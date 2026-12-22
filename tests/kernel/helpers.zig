//! Kernel-side helpers for the in-kernel tests.
//!
//! These reach into the running kernel through `@import("root")`, so they use
//! the kernel's own module instances (and their global state) rather than
//! second copies. Each helper does one measurable thing and reports the
//! result; the test cases in `main.zig` decide what is expected.

const std = @import("std");
const kernel_root = @import("root");
const cpu = kernel_root.arch.x86_64.cpu;
const vmm = kernel_root.arch.x86_64.vmm;
const usercopy = kernel_root.arch.x86_64.usercopy;
const idt = kernel_root.arch.x86_64.idt;
const gdt = kernel_root.arch.x86_64.gdt;
const uaccess = kernel_root.kernel.uaccess;
const elf = kernel_root.kernel.elf;
const heap = kernel_root.kernel.heap;
const kstack = kernel_root.kernel.kstack;
const pmm = kernel_root.kernel.pmm;
const process = kernel_root.kernel.process;
const thread = kernel_root.kernel.thread;
const vfs = kernel_root.kernel.vfs;
const name_cache = kernel_root.kernel.names;
const tarfs = kernel_root.kernel.fs.tarfs;
const backtrace = kernel_root.kernel.debug.backtrace;
const percpu = kernel_root.arch.x86_64.percpu;
const fpu = kernel_root.arch.x86_64.fpu;
const apic = kernel_root.arch.x86_64.apic;
const arch_syscall = kernel_root.arch.x86_64.syscall;
const abi = kernel_root.abi;
const hpet = kernel_root.drivers.hpet;
const pm_timer = kernel_root.drivers.pm_timer;
const tty = kernel_root.kernel.tty;
const timer = kernel_root.kernel.timer;
const clock = kernel_root.kernel.clock;
const SpinLock = kernel_root.kernel.sync.spinlock.SpinLock;
const WaitQueue = kernel_root.kernel.sync.wait_queue.WaitQueue;
const Mutex = kernel_root.kernel.sync.mutex.Mutex;
const RwLock = kernel_root.kernel.sync.rwlock.RwLock;
const random = kernel_root.kernel.random;
const nospec = kernel_root.arch.x86_64.nospec;
const meltdown = kernel_root.arch.x86_64.meltdown;
/// Where program images may be loaded and how large they may be.
pub const image_limits = process.image_limits;
/// Whether the helpers below start processes with a randomized layout.
/// Off for the tests that need two runs of a program to use exactly the
/// same memory.
pub var randomize_layout = true;

/// The limits a process gets by default.
pub const Limits = process.Limits;
/// Bytes in a kernel stack, and the usage above which the run should fail.
pub const STACK_SIZE = kstack.STACK_SIZE;
pub const STACK_WARN_BYTES = kstack.WARN_BYTES;

/// Result of loading an ELF image for inspection (see `elfProbe`).
pub const ElfProbe = struct {
    /// Entry point returned by the loader.
    entry: u64,
    /// Leaf page-table entry mapping the probed address, or 0 if unmapped.
    pte: u64,
};

/// Return the number of free physical pages.
pub fn freePages() usize {
    return pmm.free_pages;
}

/// Return true if a file exists at `path`.
pub fn hasFile(path: []const u8) bool {
    return fileExists(path);
}

/// Return the size of the file at `path`, or null if it doesn't exist.
pub fn fileSize(path: []const u8) ?u64 {
    const node = process.lookupFollowing(path) catch return null;
    defer vfs.release(&node);
    return node.size;
}

/// Read from the file at `path` starting at `offset` into
/// `buf`. Returns the number of bytes read, or null if the file doesn't exist.
pub fn readFileAt(
    path: []const u8,
    offset: u64,
    buf: []u8,
) ?usize {
    const node = process.lookupFollowing(path) catch return null;
    defer vfs.release(&node);
    return vfs.read(&node, offset, buf);
}

/// Write a pattern to both ends of physical page `page` through
/// The HHDM and return true if it reads back correctly.
pub fn pageRw(page: u64) bool {
    const memory =
        pmm.physToVirt(page)[0..pmm.PAGE_SIZE];

    memory[0] = 0xA5;
    memory[pmm.PAGE_SIZE - 1] = 0x5A;

    return memory[0] == 0xA5 and
        memory[pmm.PAGE_SIZE - 1] == 0x5A;
}

/// Allocate 257 bytes from the kernel heap, fill and verify
/// Them, then free them. Returns false on allocation failure or mismatch.
pub fn heapRoundtrip() bool {
    const memory = heap.allocator.alloc(
        u8,
        257,
    ) catch return false;

    defer heap.allocator.free(memory);

    @memset(memory, 0xBC);

    for (memory) |byte| {
        if (byte != 0xBC) return false;
    }

    return true;
}

/// Create and destroy an address space and return true if it was one page,
/// its root table, with nothing in its user half, and that page
/// was given back: exactly one page taken, and every page given back,
/// counted on this CPU with interrupts off (`pagesTakenHere`: other CPUs
/// allocate and free meanwhile). The page itself is asked too: with
/// interrupts off the freed page stays in this CPU's cache, where no
/// other CPU takes it before it is asked.
pub fn addressSpaceRoundtrip() bool {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const pages = pagesTakenHere();
    const root = vmm.createAddressSpace() catch return false;
    const entries: [*]const u64 = @ptrCast(@alignCast(pmm.physToVirt(root)));
    var ok = pmm.isAllocated(root) and pagesTakenHere() -% pages == 1;
    for (0..256) |i| ok = ok and entries[i] == 0;
    vmm.destroyAddressSpace(root);
    return ok and !pmm.isAllocated(root) and pagesTakenHere() == pages;
}

/// Load the ELF `image` into a fresh address space, then report
/// Its entry point and the leaf page-table entry mapping `addr`, and copy the
/// Bytes at `addr` (up to the end of that page) into `out`. Returns null if
/// Loading fails. The address space is always destroyed again.
pub fn elfProbe(image: []const u8, addr: u64, out: []u8) ?ElfProbe {
    const root = vmm.createAddressSpace() catch return null;
    defer vmm.destroyAddressSpace(root);
    const entry = (elf.load(root, image, process.image_limits, null) catch return null).entry;
    const pte = vmm.leafEntry(root, addr) orelse 0;
    if (vmm.translate(root, addr)) |phys| {
        const n = @min(out.len, pmm.PAGE_SIZE - (addr % pmm.PAGE_SIZE));
        @memcpy(out[0..n], pmm.physToVirt(phys)[0..n]);
    }
    return .{ .entry = entry, .pte = pte };
}

/// Load the ELF `image` into a fresh address space, destroy it again and
/// return the loader's error, or null if the image loaded.
pub fn elfLoadError(image: []const u8) ?elf.Error {
    const root = vmm.createAddressSpace() catch return error.OutOfMemory;
    defer vmm.destroyAddressSpace(root);
    _ = elf.load(root, image, process.image_limits, null) catch |e| return e;
    return null;
}

/// `elfProbe` on the file at `path`.
pub fn elfProbePath(path: []const u8, addr: u64, out: []u8) ?ElfProbe {
    const node = process.lookupFollowing(path) catch return null;
    defer vfs.release(&node);
    const image = heap.allocator.alloc(u8, node.size) catch return null;
    defer heap.allocator.free(image);
    if (vfs.read(&node, 0, image) != node.size) return null;
    return elfProbe(image, addr, out);
}

/// Return true if `process.spawn` rejects `image` and leaves
/// Physical memory and the heap exactly as they were (full rollback).
pub fn spawnFailsCleanly(image: []const u8) bool {
    // Once first: the heap keeps slabs and pages it grows by, and the
    // first attempt may be what makes it grow.
    if (process.spawn("bad", image, .{})) |p| {
        _ = process.wait(p);
        return false;
    } else |_| {}
    // Counted on this CPU, with interrupts off (`pagesTakenHere`,
    // `heap.statsHere`): other CPUs allocate and free meanwhile.
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const pages = pagesTakenHere();
    const in_use = heap.statsHere().bytes;
    const p = process.spawn("bad", image, .{}) catch {
        const taken = pagesTakenHere() -% pages;
        const bytes = heap.statsHere().bytes -% in_use;
        if (taken != 0 or bytes != 0) kernel_root.print("  failed spawn kept {d} pages, {d} heap bytes\n", .{ @as(isize, @bitCast(taken)), @as(isize, @bitCast(bytes)) });
        return taken == 0 and bytes == 0;
    };
    _ = process.wait(p); // it started; the test fails
    return false;
}

/// Whether this CPU, with what the kernel has enabled, is x86-64-v4: AVX-512
/// F, BW, CD, DQ and VL, and their state saved.
pub fn cpuHasX86_64V4() bool {
    const ebx = cpu.cpuid(7, 0).ebx;
    const want: u32 = (1 << 16) | (1 << 17) | (1 << 28) | (1 << 30) | (1 << 31); // F DQ CD BW VL
    return fpu.avx512Enabled() and ebx & want == want;
}

/// Blocks the filesystem at `/tmp` holds.
pub fn tmpBlocksUsed() usize {
    return kernel_root.kernel.fs.tmpfs.blocksUsed();
}

/// Whether the image has the fixture programs `names` (in `/fixtures`).
/// They are built from source by `tests/fixtures/build.sh`, with
/// toolchains a machine may lack; a test that needs one that is missing
/// says so and is skipped.
pub fn haveFixtures(names: []const []const u8) bool {
    var buf: [128]u8 = undefined;
    for (names) |name| {
        const path = std.fmt.bufPrint(&buf, "/fixtures/{s}", .{name}) catch return false;
        if (!fileExists(path)) {
            kernel_root.print("  skipped: the image has no {s} (tests/fixtures/build.sh)\n", .{path});
            return false;
        }
    }
    return true;
}

/// Whether the filesystem has a file at `path`.
pub fn fileExists(path: []const u8) bool {
    const node = process.lookupFollowing(path) catch return false;
    vfs.release(&node);
    return true;
}

/// Start the program in `image` and wait for it. Returns its exit status,
/// or null if it could not be started.
pub fn runImage(image: []const u8) ?u64 {
    const p = process.spawn("image", image, .{ .randomize = randomize_layout }) catch return null;
    return waitUntilGone(p);
}

/// Run the program at `path` as a child process of the current
/// Thread and wait for it. Returns its exit code (255 if it was killed by a
/// Fault), or null if it could not be started.
pub fn runProgram(path: []const u8) ?u64 {
    return runProgramLimited(path, .{});
}

/// `runProgram` with `limits` on the new process (and, by inheritance, on
/// everything it starts).
pub fn runProgramLimited(path: []const u8, limits: Limits) ?u64 {
    const p = process.spawnPath(path, .{ .limits = limits, .randomize = randomize_layout }) catch return null;
    return waitUntilGone(p);
}

/// Run the program at `path` with the arguments `argv` and the environment
/// `envp`, and wait for it. Returns its exit status, or null if it could
/// not be started.
pub fn runProgramArgs(path: []const u8, argv: []const []const u8, envp: []const []const u8) ?u64 {
    const p = process.spawnPath(path, .{ .argv = argv, .envp = envp, .randomize = randomize_layout }) catch return null;
    return waitUntilGone(p);
}

/// Look names up with the fixture `path` (`tests/fixtures/src/resolve.c`)
/// while `/test/dns` answers on the loopback address, which is named as
/// the name server for as long: the name it knows, in both of the
/// fixture's ways of asking, and one it does not. Returns 0, or the
/// number of the first failing check.
pub fn resolveNames(path: []const u8) u32 {
    const stack = kernel_root.kernel.net.stack;
    const before = stack.card_dhcp.dns;
    stack.card_dhcp.dns = 0x7F00_0001;
    defer stack.card_dhcp.dns = before;
    const server = process.spawnPath("/test/dns", .{ .randomize = randomize_layout }) catch return 1;
    var failed: u32 = 0;
    // The server has its port before anyone asks: a question sent earlier
    // is refused, and glibc's resolver, told so by each try, gives up at
    // once.
    awaitNameServer();
    if (runProgramArgs(path, &.{ "resolve", "myos.test" }, &.{}) != 0) failed = 2; // both kinds of address asked for
    if (failed == 0 and runProgramArgs(path, &.{ "resolve", "MyOS.Test", "4" }, &.{}) != 0) failed = 3; // IPv4 only; names have no case
    if (failed == 0 and runProgramArgs(path, &.{ "resolve", "nowhere.test" }, &.{}) != 2) failed = 4; // no such name
    if (failed == 0 and runProgramArgs(path, &.{ "resolve", "localhost", "4" }, &.{}) != 0) failed = 5; // from /etc/hosts, or the library itself
    // It ends by itself when nobody has asked for a while.
    if (waitUntilGone(server) != 0 and failed == 0) failed = 6;
    return failed;
}

/// Wait, for ten seconds at most, until the test's name server is bound
/// to its port.
fn awaitNameServer() void {
    const deadline = timer.now() + 10 * timer.HZ;
    while (!kernel_root.kernel.net.stack.udpBound(53) and timer.now() < deadline) {
        answerOtherCpus();
        thread.yield();
    }
}

/// The system's own programs look names up (`app/util.zig`'s resolver):
/// while `/test/dns` answers on the loopback address, `ping` finds a name
/// the server knows and reaches the machine it names (this one), is told
/// there is no such name, and knows `localhost` from `/etc/hosts` with
/// nobody asked. With no name server known a name is not found, and an
/// address still works. Returns 0, or the number of the first failing
/// check.
pub fn resolveByOwnPrograms() u32 {
    const stack = kernel_root.kernel.net.stack;
    const before = stack.card_dhcp.dns;
    defer stack.card_dhcp.dns = before;
    const ping = "/usr/bin/ping";
    var failed: u32 = 0;
    stack.card_dhcp.dns = 0;
    if (runProgramArgs(ping, &.{ "ping", "-c", "1", "loop.test" }, &.{}) != 2) failed = 1; // nobody to ask
    if (failed == 0 and runProgramArgs(ping, &.{ "ping", "-c", "1", "localhost" }, &.{}) != 0) failed = 2; // /etc/hosts
    if (failed == 0 and runProgramArgs(ping, &.{ "ping", "-c", "1", "127.0.0.1" }, &.{}) != 0) failed = 3;
    if (failed != 0) return failed;
    stack.card_dhcp.dns = 0x7F00_0001;
    const server = process.spawnPath("/test/dns", .{ .randomize = randomize_layout }) catch return 4;
    awaitNameServer();
    if (runProgramArgs(ping, &.{ "ping", "-c", "1", "loop.test" }, &.{}) != 0) failed = 5;
    if (failed == 0 and runProgramArgs(ping, &.{ "ping", "-c", "1", "LOOP.Test." }, &.{}) != 0) failed = 6;
    if (failed == 0 and runProgramArgs(ping, &.{ "ping", "-c", "1", "nowhere.test" }, &.{}) != 2) failed = 7;
    // nc, which connects over TCP, is told the same of a name; then finds
    // one, and nobody listens there.
    if (failed == 0 and runProgramArgs("/usr/bin/nc", &.{ "nc", "nowhere.test", "80" }, &.{}) != 1) failed = 8;
    if (failed == 0 and runProgramArgs("/usr/bin/nc", &.{ "nc", "loop.test", "1" }, &.{}) != 1) failed = 9;
    if (waitUntilGone(server) != 0 and failed == 0) failed = 10;
    return failed;
}

/// Start the program at `path`, note where its first instruction is, and
/// wait for it. Null if it could not be started.
pub fn entryOf(path: []const u8, randomize: bool) ?u64 {
    const p = process.spawnPath(path, .{ .randomize = randomize }) catch return null;
    const entry = p.entry;
    _ = waitUntilGone(p);
    return entry;
}

pub const PIE_BASE = process.PIE_BASE;
pub const PIE_RANDOM_PAGES = process.PIE_RANDOM_PAGES;

/// `runProgramArgs` with `limits` on the new process.
pub fn runProgramLimitedArgs(path: []const u8, argv: []const []const u8, limits: Limits) ?u64 {
    const p = process.spawnPath(path, .{ .argv = argv, .limits = limits, .randomize = randomize_layout }) catch return null;
    return waitUntilGone(p);
}

/// True if starting a program with more argument bytes than its stack
/// is given for them is refused as such.
pub fn argumentsTooLong() bool {
    const long = heap.allocator.alloc(u8, process.START_MAX) catch return false;
    defer heap.allocator.free(long);
    @memset(long, 'x');
    if (process.spawnPath("/test/hello", .{ .argv = &.{ "p", long } })) |p| {
        _ = waitUntilGone(p);
        return false;
    } else |e| {
        if (e != error.ArgumentsTooLong) return false;
    }
    return true;
}

/// Log every system call the kernel does not know, or stop doing so.
pub fn traceUnknownSyscalls(on: bool) void {
    kernel_root.kernel.syscall.trace_unknown = on;
}

/// Log every system call that fails, with its arguments and error.
pub fn traceFailingSyscalls(on: bool) void {
    kernel_root.kernel.syscall.trace_errors = on;
}

/// Log every system call with its arguments and result.
pub fn traceAllSyscalls(on: bool) void {
    kernel_root.kernel.syscall.trace_all = on;
}

/// Wait for `p` like `process.wait`, giving up the caller's reference, and
/// then until its thread has been freed as well. A process's memory is back
/// when `wait` returns; its thread and kernel stack follow when the CPU
/// that ran it has left that stack, which on another CPU is a moment
/// later. Tests that compare memory before and after wait for that too.
pub fn waitUntilGone(p: *process.Process) u64 {
    return waitGone(p, null);
}

/// `waitUntilGone`, telling in `irets` how many of the process's system
/// calls returned through `iretq` (`Process.iret_returns`).
fn waitGone(p: *process.Process, irets: ?*usize) u64 {
    process.retain(p); // to look at it after `wait` has given up one reference
    const code = process.wait(p);
    // Each of its threads holds one reference until it is freed; then ours
    // is the last. Bounded by time as well as by tries: under a hypervisor
    // the CPU that has to let go of a stack can be off the host's CPU for
    // many milliseconds, longer than a fixed number of yields takes; and a
    // caller with interrupts off sees no time pass, so the tries end it.
    const deadline = timer.now() + 10 * timer.HZ;
    var tries: usize = 0;
    while (@atomicLoad(u32, &p.refs, .monotonic) != 1) : (tries += 1) {
        if (tries >= 100_000 and (timer.now() >= deadline or tries >= 20_000_000)) break;
        answerOtherCpus();
        thread.yield();
    }
    if (irets) |n| n.* = @atomicLoad(usize, &p.iret_returns, .monotonic);
    process.release(p);
    return code;
}

/// True if a process that has ended with nobody to wait for it is no
/// process to `/proc` (`process.findShown`, `process.pidAfter`) while a
/// reference still keeps its record: its thread on the way out holds one
/// for a moment after every `wait`, and here the caller holds one.
pub fn endedProcessNotShown() bool {
    const p = process.spawnPath("/test/hello", .{ .randomize = randomize_layout }) catch return false;
    const pid = p.pid;
    process.retain(p);
    _ = process.wait(p);
    var ok = true;
    // Kept: found by those that hold processes, not by `/proc`.
    if (process.findRetained(pid)) |q| process.release(q) else ok = false;
    if (process.findShown(pid)) |q| {
        process.release(q);
        ok = false;
    }
    if (process.pidAfter(pid - 1)) |next| ok = ok and next != pid;
    // As `waitGone`: until its thread has let go, so that ours is the last.
    const deadline = timer.now() + 10 * timer.HZ;
    var tries: usize = 0;
    while (@atomicLoad(u32, &p.refs, .monotonic) != 1) : (tries += 1) {
        if (tries >= 100_000 and (timer.now() >= deadline or tries >= 20_000_000)) break;
        answerOtherCpus();
        thread.yield();
    }
    process.release(p);
    return ok;
}

/// What `runProgramIrets` found: the exit status, and how many of the
/// program's own system calls returned through `iretq`.
pub const IretRun = struct { code: u64, irets: usize };

/// Run the program at `path` and wait for it (`runProgram`), counting its
/// system calls that returned through `iretq`: its own, not every
/// process's since boot (`arch_syscall.iret_returns`), which another process's signal
/// delivery or `execve` moves too. Null if it could not be started.
pub fn runProgramIrets(path: []const u8) ?IretRun {
    const p = process.spawnPath(path, .{ .randomize = randomize_layout }) catch return null;
    var irets: usize = 0;
    const code = waitGone(p, &irets);
    return .{ .code = code, .irets = irets };
}

/// Try to start the program at `path` with `limits` and return the error
/// that stopped it. Null means it started (and now runs on its own, with
/// nobody waiting for it).
pub fn spawnError(path: []const u8, limits: Limits) ?anyerror {
    const p = process.spawnPath(path, .{ .limits = limits, .randomize = randomize_layout }) catch |e| return e;
    process.release(p);
    return null;
}

/// Size of an emergency stack, and the most any of them has been used.
pub const IST_STACK_SIZE = gdt.IST_STACK_SIZE;
pub fn istPeak() ?usize {
    return gdt.istPeak();
}

/// Nanoseconds since boot, by the kernel's clock (whatever its source).
pub fn nanos() u64 {
    return clock.nanos();
}

/// Bytes currently allocated from the kernel heap.
pub fn heapInUse() usize {
    return heap.stats().bytes_in_use;
}

// State shared by the scheduler test's worker threads.
var sched_log: [8]u8 = undefined;
var sched_len: usize = 0;
var sched_done: usize = 0;

/// Scheduler test worker: append `tag` to the log three times, yielding after
/// Each, then report completion. Interrupts stay off so only the explicit
/// Yields switch threads, which makes the interleaving deterministic.
fn schedWorker(tag: u8) void {
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    for (0..3) |_| {
        if (sched_len < sched_log.len) sched_log[sched_len] = tag;
        sched_len += 1;
        thread.yield();
    }
    signalDone(&sched_done, &done_queue);
}

/// First scheduler test worker.
fn schedWorkerA() void {
    schedWorker('A');
}

/// Second scheduler test worker.
fn schedWorkerB() void {
    schedWorker('B');
}

/// Run two kernel threads that yield to each other and check
/// That they alternate in FIFO order, that the waiting thread is woken when
/// Both are done, and that their stacks and thread structs are freed.
pub fn schedulerRoundRobin() bool {
    const in_use = heap.stats().bytes_in_use;
    const stacks = kstack.inUse();
    const pages = pmm.free_pages;
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    sched_len = 0;
    sched_done = 0;
    const a = thread.spawn(schedWorkerA, null) catch return false;
    const b = thread.spawn(schedWorkerB, null) catch return false;
    if (b.id <= a.id or a.state != .ready) return false;
    waitForDone(&sched_done, 2, &done_queue);
    return sched_len == 6 and
        std.mem.eql(u8, sched_log[0..6], "ABABAB") and
        heap.stats().bytes_in_use == in_use and // both threads reaped,
        kstack.inUse() == stacks and pmm.free_pages == pages; // with their stacks
}

/// A program with threads on every CPU runs while this thread asks for
/// its totals over and over (what `getrusage` does): no reading may be
/// absurd (more than the machine has had since boot on all its CPUs
/// together), and the kernel must not stop for an overflow, whenever a
/// thread's slice begins. Returns 0, or the number of the first failing
/// check.
pub fn runTimeWhileRunning() u32 {
    const p = process.spawnPath("/test/threads", .{ .randomize = randomize_layout }) catch return 1;
    process.retain(p);
    defer process.release(p);
    // With interrupts on, as a system call's thread has them: with them
    // off this CPU would not answer the others' requests while it asks.
    const irq = enableInterrupts();
    defer restoreInterrupts(irq);
    const most = kernel_root.kernel.stats.rdtsc() *| (percpu.count() + 1);
    var asked: usize = 0;
    // (Read anew each time round: another CPU sets it.)
    while (@as(*volatile ?u64, &p.exit_code).* == null) : (asked += 1) {
        const totals = process.schedTotals(p);
        if (totals.run > most +| kernel_root.kernel.stats.rdtsc() *| (percpu.count() + 1)) return 2;
        // Not in a tight loop: this thread would hold the lock of the
        // process tree nearly all the time.
        if (asked % 16 == 0) thread.yield();
    }
    if (waitUntilGone(p) != 0) return 3;
    return if (asked == 0) 4 else 0;
}

/// A wake that arrives before `block` must make `block`
/// Return immediately (otherwise this test hangs and times out).
pub fn wakeBeforeBlock() bool {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const me = thread.current();
    thread.wake(me);
    if (!me.wake_pending or me.state != .running) return false;
    thread.block();
    return !me.wake_pending and me.state == .running;
}

/// Mount the tar archive `image`, read the file at `path` from
/// `offset` into `buf`, then remount the initrd. Returns the bytes read, or
/// Null if the file is not found.
pub fn tarfsRead(image: []const u8, path: []const u8, offset: u64, buf: []u8) ?usize {
    const fs = tarfs.use(image);
    defer _ = tarfs.use(kernel_root.initrd_image);
    const node = fs.lookup(fs.ctx, path) orelse return null;
    return vfs.read(&node, offset, buf);
}

/// A block device (`src/kernel/block/device.zig`).
pub const BlockDevice = kernel_root.kernel.block.device.Device;

/// The block device registered as `name`, or null.
pub fn blockDevice(name: []const u8) ?*const BlockDevice {
    return kernel_root.kernel.block.registry.find(name);
}

/// The names of the block devices registered, in order, separated by
/// spaces, in `buf`.
pub fn blockDeviceNames(buf: []u8) []const u8 {
    var it = kernel_root.kernel.block.registry.iterator();
    var len: usize = 0;
    while (it.next()) |d| {
        const sep: []const u8 = if (len == 0) "" else " ";
        const s = std.fmt.bufPrint(buf[len..], "{s}{s}", .{ sep, d.name }) catch break;
        len += s.len;
    }
    return buf[0..len];
}

/// The memory behind the disk `memoryDisk` makes: 128 KiB, static,
/// since a registered device is never removed and so must never point
/// at memory that is given back.
var memory_disk_bytes: [256 * 512]u8 = undefined;
var memory_disk: kernel_root.kernel.block.memory.Memory = .{ .bytes = &memory_disk_bytes, .block_size = 512 };

/// The disk "ram0" in memory, with a GPT of two partitions ("a" from
/// block 40 to 99, "b" from 100 to 222, the last usable block), added
/// as a driver adds one (`disks.addDisk`). Made on the first call; later
/// calls return it as it is. Null if it could not be made.
pub fn memoryDisk() ?*const BlockDevice {
    const block = kernel_root.kernel.block;
    if (block.registry.find("ram0")) |d| return d;
    @memset(&memory_disk_bytes, 0);
    const dev = memory_disk.device("ram0");
    const scratch = heap.allocator.alloc(u8, 512) catch return null;
    defer heap.allocator.free(scratch);
    const guid = block.gpt.guid("6D794F53-0000-4000-8000-72616D300000");
    block.gpt.write(&dev, scratch, guid, &.{
        .{ .unique_guid = guid, .first_lba = 40, .last_lba = 99, .name = "a" },
        .{ .unique_guid = guid, .first_lba = 100, .last_lba = 222, .name = "b" },
    }) catch return null;
    return block.disks.addDisk(dev) catch null;
}

/// Whether `path` is the node of the block device `d` (its type and
/// number, as `/dev` has one for each).
pub fn isNodeOf(path: []const u8, d: *const BlockDevice) bool {
    const k = kernel_root.kernel;
    const word = k.vfs.fifoAt(path) orelse return false;
    const n = k.devices.Special.of(word).asNode() orelse return false;
    return n.type == .block and n.rdev == k.block.devnode.number(d);
}

/// Register `d` with the kernel's registry (what the test checks is refused).
pub fn registerBlockDevice(d: BlockDevice) kernel_root.kernel.block.registry.AddError!*const BlockDevice {
    return kernel_root.kernel.block.registry.register(d);
}

/// The bytes of the memory disk, for checking where a write landed.
pub fn memoryDiskBytes() []const u8 {
    return &memory_disk_bytes;
}

/// FAT32 volumes in the VFS (`src/kernel/fs/fatfs.zig`).
pub const fatfs = kernel_root.kernel.fs.fatfs;
/// EROFS volumes in the VFS (`src/kernel/fs/erofsfs.zig`).
pub const erofsfs = kernel_root.kernel.fs.erofsfs;
pub const erofs = kernel_root.kernel.fs.erofs;
/// The VFS, for what a test reads through it.
pub const Vfs = vfs;

fn vfsHas(path: []const u8) bool {
    const n = kernel_root.kernel.vfs.lookup(path) orelse return false;
    kernel_root.kernel.vfs.release(&n);
    return true;
}

/// What a path names follows every change, on a filesystem that keeps
/// the paths it has looked up (`blockfs.Names`): in the directory `/mnt`,
/// a name that is not there (asked twice), made, written, renamed away
/// (the old name asked first), a directory made and removed, the file
/// removed, made again. Each asked twice, so that the second answer is
/// one that was kept. Returns 0, or the first failing check.
pub fn namesFollowChanges() u32 {
    const kvfs = kernel_root.kernel.vfs;
    const a = "/mnt/names-a.txt";
    const b = "/mnt/names-b.txt";
    const d = "/mnt/names-d";
    if (vfsHas(a) or vfsHas(a)) return 1;
    var m: kvfs.Meta = undefined;
    if (kvfs.metaAt(a, &m)) return 2;
    {
        const n = kvfs.create(a) catch return 3;
        defer kvfs.release(&n);
        if ((kvfs.write(&n, 0, "12345") catch return 4) != 5) return 4;
    }
    if (!vfsHas(a) or !vfsHas(a) or kvfs.isDirectory(a)) return 5;
    if (vfsHas(b)) return 6;
    kvfs.rename(a, b) catch return 7;
    if (vfsHas(a) or vfsHas(a) or !vfsHas(b) or !vfsHas(b)) return 8;
    if (kvfs.isDirectory(d) or kvfs.isDirectory(d)) return 9;
    kvfs.mkdir(d) catch return 10;
    if (!kvfs.isDirectory(d) or !kvfs.isDirectory(d) or vfsHas(d)) return 11;
    kvfs.rmdir(d) catch return 12;
    if (kvfs.isDirectory(d) or kvfs.isDirectory(d)) return 13;
    kvfs.unlink(b) catch return 14;
    if (vfsHas(b) or vfsHas(b) or kvfs.metaAt(b, &m)) return 15;
    {
        const n = kvfs.create(a) catch return 16;
        kvfs.release(&n);
    }
    if (!vfsHas(a) or !vfsHas(a)) return 17;
    kvfs.unlink(a) catch return 18;
    if (vfsHas(a)) return 19;
    return 0;
}

/// The whole of the file at `path` (no links followed), read through the
/// VFS in pieces of `piece` bytes into `buf`; null if there is none, it
/// does not fit, or a read fails.
pub fn vfsContents(path: []const u8, buf: []u8, piece: usize) ?[]const u8 {
    const node = vfs.lookup(path) orelse return null;
    defer vfs.release(&node);
    if (node.size > buf.len) return null;
    var at: usize = 0;
    while (at < node.size) {
        const n = vfs.readChecked(&node, at, buf[at..@min(node.size, at + piece)]) catch return null;
        if (n == 0) return null;
        at += n;
    }
    return buf[0..at];
}

/// Room for one name of a listing: not on the stack, since a listing goes
/// deep (through a filesystem on a disk, down to the driver).
var listing_name: [vfs.NAME_MAX]u8 = undefined;

/// The names `vfs.next` gives for the directory `dir`, joined with '|',
/// in `out`.
pub fn vfsListing(dir: []const u8, out: []u8) []const u8 {
    var cookie: u64 = 0;
    var len: usize = 0;
    while (vfs.next(dir, &cookie, &listing_name)) |e| {
        const sep: []const u8 = if (len == 0) "" else "|";
        if (len + sep.len + e.name.len > out.len) break;
        @memcpy(out[len..][0..sep.len], sep);
        @memcpy(out[len + sep.len ..][0..e.name.len], e.name);
        len += sep.len + e.name.len;
    }
    return out[0..len];
}

/// What a listing gave, summed up: its entries (name, kind, number, the
/// position after each) hashed in order, and counted; as a `vfs.List`
/// that takes `left` more at most.
const ListSum = struct {
    hash: u64 = 0xcbf29ce484222325,
    n: usize = 0,
    left: usize = std.math.maxInt(usize),

    fn add(s: *ListSum, e: *const vfs.DirEntry, after: u64) void {
        for (e.name) |c| s.mix(c);
        s.mix(@backingInt(e.kind));
        for (std.mem.asBytes(&e.ino)) |c| s.mix(c);
        for (std.mem.asBytes(&after)) |c| s.mix(c);
        s.n += 1;
    }

    fn mix(s: *ListSum, c: u8) void {
        s.hash = (s.hash ^ c) *% 0x100000001b3;
    }

    fn take(ctx: *anyopaque, e: *const vfs.DirEntry, after: u64) bool {
        const s: *ListSum = @ptrCast(@alignCast(ctx));
        if (s.left == 0) return false;
        s.left -= 1;
        s.add(e, after);
        return true;
    }
};

/// A stage for `listsInBatches`, as large as `getdents64`'s.
var listing_stage: [1792]u8 = undefined;

/// Whether `dir` listed by `vfs.list` in batches of 1, 2, 3 and all, with
/// no stage and with stages of a few sizes (`vfs.List.stage`), gives
/// what `vfs.next` gives an entry at a time: 0, else which differed. The
/// number of entries into `count`.
pub fn listsInBatches(dir: []const u8, count: *usize) u32 {
    var want: ListSum = .{};
    var cookie: u64 = 0;
    while (vfs.next(dir, &cookie, &listing_name)) |e| want.add(&e, cookie);
    count.* = want.n;
    const stages = [_]usize{ 0, vfs.Gathered.MIN, vfs.Gathered.MIN + 40, listing_stage.len };
    for (stages, 0..) |stage, si| {
        for ([_]usize{ 1, 2, 3, std.math.maxInt(usize) }, 0..) |per, pi| {
            var got: ListSum = .{};
            var c: u64 = 0;
            var calls: usize = 0;
            while (true) : (calls += 1) {
                if (calls > 1_000_000) return @intCast(1 + si * 10 + pi);
                got.left = per;
                var l: vfs.List = .{ .ctx = &got, .take = ListSum.take, .name_buf = &listing_name, .stage = listing_stage[0..stage] };
                vfs.list(dir, &c, &l);
                if (!l.full) break;
            }
            if (got.hash != want.hash or got.n != want.n) return @intCast(50 + si * 10 + pi);
        }
    }
    return 0;
}

/// Return the name of the function containing code address
/// `addr`, or null if it can't be symbolized.
pub fn symbolize(addr: u64) ?[]const u8 {
    const sym = backtrace.symbolize(addr) orelse return null;
    return sym.name;
}

/// Store the return addresses of the caller's frame chain in
/// `out`, innermost first (the first one points into the caller).
pub noinline fn captureBacktrace(out: []u64) usize {
    return backtrace.capture(@frameAddress(), out);
}

/// In a fresh address space, map one user page, check that
/// `vmm.translate` finds it (including an offset into the page) and that
/// Neighbouring pages are unmapped, then destroy the address space and check
/// That no physical pages leaked.
pub fn vmmMapTranslate() bool {
    const flags = cpu.saveAndDisableInterrupts(); // (`freeHere`)
    defer cpu.restoreInterrupts(flags);
    const before = freeHere();
    const root = vmm.createAddressSpace() catch return false;
    const virt: u64 = 0x40_0000;
    const phys = pmm.alloc() orelse {
        vmm.destroyAddressSpace(root);
        return false;
    };
    vmm.map(root, virt, phys, vmm.USER | vmm.WRITABLE, false) catch return false;
    const ok = vmm.translate(root, virt) == phys and
        vmm.translate(root, virt + 0x123) == phys + 0x123 and
        vmm.translate(root, virt + pmm.PAGE_SIZE) == null and
        vmm.translate(root, virt - pmm.PAGE_SIZE) == null and
        vmm.translate(root, 0x7FFF_0000_0000) == null;
    vmm.destroyAddressSpace(root); // frees the mapped page and its tables too
    return ok and freeHere() == before;
}

/// Check that the heap usage counters track an allocation, a shrink and a
/// free, and return to their starting value. Counted as this CPU's
/// change of them (`heap.statsHere`), with interrupts off: the counters
/// themselves are every CPU's, and a thread on another CPU (TCP's, the
/// page cache's) allocates and frees between two readings.
pub fn heapStats() bool {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    // A small block: counted at its size class, resized in place only
    // within it.
    const small = heap.allocator.alloc(u8, 100) catch return false;
    const t1 = heap.statsHere();
    const same_class = heap.allocator.resize(small, 120);
    const other_class = heap.allocator.resize(small.ptr[0..120], 20);
    const t2 = heap.statsHere();
    heap.allocator.free(small.ptr[0..120]);
    if (!same_class or other_class or t2.bytes != t1.bytes) return false;

    // A large one: counted as rounded, shrunk in place.
    const s0 = heap.statsHere();
    const mem = heap.allocator.alloc(u8, 10000) catch return false;
    const s1 = heap.statsHere();
    const g1 = heap.stats();
    const shrunk = heap.allocator.resize(mem, 5000);
    const s2 = heap.statsHere();
    heap.allocator.free(mem[0..5000]);
    const s3 = heap.statsHere();
    const g3 = heap.stats();
    return s1.allocs == s0.allocs +% 1 and
        s1.bytes == s0.bytes +% 10000 and // a multiple of 16 already
        g1.peak_bytes >= g1.bytes_in_use and
        shrunk and s2.bytes == s0.bytes +% 5008 and // 5000 rounded up to 16
        s3.frees == s0.frees +% 1 and s3.allocs == s1.allocs and
        s3.bytes == s0.bytes and
        g3.bytes_mapped >= g3.bytes_in_use;
}

/// Address of the user page mapped by `enterUserPageSpace`.
pub const USER_PAGE: u64 = 0x40_0000;

/// Allocate a zeroed page and map it at `virt` in `root` with `flags`.
/// Returns its physical address, or null if memory ran out.
fn mapUserPage(root: u64, virt: u64, flags: u64) ?u64 {
    const phys = pmm.alloc() orelse return null;
    @memset(pmm.physToVirt(phys)[0..pmm.PAGE_SIZE], 0);
    vmm.map(root, virt, phys, flags, false) catch {
        pmm.free(phys);
        return null;
    };
    return phys;
}

/// True if copying `len` bytes from user address `addr` fails with a fault.
fn readFaults(addr: u64, len: usize) bool {
    var buf: [32]u8 = undefined;
    return uaccess.copyFromUser(buf[0..len], addr) == error.Fault;
}

/// True if copying `len` bytes to user address `addr` fails with a fault.
fn writeFaults(addr: u64, len: usize) bool {
    const buf: [32]u8 = @splat(0xEE);
    return uaccess.copyToUser(addr, buf[0..len]) == error.Fault;
}

/// Exercise `copyFromUser`/`copyToUser` against a private address space with
/// two writable pages at 0x400000, a hole at 0x402000 and a read-only page
/// at 0x403000. Returns 0 if everything behaves, otherwise the number of the
/// first failing check.
pub fn userCopyChecks() u32 {
    const flags = cpu.saveAndDisableInterrupts(); // no thread switch while the root is swapped
    defer cpu.restoreInterrupts(flags);
    const pages_before = freeHere();
    const root = vmm.createAddressSpace() catch return 99;
    const rw = vmm.USER | vmm.WRITABLE | vmm.NX;
    const p0 = mapUserPage(root, 0x40_0000, rw);
    const p1 = mapUserPage(root, 0x40_1000, rw);
    const ro = mapUserPage(root, 0x40_3000, vmm.USER | vmm.NX);
    vmm.loadRoot(root);
    const failed = userCopyChecksIn(p0, p1, ro);
    vmm.loadRoot(vmm.kernel_root);
    vmm.destroyAddressSpace(root);
    if (failed != 0) return failed;
    return if (freeHere() == pages_before) 0 else 100;
}

/// The checks of `userCopyChecks`, run with its address space loaded.
/// `p0`, `p1` and `ro` are the physical pages behind 0x400000, 0x401000 and 0x403000.
fn userCopyChecksIn(p0: ?u64, p1: ?u64, ro: ?u64) u32 {
    const first = pmm.physToVirt(p0 orelse return 1);
    const second = pmm.physToVirt(p1 orelse return 1);
    const readonly = pmm.physToVirt(ro orelse return 1);
    const end = kernel_root.kernel.user_range.USER_END;
    var buf: [16]u8 = undefined;

    // A buffer crossing a page boundary is written and read back whole.
    const msg = "0123456789abcdef";
    uaccess.copyToUser(0x40_0FF8, msg) catch return 2;
    if (!std.mem.eql(u8, first[0xFF8..0x1000], msg[0..8])) return 3;
    if (!std.mem.eql(u8, second[0..8], msg[8..])) return 4;
    uaccess.copyFromUser(&buf, 0x40_0FF8) catch return 5;
    if (!std.mem.eql(u8, &buf, msg)) return 6;

    // Unmapped page, null, and never-mapped parts of user space.
    if (!readFaults(0x40_2000, 8) or !writeFaults(0x40_2000, 8)) return 7;
    if (!readFaults(0, 8) or !writeFaults(0, 8)) return 8;
    if (!readFaults(0x7000_0000_0000, 8)) return 9;

    // Partly mapped: starts in the second page, runs into the hole. The
    // bytes before the hole were written, as documented.
    if (!readFaults(0x40_1FF8, 16) or !writeFaults(0x40_1FF8, 16)) return 10;
    if (second[0xFFF] != 0xEE) return 11;
    // The last mapped bytes on their own are fine.
    uaccess.copyFromUser(buf[0..8], 0x40_1FF8) catch return 12;

    // Read-only page: readable, not writable, contents untouched.
    readonly[0] = 0x77;
    uaccess.copyFromUser(buf[0..1], 0x40_3000) catch return 13;
    if (buf[0] != 0x77) return 14;
    if (!writeFaults(0x40_3000, 8) or readonly[0] != 0x77) return 15;
    // Starting in the read-only page and running off its end fails as well.
    if (!writeFaults(0x40_3FF8, 16)) return 16;

    // Kernel pointers, the end of user space, and address + length overflow
    // are rejected before any memory is touched.
    if (!readFaults(@intFromPtr(&buf), 8) or !writeFaults(@intFromPtr(&buf), 8)) return 17;
    if (!readFaults(0xFFFF_8000_0000_0000, 8) or !readFaults(end, 1)) return 18;
    if (!readFaults(end - 4, 8) or !writeFaults(end - 4, 8)) return 19;
    if (!readFaults(std.math.maxInt(u64) - 3, 8) or !writeFaults(std.math.maxInt(u64) - 3, 8)) return 20;
    if (!readFaults(0x8000_0000_0000 + 0x1000, 8)) return 21; // non-canonical

    // Empty copies succeed without touching memory, even at unmapped addresses.
    uaccess.copyFromUser(buf[0..0], 0x40_2000) catch return 22;
    uaccess.copyToUser(end, buf[0..0]) catch return 23;

    const strings = stringChecks(first, second);
    if (strings != 0) return 30 + strings;

    // The user-access window is closed again after successful and failed copies.
    if (cpu.readFlags() & (1 << 18) != 0) return 24; // RFLAGS.AC
    return 0;
}

/// `copyStringFromUser`, which reads in pieces (128 bytes, then twice
/// the last) that stop at a page's end: strings of every length around
/// the pieces' ends, one across the two pages, one that ends at the last
/// byte before the hole, one that runs into it, and one longer than the
/// buffer. `first` and `second` are the pages at 0x400000 and 0x401000;
/// 0x402000 is unmapped.
fn stringChecks(first: [*]u8, second: [*]u8) u32 {
    var dst: [1024]u8 = undefined;
    const lengths = [_]usize{ 0, 1, 126, 127, 128, 129, 383, 384, 385, 895, 896, 897, 1022 };
    for (lengths) |len| {
        for ([_]usize{ 0, 0x10, 0xF00 }) |start| {
            // The string at `start` in the first page, a NUL after it, and
            // bytes that are no NUL behind.
            for (0..0x2000 - start) |k| {
                const b: u8 = if (k == len) 0 else 'a' + @as(u8, @intCast(k % 26));
                if (start + k < 0x1000) first[start + k] = b else second[start + k - 0x1000] = b;
            }
            const got = uaccess.copyStringFromUser(&dst, 0x40_0000 + start) catch return 1;
            if (got != len or dst[len] != 0) return 2;
            for (0..len) |k| if (dst[k] != 'a' + @as(u8, @intCast(k % 26))) return 3;
        }
    }
    // Ends at the last byte before the hole: no fault.
    @memset(second[0xF00..0xFFF], 'x');
    second[0xFFF] = 0;
    const got = uaccess.copyStringFromUser(&dst, 0x40_1F00) catch return 4;
    if (got != 0xFF) return 5;
    // Runs into the hole: a fault.
    second[0xFFF] = 'x';
    if (uaccess.copyStringFromUser(&dst, 0x40_1F00)) |_| return 6 else |e| if (e != error.Fault) return 7;
    // Longer than the buffer: too long, before the hole is reached.
    @memset(second[0..0x1000], 'y');
    if (uaccess.copyStringFromUser(dst[0..300], 0x40_1000)) |_| return 8 else |e| if (e != error.TooLong) return 9;
    return 0;
}

/// True if write protection in ring 0, UMIP, SMEP and SMAP are all switched
/// on, both in the kernel's bookkeeping and in the control registers.
pub fn userProtectionOn() bool {
    const cr4 = cpu.readCr4();
    return usercopy.umip_enabled and usercopy.smep_enabled and usercopy.smapEnabled() and
        cr4 & (1 << 11) != 0 and cr4 & (1 << 20) != 0 and cr4 & (1 << 21) != 0 and
        cpu.readCr0() & (1 << 16) != 0;
}

const RFLAGS_AC: u64 = 1 << 18;
/// A vector no device uses, for `acClearedOnKernelEntry`.
const AC_TEST_VECTOR = 0xF0;
var ac_seen_in_handler: ?bool = null;

/// Interrupt handler for `acClearedOnKernelEntry`: record RFLAGS.AC.
fn acProbe(_: *idt.Frame) void {
    ac_seen_in_handler = cpu.readFlags() & RFLAGS_AC != 0;
}

/// Check that SMAP's user-access override (RFLAGS.AC) cannot leak into the
/// kernel: an interrupt taken while AC is set runs its handler with AC clear
/// and gives the interrupted code its AC back, and the `syscall` flag mask
/// clears AC on entry. Returns 0, or the number of the first failing check.
pub fn acClearedOnKernelEntry() u32 {
    if (!usercopy.smapEnabled()) return 1; // `stac` would be an invalid opcode
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    ac_seen_in_handler = null;
    idt.register(AC_TEST_VECTOR, acProbe);
    asm volatile (
        \\ .byte 0x0f, 0x01, 0xcb   # stac
        \\ int $0xF0
    );
    const ac_after = cpu.readFlags() & RFLAGS_AC != 0;
    asm volatile (".byte 0x0f, 0x01, 0xca"); // clac
    const seen = ac_seen_in_handler orelse return 2; // the handler never ran
    if (seen) return 3; // the handler ran with user access allowed
    if (!ac_after) return 4; // the interrupted code lost its AC
    if (cpu.readFlags() & RFLAGS_AC != 0) return 5;
    if (cpu.rdmsr(0xC0000084) & RFLAGS_AC == 0) return 6; // SFMASK must clear AC on syscall
    return 0;
}

/// A vector no device uses, for `emergencyStacks`.
const IST_TEST_VECTOR = 0xF1;
var ist_probe_frame: u64 = 0;

/// Interrupt handler for `emergencyStacks`: record where the CPU pushed the
/// interrupt frame, which tells which stack the handler runs on.
fn istProbe(f: *idt.Frame) void {
    ist_probe_frame = @intFromPtr(f);
}

/// True if `addr` lies in the emergency stack with IST index `index`.
fn onIstStack(index: u3, addr: u64) bool {
    const stack = gdt.istStack(index);
    const low = @intFromPtr(stack.ptr);
    return addr >= low and addr < low + stack.len;
}

/// Raise `IST_TEST_VECTOR` with its gate set to IST index `ist` and return
/// the address of the frame its handler saw (0 if the handler never ran).
fn istProbeFrame(ist: u3) u64 {
    ist_probe_frame = 0;
    idt.setGateIst(IST_TEST_VECTOR, ist);
    asm volatile ("int $0xF1");
    idt.setGateIst(IST_TEST_VECTOR, 0);
    return ist_probe_frame;
}

/// Check the emergency stacks: the double-fault, NMI, debug and
/// machine-check gates name their own IST entries, the TSS points those at
/// the ends of four separate, 16-byte aligned stacks, no other exception
/// uses an IST stack, and the CPU really switches to each such stack (and
/// back) when a gate asks for it. Returns 0, or the number of the first
/// failing check.
pub fn emergencyStacks() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);

    // Vector and the IST index its gate must name.
    const gates = [_]struct { vector: u8, ist: u3 }{
        .{ .vector = 8, .ist = gdt.IST_DOUBLE_FAULT },
        .{ .vector = 2, .ist = gdt.IST_NMI },
        .{ .vector = 1, .ist = gdt.IST_DEBUG },
        .{ .vector = 18, .ist = gdt.IST_MACHINE_CHECK },
    };
    for (gates) |g| {
        if (idt.gateIst(g.vector) != g.ist) return 1;
    }
    vectors: for (0..256) |vec| {
        for (gates) |g| {
            if (g.vector == vec) continue :vectors;
        }
        if (idt.gateIst(@intCast(vec)) != 0) return 2;
    }

    // Each index has a stack of its own; the TSS points at its aligned end.
    for (gdt.IST_INDEXES, 0..) |index, n| {
        const stack = gdt.istStack(index);
        const low = @intFromPtr(stack.ptr);
        // (Less 16 bytes: the CPU's per-CPU pointer and padding.)
        if (gdt.istTop(index) != low + stack.len - 16 or gdt.istTop(index) % 16 != 0) return 3;
        for (gdt.IST_INDEXES[n + 1 ..]) |other_index| {
            const other = gdt.istStack(other_index);
            const other_low = @intFromPtr(other.ptr);
            if (low < other_low + other.len and other_low < low + stack.len) return 4; // they overlap
        }
    }
    used: for (1..8) |index| {
        for (gdt.IST_INDEXES) |in_use| {
            if (in_use == index) continue :used;
        }
        if (gdt.istTop(@intCast(index)) != 0) return 5;
    }

    idt.register(IST_TEST_VECTOR, istProbe);
    const plain = istProbeFrame(0);
    if (plain == 0) return 6; // the handler never ran
    for (gdt.IST_INDEXES) |index| {
        if (onIstStack(index, plain)) return 7;
        if (!onIstStack(index, istProbeFrame(index))) return 10 + @as(u32, index);
    }
    // Back on the thread's own stack: a local is not on an emergency stack.
    var here: u8 = 0;
    const here_addr = @intFromPtr(&here);
    here = 1;
    for (gdt.IST_INDEXES) |index| {
        if (onIstStack(index, here_addr)) return 8;
    }
    return 0;
}

/// True if `addr` is mapped in the kernel's page tables.
fn kernelMapped(addr: u64) bool {
    return vmm.translate(vmm.kernel_root, addr) != null;
}

/// Check the kernel stack allocator: a stack is `STACK_SIZE` bytes of
/// writable, non-executable pages with an unmapped guard page right below
/// it; two stacks never touch; freeing unmaps the pages, returns them to the
/// PMM and releases the slot for reuse; and the current thread (the boot
/// thread included) runs on such a stack. Returns 0, or the number of the
/// first failing check. Alone (the other CPUs parked) and with interrupts
/// off: which slot and which kept stack a thread made meanwhile would
/// take is what is checked, and pages are counted as this CPU takes
/// them (`freeHere`).
pub fn kernelStacks() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    kstack.trim(); // stacks kept for reuse would come first, already mapped

    // The page tables of the first slots exist by now, so pages balance exactly.
    const pages = freeHere();
    const in_use = kstack.inUse();

    const a = kstack.alloc() orelse return 1;
    const b = kstack.alloc() orelse return 2;
    const a_low = @intFromPtr(a.ptr);
    const b_low = @intFromPtr(b.ptr);
    if (a.len != kstack.STACK_SIZE or a_low % pmm.PAGE_SIZE != 0) return 3;
    if (!kstack.owns(a) or !kstack.owns(b)) return 4;
    if (kstack.inUse() != in_use + 2) return 5;
    if (freeHere() != pages - 2 * kstack.STACK_PAGES) return 6;

    // Guard pages: unmapped below each stack, and recognized as guards.
    if (kernelMapped(a_low - 1) or kernelMapped(b_low - 1)) return 7;
    if (!kstack.isGuard(a_low - 1) or !kstack.isGuard(a_low - pmm.PAGE_SIZE)) return 8;
    if (kstack.isGuard(a_low) or kstack.isGuard(a_low + a.len - 1)) return 9;
    if (kstack.isGuard(@intFromPtr(&kernelStacks)) or kstack.isGuard(0)) return 10;
    // The stacks do not overlap and a guard page lies between them.
    const lower = @min(a_low, b_low);
    const upper = @max(a_low, b_low);
    if (upper < lower + kstack.STACK_SIZE + pmm.PAGE_SIZE) return 11;

    // Every page is mapped writable and not executable, to distinct frames.
    var frames: [kstack.STACK_PAGES]u64 = undefined;
    for (0..kstack.STACK_PAGES) |i| {
        const virt = a_low + i * pmm.PAGE_SIZE;
        const e = vmm.leafEntry(vmm.kernel_root, virt) orelse return 12;
        if (e & vmm.WRITABLE == 0 or e & vmm.NX == 0 or e & vmm.USER != 0) return 13;
        frames[i] = vmm.translate(vmm.kernel_root, virt).?;
        for (frames[0..i]) |other| if (other == frames[i]) return 14;
    }
    @memset(a, 0xA5); // the whole stack is usable
    @memset(b, 0x5A);
    if (a[0] != 0xA5 or a[a.len - 1] != 0xA5 or b[0] != 0x5A) return 15;

    // A freed stack is kept, still mapped, and the next alloc gets it back
    // without mapping anything; it is no thread's in the meantime.
    kstack.free(a);
    if (kstack.inUse() != in_use + 1 or kstack.cachedPages() != kstack.STACK_PAGES) return 16;
    if (!kernelMapped(a_low) or kernelMapped(a_low - 1)) return 16; // its guard still unmapped
    const kept = kstack.alloc() orelse return 16;
    if (@intFromPtr(kept.ptr) != a_low or kstack.cachedPages() != 0 or freeHere() != pages - 2 * kstack.STACK_PAGES) return 16;
    kstack.free(kept);
    // Given back for good (`trim`): unmapped, pages and slot free.
    kstack.trim();
    if (kernelMapped(a_low) or kernelMapped(a_low + a.len - 1)) return 16;
    if (kstack.inUse() != in_use + 1 or freeHere() != pages - kstack.STACK_PAGES) return 17;
    const again = kstack.alloc() orelse return 18;
    if (@intFromPtr(again.ptr) != a_low) return 19; // the slot is reused
    again[0] = 1; // and its new pages are reachable (no stale TLB entry)
    kstack.free(again);
    kstack.free(b);
    kstack.trim();
    if (kstack.inUse() != in_use or freeHere() != pages) return 20;

    // This thread runs on a kernel stack from the allocator.
    const mine = thread.current().stack orelse return 21;
    if (!kstack.owns(mine)) return 22;
    var here: u8 = 0;
    const here_addr = @intFromPtr(&here);
    here = 1;
    if (here_addr < @intFromPtr(mine.ptr) or here_addr >= @intFromPtr(mine.ptr) + mine.len) return 23;
    return 0;
}

/// Use at least `bytes` of stack, write to all of it and return the lowest
/// address written. The buffer's address escapes, so the optimizer has to
/// keep it on the stack.
noinline fn touchStack(comptime bytes: usize) usize {
    var pad: [bytes]u8 = undefined;
    @memset(&pad, 0xEE);
    std.mem.doNotOptimizeAway(&pad);
    return @intFromPtr(&pad);
}

// State of the stack usage test's worker thread.
var usage_needed: ?usize = null;
var usage_measured: ?usize = null;
var usage_done: usize = 0;

/// Stack usage test worker: write to 1 KiB of stack and compare the measured
/// usage with how deep that write really was. Nothing is assumed about how
/// much of the stack was used before: a timer interrupt may already have run
/// on it before this function turned interrupts off.
fn stackUsageWorker() void {
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    const mine = thread.current().stack.?;
    const lowest = touchStack(1024);
    usage_needed = @intFromPtr(mine.ptr) + mine.len - lowest;
    usage_measured = kstack.used(mine);
    signalDone(&usage_done, &done_queue);
}

/// Check the stack high-water mark: a fresh stack counts as unused, writing
/// to it is measured from the top, a thread's usage covers the deepest
/// address it wrote to, exited threads are recorded when reaped, and nothing in this test
/// run has come close to filling its stack. Returns 0, or the number of the
/// first failing check.
pub fn stackUsage() u32 {
    if (!kstack.track_usage) return 1; // the test kernel always measures
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);

    // A fresh stack is unused; usage is the distance from the top to the lowest write.
    const s = kstack.alloc() orelse return 2;
    if (kstack.used(s) != 0) return 3;
    s[s.len - 8] = 0;
    if (kstack.used(s) != 8) return 4;
    s[s.len - 1000] = 0;
    if (kstack.used(s) != 1000) return 5;
    s[0] = 0;
    if (kstack.used(s) != kstack.STACK_SIZE) return 6;
    kstack.free(s);
    const again = kstack.alloc() orelse return 7; // a reused slot starts clean
    if (kstack.used(again) != 0) return 8;
    kstack.free(again);

    // A thread's usage is at least as deep as the lowest address it wrote to.
    usage_needed = null;
    usage_measured = null;
    usage_done = 0;
    _ = thread.spawn(stackUsageWorker, null) catch return 9;
    waitForDone(&usage_done, 1, &done_queue);
    const needed = usage_needed orelse return 10;
    const measured = usage_measured orelse return 11;
    if (needed < 1024 or measured < needed or measured > kstack.STACK_SIZE) return 12;
    // The worker has exited and was reaped when this thread was switched
    // back to, which recorded its usage.
    thread.yield();
    if (kstack.peak() < measured) return 13;

    // This thread's own usage is plausible and can be recorded.
    const mine = thread.recordStackUsage() orelse return 14;
    if (mine == 0 or mine > kstack.STACK_SIZE) return 15;
    if (kstack.peak() < mine) return 16;
    return 0;
}

/// Record the current (boot) thread's stack usage and return the largest
/// usage any thread has had in this run, for the end-of-run report.
pub fn stackPeak() usize {
    _ = thread.recordStackUsage();
    // And every other stack there is: the threads that never exit.
    kstack.recordAll();
    return kstack.peak();
}

/// How much deeper than an ordinary allocation one goes that has to
/// grow the heap (a new slab from a chunk the free list does not have:
/// pages mapped, a page of the physical allocator's taken for each);
/// 0 until `allocDepth` and `allocDepthGrowing` have both run, each on a
/// thread of its own.
pub var alloc_depth: usize = 0;
pub var alloc_depth_growing: usize = 0;

/// For `onThread`: blocks of 1 KiB taken from the heap with interrupts
/// off (nothing else is on this stack meanwhile), and how far below the
/// frame that takes them the stack was used; 0 if that is not measured
/// or it failed.
pub fn allocDepth() u32 {
    alloc_depth = allocDepthOf(false);
    return @intCast(alloc_depth);
}

/// The same with the heap made to grow for one of them (`heap.grow_next`).
pub fn allocDepthGrowing() u32 {
    alloc_depth_growing = allocDepthOf(true);
    return @intCast(alloc_depth_growing);
}

const DepthBlock = struct { next: ?*DepthBlock, pad: [1000]u8 };

noinline fn allocDepthOf(grow: bool) usize {
    var list: ?*DepthBlock = null;
    var ok = !grow;
    var used: usize = 0;
    {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        // What is below this frame counts from here: the stack under it
        // marked unused again (nothing is there with interrupts off),
        // and looked at before they are on again.
        // (The ordinary one is a block this CPU keeps: one it was just
        // given back.)
        if (!grow) heap.allocator.destroy(heap.allocator.create(DepthBlock) catch return 0);
        const stack = thread.current().stack orelse return 0;
        const here = @frameAddress() - @intFromPtr(stack.ptr);
        if (here < 4096 or here > stack.len) return 0;
        kstack.markUnused(stack[0 .. (here - 1024) & ~@as(usize, 7)]);
        defer used = (kstack.used(stack) orelse stack.len) -| (stack.len - here);
        if (grow) heap.grow_next = true;
        // Until a block needed a new slab, which then grew the heap (the
        // CPU's own blocks and the slabs with free ones are used up
        // first); one without.
        var n: usize = 0;
        while (n < 16384) : (n += 1) {
            const b = heap.allocator.create(DepthBlock) catch break;
            b.next = list;
            list = b;
            if (grow and !heap.grow_next) {
                ok = true;
                break;
            }
            if (!grow) break;
        }
        heap.grow_next = false;
    }
    while (list) |b| {
        list = b.next;
        heap.allocator.destroy(b);
    }
    return if (ok) used else 0;
}

/// The same for a large block (64 KiB, from the free list): one that fits
/// what is free, and one the heap grows for first.
pub var alloc_depth_large: usize = 0;
pub var alloc_depth_large_growing: usize = 0;

pub fn allocDepthLarge() u32 {
    alloc_depth_large = largeDepthOf(false);
    return @intCast(alloc_depth_large);
}

pub fn allocDepthLargeGrowing() u32 {
    alloc_depth_large_growing = largeDepthOf(true);
    return @intCast(alloc_depth_large_growing);
}

/// How much deeper the allocation at the deepest point of a run could
/// have gone than it did, by the state the heap was in: the most of a
/// small block's and a large one's. 0 until all four were measured.
pub fn allocDepthExtra() usize {
    if (alloc_depth == 0 or alloc_depth_growing == 0 or alloc_depth_large == 0 or alloc_depth_large_growing == 0) return 0;
    return @max(alloc_depth_growing -| alloc_depth, alloc_depth_large_growing -| alloc_depth_large);
}

const LARGE_DEPTH_BYTES = 64 * 1024;

noinline fn largeDepthOf(grow: bool) usize {
    var block: ?[]u8 = null;
    var ok = !grow;
    var used: usize = 0;
    {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        // (The ordinary one fits what is free: one of its size was just
        // given back.)
        if (!grow) heap.allocator.free(heap.allocator.alloc(u8, LARGE_DEPTH_BYTES) catch return 0);
        const stack = thread.current().stack orelse return 0;
        const here = @frameAddress() - @intFromPtr(stack.ptr);
        if (here < 4096 or here > stack.len) return 0;
        kstack.markUnused(stack[0 .. (here - 1024) & ~@as(usize, 7)]);
        defer used = (kstack.used(stack) orelse stack.len) -| (stack.len - here);
        if (grow) heap.grow_next = true;
        block = heap.allocator.alloc(u8, LARGE_DEPTH_BYTES) catch null;
        if (grow and !heap.grow_next) ok = true;
        heap.grow_next = false;
    }
    heap.allocator.free(block orelse return 0);
    return if (ok) used else 0;
}

/// Blocks of 1 KiB taken, with interrupts off (nobody refills meanwhile),
/// until the heap's stock of ready slabs is under its low mark; null if
/// it never got there or memory ran out. The blocks are added to `list`.
fn driveHeapShort(list: *?*DepthBlock) ?heap.Ahead {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    var n: usize = 0;
    while (n < 4096) : (n += 1) {
        const b = heap.allocator.create(DepthBlock) catch return null;
        b.next = list.*;
        list.* = b;
        const now = heap.aheadState();
        if (now.spare < heap.marks.SPARE_LOW) return now;
    }
    return null;
}

/// Wait, asleep, until the heap is at its levels again: for its thread,
/// which an interrupt wakes. False if it has not got there in 5 s.
fn heapRefilled() bool {
    var waited: usize = 0;
    while (waited < 5 * timer.HZ) : (waited += 1) {
        const now = heap.aheadState();
        if (!now.short and now.spare == heap.marks.SPARE_SLABS and now.tail >= heap.marks.TAIL_LOW) return true;
        timer.sleepTicks(1);
    }
    return false;
}

/// The heap is kept ahead of need (`heap.keepAhead`): the stock of ready
/// slabs driven under its low mark is filled again by the heap's thread
/// while this one sleeps, and by `keepAhead` called as the way back to
/// user mode calls it; the allocations that take from the stock grow
/// nothing under themselves, and a refill does not count as growth under
/// an allocation. Interrupts must be on. Returns 0, or the number of the
/// first failing check.
pub fn heapKeptAhead() u32 {
    var list: ?*DepthBlock = null;
    defer while (list) |b| {
        list = b.next;
        heap.allocator.destroy(b);
    };
    // Full to begin with: the first fill is the thread's too.
    if (!heapRefilled()) return 1;
    const start = heap.aheadState();
    const mapped = heap.stats().bytes_mapped;

    // Under the mark: every new slab on the way came from the stock, and
    // nothing was mapped for it under the allocation. (With interrupts
    // off until it is looked at: the heap's thread, woken once the stock
    // runs low, takes the CPU after the preempt window, which a slow
    // emulator's allocations outlast.)
    const low = blk: {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        const got = driveHeapShort(&list) orelse return 2;
        if (!got.short or !heap.isShort()) return 3;
        break :blk got;
    };
    if (low.grown_under != start.grown_under or low.grown_ahead != start.grown_ahead) return 4;
    if (heap.stats().bytes_mapped != mapped) return 5;

    // Filled again by the heap's thread, which an interrupt woke: this
    // thread only slept.
    if (!heapRefilled()) return 6;
    const again = heap.aheadState();
    if (again.refills <= low.refills) return 7;
    if (again.grown_under != start.grown_under) return 8;

    // And what was filled is what the next allocations take: under the
    // mark again without a growth under any of them.
    const mapped_again = heap.stats().bytes_mapped;
    {
        // (With interrupts off from the last allocation to the refill
        // below: the thread does not get in between.)
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        const low_again = driveHeapShort(&list) orelse return 9;
        if (low_again.grown_under != start.grown_under or heap.stats().bytes_mapped != mapped_again) return 10;
        // As the way back to user mode does it: on this stack, at once.
        if (!heap.isShort()) return 11;
        heap.keepAhead();
        const direct = heap.aheadState();
        if (direct.short or direct.spare != heap.marks.SPARE_SLABS or direct.tail < heap.marks.TAIL_LOW) return 12;
        if (direct.refills != low_again.refills + 1 or direct.grown_under != start.grown_under) return 13;
    }
    return 0;
}

/// Recurse without end, using some stack in every call. `noinline` and the
/// volatile buffer keep the optimizer from turning it into a loop.
noinline fn recurseForever(depth: usize) usize {
    var pad: [128]u8 = undefined;
    const p: *volatile [128]u8 = &pad;
    p[depth % pad.len] = @truncate(depth);
    return recurseForever(depth + 1) + p[0];
}

/// Thread body for the `stack_overflow` scenario.
fn stackOverflowThread() void {
    _ = cpu.saveAndDisableInterrupts();
    _ = recurseForever(0);
}

/// For the `stack_overflow` scenario: overflow the kernel stack of a thread
/// with unbounded recursion. Returns only if the thread could not be started.
pub fn overflowStackInThread() void {
    _ = thread.spawn(stackOverflowThread, null) catch return;
    for (0..100) |_| thread.yield();
}

/// Thread body for the `double_fault` scenario: point RSP at unmapped kernel
/// memory and push. The page fault cannot be delivered on that stack, so the
/// CPU raises a double fault. This is what a kernel stack overflow into a
/// guard page looks like.
fn doubleFaultThread() void {
    _ = cpu.saveAndDisableInterrupts();
    asm volatile (
        \\ movabs $0xFFFFB00000001000, %%rsp
        \\ push %%rax
    );
}

/// For the `double_fault` scenario: run `doubleFaultThread` in a kernel
/// thread of its own, so the report can compare RSP with a thread stack.
/// Returns only if the thread could not be started or survived.
pub fn doubleFaultInThread() void {
    _ = thread.spawn(doubleFaultThread, null) catch return;
    for (0..100) |_| thread.yield();
}

// State shared by the PMM stress workers.
var pmm_stress_done: usize = 0;
var pmm_stress_errors: usize = 0;
var pmm_stress_next_tag: u64 = 1;

/// PMM stress worker: with interrupts on (so the timer preempts it), keep
/// allocating a batch of pages, stamping each with this worker's tag, and
/// checking that every stamp is still there before freeing the batch. A page
/// handed to both workers shows up as a foreign stamp or a duplicate.
fn pmmStressWorker() void {
    const tag = blk: {
        const held = test_lock.acquire();
        defer test_lock.release(held);
        pmm_stress_next_tag += 1;
        break :blk pmm_stress_next_tag - 1;
    };

    var pages: [32]u64 = undefined;
    var errors: usize = 0;
    for (0..1500) |round| {
        var n: usize = 0;
        while (n < pages.len) : (n += 1) {
            const p = pmm.alloc() orelse break;
            for (pages[0..n]) |other| {
                if (other == p) errors += 1;
            }
            const word: *volatile u64 = @ptrCast(@alignCast(pmm.physToVirt(p)));
            word.* = (tag << 32) | round;
            pages[n] = p;
        }
        for (pages[0..n]) |p| {
            const word: *volatile u64 = @ptrCast(@alignCast(pmm.physToVirt(p)));
            if (word.* != (tag << 32) | round) errors += 1;
            pmm.free(p);
        }
    }

    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    {
        const held = test_lock.acquire();
        defer test_lock.release(held);
        pmm_stress_errors += errors;
    }
    signalDone(&pmm_stress_done, &done_queue);
}

/// Run two preemptible kernel threads that allocate and free pages at the
/// same time. Returns true if no page was ever handed out twice and the free
/// count is back where it started: counted with the pages the heap and the
/// kernel stacks kept for the next thread hold (`pagesBesidePools`). The
/// free pages alone were 8 fewer after a first run (the suite's first cases
/// alone, 2026-12-09): the workers' two stacks, kept for reuse
/// (`kstack.free`), which the whole suite had filled with others' before.
pub fn pmmConcurrentStress() bool {
    settle(); // nothing from an earlier test still being freed
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const before = pagesBesidePools();
    const reaped = thread.reapedCount();
    pmm_stress_done = 0;
    pmm_stress_errors = 0;
    _ = thread.spawn(pmmStressWorker, null) catch return false;
    _ = thread.spawn(pmmStressWorker, null) catch return false;
    waitForDone(&pmm_stress_done, 2, &done_queue);
    // Both workers freed, their stacks back (or kept), before the count.
    var tries: usize = 0;
    const deadline = timer.now() + 10 * timer.HZ;
    while (thread.reapedCount() < reaped + 2) : (tries += 1) {
        if (tries >= 100_000 and timer.now() >= deadline) break;
        answerOtherCpus();
        thread.yield();
    }
    settle();
    const after = pagesBesidePools();
    if (after != before) kernel_root.print("  pages free with the heap's and kept stacks': {d} -> {d}\n", .{ before, after });
    return pmm_stress_errors == 0 and after == before and pmm.consistent();
}

/// The free pages with those the kernel keeps in pools of its own, which
/// grow on demand and are not given back: the heap's, its and the
/// kernel's page tables (`heap.freeWithHeapPages`, exact while the heap
/// grows on another CPU) and the kernel stacks kept for the next thread.
/// What `footprint` counts as pages.
fn pagesBesidePools() usize {
    return heap.freeWithHeapPages() + kstack.cachedPages();
}

/// `pagesBesidePools`, for the cases: the free pages with those the
/// heap, its tables and the kept kernel stacks hold.
pub fn pagesBeside() usize {
    return pagesBesidePools();
}

/// The pages this CPU has taken and not given back (`pmm.takenHere`),
/// less those the heap took growing here (its pool, as
/// `pagesBesidePools` counts it): for a case that runs with interrupts
/// off and does not block, the pages it took itself, whatever the other
/// CPUs allocate and free meanwhile. Wraps.
pub fn pagesTakenHere() usize {
    return pmm.takenHere() -% heap.statsHere().pages;
}

/// The free pages as this CPU's own allocations and frees move them: a
/// number of no meaning of its own (2^40) less the pages this CPU has
/// taken (`pmm.takenHere`). For a case that runs with interrupts off,
/// alone on its CPU, and compares free pages before and after something
/// it does: `pmm.free_pages` is every CPU's, and the heap's keeper, a
/// thread freed or TCP's thread move it on another CPU meanwhile.
fn freeHere() usize {
    return (1 << 40) -% pmm.takenHere();
}

/// For the `smap` and `smep` scenarios: switch to a new address space with
/// one user-accessible, writable, executable page at `USER_PAGE` that holds a
/// single `ret` instruction. Interrupts stay off so the scheduler keeps this
/// address space loaded. Returns false if memory ran out.
pub fn enterUserPageSpace() bool {
    _ = cpu.saveAndDisableInterrupts();
    const root = vmm.createAddressSpace() catch return false;
    const phys = mapUserPage(root, USER_PAGE, vmm.USER | vmm.WRITABLE) orelse return false;
    pmm.physToVirt(phys)[0] = 0xC3; // ret
    vmm.loadRoot(root);
    return true;
}

// Syscall and context-switch correctness

// State shared by `runPair` and its two runner threads.
var pair_path: []const u8 = "";
var pair_limits: Limits = .{};
var pair_codes: [2]?u64 = .{ null, null };
var pair_done: usize = 0;

/// Runner thread `index`: run the program and report its exit status.
fn pairRunner(index: usize) void {
    const code = runProgramLimited(pair_path, pair_limits);
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    pair_codes[index] = code;
    signalDone(&pair_done, &done_queue);
}

fn pairRunnerA() void {
    pairRunner(0);
}

fn pairRunnerB() void {
    pairRunner(1);
}

/// Run two copies of the program at `path` at the same time, each started
/// by a kernel thread of its own, and wait for both. Returns true if both
/// exited with status 0.
pub fn runPair(path: []const u8) bool {
    return runPairExpect(path, 0);
}

/// `runPair` with `limits` on both processes.
pub fn runPairLimited(path: []const u8, limits: Limits) bool {
    pair_limits = limits;
    defer pair_limits = .{};
    return runPairExpect(path, 0);
}

/// `runPair` for a program that exits with status `want`.
pub fn runPairExpect(path: []const u8, want: u64) bool {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    pair_path = path;
    pair_codes = .{ null, null };
    pair_done = 0;
    _ = thread.spawn(pairRunnerA, null) catch return false;
    _ = thread.spawn(pairRunnerB, null) catch return false;
    waitForDone(&pair_done, 2, &done_queue);
    if (pair_codes[0] == want and pair_codes[1] == want) return true;
    kernel_root.print("  two at once: exit statuses {any} and {any}, expected {d}\n", .{ pair_codes[0], pair_codes[1], want });
    return false;
}

const RFLAGS_IF: u64 = 1 << 9;
const RFLAGS_DF: u64 = 1 << 10;

/// Test-only syscall numbers handled by `syscallProbe`; must match
/// `tests/user/bad_return.zig`.
const SYS_VIA_IRET = abi.Sys.PRIVATE_BASE + 0x100;
const SYS_BAD_FLAGS = abi.Sys.PRIVATE_BASE + 0x101;
const SYS_BAD_STATE = abi.Sys.PRIVATE_BASE + 0x102;
/// The ticks the probes saw so far, inside syscalls (low 32 bits) and in
/// ring 3 (high): what `/test/preempt` runs until (`tests/user/preempt.zig`).
const SYS_PROBE_TICKS = abi.Sys.PRIVATE_BASE + 0x103;

/// What `SYS_BAD_STATE` does to the saved state.
pub const BadState = enum {
    /// Return address in the non-canonical hole.
    noncanonical_rip,
    /// Return address in kernel memory.
    kernel_rip,
    /// Kernel code selector: a return to ring 0.
    kernel_cs,
    /// Kernel stack selector.
    kernel_ss,
};

/// What the probes saw. Cleared by `installProbes`.
pub const Probes = struct {
    /// Syscalls that went through `syscallProbe`.
    syscalls: usize = 0,
    /// Timer interrupts that arrived in ring 3.
    user_ticks: usize = 0,
    /// Timer interrupts that arrived in ring 0 on a process's thread: in
    /// the middle of a syscall.
    syscall_ticks: usize = 0,
    /// `SYS_VIA_IRET` calls, each of which must return through `iretq`.
    via_iret: usize = 0,
    /// Number of the first invariant that did not hold; 0 if all did.
    violation: u32 = 0,
};

pub var probes: Probes = .{};
var bad_state: BadState = .noncanonical_rip;
var real_syscall_handler: ?arch_syscall.Handler = null;
var real_tick_handler: ?idt.Handler = null;

/// Record the first violated invariant.
fn violated(number: u32) void {
    if (probes.violation == 0) probes.violation = number;
}

/// Invariants that hold whenever the kernel runs on behalf of a process:
/// the GS base is the per-CPU area (and the user's value is parked), the
/// process's address space is loaded, and both ways into the kernel from
/// ring 3 lead to the top of this thread's kernel stack.
fn checkKernelState(base: u32) void {
    const t = thread.current();
    const p = t.process orelse return violated(base + 1);
    const stack = t.stack orelse return violated(base + 2);
    const top = @intFromPtr(stack.ptr) + stack.len;
    const gs = cpu.rdmsr(percpu.MSR_GS_BASE);
    if (gs != @intFromPtr(percpu.current()) or gs >> 63 == 0) violated(base + 3);
    if (cpu.rdmsr(percpu.MSR_KERNEL_GS_BASE) != 0) violated(base + 4);
    if (percpu.current().kernel_rsp != top) violated(base + 5);
    if (gdt.kernelStack() != top) violated(base + 6);
    if (cpu.readCr3() & ~@as(u64, 0xFFF) != p.root) violated(base + 7);
    // Running on the thread's own kernel stack; or, in the handler of an
    // interrupt that came in ring 0, on this CPU's interrupt stack.
    const rsp = @frameAddress();
    const c = percpu.current();
    if (c.on_irq_stack) {
        if (rsp < c.irq_stack_base or rsp >= c.irq_stack_top) violated(base + 8);
    } else if (rsp < @intFromPtr(stack.ptr) or rsp >= top) violated(base + 8);
}

/// Syscall handler installed by `installProbes`: check the state every
/// syscall starts and ends in, serve the test-only numbers, and pass
/// everything else to the real handler.
fn syscallProbe(f: *arch_syscall.Frame) void {
    probes.syscalls += 1;
    const t = thread.current();
    const flags = cpu.readFlags();
    // Interrupts are on while a syscall runs; the flags a program could
    // have set to confuse the kernel are off.
    if (flags & RFLAGS_IF == 0) violated(1);
    if (flags & (RFLAGS_AC | RFLAGS_DF) != 0) violated(2);
    // The frame is the first thing on this thread's kernel stack, aligned.
    if (t.stack) |stack| {
        if (@intFromPtr(f) + @sizeOf(arch_syscall.Frame) != @intFromPtr(stack.ptr) + stack.len) violated(3);
    }
    if (@intFromPtr(f) % 16 != 0) violated(4);
    // The saved state is a ring 3 state with interrupts on.
    if (f.cs != gdt.USER_CODE or f.ss != gdt.USER_DATA) violated(5);
    if (f.rflags & RFLAGS_IF == 0 or f.rip >= vmm.USER_END) violated(6);
    checkKernelState(10);

    switch (f.rax) {
        SYS_VIA_IRET => {
            probes.via_iret += 1;
            f.rax = 0x1234;
            f.rflags |= 1 << 16; // RF: sysretq cannot restore it
        },
        SYS_BAD_FLAGS => {
            f.rax = 0x1234;
            f.rflags = (f.rflags & ~RFLAGS_IF) | 0x3000 | 0x4000; // IOPL 3, NT, interrupts off
        },
        SYS_PROBE_TICKS => {
            const syscall_ticks: u64 = @atomicLoad(usize, &probes.syscall_ticks, .monotonic);
            const user_ticks: u64 = @atomicLoad(usize, &probes.user_ticks, .monotonic);
            const in_syscalls: u64 = @min(syscall_ticks, 0xFFFF_FFFF);
            const in_user: u64 = @min(user_ticks, 0xFFFF_FFFF);
            f.rax = in_syscalls | in_user << 32;
        },
        SYS_BAD_STATE => switch (bad_state) {
            .noncanonical_rip => f.rip = 0x0000_8000_0000_0000,
            .kernel_rip => f.rip = @intFromPtr(&syscallProbe),
            .kernel_cs => f.cs = gdt.KERNEL_CODE,
            .kernel_ss => f.ss = gdt.KERNEL_DATA,
        },
        else => {
            real_syscall_handler.?(f);
            // Whatever the syscall did (block, switch threads, fail), it
            // comes back with interrupts on and the same kernel state.
            if (cpu.readFlags() & RFLAGS_IF == 0) violated(20);
            checkKernelState(30);
        },
    }
}

const SYS_LATE_FAULT = abi.Sys.PRIVATE_BASE + 0x110;
var before_late_fault: ?arch_syscall.Handler = null;

/// A call for `/test/vm`: have the kernel handle a write fault at the
/// address in the first argument that says the page was there, whatever
/// is there now. 0 if the access is to be tried again, 1 if it is a bad
/// one. What a thread gets whose page another thread gave back between
/// its fault and the kernel's look at it, which no program can arrange.
fn lateFaultHook(f: *arch_syscall.Frame) void {
    if (f.rax != SYS_LATE_FAULT) return before_late_fault.?(f);
    const p = thread.current().process.?;
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const user_memory = kernel_root.kernel.user_memory;
    f.rax = if (user_memory.handleFault(p, f.rdi, .{ .write = true, .exec = false, .present = true })) |_| 0 else |_| 1;
}

/// Have `/test/vm`'s late-fault call answered (`lateFaultHook`), or not.
pub fn setLateFaultCall(on: bool) void {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    if (on and before_late_fault == null) {
        before_late_fault = arch_syscall.setHandler(lateFaultHook);
    } else if (!on) {
        if (before_late_fault) |h| _ = arch_syscall.setHandler(h);
        before_late_fault = null;
    }
}

const SYS_FAKE_DEVICE = abi.Sys.PRIVATE_BASE + 0x130;
var before_fake_device: ?arch_syscall.Handler = null;

/// A device's memory for `/test/vmrace device`: one page, mapped as a
/// device region (`vm_regions.Kind.device`) whose hold stands for what
/// keeps a device's memory a process's (a GPU blob's place in the
/// host-visible region, a BAR of a claimed device). When the last hold
/// goes the page is "given to another program": its contents become
/// `FAKE_OTHER`, and the release dawdles, so that a CPU still reaching
/// the page through a translation of the old mapping reads them. Each
/// release also checks that the page tables no longer map the region:
/// a hold given up before the flush is given up before that.
pub const FAKE_OWN: u64 = 0x0D0D_0D0D_0D0D_0D0D;
pub const FAKE_OTHER: u64 = 0x0BAD_0BAD_0BAD_0BAD;
const FAKE_DAWDLE_NS = 1_000_000;

var fake_page: u64 = 0;
var fake_proc: ?*process.Process = null;
var fake_holds: std.atomic.Value(u32) = .init(0);
/// Holds given up while the page tables still mapped their region.
pub var fake_early: std.atomic.Value(u32) = .init(0);
pub var fake_releases: std.atomic.Value(u32) = .init(0);

fn fakeRead(_: *const vfs.Node, _: u64, _: []u8) usize {
    return 0;
}

fn fakeMapPage(_: *const vfs.Node, _: u64) vfs.MapError!u64 {
    return error.PastEnd;
}

fn fakeDevicePage(_: u64, offset: u64) ?vfs.DevicePage {
    if (offset >= pmm.PAGE_SIZE) return null;
    return .{ .phys = fake_page, .cache = 0 };
}

fn fakePath(_: u64) []const u8 {
    return "/dev/fake";
}

/// The node's `ctx` is the address its one mapping was made at.
fn fakeHold(n: *const vfs.Node, take: bool, _: bool) void {
    if (take) {
        _ = fake_holds.fetchAdd(1, .acq_rel);
        return;
    }
    if (fake_proc) |p| {
        // (At the process's end its address space is gone first: root 0.)
        if (p.root != 0 and vmm.leafEntry(p.root, n.ctx) != null) _ = fake_early.fetchAdd(1, .acq_rel);
    }
    _ = fake_releases.fetchAdd(1, .acq_rel);
    if (fake_holds.fetchSub(1, .acq_rel) != 1) return;
    const word: *volatile u64 = @ptrCast(@alignCast(pmm.physToVirt(fake_page)));
    word.* = FAKE_OTHER;
    const until = clock.nanos() + FAKE_DAWDLE_NS;
    while (clock.nanos() < until) {
        kernel_root.arch.x86_64.ipi.poll(); // others' flushes need not wait for this
        std.atomic.spinLoopHint();
    }
}

const fake_ops = vfs.Ops{
    .read = fakeRead,
    .map_page = fakeMapPage,
    .hold_map = fakeHold,
    .device_page = fakeDevicePage,
    .device_path = fakePath,
};

/// `/test/vmrace device`'s call: map the fake device's page at the
/// address in the first argument (`MAP_FIXED`), its contents `FAKE_OWN`
/// again if nothing held it. The address, or an error value.
fn fakeDeviceHook(f: *arch_syscall.Frame) void {
    if (f.rax != SYS_FAKE_DEVICE) return before_fake_device.?(f);
    const p = thread.current().process.?;
    fake_proc = p;
    if (fake_holds.load(.acquire) == 0) {
        const word: *volatile u64 = @ptrCast(@alignCast(pmm.physToVirt(fake_page)));
        word.* = FAKE_OWN;
    }
    const node: vfs.Node = .{ .size = pmm.PAGE_SIZE, .ctx = f.rdi, .ops = &fake_ops };
    const user_memory = kernel_root.kernel.user_memory;
    f.rax = user_memory.mapShared(p, f.rdi, pmm.PAGE_SIZE, abi.PROT.READ | abi.PROT.WRITE, .fixed, node, true);
}

/// Have `/test/vmrace device`'s call answered (`fakeDeviceHook`), or
/// not. False if there is no page for the device.
pub fn setFakeDeviceCall(on: bool) bool {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    if (on and before_fake_device == null) {
        fake_page = pmm.allocZeroed() orelse return false;
        fake_early.store(0, .release);
        fake_releases.store(0, .release);
        before_fake_device = arch_syscall.setHandler(fakeDeviceHook);
    } else if (!on) {
        if (before_fake_device) |h| _ = arch_syscall.setHandler(h);
        before_fake_device = null;
        fake_proc = null;
        if (fake_page != 0) pmm.free(fake_page);
        fake_page = 0;
    }
    return true;
}

/// Timer handler installed by `installProbes`: check where the interrupt
/// frame is and which address space is loaded, then run the real handler
/// (which may switch threads).
fn tickProbe(f: *idt.Frame) void {
    const t = thread.current();
    if (cpu.readFlags() & RFLAGS_IF != 0) violated(40); // interrupt gates mask interrupts
    if (f.cs & 3 == 3) {
        probes.user_ticks += 1;
        // From ring 3 the CPU switched to the top of the thread's kernel stack.
        if (t.stack) |stack| {
            if (@intFromPtr(f) + @sizeOf(idt.Frame) != @intFromPtr(stack.ptr) + stack.len) violated(41);
        }
        if (f.rflags & RFLAGS_IF == 0) violated(42);
        if (percpu.current().on_irq_stack) violated(45); // that stack was empty: no other is needed
        checkKernelState(50);
    } else if (t.process != null) {
        probes.syscall_ticks += 1;
        // From ring 0 the CPU switches no stack: the frame is on the stack
        // the syscall was using, and the kernel state is already set up.
        // The handler itself runs on the CPU's interrupt stack.
        if (t.stack) |stack| {
            const at = @intFromPtr(f);
            if (at < @intFromPtr(stack.ptr) or at >= @intFromPtr(stack.ptr) + stack.len) violated(43);
        }
        if (!percpu.current().on_irq_stack) violated(44);
        // A backtrace taken here goes on from the interrupt stack into
        // the thread's: the interrupted code's own callers are in it.
        var here: [32]u64 = undefined;
        var there: [8]u64 = undefined;
        const n_here = kernel_root.kernel.debug.backtrace.capture(@frameAddress(), &here);
        const n_there = kernel_root.kernel.debug.backtrace.capture(f.rbp, &there);
        if (n_there != 0 and n_here < here.len) {
            if (std.mem.indexOf(u64, here[0..n_here], there[0..n_there]) == null) violated(46);
        }
        checkKernelState(60);
    }
    real_tick_handler.?(f);
}

/// Route syscalls and timer interrupts through the probes, with `state` as
/// what `SYS_BAD_STATE` does, and clear `probes`.
pub fn installProbes(state: BadState) void {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    probes = .{};
    bad_state = state;
    if (real_syscall_handler == null) real_syscall_handler = arch_syscall.setHandler(syscallProbe);
    if (real_tick_handler == null) {
        real_tick_handler = idt.registered(apic.TIMER_VECTOR);
        idt.register(apic.TIMER_VECTOR, tickProbe);
    }
}

/// Put the real syscall and timer handlers back.
pub fn removeProbes() void {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    if (real_syscall_handler) |h| _ = arch_syscall.setHandler(h);
    if (real_tick_handler) |h| idt.register(apic.TIMER_VECTOR, h);
    real_syscall_handler = null;
    real_tick_handler = null;
}

/// This CPU's kernel stack, for an entry from ring 3 by a system call
/// (`percpu.kernel_rsp`) and by an interrupt (the TSS), is the running
/// thread's: so from the boot thread's first moment, not only after the
/// first switch. Returns 0, or the number of the first failing check.
pub fn kernelStackIsCurrent() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const stack = thread.current().stack orelse return 1;
    const top = @intFromPtr(stack.ptr) + stack.len;
    if (percpu.current().kernel_rsp != top) return 2;
    if (gdt.kernelStack() != top) return 3;
    return 0;
}

/// Check the GS bases as seen from a kernel thread: the active one is this
/// CPU's per-CPU area (whose first field points at itself), the parked one
/// is the user's (0). Returns 0, or the number of the first failing check.
pub fn gsBases() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const gs = cpu.rdmsr(percpu.MSR_GS_BASE);
    if (gs >> 63 == 0) return 1; // not a kernel address
    if (gs != @intFromPtr(percpu.current())) return 2;
    if (percpu.current().self != percpu.current()) return 3;
    if (cpu.rdmsr(percpu.MSR_KERNEL_GS_BASE) != 0) return 4;
    const t = thread.current();
    const stack = t.stack orelse return 5;
    if (percpu.current().kernel_rsp != @intFromPtr(stack.ptr) + stack.len) {
        // Whose stack it is instead says which switch went wrong.
        const c = percpu.current();
        kernel_root.print("  CPU {d}: kernel_rsp 0x{x}, thread {d}'s stack ends 0x{x}; TSS rsp0 0x{x}; idle thread's stack ends 0x{x}\n", .{
            c.id,              c.kernel_rsp,
            t.id,              @intFromPtr(stack.ptr) + stack.len,
            gdt.kernelStack(),
            if (c.idle_thread) |i| blk: {
                const it: *thread.Thread = @ptrCast(@alignCast(i));
                break :blk if (it.stack) |s| @intFromPtr(s.ptr) + s.len else 0;
            } else 0,
        });
        return 6;
    }
    return 0;
}

/// Check how extended CPU state is set up: the control-register bits, the
/// mechanism (`want_xsave` says which one this CPU should get) and the save
/// area. Returns 0, or the number of the first failing check.
pub fn extendedStateSetup(want_xsave: bool) u32 {
    const cr0 = cpu.readCr0();
    const cr4 = cpu.readCr4();
    if (cr0 & (1 << 2) != 0 or cr0 & (1 << 3) != 0) return 1; // EM, TS: would trap SSE
    if (cr0 & (1 << 1) == 0 or cr0 & (1 << 5) == 0) return 2; // MP, NE
    if (cr4 & (1 << 9) == 0 or cr4 & (1 << 10) == 0) return 3; // OSFXSR, OSXMMEXCPT
    const leaf1 = cpu.cpuid(1, 0);
    const cpu_xsave = leaf1.ecx & (1 << 26) != 0;
    if (cpu_xsave != want_xsave) return 4; // QEMU was not started as the scenario expects
    if ((fpu.currentMode() == .xsave) != want_xsave) return 5;
    if ((cr4 & (1 << 18) != 0) != want_xsave) return 6; // OSXSAVE
    if (want_xsave) {
        const cpu_avx = leaf1.ecx & (1 << 28) != 0;
        if (fpu.avxEnabled() != cpu_avx) return 7;
        const cpu_avx512 = cpu_avx and cpu.cpuid(7, 0).ebx & (1 << 16) != 0 and cpu.cpuid(0xD, 0).eax & 0xE0 == 0xE0;
        if (fpu.avx512Enabled() != cpu_avx512) return 14;
        if (fpu.enabledFeatures() != @as(u64, if (cpu_avx512) 0xE7 else if (cpu_avx) 7 else 3)) return 8;
        if (fpu.areaSize() != cpu.cpuid(0xD, 0).ebx) return 9;
        if (cpu_avx and !cpu_avx512 and fpu.areaSize() != fpu.AVX_AREA_SIZE) return 10;
    } else {
        if (fpu.avxEnabled() or fpu.areaSize() != 512) return 11;
    }
    if (fpu.areaSize() > fpu.MAX_AREA_SIZE) return 12;
    // Kernel threads carry no saved state.
    if (thread.current().fpuArea() != null) return 13;
    return 0;
}

// What `debugProbe` saw.
var debug_probe_runs: usize = 0;
var debug_probe_gs: u64 = 0;
var debug_probe_frame: u64 = 0;

/// Debug-exception handler for `debugTrapEntry`: record the GS base the
/// handler runs with and where the CPU pushed the frame.
fn debugProbe(f: *idt.Frame) void {
    debug_probe_runs += 1;
    debug_probe_gs = cpu.rdmsr(percpu.MSR_GS_BASE);
    debug_probe_frame = @intFromPtr(f);
}

/// Raise a debug exception in ring 0 and return the GS base seen right
/// after it returns. With `user_gs` the exception is raised while the
/// user's GS base is loaded, as at the first instruction of `syscall_entry`.
fn raiseDebug(user_gs: bool) u64 {
    var lo: u32 = undefined;
    var hi: u32 = undefined;
    if (user_gs) {
        asm volatile (
            \\ swapgs
            \\ int $1
            \\ mov $0xC0000101, %%ecx
            \\ rdmsr
            \\ swapgs
            : [lo] "={eax}" (lo),
              [hi] "={edx}" (hi),
            :
            : .{ .rcx = true, .memory = true });
    } else {
        asm volatile (
            \\ int $1
            \\ mov $0xC0000101, %%ecx
            \\ rdmsr
            : [lo] "={eax}" (lo),
              [hi] "={edx}" (hi),
            :
            : .{ .rcx = true, .memory = true });
    }
    return @as(u64, hi) << 32 | lo;
}

/// Check the entry path of debug exceptions (shared with NMIs, double
/// faults and machine checks, which cannot be raised and returned from): the
/// handler runs on the debug emergency stack with the kernel's GS base
/// whichever base was loaded when the exception hit, and the interrupted
/// code gets its own base back. Returns 0, or the number of the first
/// failing check.
pub fn debugTrapEntry() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const kernel_gs = @intFromPtr(percpu.current());
    const before = idt.registered(1);
    idt.register(1, debugProbe);
    defer idt.setHandler(1, before);
    debug_probe_runs = 0;

    // With the kernel's GS base: nothing to switch.
    if (raiseDebug(false) != kernel_gs) return 1;
    if (debug_probe_runs != 1) return 2;
    if (debug_probe_gs != kernel_gs) return 3;
    if (!onIstStack(gdt.IST_DEBUG, debug_probe_frame)) return 4;

    // With the user's GS base, in ring 0: the saved CS says "kernel", and
    // only the GS base itself shows that it must be switched.
    const after = raiseDebug(true);
    if (debug_probe_runs != 2) return 5;
    if (debug_probe_gs != kernel_gs) return 6; // the handler ran with the user's base
    if (after != 0) return 7; // the interrupted code did not get the user's base back
    if (!onIstStack(gdt.IST_DEBUG, debug_probe_frame)) return 8;
    if (cpu.rdmsr(percpu.MSR_GS_BASE) != kernel_gs or cpu.rdmsr(percpu.MSR_KERNEL_GS_BASE) != 0) return 9;

    // A user GS base that looks like a kernel address, as a program can
    // load with FSGSBASE: the kernel must not take it for its own.
    const fake: u64 = 0xFFFF_8000_0010_0000;
    const saved_user = cpu.rdmsr(percpu.MSR_KERNEL_GS_BASE);
    cpu.wrmsr(percpu.MSR_KERNEL_GS_BASE, fake);
    const after_fake = raiseDebug(true);
    cpu.wrmsr(percpu.MSR_KERNEL_GS_BASE, saved_user);
    if (debug_probe_runs != 3) return 10;
    if (debug_probe_gs != kernel_gs) return 11; // it ran with the program's base
    if (after_fake != fake) return 12; // and gave the wrong one back
    return 0;
}

// Memory-management correctness

/// Check that the physical allocator refuses every free that is not of an
/// allocated page, and that a refusal changes nothing. Returns 0, or the
/// number of the first failing check.
pub fn pmmRejectsBadFrees() u32 {
    const flags = cpu.saveAndDisableInterrupts(); // (`freeHere`)
    defer cpu.restoreInterrupts(flags);
    const before = freeHere();
    const page = pmm.alloc() orelse return 1;

    // Not the start of a page.
    if (pmm.tryFree(page + 1) != error.Misaligned) return 2;
    if (pmm.tryFree(page + 0x800) != error.Misaligned) return 3;
    if (pmm.tryFree(page + pmm.PAGE_SIZE - 1) != error.Misaligned) return 4;
    // Beyond the memory the machine has.
    const beyond = @as(u64, pmm.totalPages()) * pmm.PAGE_SIZE;
    if (pmm.tryFree(beyond) != error.OutOfRange) return 5;
    if (pmm.tryFree(0x0000_7FFF_FFFF_F000) != error.OutOfRange) return 6;
    if (pmm.tryFree(0xFFFF_FFFF_FFFF_F000) != error.OutOfRange) return 7;
    // Memory the allocator never hands out: page 0 and the legacy video
    // hole, which is device memory on every PC.
    if (pmm.tryFree(0) != error.NotManaged) return 8;
    if (pmm.tryFree(0xA_0000) != error.NotManaged) return 9;
    if (pmm.isAllocated(0) or pmm.isAllocated(0xA_0000)) return 10;
    // All of that left the page allocated and the count alone.
    if (!pmm.isAllocated(page) or freeHere() != before - 1) return 11;

    // The real free works once...
    pmm.tryFree(page) catch return 12;
    if (pmm.isAllocated(page) or freeHere() != before) return 13;
    // ...and only once.
    if (pmm.tryFree(page) != error.NotAllocated) return 14;
    if (freeHere() != before) return 15;
    // A page that was never handed out is not allocated either: the next
    // allocation returns the lowest free page at or after the hint, so the
    // page just freed comes back, and it is usable.
    const again = pmm.alloc() orelse return 16;
    pmm.free(again);
    if (freeHere() != before or !pmm.consistent()) return 17;
    return 0;
}

// Pages taken by `drainMemory`, chained through their first word.
var drained_head: u64 = 0;
var drained_count: usize = 0;

/// Allocate physical pages until only `leave` are free, and keep them until
/// `releaseDrained`. Returns the number of free pages afterwards.
pub fn drainMemory(leave: usize) usize {
    while (pmm.free_pages > leave) {
        const page = pmm.alloc() orelse break;
        const link: *u64 = @ptrCast(@alignCast(pmm.physToVirt(page)));
        link.* = drained_head;
        drained_head = page;
        drained_count += 1;
    }
    return pmm.free_pages;
}

/// Give `count` of the drained pages back (all of them if there are fewer).
pub fn releaseSome(count: usize) void {
    var n: usize = 0;
    while (n < count and drained_head != 0) : (n += 1) {
        const page = drained_head;
        const link: *u64 = @ptrCast(@alignCast(pmm.physToVirt(page)));
        drained_head = link.*;
        drained_count -= 1;
        pmm.free(page);
    }
}

/// Give every drained page back.
pub fn releaseDrained() void {
    releaseSome(drained_count);
}

/// Everything the kernel holds on to, in one comparable value: memory that
/// is neither free nor part of the heap's pool, heap bytes in use, and
/// kernel stacks. The heap keeps pages it has grown by, so free pages alone
/// go down the first time something large is allocated.
pub const Footprint = struct {
    pages: usize,
    heap_bytes: usize,
    stacks: usize,
    /// Not compared, but told when two footprints differ: the threads
    /// made and freed since boot and the processes there are, which say
    /// what was still on its way out.
    threads_made: usize = 0,
    threads_freed: usize = 0,
    processes: usize = 0,
    /// Requests sent to the disks' drivers since boot. The free pages are
    /// compared only when none was sent between two footprints: a disk's
    /// driver is a process, whose own memory moves as it works (its stack
    /// reaching a page it had not, a new process after a kill), and the
    /// IOMMU keeps the tables its requests' mappings made.
    disk_sent: u64 = 0,

    pub fn eql(a: Footprint, b: Footprint) bool {
        return (a.pages == b.pages or a.disk_sent != b.disk_sent) and a.heap_bytes == b.heap_bytes and a.stacks == b.stacks;
    }
};

pub fn footprint() Footprint {
    // The numbers are read one after the other, and another CPU may free
    // a thread in between (its stack counted as in use, its heap as
    // gone): taken again if a thread was made, freed or on its way out
    // while they were read.
    var f: Footprint = undefined;
    for (0..16) |_| {
        settle();
        // What the cache of names keeps is a cache, as the page cache's
        // pages are: let go of, so that it is not counted as held.
        if (name_cache.get()) |c| c.clear();
        kernel_root.kernel.syscall.dropPathBuffers(); // (kept for the next path, one a CPU)
        const made = thread.spawnedCount();
        const freed = thread.reapedCount();
        f = footprintNow();
        f.threads_made = made;
        f.threads_freed = freed;
        f.processes = process.liveCount();
        for (kernel_root.kernel.pcblock.all()) |*d| f.disk_sent += @atomicLoad(u64, &d.stats.sent, .monotonic);
        if (thread.spawnedCount() == made and thread.reapedCount() == freed and settled()) break;
    }
    return f;
}

fn footprintNow() Footprint {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const h = heap.stats();
    return .{
        // Free pages, plus what the heap holds and the page tables the
        // kernel has added to map its own memory: the heap grows on demand
        // and keeps what it got, tables included, so neither is a leak.
        // (Read together under the heap's lock: its keeper may be growing
        // it on another CPU.)
        .pages = pagesBesidePools(),
        .heap_bytes = h.bytes_in_use,
        .stacks = kstack.inUse(),
    };
}

/// Wait until every thread that has exited has been freed too: one that
/// ended in an earlier test may wait to be reaped until the CPU it ended
/// on next switches threads, which a virtual CPU the host holds up does
/// late. Counted then, its memory would be gone by the next count and
/// look like a difference. Bounded by time (10 s) and, for a caller with
/// interrupts off, by tries.
fn settle() void {
    const deadline = timer.now() + 10 * timer.HZ;
    var tries: usize = 0;
    // Every exited thread reaped, and none left of a process that has
    // exited: it reports its exit status while the last of its threads
    // may still be on their way out, and those would be freed later, while
    // the next part of the case is measured.
    while (!settled()) : (tries += 1) {
        if (tries >= 100_000 and (timer.now() >= deadline or tries >= 20_000_000)) return;
        answerOtherCpus();
        thread.yield();
    }
}

/// For a loop that waits with interrupts off (the test thread has them
/// off unless a case turns them on): do what other CPUs have asked of
/// this one. Freeing a thread's kernel stack can need every CPU to drop
/// a mapping; the CPU doing that waits, holding the kernel stacks' lock,
/// until all have. A loop here that waits for that very thread to be
/// freed, and never answers, waits for itself: until it gives up, which
/// is longer than another CPU waits for that lock before it calls it
/// stuck (seen in CI 2026-11-30: "spinlock: stuck", in `kstack.free`).
/// The kernel's own waits with interrupts off answer the same way
/// (`ipi.poll` in the spinlock's wait).
fn answerOtherCpus() void {
    if (cpu.readFlags() & RFLAGS_IF == 0) ipi.poll();
}

/// Whether no thread is on its way out. The counts are read in the order
/// a thread passes through them (its process's, then the leaving ones,
/// then the exited ones), and each is left only once the thread is in the
/// next: so a thread that was past one count when it was read is found in
/// a later one. The reaped ones are read before the exited ones for the
/// same reason: equal then means nothing was waiting to be freed when the
/// exited ones were read.
fn settled() bool {
    if (process.dyingThreads() != 0) return false;
    if (thread.leavingCount() != 0) return false;
    const reaped = thread.reapedCount();
    return thread.exitedCount() == reaped;
}

const VM_A: u64 = 0x40_0000;
/// 2 MiB above `VM_A`: another page table under the same page directory.
const VM_B: u64 = VM_A + 0x20_0000;
/// In another PML4 slot: nothing shared with `VM_A` below the root.
const VM_FAR: u64 = 0x7000_0000_0000;
/// A kernel address nothing uses, in a PML4 slot of its own.
const VM_KERNEL: u64 = 0xFFFF_B800_0000_0000;
const USER_RW = vmm.USER | vmm.WRITABLE | vmm.NX;

/// Check that `map` refuses to replace a mapping, of either page size, and
/// leaves the existing one and the free-page count alone. Returns 0, or
/// the number of the first failing check.
pub fn vmmMapConflicts() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const start = freeHere();
    const root = vmm.createAddressSpace() catch return 1;
    const p1 = pmm.alloc() orelse return 2;
    const p2 = pmm.alloc() orelse return 3;

    vmm.map(root, VM_A, p1, USER_RW, false) catch return 4;
    const pte = vmm.leafEntry(root, VM_A) orelse return 5;
    const mapped = freeHere();
    // A second mapping of the same address, with other flags or not.
    if (vmm.map(root, VM_A, p2, USER_RW, false) != error.AlreadyMapped) return 6;
    if (vmm.map(root, VM_A, p2, vmm.USER, false) != error.AlreadyMapped) return 7;
    if (vmm.map(root, VM_A, p1, USER_RW, false) != error.AlreadyMapped) return 8;
    if (vmm.leafEntry(root, VM_A) != pte or vmm.translate(root, VM_A) != p1) return 9;
    if (freeHere() != mapped) return 10;
    // A 2 MiB page where a table of 4 KiB pages already is.
    if (vmm.map(root, VM_A, 0x20_0000, USER_RW, true) != error.AlreadyMapped) return 11;
    if (vmm.translate(root, VM_A) != p1 or freeHere() != mapped) return 12;
    // A 4 KiB page inside a 2 MiB page: the direct map of physical memory.
    const hhdm_page = @intFromPtr(pmm.physToVirt(0x20_0000));
    const hhdm_before = vmm.leafEntry(vmm.kernel_root, hhdm_page);
    if (vmm.map(vmm.kernel_root, hhdm_page, p2, vmm.WRITABLE | vmm.NX, false) != error.AlreadyMapped) return 13;
    if (vmm.leafEntry(vmm.kernel_root, hhdm_page) != hhdm_before or freeHere() != mapped) return 14;
    // The neighbouring page is free to map.
    vmm.map(root, VM_A + pmm.PAGE_SIZE, p2, USER_RW, false) catch return 15;
    if (vmm.translate(root, VM_A + pmm.PAGE_SIZE) != p2 or vmm.translate(root, VM_A) != p1) return 16;

    vmm.destroyAddressSpace(root); // frees p1 and p2 with the tables
    return if (freeHere() == start and pmm.consistent()) 0 else 17;
}

/// Check `unmap`: the translation goes away, the page comes back to the
/// caller, page tables that became empty are freed (and only those), and
/// the shared kernel tables stay. Returns 0, or the number of the first
/// failing check.
pub fn vmmUnmap() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const start = freeHere();
    const root = vmm.createAddressSpace() catch return 1;
    const p1 = pmm.alloc() orelse return 2;
    const p2 = pmm.alloc() orelse return 3;
    const empty = freeHere(); // an address space with nothing mapped

    // One page: three tables appear, and all three go again.
    if (vmm.unmap(root, VM_A) != null) return 4; // nothing there yet
    vmm.map(root, VM_A, p1, USER_RW, false) catch return 5;
    if (freeHere() != empty - 3) return 6; // PDPT, PD, PT
    if (vmm.unmap(root, VM_A) != p1) return 7;
    if (vmm.translate(root, VM_A) != null or vmm.leafEntry(root, VM_A) != null) return 8;
    if (freeHere() != empty) return 9;
    if (vmm.unmap(root, VM_A) != null) return 10; // a second unmap finds nothing
    if (!pmm.isAllocated(p1)) return 11; // the page itself is the caller's to free

    // Two pages in one page table: the table stays until both are gone.
    vmm.map(root, VM_A, p1, USER_RW, false) catch return 12;
    vmm.map(root, VM_A + pmm.PAGE_SIZE, p2, USER_RW, false) catch return 13;
    if (freeHere() != empty - 3) return 14;
    if (vmm.unmap(root, VM_A) != p1 or freeHere() != empty - 3) return 15;
    if (vmm.translate(root, VM_A + pmm.PAGE_SIZE) != p2) return 16;
    if (vmm.unmap(root, VM_A + pmm.PAGE_SIZE) != p2 or freeHere() != empty) return 17;

    // Two page tables under one page directory: only the empty one goes.
    vmm.map(root, VM_A, p1, USER_RW, false) catch return 18;
    vmm.map(root, VM_B, p2, USER_RW, false) catch return 19;
    if (freeHere() != empty - 4) return 20; // PDPT, PD, two PTs
    if (vmm.unmap(root, VM_A) != p1 or freeHere() != empty - 3) return 21;
    if (vmm.translate(root, VM_B) != p2) return 22;
    if (vmm.unmap(root, VM_B) != p2 or freeHere() != empty) return 23;

    // Kernel addresses: the table the PML4 points at is shared by every
    // address space and must stay; the ones below it go.
    const kernel_free = freeHere();
    vmm.map(vmm.kernel_root, VM_KERNEL, p1, vmm.WRITABLE | vmm.NX, false) catch return 24;
    if (freeHere() != kernel_free - 2) return 25; // PD and PT only
    if (vmm.translate(root, VM_KERNEL) != p1) return 26; // visible in every address space
    if (vmm.unmap(vmm.kernel_root, VM_KERNEL) != p1 or freeHere() != kernel_free) return 27;
    if (vmm.translate(root, VM_KERNEL) != null) return 28;
    vmm.map(vmm.kernel_root, VM_KERNEL, p1, vmm.WRITABLE | vmm.NX, false) catch return 29; // still usable
    if (vmm.unmap(vmm.kernel_root, VM_KERNEL) != p1 or freeHere() != kernel_free) return 30;

    // Many rounds leave nothing behind.
    for (0..2000) |round| {
        const a = VM_A + (round % 7) * pmm.PAGE_SIZE;
        vmm.map(root, a, p1, USER_RW, false) catch return 31;
        vmm.map(root, VM_FAR, p2, USER_RW, false) catch return 32;
        if (vmm.unmap(root, a) != p1 or vmm.unmap(root, VM_FAR) != p2) return 33;
    }
    if (freeHere() != empty) return 34;

    // Tearing down an address space frees pages and tables in every part of it.
    vmm.map(root, VM_A, p1, USER_RW, false) catch return 35;
    vmm.map(root, VM_FAR, p2, USER_RW, false) catch return 36;
    if (freeHere() != empty - 6) return 37;
    vmm.destroyAddressSpace(root);
    return if (freeHere() == start and pmm.consistent()) 0 else 38;
}

/// The first byte at user address `addr`, read through the page tables
/// (and so through the TLB), or null if the read faults.
fn userByte(addr: u64) ?u8 {
    var b: [1]u8 = undefined;
    uaccess.copyFromUser(&b, addr) catch return null;
    return b[0];
}

/// Check that `unmap` flushes the TLB: after a page has been read through
/// its mapping (so the translation is cached), unmapping makes the next
/// access fault, and mapping another page there shows that page's contents,
/// never the old one's. Returns 0, or the number of the first failing check.
pub fn vmmTlbFlush() u32 {
    const flags = cpu.saveAndDisableInterrupts(); // no thread switch while the root is swapped
    defer cpu.restoreInterrupts(flags);
    const start = freeHere();
    const root = vmm.createAddressSpace() catch return 1;
    const p1 = pmm.alloc() orelse return 2;
    const p2 = pmm.alloc() orelse return 3;
    pmm.physToVirt(p1)[0] = 0x11;
    pmm.physToVirt(p2)[0] = 0x22;
    vmm.loadRoot(root);
    defer vmm.loadRoot(vmm.kernel_root);

    var failed: u32 = 0;
    for (0..50) |_| {
        vmm.map(root, VM_A, p1, USER_RW, false) catch return 4;
        if (userByte(VM_A) != 0x11) failed = 5; // now cached in the TLB
        if (vmm.unmap(root, VM_A) != p1) failed = 6;
        if (userByte(VM_A) != null) failed = 7; // a stale entry would still read 0x11
        vmm.map(root, VM_A, p2, USER_RW, false) catch return 8;
        if (userByte(VM_A) != 0x22) failed = 9; // a stale entry would read 0x11
        // A write goes to the new page too.
        uaccess.copyToUser(VM_A, &.{0x33}) catch {
            failed = 10;
        };
        if (pmm.physToVirt(p2)[0] != 0x33 or pmm.physToVirt(p1)[0] != 0x11) failed = 11;
        pmm.physToVirt(p2)[0] = 0x22;
        if (vmm.unmap(root, VM_A) != p2) failed = 12;
        if (userByte(VM_A) != null) failed = 13;
        if (failed != 0) break;
    }
    vmm.loadRoot(vmm.kernel_root);
    pmm.free(p1);
    pmm.free(p2);
    vmm.destroyAddressSpace(root);
    if (failed != 0) return failed;
    return if (freeHere() == start) 0 else 14;
}

/// Entry for the thread `memoryExhaustion` must not be able to start.
fn neverRuns() void {}

/// Check that running out of physical memory is an error everywhere and
/// corrupts nothing: with no page left, and with too few for the page
/// tables a mapping needs, `map` fails and leaves the address space as it
/// was; address spaces, kernel stacks, heap blocks, threads and processes
/// cannot be created and leave nothing behind. Returns 0, or the number of
/// the first failing check.
pub fn memoryExhaustion() u32 {
    kstack.trim(); // all memory there is, to be used up
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const before = footprint();
    const root = vmm.createAddressSpace() catch return 1;
    const p1 = pmm.alloc() orelse return 2;
    const p2 = pmm.alloc() orelse return 3;
    vmm.map(root, VM_A, p1, USER_RW, false) catch return 4;
    const pte = vmm.leafEntry(root, VM_A);

    var failed: u32 = 0;
    check: {
        if (drainMemory(0) != 0 or pmm.alloc() != null) {
            failed = 5;
            break :check;
        }
        // Next to an existing mapping only one table is missing; with no
        // page free that fails as well.
        if (vmm.map(root, VM_B, p2, USER_RW, false) != error.OutOfMemory) failed = 11;
        // A mapping that needs three new tables, with 0, 1 and 2 pages
        // free: never enough, and nothing may be left half-built.
        for (0..3) |have| {
            if (pmm.free_pages != have) failed = 6;
            if (vmm.map(root, VM_FAR, p2, USER_RW, false) != error.OutOfMemory) failed = 7;
            if (pmm.free_pages != have) failed = 8; // tables it had added were freed again
            if (vmm.leafEntry(root, VM_FAR) != null) failed = 9;
            if (vmm.leafEntry(root, VM_A) != pte) failed = 10; // the old mapping is intact
            if (pmm.free_pages != have) failed = 12;
            releaseSome(1);
        }
        // With 3 pages the same mapping works, and uses exactly those.
        vmm.map(root, VM_FAR, p2, USER_RW, false) catch {
            failed = 13;
            break :check;
        };
        if (pmm.free_pages != 0 or vmm.translate(root, VM_FAR) != p2) failed = 14;
        if (vmm.unmap(root, VM_FAR) != p2 or pmm.free_pages != 3) failed = 15;

        // Everything else that allocates fails cleanly with nothing free.
        if (drainMemory(0) != 0) failed = 16;
        if (name_cache.get()) |c| c.clear(); // (a cache: what it keeps is not held)
        const stacks = kstack.inUse();
        const in_use = heap.stats().bytes_in_use;
        if (vmm.createAddressSpace()) |r| {
            vmm.destroyAddressSpace(r);
            failed = 17;
        } else |_| {}
        if (kstack.alloc() != null) failed = 18;
        if (heap.allocator.alloc(u8, 64 * 1024 * 1024)) |block| {
            heap.allocator.free(block);
            failed = 19;
        } else |_| {}
        if (thread.spawn(neverRuns, null)) |_| {
            failed = 20;
        } else |_| {}
        if (process.spawnPath("/test/hello", .{})) |p| {
            process.release(p);
            failed = 21;
        } else |e| {
            if (e != error.OutOfMemory) failed = 22;
        }
        // The names looked up on the way are a cache's, let go of.
        if (name_cache.get()) |c| c.clear();
        if (kstack.inUse() != stacks or heap.stats().bytes_in_use != in_use) failed = 23;
        if (pmm.free_pages != 0) failed = 24;
        // One stack's worth short of a kernel stack: the pages it did get go back.
        releaseSome(kstack.STACK_PAGES - 1);
        if (kstack.alloc() != null or pmm.free_pages != kstack.STACK_PAGES - 1) failed = 25;
        if (vmm.leafEntry(root, VM_A) != pte) failed = 26;
    }
    releaseDrained();
    pmm.free(p2);
    vmm.destroyAddressSpace(root);
    if (failed != 0) return failed;
    if (!pmm.consistent()) return 27;
    return if (footprint().eql(before)) 0 else 28;
}

/// Start `/test/hello` again and again, each time letting one more page
/// allocation succeed before the allocator starts failing, until a start
/// succeeds. Every failed start must report out-of-memory and leave nothing
/// behind, whichever allocation it was that failed: a page table, a page of
/// the program, the user stack, the kernel stack, heap growth. Returns 0,
/// or the number of the first failing check; `failures.*` is the number of
/// allocation points that were made to fail.
pub fn spawnAllocationFailures(failures: *usize) u32 {
    kstack.trim(); // every allocation a spawn makes, a kernel stack's included
    failures.* = 0;
    // Stands in for a parent process, to see what is counted against it.
    // A static: a process structure is too large for a kernel stack frame.
    const parent = &stand_in_process;
    parent.* = .{ .root = 0, .entry = 0, .name = "test parent" };
    var n: usize = 0;
    while (n < 2000) : (n += 1) {
        const flags = cpu.saveAndDisableInterrupts();
        const before = footprint();
        pmm.fail_after = n;
        const result = process.spawnPath("/test/hello", .{ .parent = parent });
        pmm.fail_after = null;
        if (result) |p| {
            const counted = parent.descendants;
            const code = process.wait(p); // it started: let it run and finish
            cpu.restoreInterrupts(flags);
            if (code != 0) return 1;
            if (counted != 1 or parent.descendants != 0) return 6; // alive, then gone
            return if (failures.* > 10) 0 else 2; // too few: the sweep tested nothing
        } else |e| {
            const after = footprint();
            cpu.restoreInterrupts(flags);
            if (e != error.OutOfMemory) return 3;
            if (!after.eql(before)) return 4;
            if (parent.descendants != 0) return 7; // a process that never started is not counted
            failures.* += 1;
        }
    }
    return 5; // it never succeeded
}

/// Allocate enough kernel stacks to need new page tables on the way, and
/// before each one make every allocation inside `kstack.alloc` fail in
/// turn: a failed attempt must give back the pages it had taken. Returns 0,
/// or the number of the first failing check.
pub fn kstackAllocationFailures() u32 {
    kstack.trim(); // a kept stack would be handed out without an allocation to fail
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const before = footprint();
    const count = 220; // 5 pages per slot: at least two page-table boundaries
    const stacks = heap.allocator.alloc(?[]u8, count) catch return 1;
    @memset(stacks, null);

    var failed: u32 = 0;
    var needed_table = false;
    for (stacks) |*slot| {
        var n: usize = 0;
        while (n < 8) : (n += 1) {
            const pages = pmm.free_pages;
            const in_use = kstack.inUse();
            pmm.fail_after = n;
            const stack = kstack.alloc();
            pmm.fail_after = null;
            if (stack) |s| {
                if (n > kstack.STACK_PAGES) needed_table = true;
                slot.* = s;
                break;
            }
            if (pmm.free_pages != pages or kstack.inUse() != in_use) failed = 2;
        }
        if (slot.* == null) failed = 3;
        if (failed != 0) break;
    }
    for (stacks) |slot| {
        if (slot) |s| kstack.free(s);
    }
    heap.allocator.free(stacks); // before the footprint is compared
    if (failed != 0) return failed;
    if (!needed_table) return 4; // no attempt had to allocate a page table
    return if (footprint().eql(before) and pmm.consistent()) 0 else 5;
}

/// Make the heap grow one page at a time across a page-table boundary, with
/// the allocation of that page table failing: the page the heap had taken
/// for the spot must go back to the PMM. Each attempt asks for far more
/// than can be had while only one page allocation is allowed, so the heap
/// keeps the single page it could map and the request fails. 600 attempts
/// cover more than the 512 pages of one page table. Returns 0, or the
/// number of the first failing check.
pub fn heapGrowthFailures() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const before = footprint();
    var stuck: usize = 0; // attempts that could not grow at all: a table was needed
    for (0..600) |_| {
        const mapped = heap.stats().bytes_mapped;
        pmm.fail_after = 1;
        const block = heap.allocator.alloc(u8, 512 * 1024 * 1024);
        pmm.fail_after = null;
        if (block) |b| {
            heap.allocator.free(b);
            return 1;
        } else |_| {}
        if (heap.stats().bytes_mapped == mapped) stuck += 1;
    }
    if (stuck == 0) return 2; // never reached a page-table boundary
    // The heap kept what it mapped; nothing else is gone.
    return if (footprint().eql(before) and pmm.consistent()) 0 else 3;
}

// State of `pmmLockHolds` and its hook.
var lock_workers: [2]usize = .{ 0, 0 }; // thread IDs the hook acts on
var lock_inside: usize = 0;
var lock_entries: usize = 0;
var lock_overlaps: usize = 0;
var lock_irq_on: usize = 0;
var lock_errors: usize = 0;
var lock_done: usize = 0;

/// Longer than a time slice (50 ms), so a thread that could be preempted
/// while it waits is preempted.
const LOCK_HOLD_NS = 70 * 1000 * 1000;

/// `pmm.critical_hook` for `pmmLockHolds`: stay inside the allocator's
/// critical section for longer than a time slice, and notice if another
/// thread is in there at the same time.
fn lockHook() void {
    const id = thread.id();
    if (id != lock_workers[0] and id != lock_workers[1]) return;
    lock_entries += 1;
    if (cpu.readFlags() & RFLAGS_IF != 0) lock_irq_on += 1;
    lock_inside += 1;
    if (lock_inside != 1) lock_overlaps += 1;
    const until = clock.nanos() + LOCK_HOLD_NS;
    while (clock.nanos() < until) {}
    if (lock_inside != 1) lock_overlaps += 1;
    lock_inside -= 1;
}

/// Worker for `pmmLockHolds`: allocate and free with interrupts on, so the
/// timer can preempt it anywhere the allocator lets it.
var lock_go: std.atomic.Value(bool) = .init(false);

fn lockWorker() void {
    while (!lock_go.load(.acquire)) thread.yield(); // until the hook knows this thread
    for (0..2) |_| {
        if (pmm.alloc()) |page| pmm.free(page) else lock_errors += 1;
    }
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&lock_done, &done_queue);
}

/// Prove that the physical allocator's critical sections exclude other
/// threads. Two preemptible threads allocate and free while a hook holds
/// each of them inside the critical section for longer than a time slice.
/// With the lock (interrupts off) the other thread cannot run in that time;
/// without it the timer switches to the other thread, which enters the
/// critical section too. Returns 0, or the number of the first failing check.
pub fn pmmLockHolds() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const before = pmm.free_pages;
    lock_inside = 0;
    lock_entries = 0;
    lock_overlaps = 0;
    lock_irq_on = 0;
    lock_errors = 0;
    lock_done = 0;
    const a = thread.spawn(lockWorker, null) catch return 1;
    const b = thread.spawn(lockWorker, null) catch return 1;
    lock_workers = .{ a.id, b.id };
    pmm.critical_hook = lockHook;
    lock_go.store(true, .release);
    waitForDone(&lock_done, 2, &done_queue);
    lock_go.store(false, .release);
    pmm.critical_hook = null;
    lock_workers = .{ 0, 0 };

    if (lock_errors != 0) return 2;
    if (lock_entries < 8) return 3; // two threads, two allocations and two frees each
    if (lock_overlaps != 0) return 4; // two threads inside at once
    if (lock_irq_on != 0) return 5; // inside the critical section with interrupts on
    return if (pmm.free_pages == before and pmm.consistent()) 0 else 6;
}

/// Start the program at `path`, compare the pages the kernel charged to
/// the new process with the pages that actually left the allocator (its
/// program, stack, page tables and kernel stack), and wait for it. Returns
/// the charged number, or null if the two differ or it could not start.
pub fn chargedPages(path: []const u8) ?u64 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const before = footprint();
    const p = process.spawnPath(path, .{ .randomize = randomize_layout }) catch return null;
    const taken = before.pages - footprint().pages; // it has not run yet
    const charged = p.pages;
    _ = process.wait(p); // until it exits; `p` is gone after this
    if (charged != taken) return null;
    return charged;
}

// Synchronization and timers

/// True if interrupts are enabled.
fn interruptsOn() bool {
    return cpu.readFlags() & RFLAGS_IF != 0;
}

// State of the spinlock contention test.
var spin_lock: SpinLock = .{};
var spin_counter: u64 = 0;
var spin_done: usize = 0;
var spin_waiter: WaitQueue = .{};

/// The lock of the conditions the tests wait for: their counters of
/// finished threads, and the wait queues that go with them.
var test_lock: SpinLock = .{};
/// Where a test's main thread waits for its workers (`waitForDone`), for
/// the tests that have no queue of their own.
var done_queue: WaitQueue = .{};

/// Count one more in `counter` and wake everyone on `queue`, under `test_lock`.
fn signalDone(counter: *usize, queue: *WaitQueue) void {
    const held = test_lock.acquire();
    defer test_lock.release(held);
    counter.* += 1;
    _ = queue.wakeAll();
}

/// Sleep on `queue` until `counter` has reached `n`, and then until the
/// threads that counted have gone (`quiesce`). The other side is `signalDone`.
fn waitForDone(counter: *const usize, n: usize, queue: *WaitQueue) void {
    {
        const held = test_lock.acquire();
        defer test_lock.release(held);
        while (counter.* < n) queue.wait(&test_lock);
    }
    quiesce();
}

/// Threads that exist: created and not yet freed.
fn threadsAlive() usize {
    return thread.spawnedCount() - thread.reapedCount();
}

/// What `threadsAlive` was when the running test case began.
var alive_at_start: usize = 0;

/// Note the threads that exist now as the ones that are not this test's.
/// The test runner calls it before each case.
pub fn beginCase() void {
    alive_at_start = threadsAlive();
}

/// Let other threads run until every thread this test case started has
/// been freed, with its stack and (for a process) what was left of the
/// process. A thread that has finished its work is not gone yet: it still
/// has to exit, its CPU has to leave its stack, and some CPU has to free
/// it at its next thread switch. On one CPU all of that has happened by
/// the time the thread that waited for it runs again; with several it
/// takes a moment longer, and a test that compares memory before and
/// after has to wait for it. Gives up after about half a second, for the
/// test that leaves a thread behind on purpose.
pub fn quiesce() void {
    for (0..5000) |_| {
        if (threadsAlive() <= alive_at_start) return;
        thread.yield();
    }
    // More threads than at the start still: the test's own on their way
    // out, or threads the kernel started in this case and keeps (a
    // filesystem's committer at its first mount, the cache's I/O threads).
    // The second kind never go, and waiting the whole second for them, in
    // every case that mounts something first, was seconds of every run.
    // So: until the number has stood still for five ticks with no thread
    // on its way out, or a second at the most.
    var alive = threadsAlive();
    var still: usize = 0;
    for (0..50) |_| {
        if (alive <= alive_at_start) return;
        timer.sleepTicks(1);
        const now = threadsAlive();
        still = if (now == alive and settled()) still + 1 else 0;
        alive = now;
        if (still >= 5) return;
    }
}

/// A request to switch threads that came for a thread which then blocked
/// (`thread.preemptForWoken`, the interrupt not taken yet) must not keep
/// the idle CPU from taking interrupts: it did, and on the boot CPU, whose
/// tick runs the timers, a sleep then never ended. Sleeps three ticks
/// with the request standing and checks that this CPU took timer
/// interrupts meanwhile. Returns 0, or the number of the first failing check.
const readiness = kernel_root.kernel.readiness;
var rd_a: readiness.Source = .{};
var rd_b: readiness.Source = .{};
var rd_wakes: std.atomic.Value(u32) = .init(0);
var rd_stop: std.atomic.Value(bool) = .init(false);
var rd_hooked: std.atomic.Value(bool) = .init(false);
var rd_done: usize = 0;
var rd_waiter_q: WaitQueue = .{};
var rd_freed: u32 = 0;

fn rdWaiter() void {
    var w = readiness.Waiter.init();
    var hook: readiness.Hook = .{};
    readiness.watch(&hook, &rd_a, &w);
    rd_hooked.store(true, .release);
    while (true) {
        w.arm();
        if (rd_stop.load(.acquire)) break;
        _ = readiness.wait(&w, null);
        _ = rd_wakes.fetchAdd(1, .acq_rel);
    }
    readiness.unwatch(&hook);
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&rd_done, &rd_waiter_q);
}

fn rdFree(_: *readiness.Source) void {
    rd_freed += 1;
}

/// Wait until `rdWaiter` (`t`) has counted `n` wake-ups and waits again,
/// for at most ten seconds; true if it then has counted exactly `n`.
fn rdUntilWakes(t: *const thread.Thread, n: u32) bool {
    const until = clock.nanos() + 10 * std.time.ns_per_s;
    while (rd_wakes.load(.acquire) < n) {
        if (clock.nanos() > until) return false;
        thread.yield();
    }
    return untilBlocked(t) and rd_wakes.load(.acquire) == n;
}

/// Each object keeps who waits for it (`readiness.zig`): a waiter hooked
/// to one object is not woken by changes to another, is woken by its own;
/// and an object retired while hooked is freed when the last hook goes.
/// Returns 0, or the first failing check.
pub fn readinessPerObject() u32 {
    rd_a = .{};
    rd_b = .{};
    rd_wakes.store(0, .release);
    rd_stop.store(false, .release);
    rd_hooked.store(false, .release);
    rd_done = 0;
    const t = thread.spawn(rdWaiter, null) catch return 1;
    // It waits now: hooked and blocked. (Waited for, not ticks taken as
    // long enough: a CPU the host holds up may not have run it by then.)
    while (!rd_hooked.load(.acquire)) timer.sleepTicks(1);
    if (!untilBlocked(t)) return 8;
    const slices = @atomicLoad(u64, &t.slices, .acquire);
    for (0..100) |_| rd_b.changed();
    // Not woken by another object's changes: a wake-up makes it ready at
    // once, and if it has run since, its slices say so.
    if (@as(*const volatile thread.State, &t.state).* != .blocked or @atomicLoad(u64, &t.slices, .acquire) != slices or rd_wakes.load(.acquire) != 0) return 2;
    // Nor later, by anything those changes left to be done: after three
    // ticks it is still blocked and has not run. (A thread nobody woke
    // stays so however long the host holds a CPU up.)
    timer.sleepTicks(3);
    if (@as(*const volatile thread.State, &t.state).* != .blocked or @atomicLoad(u64, &t.slices, .acquire) != slices or rd_wakes.load(.acquire) != 0) return 9;
    rd_a.changed();
    // Its own woke it, once: it counted the wake-up and waits again.
    if (!rdUntilWakes(t, 1)) return 3;
    // Retired while hooked: not freed yet; freed when the hook goes.
    rd_freed = 0;
    rd_a.retire(rdFree);
    if (rd_freed != 0) return 4;
    if (!rdUntilWakes(t, 2)) return 5; // the retirement woke it
    rd_stop.store(true, .release);
    rd_a.changed();
    waitForDone(&rd_done, 1, &rd_waiter_q);
    if (rd_freed != 1) return 6;
    // Nobody hooked: freed at once.
    rd_freed = 0;
    rd_b.retire(rdFree);
    if (rd_freed != 1) return 7;
    return 0;
}

var ex_source: readiness.Source = .{};
var ex_next: readiness.Source = .{};
var ex_hooks: [4]readiness.Hook = undefined;
var ex_next_hook: readiness.Hook = .{};
/// How often each hook was told, and what each says (a thread woken).
var ex_told: [4]u32 = @splat(0);
var ex_says: [4]bool = @splat(true);
var ex_next_told: u32 = 0;

fn exNotify(h: *readiness.Hook, later: *readiness.Later) bool {
    const i = (@intFromPtr(h) - @intFromPtr(&ex_hooks)) / @sizeOf(readiness.Hook);
    ex_told[i] += 1;
    if (i == 0) later.add(&ex_next); // an instance's change: told after
    return ex_says[i];
}

fn exNextNotify(_: *readiness.Hook, _: *readiness.Later) bool {
    ex_next_told += 1;
    return true;
}

fn exTold(a: u32, b: u32, c: u32, d: u32) bool {
    return std.mem.eql(u32, &ex_told, &.{ a, b, c, d });
}

/// The routing of a change among a source's hooks (`readiness.zig`): every
/// hook that is not exclusive is told; of the exclusive ones, in turn,
/// until one says it woke a thread, and that one goes last; one that goes
/// passes a wake on to the next that wakes one; a source put on the
/// `Later` list is told once the first one's lock is let go. Returns 0, or
/// the first failing check.
pub fn readinessExclusive() u32 {
    ex_source = .{};
    ex_next = .{};
    ex_told = @splat(0);
    ex_says = @splat(true);
    ex_next_told = 0;
    readiness.watchCall(&ex_hooks[0], &ex_source, exNotify, false);
    for (ex_hooks[1..]) |*h| readiness.watchCall(h, &ex_source, exNotify, true);
    readiness.watchCall(&ex_next_hook, &ex_next, exNextNotify, false);
    ex_source.changed();
    if (!exTold(1, 1, 0, 0)) return 1; // all of the others, the first exclusive
    if (ex_next_told != 1) return 2; // and what it put on the list, after
    ex_source.changed();
    if (!exTold(2, 1, 1, 0)) return 3; // the next exclusive one: the first went last
    ex_source.changed();
    if (!exTold(3, 1, 1, 1)) return 4;
    // One that woke nobody (its thread is busy): the next is told too.
    ex_says[1] = false;
    ex_source.changed();
    if (!exTold(4, 2, 2, 1)) return 5;
    ex_source.changed();
    if (!exTold(5, 3, 2, 2)) return 6; // 1 says no again, then 3
    // None wakes anyone: each is told, so each has the change waiting.
    @memset(&ex_says, false);
    ex_source.changed();
    if (!exTold(6, 4, 3, 3)) return 7;
    // An exclusive one goes: the wake is passed on (to the exclusive ones
    // only), until one wakes a thread.
    ex_says[3] = true;
    readiness.unwatch(&ex_hooks[2]);
    if (!exTold(6, 5, 3, 4)) return 8;
    // One that is not exclusive goes: nothing passed on.
    readiness.unwatch(&ex_hooks[0]);
    if (!exTold(6, 5, 3, 4)) return 9;
    readiness.unwatch(&ex_hooks[1]);
    readiness.unwatch(&ex_hooks[3]);
    readiness.unwatch(&ex_next_hook);
    if (ex_source.hooks != null or ex_source.hooked != 0 or ex_next.pins.load(.acquire) != 0) return 10;
    return 0;
}

const kflock = kernel_root.kernel.flock;
var fl_key_a: kflock.Key = .{ .a = 0x1000, .b = 1 };
var fl_got: std.atomic.Value(bool) = .init(false);
var fl_done: usize = 0;
var fl_waiter_q: WaitQueue = .{};

fn flWaiter() void {
    kflock.acquire(fl_key_a, 2, true, false) catch {};
    fl_got.store(true, .release);
    kflock.release(fl_key_a, 2);
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&fl_done, &fl_waiter_q);
}

/// A thread waiting for one file's `flock` is not woken by the locks of
/// another file coming and going, and is by its own being given up.
/// Returns 0, or the first failing check.
pub fn flockWakesOwnWaiters() u32 {
    fl_got.store(false, .release);
    fl_done = 0;
    // Another file in another bucket.
    var key_b: kflock.Key = .{ .a = 0x2000, .b = 1 };
    while (kflock.queueOf(key_b) == kflock.queueOf(fl_key_a)) key_b.b += 1;
    kflock.acquire(fl_key_a, 1, true, false) catch return 1;
    const t = thread.spawn(flWaiter, null) catch return 2;
    // It waits now: blocked, as it is only in the lock's wait. (Waited
    // for, not three ticks taken as long enough: a CPU the host holds up
    // may not have run it by then.)
    if (!untilBlocked(t)) return 7;
    const slices = @atomicLoad(u64, &t.slices, .acquire);
    for (0..100) |_| {
        kflock.acquire(key_b, 3, true, false) catch return 3;
        kflock.release(key_b, 3);
    }
    // Not woken by another file's locks: a wake-up makes it ready at once,
    // and if it has run since, its slices say so.
    const state = @as(*const volatile thread.State, &t.state).*;
    if (state != .blocked or @atomicLoad(u64, &t.slices, .acquire) != slices or fl_got.load(.acquire)) return 4;
    // Nor later: after three ticks it is still blocked and has not run.
    // (A thread nobody woke stays so however long the host holds a CPU
    // up.)
    timer.sleepTicks(3);
    if (@as(*const volatile thread.State, &t.state).* != .blocked or @atomicLoad(u64, &t.slices, .acquire) != slices or fl_got.load(.acquire)) return 8;
    kflock.release(fl_key_a, 1);
    waitForDone(&fl_done, 1, &fl_waiter_q);
    if (!fl_got.load(.acquire)) return 5;
    if (kflock.count() != 0) return 6;
    return 0;
}

const netdev = kernel_root.kernel.net.netdev;
const fw_cfg = @import("fw_cfg.zig");
var arp_reply: std.atomic.Value(bool) = .init(false);
var arp_gateway_mac: [6]u8 = @splat(0);

fn arpCapture(_: *const netdev.Device, frame: []const u8) void {
    // An ARP reply (operation 2) from 10.0.2.2 to 10.0.2.15.
    if (frame.len < 42 or frame[12] != 0x08 or frame[13] != 0x06) return;
    if (frame[20] != 0 or frame[21] != 2) return;
    if (!std.mem.eql(u8, frame[28..32], &.{ 10, 0, 2, 2 }) or !std.mem.eql(u8, frame[38..42], &.{ 10, 0, 2, 15 })) return;
    @memcpy(&arp_gateway_mac, frame[22..28]);
    arp_reply.store(true, .release);
}

/// Give the stack the address QEMU's user networking has for it
/// (10.0.2.15/24, the gateway 10.0.2.2), by hand: the kernel starts with
/// none, and the cases that reach the host set it rather than count on
/// an earlier case's DHCP.
pub fn useQemuAddress() void {
    const ip = kernel_root.kernel.net.packet.ip;
    const stack = kernel_root.kernel.net.stack;
    if (stack.card.address == ip(10, 0, 2, 15) and stack.card.gateway == ip(10, 0, 2, 2)) return;
    stack.setAddress(ip(10, 0, 2, 15), ip(255, 255, 255, 0), ip(10, 0, 2, 2));
}

/// Loopback datagram from a new endpoint to another: whether it came.
fn loopbackWorks() bool {
    const stack = kernel_root.kernel.net.stack;
    const a = stack.udpOpen() catch return false;
    defer stack.udpClose(a);
    const b = stack.udpOpen() catch return false;
    defer stack.udpClose(b);
    stack.udpBindSocket(b, 0, 0) catch return false;
    stack.udpSendFrom(a, kernel_root.kernel.net.packet.ip(127, 0, 0, 1), stack.udpNames(b).port, "here") catch return false;
    var buf: [8]u8 = undefined;
    const d = (stack.udpRecv(b, &buf, false) catch return false) orelse return false;
    return d.len == 4 and std.mem.eql(u8, buf[0..4], "here");
}

/// The stack starts with no address (no DHCP server has answered: the
/// test kernel asks none at boot), and then nothing but loopback works;
/// one set by hand works, and so does clearing it; with no gateway only
/// the subnet is reached. Ends with no address. 0, or the first failing
/// check.
pub fn networkNoAddress() u32 {
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    const host = ip(10, 0, 2, 2);
    if (stack.card.address != 0 or stack.card.netmask != 0 or stack.card.gateway != 0 or stack.card_dhcp.lease != null) return 1;
    if (!loopbackWorks()) return 2;
    const u = stack.udpOpen() catch return 3;
    defer stack.udpClose(u);
    if (stack.udpSendFrom(u, host, 9, "x")) |_| return 4 else |e| if (e != error.NoRoute and e != error.NoDevice) return 4;
    if (stack.tcpOpen(host, 9, 0)) |cn| {
        stack.tcpClose(cn);
        return 5;
    } else |e| if (e != error.NoRoute and e != error.NoDevice) return 5;
    if (stack.ping(host, 0x4d59, 20, 500)) return 6;
    // By hand.
    stack.setAddress(ip(10, 0, 2, 15), ip(255, 255, 255, 0), host);
    defer stack.clearAddress();
    if (stack.card.address != ip(10, 0, 2, 15) or stack.card.netmask != ip(255, 255, 255, 0) or stack.card.gateway != host) return 10;
    if (!loopbackWorks()) return 11;
    const card = netdev.first() != null;
    if (card and !stack.ping(host, 0x4d59, 21, 2000)) {
        printNetState();
        return 12;
    }
    // A neighbour that does not answer ARP (an address nobody has): the
    // datagram is lost and reported sent, as on Linux; not "no route".
    if (card) {
        const dropped = stack.stats.dropped;
        stack.udpSendFrom(u, ip(10, 0, 2, 99), 9, "x") catch return 15;
        if (stack.stats.dropped == dropped) return 16;
    }
    // No gateway: the subnet only.
    stack.setAddress(ip(10, 0, 2, 15), ip(255, 255, 255, 0), 0);
    if (stack.udpSendFrom(u, ip(192, 0, 2, 1), 9, "x")) |_| return 13 else |e| if (e != error.NoRoute and e != error.NoDevice) return 13;
    if (card and !stack.ping(host, 0x4d59, 22, 2000)) return 14;
    // Cleared: none again, loopback still there.
    stack.clearAddress();
    if (stack.card.address != 0 or stack.card.gateway != 0) return 15;
    if (stack.ping(host, 0x4d59, 23, 500)) return 16;
    if (!loopbackWorks()) return 17;
    return 0;
}

/// The stack: QEMU's gateway answers a ping (ARP first, then ICMP echo),
/// and ARP knows it afterwards. 0 if there is no card.
pub fn networkPing() u32 {
    _ = netdev.first() orelse return 0;
    useQemuAddress();
    const stack = kernel_root.kernel.net.stack;
    const gw = kernel_root.kernel.net.packet.ip(10, 0, 2, 2);
    if (!stack.ping(gw, 0x4d59, 1, 2000)) return 1;
    if (!stack.knows(gw)) return 2;
    if (!stack.ping(gw, 0x4d59, 2, 2000)) return 3; // again, from the cache
    return 0;
}

/// The byte at position `i` of the test's stream: the reader can tell
/// whether what comes back is what went.
fn tcpPattern(i: usize) u8 {
    return @truncate(i *% 31 +% (i >> 8));
}

/// TCP, with the host: a connection to an echo server there (through
/// QEMU's user networking; its port comes in fw_cfg) carries 300 KiB out
/// and back, every byte checked, and is closed in order; nobody listening
/// is a refusal; then a connection from the host (forwarded to port 8080
/// here) is accepted, its line read and answered. 0 if there is no card
/// or no server on the host (the script did not start one); else 0, or
/// the first failing check.
pub fn networkTcp() u32 {
    useQemuAddress();
    _ = netdev.first() orelse return 0;
    var port_text: [16]u8 = undefined;
    const text = fw_cfg.readFile("opt/myos/tcp_echo_port", &port_text) orelse return 0;
    const port = std.fmt.parseInt(u16, std.mem.trim(u8, text, " \n"), 10) catch return 1;
    const stack = kernel_root.kernel.net.stack;
    const host = kernel_root.kernel.net.packet.ip(10, 0, 2, 2);
    if (stack.tcpCount() != 0) return 2;
    // TIME-WAIT is a minute: the connection closed here would be freed
    // in the middle of a later case, which counts memory. A moment, here.
    stack.tcp_config.time_wait = 200;
    stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer stack.tcp_config = .{};

    // Listening before anything else: the host's caller has been trying
    // since the boot began, and is reset until now.
    const listener = stack.tcpListen(8080, 0) catch return 3;
    defer stack.tcpUnlisten(listener);
    if (stack.tcpListen(8080, 0) != error.PortTaken) return 4;

    {
        const cn = stack.tcpConnect(host, port, 5000) catch return 10;
        const total = 300 * 1024;
        var sent: usize = 0;
        var got: usize = 0;
        var chunk: [2048]u8 = undefined;
        const until = clock.nanos() + 30 * std.time.ns_per_s;
        // Written and read in turns, neither waiting for the other: the
        // server sends back what it gets, and stops taking more when
        // nobody reads what it sent.
        while (got < total) {
            if (clock.nanos() > until) return 11;
            var progress = false;
            if (sent < total) {
                const want = @min(chunk.len, total - sent);
                for (chunk[0..want], 0..) |*b, i| b.* = tcpPattern(sent + i);
                const n = stack.tcpSend(cn, chunk[0..want]) catch return 12;
                sent += n;
                progress = n != 0;
            }
            var closed = false;
            const n = stack.tcpRecv(cn, &chunk, &closed) catch return 13;
            if (closed) return 14; // before everything came back
            for (chunk[0..n], 0..) |b, i| if (b != tcpPattern(got + i)) return 15;
            got += n;
            if (n == 0 and !progress) timer.sleepTicks(1);
        }
        // Closed in order: the server sees the end and closes too.
        stack.tcpClose(cn);
    }

    // Nobody listens on the host's port 1 (it would need root there).
    if (stack.tcpConnect(host, 1, 5000)) |cn| {
        stack.tcpClose(cn);
        return 20;
    } else |e| if (e != error.Refused) return 21;

    // The host's caller: its line, our answer, both ends closed.
    {
        const cn = stack.tcpAccept(listener, 20_000) catch return 30;
        var line: [64]u8 = undefined;
        var have: usize = 0;
        while (have == 0 or line[have - 1] != '\n') {
            if (have == line.len) return 31;
            const n = stack.tcpRead(cn, line[have..], 5000) catch return 32;
            if (n == 0) return 33;
            have += n;
        }
        if (!std.mem.eql(u8, line[0..have], "ping from the host\n")) return 34;
        stack.tcpWrite(cn, "pong from MyOS\n", 5000) catch return 35;
        // It closes when it has the answer.
        const n = stack.tcpRead(cn, &line, 5000) catch return 36;
        if (n != 0) return 37;
        stack.tcpClose(cn);
    }
    return 0;
}

/// A network card whose driver is a process: the driver killed in the
/// middle of a TCP transfer with the host, started again by the kernel,
/// and the connection going on to its end, every byte as sent (what was
/// lost while no driver ran is sent again by TCP). Returns 0, or the
/// number of the first failing check; 0 at once on a machine whose card
/// has no driver in a process, or with no peer on the host.
pub fn networkDriverRestart() u32 {
    const programs = kernel_root.kernel.driver_programs;
    const r = for (programs.all()) |*one| {
        if (one.card != null) break one;
    } else return 0;
    var port_text: [16]u8 = undefined;
    const text = fw_cfg.readFile("opt/myos/tcp_echo_port", &port_text) orelse return 0;
    const port = std.fmt.parseInt(u16, std.mem.trim(u8, text, " \n"), 10) catch return 1;
    if (!programs.waitCards(10_000)) return 2;
    useQemuAddress();
    const stack = kernel_root.kernel.net.stack;
    const host = kernel_root.kernel.net.packet.ip(10, 0, 2, 2);
    stack.tcp_config.time_wait = 200;
    stack.tcp_config.fin_timeout = 2000;
    defer stack.tcp_config = .{};
    const pid = r.pid.load(.acquire);
    const starts = r.starts.load(.acquire);
    if (pid == 0) return 3;

    const cn = stack.tcpConnect(host, port, 5000) catch return 10;
    const total = 512 * 1024;
    const kill_at = 128 * 1024;
    var killed = false;
    var sent: usize = 0;
    var got: usize = 0;
    const until = clock.nanos() + 60 * std.time.ns_per_s;
    while (got < total) {
        if (clock.nanos() > until) {
            stack.tcpClose(cn);
            return 11;
        }
        if (!killed and got >= kill_at) {
            // Killed with frames in flight both ways.
            if (process.signalPid(pid, 9) != .sent) return 12;
            killed = true;
        }
        var progress = false;
        if (sent < total) {
            const want = @min(link_data.len, total - sent);
            for (link_data[0..want], 0..) |*b, i| b.* = tcpPattern(sent + i);
            const n = stack.tcpSend(cn, link_data[0..want]) catch return 13;
            sent += n;
            progress = n != 0;
        }
        var closed = false;
        const n = stack.tcpRecv(cn, &link_data, &closed) catch return 14;
        if (closed) return 15;
        for (link_data[0..n], 0..) |b, i| if (b != tcpPattern(got + i)) return 16;
        got += n;
        if (n == 0 and !progress) timer.sleepTicks(1);
    }
    stack.tcpClose(cn);
    if (!killed) return 17;
    // Started again: another process, one start more, the card up.
    if (r.starts.load(.acquire) <= starts) return 18;
    const now = r.pid.load(.acquire);
    if (now == 0 or now == pid) return 19;
    if (!programs.waitCards(10_000)) return 20;
    return 0;
}

/// The port of the host's echo server as the script gave it (text, for a
/// program's argument); null if it started none.
pub fn tcpEchoPort(buf: *[16]u8) ?[:0]const u8 {
    const text = std.mem.trim(u8, fw_cfg.readFile("opt/myos/tcp_echo_port", buf[0..15]) orelse return null, " \n");
    if (text.len == 0 or text.len > 15) return null;
    std.mem.copyForwards(u8, buf[0..text.len], text);
    buf[text.len] = 0;
    return buf[0..text.len :0];
}

const driver_programs = kernel_root.kernel.driver_programs;
const pcinet = kernel_root.kernel.pcinet;
const NetCounters = @TypeOf(pcinet.counters(undefined).?);
/// What the virtio-net driver takes in one round at most
/// (`drivers/virtio_net.zig`, `BUDGET`: Linux's NAPI weight).
const RX_BUDGET = 64;

/// The virtio-net card and the driver program over it: null when the
/// machine has none whose driver runs, attached, its link up.
const DriverCard = struct { r: *driver_programs.Running, c: *pcinet.Card };

fn virtioCard() ?DriverCard {
    for (driver_programs.all()) |*r| {
        if (!std.mem.eql(u8, r.name, "virtio_net")) continue;
        const c = r.card orelse continue;
        if (!driver_programs.waitCards(10_000)) return null;
        return .{ .r = r, .c = c };
    }
    return null;
}

/// What the card's driver says it did (zero when it is not attached).
fn cardCounters(v: DriverCard) NetCounters {
    return pcinet.counters(v.c) orelse .{};
}

/// Signal `sig` to the card's driver process: false when none runs.
fn signalDriver(v: DriverCard, sig: u32) bool {
    const pid = v.r.pid.load(.acquire);
    return pid != 0 and process.signalPid(pid, sig) == .sent;
}

/// The driver's thread (its process's only one) kept to the CPUs of
/// `mask`; the CPUs it had, or null when no driver runs.
fn driverAffinity(v: DriverCard, mask: u64) ?u64 {
    const pid = v.r.pid.load(.acquire);
    if (pid == 0) return null;
    const p = process.findRetained(pid) orelse return null;
    defer process.release(p);
    const before = process.threadAffinity(p, pid, null) orelse return null;
    _ = process.threadAffinity(p, pid, mask);
    return before;
}

/// The buffers of the cases below (static: the test thread's kernel stack
/// has no room for them).
var flood_chunk: [2048]u8 = undefined;
var link_data: [4096]u8 = undefined;
var link_back: [4096]u8 = undefined;

/// The host's flood of datagrams (`tools/net-peer`: "flood N SIZE"), to a
/// port a handler of the kernel's takes (no socket's queue to overflow).
const FLOOD_PORT = 5999;
const FLOOD_COUNT = 300;
const FLOOD_SIZE = 256;
var flood_got: std.atomic.Value(u32) = .init(0);

fn floodIn(_: kernel_root.kernel.net.packet.Ip, _: u16, data: []const u8) void {
    if (data.len == FLOOD_SIZE) _ = flood_got.fetchAdd(1, .monotonic);
}

/// A thread kept to the driver's CPU that only counts its turns, and
/// notes when it ran while the driver had the receive queue (its
/// interrupt off) after a round: the driver let it run in the middle of
/// a flood.
var flood_stop: std.atomic.Value(bool) = .init(false);
var flood_turns: std.atomic.Value(u64) = .init(0);
var flood_seen_mid: std.atomic.Value(bool) = .init(false);
/// The driver's rounds when it was let go (the most there is until then).
var flood_rounds_from: std.atomic.Value(u64) = .init(std.math.maxInt(u64));
var flood_card: ?*pcinet.Card = null;
var flood_done: usize = 0;
var flood_waiter: WaitQueue = .{};

fn floodSpinner() void {
    var n: u64 = 0;
    while (!flood_stop.load(.acquire)) : (n += 1) {
        _ = flood_turns.fetchAdd(1, .monotonic);
        // (The counters now and then: they are read under the card's lock.)
        if (n % 64 == 0) if (flood_card) |c| if (pcinet.counters(c)) |k| {
            if (k.irq_off > k.irq_on and k.rounds > flood_rounds_from.load(.acquire)) flood_seen_mid.store(true, .release);
        };
        std.atomic.spinLoopHint();
    }
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&flood_done, &flood_waiter);
}

/// The spinner started on CPU 0, with the driver's thread kept there too;
/// the driver's CPUs before, for `floodSpinnerStop`.
fn floodSpinnerStart(v: DriverCard) ?u64 {
    flood_stop.store(false, .release);
    flood_seen_mid.store(false, .release);
    flood_rounds_from.store(std.math.maxInt(u64), .release);
    flood_turns.store(0, .release);
    flood_card = v.c;
    flood_done = 0;
    const before = driverAffinity(v, 1) orelse return null;
    const spinner = thread.create(floodSpinner, null) catch {
        _ = driverAffinity(v, before);
        return null;
    };
    spinner.affinity = 1;
    thread.start(spinner);
    return before;
}

fn floodSpinnerStop(v: DriverCard, affinity: u64) void {
    flood_stop.store(true, .release);
    waitForDone(&flood_done, 1, &flood_waiter);
    flood_card = null;
    _ = driverAffinity(v, affinity);
}

/// NAPI on the card's receive queue, in its driver process
/// (`drivers/virtio_net.zig`, `pollLoop`), with a flood of datagrams from
/// the host. While the driver is stopped (`SIGSTOP`, as a CPU busy with
/// other work would hold it) frames wait in the device's ring; let go
/// (`SIGCONT`), it takes them `RX_BUDGET` a round, more than one round,
/// and a thread of its CPU runs between rounds while it still has the
/// queue; each interrupt-off has its interrupt-on at the end (a ping's
/// reply comes by it). Few interrupts for many frames, and the datagrams
/// arrive (UDP may lose some on the host: nine tenths at least). The
/// counts are those the driver keeps where the kernel reads them
/// (`pcinet.counters`). 0 if there is no such card or no peer on the
/// host.
pub fn networkRxFlood() u32 {
    var text: [16]u8 = undefined;
    const port_text = tcpEchoPort(&text) orelse return 0;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return 1;
    const v = virtioCard() orelse return 0;
    useQemuAddress();
    const stack = kernel_root.kernel.net.stack;
    const host = kernel_root.kernel.net.packet.ip(10, 0, 2, 2);
    if (!stack.ping(host, 0x4d59, 30, 2000)) return 2; // (and ARP knows the host)
    flood_got.store(0, .release);
    stack.udpBind(FLOOD_PORT, floodIn) catch return 3;
    defer stack.udpUnbind(FLOOD_PORT);

    // The request goes out through the driver; once it has handed it to
    // the device, the driver is stopped (on its way out of the kernel),
    // most likely before the flood is back; what it took of it before it
    // stopped is counted, not checked.
    const before = cardCounters(v);
    var request: [32]u8 = undefined;
    stack.udpSend(host, FLOOD_PORT, port, std.fmt.bufPrint(&request, "flood {d} {d}", .{ FLOOD_COUNT, FLOOD_SIZE }) catch unreachable) catch return 4;
    const sent_by = clock.nanos() + 2 * std.time.ns_per_s;
    // Interrupts on while the request goes out: the send's interrupt wakes
    // the driver's thread (it cannot run with this CPU's interrupts off),
    // and the loop ends as soon as the request is handed to the device --
    // before the flood it brings back can arrive, so the flood waits in the
    // ring while the driver is stopped.
    const irq = enableInterrupts();
    while (cardCounters(v).sent == before.sent and clock.nanos() < sent_by) std.atomic.spinLoopHint();
    restoreInterrupts(irq);
    if (!signalDriver(v, abi.SIGSTOP)) return 5;
    // Frames come in and wait (the ring holds 128; QEMU keeps the rest).
    // Each batch raises the device's interrupt, which no driver turns off
    // now (the local APIC makes one of those that come while one is
    // pending): waited for until none has come for 20 ticks.
    const filled_by = clock.nanos() + 3 * std.time.ns_per_s;
    var raised = pcinet.unreadInterrupts(v.c);
    var quiet: usize = 0;
    while (clock.nanos() < filled_by and quiet < 20) {
        timer.sleepTicks(1);
        const now = pcinet.unreadInterrupts(v.c);
        quiet = if (now == raised) quiet + 1 else 0;
        raised = now;
    }
    const held = cardCounters(v);
    // Stopped: it takes nothing in over 5 more ticks.
    timer.sleepTicks(5);
    const still_held = cardCounters(v);
    const rx_affinity = floodSpinnerStart(v) orelse {
        _ = signalDriver(v, abi.SIGCONT);
        return 6;
    };
    // (Seen in the middle only once the driver has taken a round: before
    // that it is still stopped.)
    flood_rounds_from.store(held.rounds, .release);
    if (!signalDriver(v, abi.SIGCONT)) {
        floodSpinnerStop(v, rx_affinity);
        return 7;
    }
    // Taken in: all of it, or nothing more over 50 sleeps of a tick (half
    // a second, counted in sleeps: a stretch the host holds the guest up
    // is one of them, not all); the driver idle again.
    const until = clock.nanos() + 10 * std.time.ns_per_s;
    var last = flood_got.load(.acquire);
    var still: usize = 0;
    while (clock.nanos() < until) {
        timer.sleepTicks(1);
        const got = flood_got.load(.acquire);
        still += 1;
        if (got != last) {
            last = got;
            still = 0;
        }
        const k = cardCounters(v);
        if (k.irq_off != k.irq_on) continue;
        if (got >= FLOOD_COUNT or still > 50) break;
    }
    floodSpinnerStop(v, rx_affinity);
    // The counts read with the driver at rest, the offs and ons compared
    // as they stand since its start: at rest the two are equal.
    var after = cardCounters(v);
    const settled_by = clock.nanos() + 2 * std.time.ns_per_s;
    while (clock.nanos() < settled_by) {
        if (after.irq_off == after.irq_on) break;
        timer.sleepTicks(1);
        after = cardCounters(v);
    }
    const frames = after.frames - before.frames;
    const interrupts = after.interrupts - before.interrupts;
    kernel_root.print("  flood: {d} of {d} datagrams, {d} frames ({d} before the driver stopped), {d} interrupts handled ({d} raised while it was stopped), {d} rounds, {d} at the budget, {d} found after the interrupt was on\n", .{
        flood_got.load(.acquire),     FLOOD_COUNT,                              frames,                                   held.frames - before.frames, interrupts, raised,
        after.rounds - before.rounds, after.budget_spent - before.budget_spent, after.rearmed_busy - before.rearmed_busy,
    });
    if (after.frames - held.frames <= RX_BUDGET) return 10; // too few came for a round to use its budget
    if (still_held.frames != held.frames) return 11; // the driver took frames in while it was stopped
    if (after.budget_spent == before.budget_spent) return 12; // no round stopped at the budget
    if (after.most_in_round > RX_BUDGET) return 13;
    if (after.rounds - before.rounds < frames / RX_BUDGET) return 14;
    if (after.irq_off != after.irq_on) return 15; // an off with no on
    if (after.irq_off == before.irq_off) return 16;
    if (after.irq_on == before.irq_on) return 17; // the interrupt never on again
    if (interrupts * 4 > frames) return 18; // not fewer interrupts than frames
    if (!flood_seen_mid.load(.acquire)) return 19; // nothing else ran on its CPU while frames waited
    if (flood_got.load(.acquire) < FLOOD_COUNT * 9 / 10) return 20;
    // The interrupt is on: a reply comes by it.
    if (!stack.ping(host, 0x4d59, 31, 2000)) return 21;
    return 0;
}

/// A stream from the host (the peer's source: 256 KiB on one connection)
/// while a thread kept to the driver's CPU spins: every byte comes,
/// in order, and the spinner gets turns all the while. 0 if there is no
/// virtio-net card whose driver runs, or no peer on the host.
pub fn networkRxStream() u32 {
    var text: [16]u8 = undefined;
    const port_text = tcpEchoPort(&text) orelse return 0;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return 1;
    const v = virtioCard() orelse return 0;
    useQemuAddress();
    const stack = kernel_root.kernel.net.stack;
    const host = kernel_root.kernel.net.packet.ip(10, 0, 2, 2);
    stack.tcp_config.time_wait = 200; // (as in `networkTcp`)
    stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer stack.tcp_config = .{};
    const cn = stack.tcpConnect(host, port, 5000) catch return 2;
    defer stack.tcpClose(cn);
    const rx_affinity = floodSpinnerStart(v) orelse return 3;
    const frames = cardCounters(v).frames;
    const total = 4 * 65536;
    var failed: u32 = 0;
    // "source", and a byte for each 64 KiB.
    stack.tcpWrite(cn, "source\nxxxx", 5000) catch {
        failed = 4;
    };
    const turns_before = flood_turns.load(.acquire);
    var got: usize = 0;
    const chunk = &flood_chunk;
    const until = clock.nanos() + 30 * std.time.ns_per_s;
    while (failed == 0 and got < total) {
        if (clock.nanos() > until) {
            failed = 5;
            break;
        }
        const n = stack.tcpRead(cn, chunk, 5000) catch {
            failed = 6;
            break;
        };
        if (n == 0) failed = 7; // closed before the end
        for (chunk[0..n], 0..) |b, i| {
            if (b != tcpPattern(got + i)) failed = 8;
        }
        got += n;
    }
    const turns = flood_turns.load(.acquire) - turns_before;
    floodSpinnerStop(v, rx_affinity);
    if (failed != 0) return failed;
    if (turns == 0) return 9; // the spinner had no turn while the stream came
    if (cardCounters(v).frames - frames < total / 1460) return 10;
    return 0;
}

/// The cable out and in again (`tools/net-peer` asks QEMU's monitor): the
/// device's configuration interrupt tells its driver each time and the stack
/// knows; while it is out ARP has forgotten the host, a datagram is
/// reported sent at once (as on Linux) and is lost, and what is written
/// on a TCP connection is lost on the way. When it is back the connection
/// sends again at once (not when its backed-off timer says): everything
/// comes back from the echo server and the connection lives on; and the
/// lease DHCP gave is renewed. 0 if there is no virtio-net card whose
/// driver runs, or no peer.
pub fn networkLinkChange() u32 {
    var text: [16]u8 = undefined;
    const port_text = tcpEchoPort(&text) orelse return 0;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return 1;
    const v = virtioCard() orelse return 0;
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    const host = ip(10, 0, 2, 2);
    if (!stack.linkIsUp()) return 2;
    // A lease from QEMU's server, to see it renewed; by hand again at the
    // end (the address is the same, with no lease to keep).
    if (!stack.configure(3000)) return 3;
    defer stack.setAddress(ip(10, 0, 2, 15), ip(255, 255, 255, 0), host);
    if (!stack.ping(host, 0x4d59, 40, 2000)) return 4;
    stack.tcp_config.time_wait = 200; // (as in `networkTcp`)
    stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer stack.tcp_config = .{};
    const cn = stack.tcpConnect(host, port, 5000) catch return 5;
    defer stack.tcpClose(cn);
    const changes = cardCounters(v).link_changes;
    const link_resends = cn.link_resends;
    // A netlink socket that listens for links (`RTMGRP_LINK`, what .NET's
    // NetworkChange opens): told when the link goes down, and when it is
    // up again.
    const knetlink = kernel_root.kernel.netlink;
    const listener = knetlink.create(false, knetlink.ROUTE, null) catch return 28;
    defer knetlink.destroy(listener);
    knetlink.bind(listener, 0, 0x1, 1) catch return 29;
    stack.tcpWrite(cn, "link-cycle 1000\n", 5000) catch return 6;

    // Down: the device says so by its interrupt.
    var until = clock.nanos() + 5 * std.time.ns_per_s;
    while (stack.linkIsUp() and clock.nanos() < until) timer.sleepTicks(1);
    if (stack.linkIsUp()) return 7;
    if (pcinet.isUp(v.c)) return 8;
    if (cardCounters(v).link_changes != changes + 1) return 9;
    if (stack.knows(host)) return 10; // ARP forgot what it knew
    // A datagram: sent, as Linux says, and lost; at once, with no wait for
    // ARP.
    {
        const u = stack.udpOpen() catch return 11;
        defer stack.udpClose(u);
        const dropped = stack.stats.dropped;
        const asked = stack.stats.arp_asked;
        stack.udpSendFrom(u, host, port, "while the cable is out") catch return 12;
        // No wait for ARP: nothing asked. (Not "back within 200 ms" by the
        // clock, which a CPU the host holds up makes longer.)
        if (stack.stats.arp_asked != asked) return 13;
        if (stack.stats.dropped == dropped) return 14;
    }
    // Written on the connection: lost on the way for now.
    const data = &link_data;
    for (data, 0..) |*b, i| b.* = tcpPattern(i);
    stack.tcpWrite(cn, data, 1000) catch return 15;

    // Up again. Meanwhile, when the connection's backed-off timer would
    // have it send again (ms), as it was last seen while the link was down.
    until = clock.nanos() + 5 * std.time.ns_per_s;
    var due_down: u64 = 0;
    while (clock.nanos() < until) {
        const due = cn.due.load(.seq_cst);
        if (stack.linkIsUp()) break;
        due_down = due;
        timer.sleepTicks(1);
    }
    if (!stack.linkIsUp()) return 16;
    const up_ms = clock.nanos() / std.time.ns_per_ms;
    if (cardCounters(v).link_changes != changes + 2) return 17;
    // The listener was told of both: two RTM_NEWLINK for eth0, the first
    // without IFF_RUNNING, the second with it, each saying that it and
    // IFF_LOWER_UP changed.
    for ([_]bool{ false, true }) |running| {
        var message: [128]u8 = undefined;
        // Told on the driver's thread after the change is counted, which
        // on another CPU may be a moment after this one saw the count.
        const told_by = clock.nanos() + std.time.ns_per_s;
        const got_told = while (true) {
            break knetlink.recv(listener, &message, true, false) catch |e| {
                if (e != error.Again or clock.nanos() > told_by) return 30;
                timer.sleepTicks(1);
                continue;
            };
        };
        if (got_told.n < 32 or std.mem.readInt(u16, message[4..6], .little) != 16) return 31;
        if (std.mem.readInt(i32, message[20..24], .little) != 2) return 32;
        const flags = std.mem.readInt(u32, message[24..28], .little);
        if ((flags & 0x40 != 0) != running or std.mem.readInt(u32, message[28..32], .little) != 0x10040) return 33;
    }
    if (!stack.card_dhcp.verify) return 18; // the lease to be renewed now
    // Everything back from the echo server: sent again when the link came
    // back, before the timer's next try.
    var got: usize = 0;
    const back = &link_back;
    while (got < back.len) {
        const n = stack.tcpRead(cn, back[got..], 5000) catch return 19;
        if (n == 0) return 20;
        got += n;
    }
    const back_ms = clock.nanos() / std.time.ns_per_ms;
    if (!std.mem.eql(u8, back, data)) return 21;
    kernel_root.print("  link: back {d} ms after it came up; the connection's timer would have sent it again {d} ms after\n", .{ back_ms - up_ms, due_down -| up_ms });
    // Sent again because the link came back: its timer, set for later,
    // brought forward (`Conn.link_resends`). (Not "back before the timer
    // would have sent it" by the clock: when the timer was 150 ms off, a
    // host that held a CPU up made the round trip longer than that.)
    if (due_down > up_ms and cn.link_resends != link_resends + 1) return 22;
    if (stack.tcpStatus(cn).failed != null) return 23;
    // The lease renewed with QEMU's server, before its time.
    const next = stack.leaseNextMs() orelse return 24;
    if (next > clock.nanos() / std.time.ns_per_ms) return 25;
    if (stack.maintainLease(2000) != .renewed) return 26;
    if (stack.card_dhcp.verify) return 27;
    return 0;
}

/// Keepalive with the times a program set (`TCP_KEEPIDLE` and the
/// others): a quiet connection to the host's echo server is probed and,
/// answered, stays; when the answers stop coming (what is sent to the
/// host is lost), it is given up after the probes it was told to send,
/// and says it timed out. 0 if there is no peer on the host.
pub fn networkKeepalive() u32 {
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    var text: [16]u8 = undefined;
    const port_text = tcpEchoPort(&text) orelse return 0;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return 1;
    useQemuAddress();
    stack.tcp_config.time_wait = 200; // (as in `networkTcp`)
    stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer stack.tcp_config = .{};
    const host = ip(10, 0, 2, 2);
    const cn = stack.tcpOpen(host, port, 0) catch return 2;
    stack.tcpAwaitOpen(cn, 5000) catch {
        stack.tcpClose(cn);
        return 3;
    };
    // Quiet for 300 ms, then a probe every 200 ms; two unanswered end it.
    stack.tcpKeepaliveTimes(cn, 300, 200, 2);
    stack.tcpKeepalive(cn, true);
    const sent = stack.stats.sent;
    timer.sleepTicks(timer.msToTicks(1500));
    var failed: u32 = 0;
    const alive = stack.tcpStatus(cn);
    if (alive.failed != null or alive.closed) failed = 4; // its probes were answered
    if (failed == 0 and stack.stats.sent - sent < 3) failed = 5; // and there were probes
    if (failed == 0) {
        stack.tcp_lose_to = host;
        defer stack.tcp_lose_to = 0;
        const until = clock.nanos() + 5 * std.time.ns_per_s;
        while (stack.tcpStatus(cn).failed == null and clock.nanos() < until) timer.sleepTicks(1);
        const dead = stack.tcpStatus(cn);
        if (dead.failed == null) failed = 6 else if (dead.failed.? != error.TimedOut) failed = 7;
    }
    stack.tcpClose(cn);
    if (!networkTcpSettled() and failed == 0) failed = 8;
    return failed;
}

/// Wait until the connections `networkTcp` closed are out of the table:
/// their last segments acknowledged, TIME-WAIT (shortened there) over,
/// their buffers freed. False if one is still there after five seconds.
pub fn networkTcpSettled() bool {
    const stack = kernel_root.kernel.net.stack;
    const until = clock.nanos() + 5 * std.time.ns_per_s;
    while (clock.nanos() < until) {
        if (stack.tcpCount() == 0) return true;
        timer.sleepTicks(1);
    }
    // Which ones, and what they wait for: one that stays has been seen
    // (CI, four CPUs, 2026-11-30) and not explained.
    var left: [8]stack.ConnReport = undefined;
    for (left[0..stack.tcpReport(&left)]) |c| {
        const l = c.local;
        const r = c.remote;
        kernel_root.print("  a connection is still there: {t}, {d}.{d}.{d}.{d}:{d} to {d}.{d}.{d}.{d}:{d}{s}{s}, {d} bytes not acknowledged, {d} not read, sent again {d} times\n", .{
            c.state,
            @as(u8, @truncate(l.addr >> 24)),
            @as(u8, @truncate(l.addr >> 16)),
            @as(u8, @truncate(l.addr >> 8)),
            @as(u8, @truncate(l.addr)),
            l.port,
            @as(u8, @truncate(r.addr >> 24)),
            @as(u8, @truncate(r.addr >> 16)),
            @as(u8, @truncate(r.addr >> 8)),
            @as(u8, @truncate(r.addr)),
            r.port,
            if (c.orphan) ", nobody holds it" else "",
            if (c.queued) ", not accepted" else "",
            c.unacknowledged,
            c.unread,
            c.retries,
        });
    }
    return false;
}

/// Hand the stack an ARP message as if the card had received it: `op`
/// from `sender_ip` at `sender_mac`, about `target_ip`, in a frame to
/// `eth_dst`.
fn injectArp(dev: *const netdev.Device, op: u16, sender_ip: u32, sender_mac: [6]u8, target_ip: u32, eth_dst: [6]u8) void {
    const packet = kernel_root.kernel.net.packet;
    var frame: [packet.ETH_MIN_FRAME]u8 = @splat(0);
    packet.writeEthernet(&frame, eth_dst, sender_mac, packet.ETHERTYPE_ARP);
    packet.writeArp(frame[packet.ETH_HEADER..], .{ .op = op, .sender_mac = sender_mac, .sender_ip = sender_ip, .target_mac = @splat(0), .target_ip = target_ip });
    kernel_root.kernel.net.stack.receive(dev, &frame);
}

/// The hardware address a connection sends to now, as `want` says.
fn sendsTo(cn: *const kernel_root.kernel.net.stack.Conn, want: [6]u8) bool {
    const m = cn.mac orelse return false;
    return std.mem.eql(u8, &m, &want);
}

/// A TCP connection follows its next hop while it lives: a gratuitous ARP
/// that names a new card for the peer, the peer's entry pushed out of the
/// ARP cache (asked for again, without waiting, and the card known before
/// used meanwhile) and its answer, and a smaller subnet that puts the peer
/// beyond the gateway; and when nothing gets through, ARP is asked again.
/// The peer (10.0.2.77, which nobody has) is made here: its ARP messages
/// and segments are injected as if from the card. 0 if there is no card;
/// else 0, or the first failing check.
pub fn networkNextHop() u32 {
    useQemuAddress();
    const dev = netdev.first() orelse return 0;
    const stack = kernel_root.kernel.net.stack;
    const packet = kernel_root.kernel.net.packet;
    const ip = packet.ip;
    const us = stack.card.address;
    const gw = ip(10, 0, 2, 2);
    const peer = ip(10, 0, 2, 77);
    const everyone: [6]u8 = @splat(0xFF);
    const card = [_][6]u8{ .{ 0x02, 0x4d, 0x59, 0, 0, 1 }, .{ 0x02, 0x4d, 0x59, 0, 0, 2 }, .{ 0x02, 0x4d, 0x59, 0, 0, 3 } };
    if (stack.tcpCount() != 0) return 1;
    // Short timeouts, so that two come soon.
    stack.tcp_config.rto_initial = 100;
    stack.tcp_config.rto_min = 50;
    defer stack.tcp_config = .{};
    // The peer's segments are not put on the wire, where QEMU would
    // answer them (where they would go is still worked out: that is what
    // is looked at).
    stack.tcp_lose_to = peer;
    defer stack.tcp_lose_to = 0;
    // Put back as it was (the address helper looks at the gateway only).
    defer stack.setAddress(us, ip(255, 255, 255, 0), gw);

    // The peer's card, from a reply (to us: kept), and a connection to it.
    injectArp(dev, packet.ARP_REPLY, peer, card[0], us, dev.mac);
    if (!std.mem.eql(u8, &(stack.macOf(peer) orelse return 2), &card[0])) return 3;
    const cn = stack.tcpOpen(peer, 7, 0) catch return 4;
    defer stack.tcpClose(cn);
    if (!sendsTo(cn, card[0]) or cn.hop != peer) return 5;

    // A gratuitous ARP (not for us, to everyone): the peer has another
    // card. The cache follows, and the next segment goes there: the ACK
    // that answers the handshake.
    injectArp(dev, packet.ARP_REQUEST, peer, card[1], peer, everyone);
    if (!std.mem.eql(u8, &(stack.macOf(peer) orelse return 6), &card[1])) return 7;
    stack.tcpInject(peer, us, .{ .src_port = 7, .dst_port = cn.c.local.port, .seq = 1000, .ack = cn.c.iss +% 1, .flags = .{ .syn = true, .ack = true }, .window = 65535, .mss = 1460 });
    if (cn.c.state != .established) return 8;
    if (!sendsTo(cn, card[1])) return 9;

    // The peer pushed out of the cache by 32 others: asked for again at
    // the next segment, once (not again within a second), and the card
    // known before used meanwhile.
    for (0..32) |i| injectArp(dev, packet.ARP_REPLY, ip(10, 0, 2, 100 + @as(u8, @intCast(i))), .{ 0x02, 0x4d, 0x59, 1, 0, @intCast(i) }, us, dev.mac);
    if (stack.knows(peer)) return 10;
    // (Its own requests, `Conn.arp_asks`: the stack's count is every
    // connection's and ping's, and the gateway's entry asked for by
    // anyone moves it.)
    const asked = cn.arp_asks;
    if ((stack.tcpSend(cn, "one") catch return 11) != 3) return 11;
    if (cn.arp_asks != asked + 1) return 12;
    if (!sendsTo(cn, card[1])) return 13;
    stack.tcpInject(peer, us, .{ .src_port = 7, .dst_port = cn.c.local.port, .seq = 1001, .ack = cn.c.snd_max, .flags = .{ .ack = true }, .window = 65535 });
    if (cn.arp_asks != asked + 1) return 14;
    // The answer, with a third card: the next segment goes there.
    injectArp(dev, packet.ARP_REPLY, peer, card[2], us, dev.mac);
    if ((stack.tcpSend(cn, "two") catch return 15) != 3) return 15;
    if (!sendsTo(cn, card[2])) return 16;
    stack.tcpInject(peer, us, .{ .src_port = 7, .dst_port = cn.c.local.port, .seq = 1001, .ack = cn.c.snd_max, .flags = .{ .ack = true }, .window = 65535 });

    // The subnet made smaller (as a renewal with other options could): the
    // peer is beyond the gateway now. Its card is forgotten (the hop
    // changed), the gateway is asked for, and once ARP has answered the
    // segments go to the gateway's card.
    stack.setAddress(us, ip(255, 255, 255, 192), gw);
    if ((stack.tcpSend(cn, "three") catch return 17) != 5) return 17;
    if (cn.hop != gw or cn.mac != null) return 18;
    const until = clock.nanos() + 2 * std.time.ns_per_s;
    while (!stack.knows(gw) and clock.nanos() < until) timer.sleepTicks(1);
    const gw_card = stack.macOf(gw) orelse return 19;
    stack.tcpInject(peer, us, .{ .src_port = 7, .dst_port = cn.c.local.port, .seq = 1001, .ack = cn.c.snd_una, .flags = .{ .ack = true }, .window = 65535 });
    if (!sendsTo(cn, gw_card)) return 20;

    // Nothing gets through (nobody answers for 10.0.2.77): after two
    // timeouts in a row ARP is asked about the hop again.
    const asked_again = cn.arp_asks;
    const later = clock.nanos() + 5 * std.time.ns_per_s;
    while (cn.arp_asks == asked_again and clock.nanos() < later) timer.sleepTicks(1);
    if (cn.arp_asks == asked_again) return 21;
    if (cn.c.retries < 2) return 22;

    // A reset from the peer ends it (and `tcpClose` frees it).
    stack.tcpInject(peer, us, .{ .src_port = 7, .dst_port = cn.c.local.port, .seq = cn.c.rcv_nxt, .flags = .{ .rst = true }, .window = 0 });
    if (cn.c.state != .closed) return 23;
    return 0;
}

/// DHCP: QEMU's server gives the address, the netmask, the gateway and
/// the name server (10.0.2.15/24, 10.0.2.2, 10.0.2.3), and the gateway
/// answers a ping from the address given. 0 if there is no card.
pub fn networkDhcp() u32 {
    _ = netdev.first() orelse return 0;
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    // Wrong on purpose, so that what is there afterwards is the server's.
    stack.card.netmask = ip(255, 0, 0, 0);
    stack.card.gateway = ip(10, 9, 9, 9);
    if (!stack.configure(3000)) return 1;
    if (stack.card.address != ip(10, 0, 2, 15)) return 2;
    if (stack.card.netmask != ip(255, 255, 255, 0)) return 3;
    if (stack.card.gateway != ip(10, 0, 2, 2)) return 4;
    if (stack.card_dhcp.dns != ip(10, 0, 2, 3)) return 5;
    if (stack.card_dhcp.lease_seconds == 0) return 6;
    if (!stack.ping(stack.card.gateway, 0x4d59, 3, 2000)) return 7;
    // Asked again (as when a lease runs out): the same answer.
    if (!stack.configure(3000) or stack.card.address != ip(10, 0, 2, 15)) return 8;
    return 0;
}

/// Call `maintainLease` until it does something, up to `ms`.
fn leaseEvent(ms: u64) kernel_root.kernel.net.stack.LeaseEvent {
    const stack = kernel_root.kernel.net.stack;
    const until = clock.nanos() + ms * std.time.ns_per_ms;
    while (clock.nanos() < until) {
        const e = stack.maintainLease(300);
        if (e != .nothing) return e;
        timer.sleepTicks(1);
    }
    return .nothing;
}

/// The DHCP lease kept, with times made short here (QEMU's server gives
/// a day): renewed at T1 from the server; at T2 from anyone when the
/// server named in the lease does not answer, the address kept while it
/// asks; given up when it runs out with no server answering (made deaf
/// here: QEMU's server cannot be stopped), and asked for again; given
/// back (DHCPRELEASE). Ends with QEMU's address again. 0 if there is no
/// card; else 0, or the first failing check.
pub fn networkDhcpLease() u32 {
    _ = netdev.first() orelse return 0;
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    const qemu = ip(10, 0, 2, 15);
    stack.lease_min_retry_ms = 100;
    defer stack.lease_min_retry_ms = 60_000;
    defer stack.dhcp_deaf = false;
    if (!stack.configure(3000)) return 1;
    const l = stack.card_dhcp.lease orelse return 2;
    if (l.address != qemu or l.server != ip(10, 0, 2, 2)) return 3;
    if (l.end_ms - l.start_ms != @as(u64, stack.card_dhcp.lease_seconds) * 1000) return 4;
    if (stack.maintainLease(300) != .nothing) return 5; // bound: nothing due

    // T1: the server gives it again, for its whole time.
    const shortened_at = clock.nanos();
    stack.leaseShorten(100, 400, 2000);
    // Not yet: unless T1 has come meanwhile, by the clock (a CPU the host
    // held up for 100 ms between the two calls); then this was the renewal.
    const asked_at = clock.nanos();
    const at_once = stack.maintainLease(300);
    if (at_once == .nothing) {
        if (leaseEvent(3000) != .renewed) return 11;
    } else {
        if (asked_at - shortened_at < 100 * std.time.ns_per_ms) return 10;
        if (at_once != .renewed) return 11;
    }
    if (stack.card.address != qemu) return 12;
    const renewed = stack.card_dhcp.lease orelse return 13;
    if (renewed.end_ms - renewed.start_ms < 1000 * 1000) return 14; // QEMU's day, not 2 s

    // The server in the lease is gone (an address nobody has): renewing
    // gets no answer and the address stays; at T2 everyone is asked,
    // and QEMU's server answers.
    stack.leaseShorten(100, 1500, 30_000);
    stack.card_dhcp.lease.?.server = ip(10, 0, 2, 99);
    if (leaseEvent(3000) != .no_answer) return 20;
    if (stack.card.address != qemu or stack.card_dhcp.lease == null) return 21;
    if (!stack.ping(ip(10, 0, 2, 2), 0x4d59, 11, 2000)) return 22; // and it works meanwhile
    // (Asked again before T2, perhaps, with no answer: ARP takes a second
    // to give up on the server.)
    const rebound = while (true) {
        const e = leaseEvent(5000);
        if (e != .no_answer) break e;
        if (stack.card.address != qemu) return 21;
    };
    if (rebound != .renewed) return 23;
    if (stack.card_dhcp.lease.?.server != ip(10, 0, 2, 2)) return 24;

    // No server answers: asked at T1 and T2 and again, the address
    // kept, until the lease runs out; then it is given up and asked for
    // from scratch, which gets nothing either.
    stack.dhcp_deaf = true;
    stack.leaseShorten(100, 600, 1500);
    var unanswered: usize = 0;
    const event = while (true) {
        const e = leaseEvent(5000);
        if (e != .no_answer) break e;
        unanswered += 1;
        if (stack.card.address != qemu) return 30; // kept while it asks
    };
    if (event != .expired) return 31;
    if (unanswered < 2) return 32; // renewing and rebinding
    if (stack.card.address != 0 or stack.card_dhcp.lease != null) return 33;
    if (stack.maintainLease(300) != .nothing) return 34; // no lease: nothing to keep
    if (stack.leaseNextMs() != null) return 35;

    // A server again.
    stack.dhcp_deaf = false;
    if (!stack.configure(3000) or stack.card.address != qemu or stack.card_dhcp.lease == null) return 40;

    // Given back: no address, no lease; nothing to give back the second time.
    if (!stack.release()) return 50;
    if (stack.card.address != 0 or stack.card_dhcp.lease != null) return 51;
    if (stack.release()) return 52;
    if (!stack.configure(3000) or stack.card.address != qemu) return 53;

    // Kept (`stack.keepAddress`, the boot thread's steps): with no lease
    // and nobody answering, DHCP is asked again, after a wait that
    // doubles (50 and 100 ms here); the answer is taken when one comes.
    stack.discover_wait_ms = 50;
    defer stack.discover_wait_ms = 4000;
    stack.clearAddress();
    stack.dhcp_deaf = true;
    var keeper: stack.Keeper = .{};
    if (stack.keepAddress(&keeper, 200) != .no_answer or keeper.unanswered != 1) return 60;
    var before = clock.nanos();
    if (stack.keepAddress(&keeper, 200) != .no_answer or keeper.unanswered != 2) return 61;
    if (clock.nanos() - before < (50 + 200 - 20) * std.time.ns_per_ms) return 62; // it waited, then asked
    stack.dhcp_deaf = false;
    before = clock.nanos();
    if (stack.keepAddress(&keeper, 3000) != .address or keeper.unanswered != 0) return 63;
    if (clock.nanos() - before < (100 - 20) * std.time.ns_per_ms) return 64; // twice the wait
    if (stack.card.address != qemu or stack.card_dhcp.lease == null) return 65;
    // With a lease there is nothing to ask: its next step is waited for
    // (not here: it is half the lease away). An address set by hand is
    // left alone, and looked at again after a while.
    const by_hand = ip(10, 0, 2, 99);
    stack.setAddress(by_hand, ip(255, 255, 255, 0), ip(10, 0, 2, 2));
    if (stack.keepAddress(&keeper, 200) != .waited or stack.card.address != by_hand or stack.card_dhcp.lease != null) return 66;
    if (!stack.configure(3000) or stack.card.address != qemu) return 67;
    // With the link down nothing is asked: the keeper waits for the link
    // (here 100 ms), and asks as soon as it comes up.
    const dev = netdev.first() orelse return 68;
    stack.clearAddress();
    stack.link_wait_ms = 100;
    defer stack.link_wait_ms = 60_000;
    stack.linkChanged(dev, false);
    keeper = .{};
    const sent = stack.stats.sent;
    if (stack.keepAddress(&keeper, 200) != .waited or keeper.unanswered != 0) {
        stack.linkChanged(dev, true);
        return 69;
    }
    if (stack.stats.sent != sent) {
        stack.linkChanged(dev, true);
        return 70; // no ask went out
    }
    stack.linkChanged(dev, true);
    if (stack.keepAddress(&keeper, 3000) != .address or stack.card.address != qemu) return 71;
    return 0;
}

/// A port no UDP endpoint has: the discard port, which nothing binds, and
/// below the range ports are chosen from, so never one given to a socket
/// of the test. (A port given and let go a moment before could be the one
/// chosen next for the sender, once in some tens of thousands of runs:
/// what it sent then came to itself.)
const CLOSED_UDP_PORT: u16 = 9;

/// Hand the stack a frame as if the card had received it: a UDP datagram
/// of 8 bytes from the host (10.0.2.2, at `mac`) to `dst`:`port`, in a
/// frame to `eth_dst`.
fn injectUdp(dev: *const netdev.Device, mac: [6]u8, eth_dst: [6]u8, src: u32, dst: u32, port: u16) void {
    const packet = kernel_root.kernel.net.packet;
    var frame: [packet.ETH_HEADER + packet.IP_HEADER + packet.UDP_HEADER + 8]u8 = undefined;
    packet.writeEthernet(&frame, eth_dst, mac, packet.ETHERTYPE_IPV4);
    const len = packet.writeUdp(frame[packet.ETH_HEADER + packet.IP_HEADER ..], src, dst, 40000, port, "knock 42");
    packet.writeIpv4(frame[packet.ETH_HEADER..], src, dst, packet.PROTO_UDP, 0x4242, len);
    kernel_root.kernel.net.stack.receive(dev, &frame);
}

/// UDP to a port nobody has: answered with ICMP "port unreachable", and
/// a connected socket hears of it as `error.Refused`, once. Over
/// loopback (to 127.0.0.1 and to our own address); from the wire, with
/// the host's answer made here (QEMU gives none); then datagrams to us
/// from the wire, made here too: those to everyone, from 0.0.0.0 or in a
/// broadcast frame are not answered, and of twenty to us at once only
/// the limit's burst is. 0, or the first failing check.
pub fn networkUdpRefused() u32 {
    useQemuAddress();
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    var buf: [16]u8 = undefined;
    for ([_]u32{ ip(127, 0, 0, 1), stack.card.address }) |to| {
        if (to == 0) continue;
        const closed = CLOSED_UDP_PORT;
        const u = stack.udpOpen() catch return 2;
        defer stack.udpClose(u);
        stack.udpConnect(u, to, closed) catch return 3;
        stack.udpSendFrom(u, to, closed, "anyone?") catch return 4;
        // Loopback is taken in before the call returns: the answer is there.
        if (!stack.udpPendingError(u, false)) return 5;
        if (stack.udpRecv(u, &buf, false)) |_| return 6 else |e| if (e != error.Refused) return 6;
        if ((stack.udpRecv(u, &buf, false) catch return 7) != null) return 7; // told once
        stack.udpSendFrom(u, to, closed, "anyone?") catch return 8;
        if (stack.udpSendFrom(u, to, closed, "anyone?")) |_| return 9 else |e| if (e != error.Refused) return 9;
        stack.udpSendFrom(u, to, closed, "anyone?") catch return 10;
        // Not connected: not told.
        const v = stack.udpOpen() catch return 11;
        defer stack.udpClose(v);
        stack.udpSendFrom(v, to, closed, "anyone?") catch return 12;
        if (stack.udpPendingError(v, false)) return 13;
    }
    const dev = netdev.first() orelse return 0;
    const host = ip(10, 0, 2, 2);
    if (stack.card.address == 0) return 0;
    if (!stack.ping(host, 0x4d59, 9, 2000)) return 30;
    const mac = stack.macOf(host) orelse return 31;
    {
        // From the wire. QEMU's user networking does not say when nothing
        // has the host's port (its socket there is not connected, so the
        // host does not tell it): the host's answer is made here, as it
        // would come, quoting what was sent.
        const packet = kernel_root.kernel.net.packet;
        const u = stack.udpOpen() catch return 20;
        defer stack.udpClose(u);
        stack.udpConnect(u, host, 1) catch return 21;
        stack.udpSendFrom(u, host, 1, "anyone?") catch return 22;
        var sent: [packet.IP_HEADER + packet.UDP_HEADER + 7]u8 = undefined;
        const ulen = packet.writeUdp(sent[packet.IP_HEADER..], stack.card.address, host, stack.udpNames(u).port, 1, "anyone?");
        packet.writeIpv4(&sent, stack.card.address, host, packet.PROTO_UDP, 1, ulen);
        const original = packet.parseIpv4(&sent) orelse return 23;
        var frame: [packet.ETH_HEADER + packet.IP_HEADER + packet.ICMP_HEADER + sent.len]u8 = undefined;
        packet.writeEthernet(&frame, dev.mac, mac, packet.ETHERTYPE_IPV4);
        const at = packet.ETH_HEADER + packet.IP_HEADER;
        const len = packet.writeIcmpUnreachable(frame[at..], packet.ICMP_PORT_UNREACHABLE, original);
        packet.writeIpv4(frame[packet.ETH_HEADER..], host, stack.card.address, packet.PROTO_ICMP, 2, len);
        // For another port of ours first: nobody is told.
        std.mem.writeInt(u16, frame[at + packet.ICMP_HEADER + packet.IP_HEADER ..][0..2], stack.udpNames(u).port +% 1, .big);
        std.mem.writeInt(u16, frame[at + 2 ..][0..2], 0, .big);
        std.mem.writeInt(u16, frame[at + 2 ..][0..2], packet.checksum(frame[at .. at + len], 0), .big);
        stack.receive(dev, frame[0 .. at + len]);
        if (stack.udpPendingError(u, false)) return 24;
        std.mem.writeInt(u16, frame[at + packet.ICMP_HEADER + packet.IP_HEADER ..][0..2], stack.udpNames(u).port, .big);
        std.mem.writeInt(u16, frame[at + 2 ..][0..2], 0, .big);
        std.mem.writeInt(u16, frame[at + 2 ..][0..2], packet.checksum(frame[at .. at + len], 0), .big);
        stack.receive(dev, frame[0 .. at + len]);
        if (stack.udpSendFrom(u, host, 1, "anyone?")) |_| return 25 else |e| if (e != error.Refused) return 25;
    }
    const closed = CLOSED_UDP_PORT;
    const before = stack.stats.unreachable_sent;
    const everyone: [6]u8 = @splat(0xFF);
    injectUdp(dev, mac, everyone, host, ip(255, 255, 255, 255), closed);
    injectUdp(dev, mac, dev.mac, host, stack.card.address | ~stack.card.netmask, closed);
    injectUdp(dev, mac, everyone, host, stack.card.address, closed); // to us, in a frame to everyone
    injectUdp(dev, mac, dev.mac, 0, stack.card.address, closed);
    injectUdp(dev, mac, dev.mac, host, ip(224, 0, 0, 251), closed);
    if (stack.stats.unreachable_sent != before) return 33;
    for (0..20) |_| injectUdp(dev, mac, dev.mac, host, stack.card.address, closed);
    const answered = stack.stats.unreachable_sent - before;
    // At most the burst, and one more if a second went by meanwhile (a
    // datagram to a closed port earlier in the boot may have used some).
    if (answered == 0 or answered > 7) return 34;
    return 0;
}

var injected_id: u16 = 0x6000;

fn udpPattern(i: usize, seed: usize) u8 {
    return @truncate(i *% 13 +% seed +% (i >> 10));
}

/// Wait up to five seconds for a datagram for `u` and read it into `buf`.
fn udpAwaitDatagram(u: *kernel_root.kernel.net.stack.Udp, buf: []u8) ?kernel_root.kernel.net.stack.Datagram {
    const stack = kernel_root.kernel.net.stack;
    const until = clock.nanos() + 5 * std.time.ns_per_s;
    while (clock.nanos() < until) {
        if (stack.udpRecv(u, buf, false) catch return null) |d| return d;
        timer.sleepTicks(1);
    }
    return null;
}

/// UDP datagrams longer than a frame: over loopback whole (20000 bytes
/// and the longest, 65507; one more is too long); to the host's UDP echo
/// and back, in fragments both ways (QEMU's user networking puts the
/// guest's together and cuts the answer up again); and fragments made
/// here and handed to the stack as if they had come: out of order they
/// make the datagram, overlapping they make nothing. Nothing is left
/// held. 0, or the first failing check.
pub fn networkUdpLarge() u32 {
    useQemuAddress();
    const stack = kernel_root.kernel.net.stack;
    const packet = kernel_root.kernel.net.packet;
    const ip = packet.ip;
    const buf = heap.allocator.alloc(u8, stack.UDP_MAX + 1) catch return 1;
    defer heap.allocator.free(buf);
    const rx = stack.udpOpen() catch return 2;
    defer stack.udpClose(rx);
    stack.udpBindSocket(rx, 0, 0) catch return 3;
    const port = stack.udpNames(rx).port;
    const tx = stack.udpOpen() catch return 4;
    defer stack.udpClose(tx);
    if (stack.udpSendFrom(tx, ip(127, 0, 0, 1), port, buf[0 .. stack.UDP_MAX + 1])) |_| return 5 else |e| if (e != error.TooLong) return 5;
    for ([_]u32{ ip(127, 0, 0, 1), stack.card.address }) |to| {
        if (to == 0) continue;
        for ([_]usize{ 20000, stack.UDP_MAX }) |size| {
            for (buf[0..size], 0..) |*b, i| b.* = udpPattern(i, size);
            stack.udpSendFrom(tx, to, port, buf[0..size]) catch return 6;
            @memset(buf, 0);
            const d = udpAwaitDatagram(rx, buf) orelse return 7;
            if (d.full_len != size or d.len != size or d.port != stack.udpNames(tx).port) return 8;
            for (buf[0..size], 0..) |b, i| if (b != udpPattern(i, size)) return 9;
        }
    }

    const dev = netdev.first() orelse return 0;
    if (stack.card.address == 0) return 0;
    const host = ip(10, 0, 2, 2);
    var text: [16]u8 = undefined;
    if (tcpEchoPort(&text)) |echo_text| {
        const echo = std.fmt.parseInt(u16, echo_text, 10) catch return 20;
        const u = stack.udpOpen() catch return 21;
        defer stack.udpClose(u);
        stack.udpConnect(u, host, echo) catch return 22;
        const before = stack.stats.reassembled;
        for (buf[0..20000], 0..) |*b, i| b.* = udpPattern(i, 7);
        stack.udpSendFrom(u, host, echo, buf[0..20000]) catch return 23;
        @memset(buf, 0);
        const d = udpAwaitDatagram(u, buf) orelse return 24;
        if (d.len != 20000) return 25;
        for (buf[0..20000], 0..) |b, i| if (b != udpPattern(i, 7)) return 26;
        if (stack.stats.reassembled == before) return 27; // it came in fragments
    }

    // Fragments made here: a datagram of 3000 bytes from the host to `port`.
    const mac = stack.macOf(host) orelse blk: {
        if (!stack.ping(host, 0x4d59, 10, 2000)) return 30;
        break :blk stack.macOf(host) orelse return 30;
    };
    const data = buf[0..3000];
    for (data, 0..) |*b, i| b.* = udpPattern(i, 3);
    var header: [packet.UDP_HEADER]u8 = undefined;
    packet.writeUdpHeader(&header, host, stack.card.address, 40000, port, data);
    var frame: [packet.ETH_HEADER + 1500]u8 = undefined;
    const Piece = packet.Fragments.Piece;
    const pieces = [_]Piece{
        .{ .offset = 0, .len = 1480, .more = true },
        .{ .offset = 1480, .len = 1480, .more = true },
        .{ .offset = 2960, .len = 48, .more = false },
    };
    // Backwards: the datagram comes when the first piece does.
    for (0..2) |round| {
        // (A number of its own each time: what an earlier run left waits.)
        injected_id +%= 1;
        const id = injected_id;
        const order = [_]usize{ 2, 1, 0 };
        for (order, 0..) |o, k| {
            if (round == 1 and k == 1) {
                // An overlap before the rest: the datagram is dropped.
                const across: Piece = .{ .offset = 2952, .len = 16, .more = true };
                const len = packet.writeFragment(frame[packet.ETH_HEADER..], host, stack.card.address, packet.PROTO_UDP, id, across, &header, data);
                packet.writeEthernet(&frame, dev.mac, mac, packet.ETHERTYPE_IPV4);
                stack.receive(dev, frame[0 .. packet.ETH_HEADER + len]);
            }
            const len = packet.writeFragment(frame[packet.ETH_HEADER..], host, stack.card.address, packet.PROTO_UDP, id, pieces[o], &header, data);
            packet.writeEthernet(&frame, dev.mac, mac, packet.ETHERTYPE_IPV4);
            stack.receive(dev, frame[0 .. packet.ETH_HEADER + len]);
        }
        const got = stack.udpRecv(rx, buf[3000..6000], false) catch return 31;
        if (round == 0) {
            const d = got orelse return 32;
            if (d.len != 3000 or !std.mem.eql(u8, buf[3000..6000], data)) return 33;
        } else if (got != null) return 34; // the overlap made it be dropped
    }
    return 0;
}

/// The network card sends and receives: an ARP request for QEMU's gateway
/// (10.0.2.2, user networking) brings back its reply. 0 if there is no
/// card (a test kernel without one); else 0, or the first failing check.
pub fn networkArp() u32 {
    const dev = netdev.first() orelse return 0;
    if (!dev.link_up()) return 1;
    arp_reply.store(false, .release);
    const before = netdev.receiver; // the stack's
    netdev.receiver = arpCapture;
    defer netdev.receiver = before;
    var frame: [60]u8 = @splat(0);
    @memset(frame[0..6], 0xFF); // to everyone
    @memcpy(frame[6..12], &dev.mac);
    frame[12] = 0x08;
    frame[13] = 0x06; // ARP
    frame[14] = 0;
    frame[15] = 1; // Ethernet
    frame[16] = 0x08;
    frame[17] = 0x00; // IPv4
    frame[18] = 6;
    frame[19] = 4;
    frame[20] = 0;
    frame[21] = 1; // a request
    @memcpy(frame[22..28], &dev.mac);
    @memcpy(frame[28..32], &[_]u8{ 10, 0, 2, 15 });
    @memcpy(frame[38..42], &[_]u8{ 10, 0, 2, 2 });
    dev.send(&frame) catch return 2;
    const until = clock.nanos() + 2 * std.time.ns_per_s;
    while (!arp_reply.load(.acquire) and clock.nanos() < until) timer.sleepTicks(1);
    if (!arp_reply.load(.acquire)) return 3; // no reply, by interrupt
    if (std.mem.eql(u8, &arp_gateway_mac, &[_]u8{ 0, 0, 0, 0, 0, 0 })) return 4;
    // Again, many times: the transmit buffers are given back and reused.
    for (0..300) |_| {
        // A full transmit queue says `Busy`: the card has not given the
        // buffers back yet. Then a moment, and again.
        var tries: usize = 0;
        while (true) : (tries += 1) {
            dev.send(&frame) catch |e| {
                if (e != error.Busy or tries > 100) return 5;
                timer.sleepTicks(1);
                continue;
            };
            break;
        }
    }
    return 0;
}

var alone_stop: std.atomic.Value(bool) = .init(false);
var alone_turns: [2]std.atomic.Value(u64) = .{ .init(0), .init(0) };
/// Goes up at every turn of the first thread at which its CPU was not
/// left alone by the timer (`aloneSpin`).
var alone_disturbed: std.atomic.Value(u64) = .init(0);
var alone_done: usize = 0;
var alone_waiter: WaitQueue = .{};

/// Spin until told to stop. The first thread (`which` 0) watches the CPU
/// it is kept to, from that CPU, between its interrupts: a tick set for
/// it (`PerCpu.tick_due`), a timer interrupt taken since the last turn,
/// or the thread itself switched away from and back, each counted in
/// `alone_disturbed`. A tick that is set stays so until it comes, 10 ms,
/// and is seen at every turn in between.
fn aloneSpin(which: usize) void {
    const me = thread.current();
    const c = percpu.get(1); // both are kept to it
    var interrupts = @atomicLoad(u64, &c.ticks, .monotonic);
    var slices = @atomicLoad(u64, &me.slices, .monotonic);
    while (!alone_stop.load(.acquire)) {
        if (which == 0) {
            const i = @atomicLoad(u64, &c.ticks, .monotonic);
            const s = @atomicLoad(u64, &me.slices, .monotonic);
            if (@atomicLoad(u64, &c.tick_due, .monotonic) != std.math.maxInt(u64) or i != interrupts or s != slices) {
                _ = alone_disturbed.fetchAdd(1, .release);
                interrupts = i;
                slices = s;
            }
        }
        _ = alone_turns[which].fetchAdd(1, .release);
        std.atomic.spinLoopHint();
    }
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&alone_done, &alone_waiter);
}
fn aloneFirst() void {
    aloneSpin(0);
}
fn aloneSecond() void {
    aloneSpin(1);
}

/// A thread that runs alone on a CPU takes no ticks there (`nohz_full`);
/// a second one kept to that CPU starts them again, and both get turns.
/// Needs a second CPU (0 without one). Returns 0, or the first failing
/// check.
pub fn tickWhenAlone() u32 {
    if (percpu.count() < 2 or kernel_root.kernel.profile.enabled) return 0;
    const target = percpu.get(1);
    alone_stop.store(false, .release);
    alone_done = 0;
    alone_disturbed.store(0, .release);
    for (&alone_turns) |*t| t.store(0, .release);
    const first = thread.create(aloneFirst, null) catch return 1;
    first.affinity = 1 << 1;
    thread.start(first);
    var failed: u32 = 0;
    const until = clock.nanos() + 10 * std.time.ns_per_s;
    // It gets there and runs.
    while (thread.runningOn(1).thread != @as(?*anyopaque, @ptrCast(first))) {
        if (clock.nanos() > until) {
            failed = 6;
            break;
        }
        timer.sleepTicks(1);
    }
    // Alone, CPU 1's tick stops: there are 100 ms in which no tick is set
    // for it and its timer does not interrupt it, as the thread itself
    // sees from there (`aloneSpin`), and it keeps the CPU with nothing
    // waiting in its queue. With the tick running there are no such
    // 100 ms: it comes every 10, and the next is set as it comes.
    //
    // Waited for, not counted in the first 100 ms: CPU 1's timer comes
    // rightly while the thread is alone, and a count of its interrupts
    // says nothing then. A tick set before the thread was alone is still
    // to come; a kernel timer armed on CPU 1 by a thread that ran there
    // before (a sleep, a wait's timeout) fires there, and when it wakes
    // its thread, which goes to an idle CPU's queue, the interrupt finds
    // a thread waiting and sets one more tick; a thread waiting for a CPU
    // the host holds up keeps the tick for as long.
    var quiet = false;
    const quiet_until = clock.nanos() + 10 * std.time.ns_per_s;
    while (failed == 0 and !quiet and clock.nanos() < quiet_until) {
        const disturbed = alone_disturbed.load(.acquire);
        const turns = alone_turns[0].load(.acquire);
        timer.sleepTicks(10);
        const on = thread.runningOn(1);
        // (Turns made: a CPU 1 the host held up all the while saw nothing.)
        quiet = alone_disturbed.load(.acquire) == disturbed and alone_turns[0].load(.acquire) != turns and
            on.thread == @as(?*anyopaque, @ptrCast(first)) and on.queued == 0;
    }
    if (failed == 0 and !quiet) failed = 3; // ticked though alone
    const second = thread.create(aloneSecond, null) catch {
        alone_stop.store(true, .release);
        waitForDone(&alone_done, 1, &alone_waiter);
        return 2;
    };
    second.affinity = 1 << 1;
    thread.start(second);
    // Shared: slices are counted (ten ticks of CPU 1, two slices), and the
    // second gets a turn. Waited for, not timed: a CPU 1 the host holds
    // up takes fewer interrupts in 200 ms.
    const shared_before = @atomicLoad(u64, &target.sched_ticks, .monotonic);
    const shared_until = clock.nanos() + 10 * std.time.ns_per_s;
    while (@atomicLoad(u64, &target.sched_ticks, .monotonic) - shared_before < 10 or alone_turns[1].load(.acquire) == 0) {
        if (clock.nanos() > shared_until) break;
        timer.sleepTicks(1);
    }
    const shared_ticks = @atomicLoad(u64, &target.sched_ticks, .monotonic) - shared_before;
    const second_turns = alone_turns[1].load(.acquire);
    alone_stop.store(true, .release);
    waitForDone(&alone_done, 2, &alone_waiter);
    if (failed != 0) return failed;
    if (shared_ticks < 10) return 4; // no slices counted with two to share the CPU
    if (second_turns == 0) return 5; // the second never ran
    return 0;
}

/// Two threads, each kept to a CPU of its own, that wake each other in
/// turn (`pingPongTurn`), and the CPUs they are on.
const PING_PONG_ROUNDS = 10_000;
var ping_pong_turn = std.atomic.Value(u32).init(0);
var ping_pong_threads: [2]?*thread.Thread = .{ null, null };
var ping_pong_done: usize = 0;
var ping_pong_waiter: WaitQueue = .{};

fn pingPongTurn(me: u32) void {
    _ = cpu.saveAndDisableInterrupts(); // `block` wants them off; restored when the thread exits
    for (0..PING_PONG_ROUNDS) |round| {
        // Nothing else to run there: the CPU polls on this thread's stack
        // until the other's wake-up comes.
        while (ping_pong_turn.load(.acquire) != me) thread.block();
        ping_pong_turn.store(1 - me, .release);
        // (The first has made its last round when the second makes its own.)
        if (me == 0 or round + 1 < PING_PONG_ROUNDS) thread.wake(ping_pong_threads[1 - me].?);
    }
    signalDone(&ping_pong_done, &ping_pong_waiter);
}
fn pingPongFirst() void {
    pingPongTurn(0);
}
fn pingPongSecond() void {
    pingPongTurn(1);
}

/// A CPU that polls for work and finds it is not sent an interrupt for
/// it: two threads on CPUs 1 and 2 wake each other 10 000 times each,
/// and those CPUs are sent about as many interrupts to end a halt as they
/// halted (a virtual CPU held up by the host polls for too long, and
/// halts). One that stopped saying it polled the moment it saw the work,
/// before its waker looked, was sent one for some of the wake-ups without
/// a halt (67 of 4000 under KVM, against none since; in ASP.NET Core's
/// request path, where the waker has more to do between the two, nearly
/// half). Under the emulator (`tests_smp`) every wake-up comes after a
/// halt, so the check catches it only in `tests_kvm`. Needs three CPUs
/// (0 without them). Returns 0, or the first
/// failing check; `interrupts` and `halts` say how many there were.
pub fn wakesWhilePolling(interrupts: *u64, halts: *u64) u32 {
    interrupts.* = 0;
    halts.* = 0;
    if (percpu.count() < 3 or thread.isParked(1) or thread.isParked(2)) return 0;
    const cpus = [2]*percpu.PerCpu{ percpu.get(1), percpu.get(2) };
    ping_pong_turn.store(0, .release);
    ping_pong_done = 0;
    const first = thread.create(pingPongFirst, null) catch return 1;
    first.affinity = 1 << 1;
    const second = thread.create(pingPongSecond, null) catch {
        thread.destroy(first);
        return 2;
    };
    second.affinity = 1 << 2;
    ping_pong_threads = .{ first, second };
    var interrupts_before: u64 = 0;
    var halts_before: u64 = 0;
    for (cpus) |c| {
        interrupts_before += @atomicLoad(u64, &c.wake_interrupts, .monotonic);
        halts_before += @atomicLoad(u64, &c.halts, .monotonic) + @atomicLoad(u64, &c.late_finds, .monotonic);
    }
    thread.start(second);
    thread.start(first);
    waitForDone(&ping_pong_done, 2, &ping_pong_waiter);
    for (cpus) |c| {
        interrupts.* += @atomicLoad(u64, &c.wake_interrupts, .monotonic);
        halts.* += @atomicLoad(u64, &c.halts, .monotonic) + @atomicLoad(u64, &c.late_finds, .monotonic);
    }
    interrupts.* -= interrupts_before;
    halts.* -= halts_before;
    ping_pong_threads = .{ null, null };
    // Counted with the halts: a CPU that stopped polling and found work in
    // its last look, its waker having sent one meanwhile (`late_finds`;
    // as many as the host held the CPU up while it polled, which used to
    // be slack of the check). A little over still: other threads come to
    // these CPUs now and then.
    if (interrupts.* > halts.* + PING_PONG_ROUNDS / 200) return 3;
    return 0;
}

pub fn idleWithPreemptRequest() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const c = percpu.current();
    const before = clock.nanos();
    thread.requestPreemptHere();
    timer.sleepTicks(3); // with interrupts off, as a system call would
    if (percpu.current() != c) return 0; // woken elsewhere: nothing to measure
    // Woken in time: the interrupt that ends the sleep got through (with
    // interrupts shut out the sleep would not end at all, or late).
    if (clock.nanos() - before > 20 * timer.NS_PER_TICK) return 1;
    if (c.preempt_requested) return 2;
    return 0;
}

/// What `preemptWhileHalted`'s thread found when it got CPU 1: 0 all
/// well, 1 the CPU's timer set for idling (stopped, or later than a tick)
/// while it was not running a thread alone, 2 still said to poll, 3 not
/// on CPU 1.
var halted_preempt_state: u32 = 0;
var halted_preempt_done: usize = 0;
var halted_preempt_waiter: WaitQueue = .{};

fn haltedPreemptBody() void {
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    const c = percpu.current();
    const deadline = c.timer_deadline;
    const ticking = @atomicLoad(bool, &c.tickless, .seq_cst) or deadline <= clock.nanos() + timer.NS_PER_TICK;
    halted_preempt_state = if (c.id != 1) 3 else if (!ticking) 1 else if (@atomicLoad(bool, &c.polling, .seq_cst)) 2 else 0;
    signalDone(&halted_preempt_done, &halted_preempt_waiter);
}

/// A CPU halted with nothing to run that is given a thread and, before it
/// has answered, asked to switch for one (`thread.preemptHaltedCpu`: two
/// wakers at once) runs that thread as a running CPU does: its timer at
/// most a tick away (or none, running it alone, `tickless`), not saying
/// it polls. The interrupt that asked used to switch threads inside the
/// halt (`thread.idleOnce`), with the timer still set for idling: on CPU 0
/// up to a second away (timers other CPUs added came that late), on the
/// others stopped. 20 rounds on CPU 1, each once it has halted. Needs two
/// CPUs (0 without them). Returns 0, or the first failing check (10 plus
/// the thread's state for a wrong one).
pub fn preemptWhileHalted() u32 {
    if (percpu.count() < 2 or thread.isParked(1)) return 0;
    const target = percpu.get(1);
    for (0..20) |_| {
        halted_preempt_done = 0;
        halted_preempt_state = 0;
        const t = thread.create(haltedPreemptBody, null) catch return 1;
        t.affinity = 1 << 1;
        // CPU 1 halts once it has polled 50 µs with nothing to run.
        const until = clock.nanos() + 2 * std.time.ns_per_s;
        while (!thread.preemptHaltedCpu(1, t)) {
            if (clock.nanos() > until) {
                thread.destroy(t);
                return 0; // never seen halted (a busy host): nothing to check
            }
            if (@atomicLoad(bool, &target.idle, .monotonic)) std.atomic.spinLoopHint() else thread.yield();
        }
        waitForDone(&halted_preempt_done, 1, &halted_preempt_waiter);
        if (halted_preempt_state != 0) return 10 + halted_preempt_state;
    }
    return 0;
}

/// What `ownTimerBody` found: 0 all well, 1 not on CPU 1, 2 CPU 1's timer
/// not set for a new first timer armed there, 3 the timer not fired by
/// CPU 1's own interrupt set for it, 4 a first timer cancelled left CPU
/// 1's timer set for it (an interrupt for nothing).
var first_timer_state: u32 = 0;
var first_timer_done: usize = 0;
var first_timer_waiter: WaitQueue = .{};

/// Where `ownTimerBody`'s timer fired, and what that CPU's interrupt was
/// set for (`PerCpu.timer_came_for`).
var first_timer_fired: Atomic(bool) = .init(false);
var first_timer_fired_on: usize = 0;
var first_timer_came_for: u64 = 0;

fn firstTimerNothing(_: *timer.Timer) void {
    const c = percpu.current();
    first_timer_fired_on = c.id;
    first_timer_came_for = c.timer_came_for;
    first_timer_fired.store(true, .release);
}

fn ownTimerBody() void {
    defer signalDone(&first_timer_done, &first_timer_waiter);
    thread.setAffinity(thread.current(), 1 << 1);
    thread.moveIfNotAllowed();
    var t: timer.Timer = .{ .callback = firstTimerNothing };
    // Three milliseconds on: sooner than anything else of the kernel's
    // on this CPU, as a rule; looked at again a few times if not.
    var due: u64 = 0;
    for (0..5) |_| {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        const c = percpu.current();
        if (c.id != 1) {
            first_timer_state = 1;
            return;
        }
        first_timer_fired.store(false, .release);
        due = clock.nanos() + 3 * std.time.ns_per_ms;
        timer.addAt(&t, due);
        if (c.timer_deadline <= due) break;
        _ = timer.cancel(&t);
        due = 0;
    }
    if (due == 0) {
        first_timer_state = 2;
        return;
    }
    // Fired by this CPU's interrupt, set for it (how much later it came is
    // the host's), within a second.
    const until = clock.nanos() + std.time.ns_per_s;
    while (!first_timer_fired.load(.acquire) and clock.nanos() < until) std.atomic.spinLoopHint();
    if (!first_timer_fired.load(.acquire)) {
        _ = timer.cancel(&t);
        first_timer_state = 3;
        return;
    }
    if (first_timer_fired_on != 1 or first_timer_came_for > due) {
        first_timer_state = 3;
        return;
    }
    // Armed and cancelled before it is due: the CPU's timer is set anew,
    // not left to come for nothing. (Where another timer of the kernel's
    // came first, the CPU was not set for this one: tried again.)
    for (0..5) |_| {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        const c = percpu.current();
        const at = clock.nanos() + 5 * std.time.ns_per_ms;
        timer.addAt(&t, at);
        const set_for_it = c.timer_deadline == at;
        _ = timer.cancel(&t);
        if (!set_for_it) continue;
        if (c.timer_deadline == at) first_timer_state = 4;
        return;
    }
}

/// A timer is armed on the CPU that arms it, and that CPU's own timer
/// interrupt fires it (Linux's high-resolution timers, per CPU): from
/// CPU 1, a timer 3 ms on sets CPU 1's timer for it at once, and fires
/// in CPU 1's interrupt set for its deadline; one cancelled before its
/// time has CPU 1's timer set anew, so it costs no interrupt. Needs two
/// CPUs (0 without them). Returns 0, or 10 plus what the thread found.
pub fn timerOnItsCpu() u32 {
    if (percpu.count() < 2 or thread.isParked(1)) return 0;
    first_timer_done = 0;
    first_timer_state = 0;
    _ = thread.spawn(ownTimerBody, null) catch return 1;
    waitForDone(&first_timer_done, 1, &first_timer_waiter);
    return if (first_timer_state != 0) 10 + first_timer_state else 0;
}

/// Two threads, on CPUs 1 and 2, take turns at a mutex held across an
/// "I/O" (`HAND_OVER_IO_NS` of waiting for a third thread on CPU 3 to say
/// it is done, as a disk's interrupt would): how long from the release to
/// the next holder running (`hand_over_ns`).
const HAND_OVER_ROUNDS = 400;
const HAND_OVER_IO_NS = 80_000;
var hand_over_mutex: Mutex = .{};
var hand_over_released: std.atomic.Value(u64) = .init(0);
var hand_over_last: std.atomic.Value(u32) = .init(2);
var hand_over_ns: [2 * HAND_OVER_ROUNDS]u64 = undefined;
var hand_over_count: std.atomic.Value(usize) = .init(0);
var hand_over_io_lock: SpinLock = .{};
var hand_over_io_queue: WaitQueue = .{};
var hand_over_io_done: WaitQueue = .{};
var hand_over_io_asked: ?*thread.Thread = null;
var hand_over_io_finished = false;
var hand_over_stop = std.atomic.Value(bool).init(false);
var hand_over_done: usize = 0;
var hand_over_waiter: WaitQueue = .{};

/// Ask the "device" for an I/O and sleep until it is done.
fn handOverIo() void {
    const held = hand_over_io_lock.acquire();
    defer hand_over_io_lock.release(held);
    hand_over_io_asked = thread.current();
    hand_over_io_finished = false;
    _ = hand_over_io_queue.wakeAll();
    while (!hand_over_io_finished) hand_over_io_done.wait(&hand_over_io_lock);
}

/// The "device": waits `HAND_OVER_IO_NS` for each I/O, then wakes its thread.
fn handOverDevice() void {
    while (true) {
        {
            const held = hand_over_io_lock.acquire();
            defer hand_over_io_lock.release(held);
            while (hand_over_io_asked == null and !hand_over_stop.load(.acquire)) hand_over_io_queue.wait(&hand_over_io_lock);
            if (hand_over_io_asked == null) break;
        }
        const until = clock.nanos() + HAND_OVER_IO_NS;
        while (clock.nanos() < until) std.atomic.spinLoopHint();
        const held = hand_over_io_lock.acquire();
        defer hand_over_io_lock.release(held);
        hand_over_io_asked = null;
        hand_over_io_finished = true;
        _ = hand_over_io_done.wakeAll();
    }
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&hand_over_done, &hand_over_waiter);
}

fn handOverTurns(me: u32) void {
    for (0..HAND_OVER_ROUNDS) |_| {
        hand_over_mutex.lock();
        const now = clock.nanos();
        // Handed over by the other thread: the time since it let go.
        if (hand_over_last.load(.acquire) == 1 - me) {
            const i = hand_over_count.fetchAdd(1, .monotonic);
            if (i < hand_over_ns.len) hand_over_ns[i] = now -| hand_over_released.load(.acquire);
        }
        handOverIo();
        hand_over_last.store(me, .release);
        hand_over_released.store(clock.nanos(), .release);
        hand_over_mutex.unlock();
    }
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&hand_over_done, &hand_over_waiter);
}
fn handOverFirst() void {
    handOverTurns(0);
}
fn handOverSecond() void {
    handOverTurns(1);
}

/// True if the CPU says it runs under KVM (CPUID's hypervisor leaf).
fn underKvm() bool {
    if (cpu.cpuid(1, 0).ecx & (1 << 31) == 0) return false;
    const r = cpu.cpuid(0x4000_0000, 0);
    var sig: [12]u8 = undefined;
    std.mem.writeInt(u32, sig[0..4], r.ebx, .little);
    std.mem.writeInt(u32, sig[4..8], r.ecx, .little);
    std.mem.writeInt(u32, sig[8..12], r.edx, .little);
    return std.mem.eql(u8, &sig, "KVMKVMKVM\x00\x00\x00");
}

/// A mutex held across an I/O and handed between two threads on CPUs of
/// their own reaches the next holder in microseconds (the median of the
/// hand-overs into `median_ns`), not at the next tick: the waiter's CPU
/// polls or halts, and its waker either finds it polling or interrupts it.
/// The bound (a quarter of a tick) is checked under KVM, where it
/// measures 5 to 15 µs; the emulator's CPUs take their interrupts too
/// unevenly to time, so there it is only run. Needs four CPUs (0 without them). Returns 0, or the first
/// failing check.
pub fn mutexHandOver(median_ns: *u64) u32 {
    median_ns.* = 0;
    if (percpu.count() < 4) return 0;
    for (1..4) |i| if (thread.isParked(i)) return 0;
    hand_over_count.store(0, .release);
    hand_over_last.store(2, .release);
    hand_over_stop.store(false, .release);
    hand_over_done = 0;
    const device = thread.create(handOverDevice, null) catch return 1;
    device.affinity = 1 << 3;
    const first = thread.create(handOverFirst, null) catch {
        thread.destroy(device);
        return 2;
    };
    first.affinity = 1 << 1;
    const second = thread.create(handOverSecond, null) catch {
        thread.destroy(device);
        thread.destroy(first);
        return 3;
    };
    second.affinity = 1 << 2;
    thread.start(device);
    thread.start(first);
    thread.start(second);
    {
        const held = test_lock.acquire();
        defer test_lock.release(held);
        while (hand_over_done < 2) hand_over_waiter.wait(&test_lock);
    }
    {
        const held = hand_over_io_lock.acquire();
        defer hand_over_io_lock.release(held);
        hand_over_stop.store(true, .release);
        _ = hand_over_io_queue.wakeAll();
    }
    waitForDone(&hand_over_done, 3, &hand_over_waiter);
    const n = @min(hand_over_count.load(.acquire), hand_over_ns.len);
    if (n == 0) return 4; // they never took turns
    const taken = hand_over_ns[0..n];
    // In place: `std.mem.sort` keeps a 4 KiB cache on the stack.
    std.mem.sortUnstable(u64, taken, {}, std.sort.asc(u64));
    median_ns.* = taken[n / 2];
    // Not at the next tick: waiting for it makes the median half a tick
    // (5 ms; the releases fall anywhere in a tick), so the bound is half
    // that. (It was 100 µs, ten times what it measures on a quiet host:
    // each hand-over wakes a virtual CPU that halted, and a loaded host
    // runs that CPU again when it gets to it, which the case does not
    // control.)
    if (underKvm() and median_ns.* > timer.NS_PER_TICK / 4) return 5;
    return 0;
}

/// Let other threads run until `count` returns `n`. False if it never happens.
fn untilCount(comptime count: fn () usize, n: usize) bool {
    // Bounded by time, not by a number of yields: with the other virtual
    // CPUs held up by the host, a program may take many yields to start.
    const until = clock.nanos() + 10 * std.time.ns_per_s;
    while (clock.nanos() < until) {
        if (count() == n) return true;
        thread.yield();
    }
    return count() == n;
}
const SPIN_ROUNDS = 20_000;

/// Add to a shared counter with a read, a pause and a write: an update is
/// lost if another thread gets in between, which only the lock prevents.
fn spinWorker() void {
    for (0..SPIN_ROUNDS) |_| {
        const held = spin_lock.acquire();
        const seen = spin_counter;
        for (0..20) |_| std.atomic.spinLoopHint();
        spin_counter = seen + 1;
        spin_lock.release(held);
    }
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&spin_done, &spin_waiter);
}

/// Check spinlocks: taking one turns interrupts off and releasing restores
/// what was there, also when locks nest; a held lock cannot be taken again;
/// and preemptible threads never lose an update made under one. Must be
/// called with interrupts on. Returns 0, or the number of the first failing check.
pub fn spinlockChecks() u32 {
    if (!interruptsOn()) return 1;
    var a: SpinLock = .{};
    var b: SpinLock = .{ .rank = .timer }; // taken inside `a`, so it ranks after it

    const held_a = a.acquire();
    if (interruptsOn() or !a.isHeld()) return 2;
    const held_b = b.acquire();
    if (interruptsOn()) return 3;
    b.release(held_b);
    if (interruptsOn()) return 4; // still inside `a`: must stay off
    if (b.isHeld() or !a.isHeld()) return 5;
    // A held lock cannot be taken, and asking does not disturb anything.
    if (a.tryAcquire() != null) return 6;
    if (interruptsOn() or !a.isHeld()) return 7;
    a.release(held_a);
    if (!interruptsOn() or a.isHeld()) return 8;

    // Taken with interrupts already off: release leaves them off.
    const flags = cpu.saveAndDisableInterrupts();
    const inner = a.acquire();
    a.release(inner);
    const still_off = !interruptsOn();
    cpu.restoreInterrupts(flags);
    if (!still_off or !interruptsOn()) return 9;

    // tryAcquire on a free lock behaves like acquire.
    const tried = a.tryAcquire() orelse return 10;
    if (interruptsOn()) return 11;
    a.release(tried);
    if (!interruptsOn()) return 12;

    // Two preemptible threads, one counter.
    spin_counter = 0;
    spin_done = 0;
    _ = thread.spawn(spinWorker, null) catch return 13;
    _ = thread.spawn(spinWorker, null) catch return 13;
    waitForDone(&spin_done, 2, &spin_waiter);
    if (spin_counter != 2 * SPIN_ROUNDS) return 14;
    return 0;
}

// State of the wait queue test.
var wq: WaitQueue = .{};
/// The lock of `wq`, `wq_finished` and the conditions waited for on them.
var wq_lock: SpinLock = .{};
var wq_go: [3]bool = @splat(false);
var wq_order: [8]u8 = undefined;
var wq_order_len: usize = 0;
var wq_wakeups: [3]usize = @splat(0);
var wq_next_index: usize = 0;
var wq_finished: WaitQueue = .{};
var wq_threads: [3]?*thread.Thread = @splat(null);

/// Wait on `wq` until this waiter's flag is set, then note the order.
fn wqWaiter() void {
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    const held = wq_lock.acquire();
    defer wq_lock.release(held);
    const index = wq_next_index;
    wq_next_index += 1;
    while (!wq_go[index]) {
        wq.wait(&wq_lock);
        wq_wakeups[index] += 1;
    }
    wq_order[wq_order_len] = @intCast(index);
    wq_order_len += 1;
    _ = wq_finished.wakeAll();
}

/// `wq.wakeOne`, `wakeAll`, `waiting` and `waitTimeout` under the queue's lock.
fn wqWakeOne() ?*thread.Thread {
    const held = wq_lock.acquire();
    defer wq_lock.release(held);
    return wq.wakeOne();
}

fn wqWakeAll() usize {
    const held = wq_lock.acquire();
    defer wq_lock.release(held);
    return wq.wakeAll();
}

fn wqWaiting() usize {
    const held = wq_lock.acquire();
    defer wq_lock.release(held);
    return wq.waiting();
}

fn wqWaitTimeout(ticks: u64) bool {
    const held = wq_lock.acquire();
    defer wq_lock.release(held);
    return wq.waitTimeout(&wq_lock, ticks);
}

/// Sleep until `n` of the waiters have finished.
fn wqUntilFinished(n: usize) void {
    const held = wq_lock.acquire();
    defer wq_lock.release(held);
    while (wq_order_len < n) wq_finished.wait(&wq_lock);
}

/// Wake `wq` from a timer, for the timeout test.
fn wqTimerWake(_: *timer.Timer) void {
    _ = wqWakeOne();
}

/// Check wait queues: several threads wait on one queue and are woken one
/// at a time in arrival order, or all at once; a waiter whose condition is
/// not true yet goes back to sleep; a wake-up with nobody waiting is not
/// remembered; a wait with a timeout ends when it is woken or when time is
/// up, whichever is first. Returns 0, or the number of the first failing check.
pub fn waitQueueChecks() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const before = footprint();
    // Its own timers are what is checked, not `timer.pending()`: that
    // counts every timer of the kernel, and others come and go while this
    // runs (a thread's wait with a timeout ending, NVMe's, a committer's;
    // once in CI, check 24, 2026-12-01). The waits' timeouts are
    // `WakeTimer`s of this thread.
    const me = thread.current();
    if (timer.pendingWakeTimersOf(me) != 0) return 25;
    wq_go = @splat(false);
    wq_wakeups = @splat(0);
    wq_order_len = 0;
    wq_next_index = 0;

    if (wqWakeOne() != null or wqWakeAll() != 0) return 1; // empty: nothing to wake
    for (&wq_threads) |*t| {
        t.* = thread.spawn(wqWaiter, null) catch return 2;
        thread.yield(); // let it reach the queue, so the order is known
    }
    if (!untilCount(wqWaiting, 3)) return 3;
    if (wq_order_len != 0) return 4;

    // A wake-up for a condition that is not true: the waiter looks and
    // sleeps again, at the back of the queue.
    if (wqWakeOne() != wq_threads[0]) return 5; // first in, first woken
    if (!untilCount(wqWaiting, 3)) return 6;
    if (wq_wakeups[0] != 1 or wq_order_len != 0) return 7;
    // The queue is now 1, 2, 0. A plain `thread.wake` is not a wake-up of
    // the queue: the thread stays on it.
    thread.wake(wq_threads[1].?);
    thread.wake(wq_threads[1].?); // twice: must not queue it twice either
    for (0..20) |_| thread.yield();
    if (wqWaiting() != 3 or wq_wakeups[1] != 0) return 8;

    // One at a time, in order.
    wq_go[1] = true;
    if (wqWakeOne() != wq_threads[1]) return 9;
    wqUntilFinished(1);
    if (wqWaiting() != 2) return 10; // the other two were left alone
    if (wq_order[0] != 1) return 11;
    // All at once: both run, in the order they waited (2, then 0).
    wq_go[2] = true;
    wq_go[0] = true;
    if (wqWakeAll() != 2) return 12;
    wqUntilFinished(3);
    if (!std.mem.eql(u8, wq_order[0..3], &.{ 1, 2, 0 })) return 13;
    if (wqWaiting() != 0) return 14;

    // A wake-up with nobody waiting is gone: the next wait really waits.
    // Never shorter than its timeout; and not longer than three ticks more
    // in the best of five: a timer set for the wrong time makes every one
    // longer, a virtual CPU the host holds up one now and then.
    if (wqWakeOne() != null) return 15;
    var shortest_wait: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        const t0 = timer.now();
        if (wqWaitTimeout(3)) return 16; // nobody wakes us: time runs out
        const waited = timer.now() - t0;
        if (waited < 3) return 17;
        if (wqWaiting() != 0 or thread.current().wait_queue != null) return 18;
        shortest_wait = @min(shortest_wait, waited);
        if (shortest_wait <= 6) break;
    }
    if (shortest_wait > 6) return 25;

    // Woken before the timeout: returns true, early, and disarms its timer.
    // By the waker: before its own timeout every time, and within ten
    // ticks in the best of five (a wake-up that left it waiting for
    // something else, a tick or another wake-up, takes longer every time).
    var waker: timer.Timer = .{ .callback = wqTimerWake };
    var shortest_woken: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        timer.add(&waker, 2);
        const t1 = timer.now();
        if (!wqWaitTimeout(500)) return 19;
        const took = timer.now() - t1;
        if (took >= 500) return 20; // by the waker, not at the timeout
        if (waker.armed or timer.pendingWakeTimersOf(me) != 0) return 21;
        shortest_woken = @min(shortest_woken, took);
        if (shortest_woken <= 10) break;
    }
    if (shortest_woken > 10) return 26;

    // Woken and out of time on the same tick: the wake-up counts. (The
    // waker was armed first, so it fires first and takes this thread off
    // the queue; then the timeout fires, before the thread has run.)
    timer.add(&waker, 3);
    if (!wqWaitTimeout(3)) return 23;
    if (waker.armed or timer.pendingWakeTimersOf(me) != 0 or wqWaiting() != 0) return 24;

    quiesce();
    return if (footprint().eql(before)) 0 else 22;
}

/// What a sleep on a timer of the case's own (`sleepSeen`) saw: how long
/// it took, when its timer was due, what the timer interrupt that fired
/// it was set for (`PerCpu.timer_came_for`), on which CPU, how many ticks
/// of the sleeper's CPU came after the interrupt that fired it until the
/// sleeper ran again (if it ran on the CPU it slept on; else null), and
/// whether the thread its CPU ran when it was woken had had a tick yet.
pub const SleepSeen = struct {
    took_ns: u64,
    due_ns: u64,
    came_for_ns: u64,
    fired_on: usize,
    /// Counted in the CPU's ticks (`PerCpu.sched_ticks`), where the
    /// scheduler counts slices and switches; not in its timer interrupts,
    /// some of which come for another timer only (seen under TCG on a
    /// loaded host, on one CPU, between a wake and the tick).
    ticks_to_run: ?u64,
    /// The CPU's thread at the wake had had no tick since it got the CPU
    /// (`thread.ranWindow`): a third thread had had the CPU during the sleep,
    /// or a host held the CPU up and its first tick came in the interrupt
    /// of the wake. The woken thread then waits for that thread's first
    /// tick and runs at the next (`thread.preemptForWoken`): two ticks.
    cpu_fresh: bool,

    /// The interrupt that ended it was set for its deadline, not later:
    /// a sleep is "not a tick more" by what the kernel did. How much later
    /// than that the interrupt came, and the sleeper ran, is the host's
    /// (a virtual CPU held up for 15 ms made 3-tick sleeps of 4.5 ticks).
    pub fn onTime(self: SleepSeen) bool {
        return self.came_for_ns <= self.due_ns;
    }
};

const OwnSleep = struct {
    timer: timer.Timer = .{ .callback = fire },
    sleeper: *thread.Thread,
    /// The CPU it slept on, whose interrupts are counted from the firing.
    on: *percpu.PerCpu,
    fired: Atomic(bool) = .init(false),
    finished: Atomic(bool) = .init(false),
    came_for: u64 = 0,
    fired_on: usize = 0,
    ticks_at_fire: u64 = 0,
    cpu_fresh: bool = false,

    /// In the timer interrupt, as `timer.WakeTimer`'s: what the interrupt
    /// was set for, then the wake, then nothing of the sleeper's touched.
    fn fire(t: *timer.Timer) void {
        const self: *OwnSleep = @fieldParentPtr("timer", t);
        const c = percpu.current();
        self.came_for = c.timer_came_for;
        self.fired_on = c.id;
        // (This interrupt is counted already, if it is the tick: the count
        // is made before the timers run.)
        self.ticks_at_fire = @atomicLoad(u64, &self.on.sched_ticks, .monotonic);
        // (Read before the wake looks at it, and before this interrupt's
        // tick, if it is one, clears it: `timer.tick` runs the timers first.)
        // Whether the CPU's thread has run the preempt window yet
        // (`thread.preemptible`): a woken thread takes the CPU from it
        // then, and waits the window's end otherwise.
        self.cpu_fresh = !thread.ranWindow(self.on);
        self.fired.store(true, .release);
        thread.wake(self.sleeper);
        self.finished.store(true, .release);
    }
};

/// What `timerAgainstClock` saw of this CPU's timer, by the clock: the
/// shortest time from setting it to finding its interrupt pending (read
/// after it was found: never less than when it came), and the least time
/// at which it was last found not pending (before it came: a host that
/// holds the CPU up after the interrupt came does not make that longer).
pub const TimerRate = struct {
    samples: u32 = 0,
    shortest_ns: u64 = std.math.maxInt(u64),
    best_ns: u64 = std.math.maxInt(u64),
};

/// How long `timerAgainstClock` sets the timer for, and how far off the
/// clock it may come: a tenth, and a millisecond more for being late.
pub const TIMER_ASK_NS: u64 = 50 * std.time.ns_per_ms;
const TIMER_OFF_TENTHS = 1;

/// The timer against the clock, independent of what the kernel says it
/// set its timer for (`PerCpu.timer_deadline`, which `SleepSeen` reads):
/// this CPU's timer set for `TIMER_ASK_NS` the kernel's way
/// (`apic.timerOneShot`: TSC deadline or count mode, with the rate
/// measured at boot), with interrupts off, and its interrupt watched for
/// in the APIC's request register while the clock is read. A rate measured
/// wrong, or a timer set in the wrong unit, makes it come early or late
/// by that much every time; a host that holds the CPU up makes it seen
/// late now and then, never early. So no sample may come early by more
/// than a tenth, and the best may not come late by more than a tenth and
/// a millisecond: a rate a fifth off fails, a slow host does not. At least
/// three samples, and up to ten while none has come within that.
/// Each sample's interrupt is taken when interrupts are on again, as a
/// tick. Returns 0, 1 if no sample could be taken, 2 if one came early, 3
/// if even the best came late.
pub fn timerAgainstClock(rate: *TimerRate) u32 {
    rate.* = .{};
    const late_most = TIMER_ASK_NS + TIMER_ASK_NS * TIMER_OFF_TENTHS / 10 + std.time.ns_per_ms;
    for (0..10) |_| {
        if (rate.samples >= 3 and rate.best_ns <= late_most) break;
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        const c = percpu.current();
        const t0 = clock.nanos();
        // Said as `timer.arm` says it, so that a timer added on another
        // CPU meanwhile interrupts this one if it is due sooner.
        @atomicStore(u64, &c.timer_deadline, t0 + TIMER_ASK_NS, .seq_cst);
        apic.timerOneShot(TIMER_ASK_NS);
        const t1 = clock.nanos();
        // One pending already: the timer as it was set before came just
        // before it was set again. Not a sample; it is taken as a tick.
        if (apic.timerPending()) continue;
        var clear_at = t1;
        var seen_at: ?u64 = null;
        while (true) {
            const now = clock.nanos();
            if (apic.timerPending()) {
                seen_at = clock.nanos();
                break;
            }
            clear_at = now;
            if (now - t0 > 3 * TIMER_ASK_NS) break;
            std.atomic.spinLoopHint();
        }
        rate.samples += 1;
        rate.best_ns = @min(rate.best_ns, clear_at - t1);
        if (seen_at) |at| {
            rate.shortest_ns = @min(rate.shortest_ns, at - t0);
        } else timer.arm(.running); // never came: the CPU's timer set again
    }
    if (rate.samples == 0) return 1;
    if (rate.shortest_ns < TIMER_ASK_NS - TIMER_ASK_NS * TIMER_OFF_TENTHS / 10) return 2;
    if (rate.best_ns > late_most) return 3;
    return 0;
}

/// `timer.sleepTicks(n)`, on a timer of the caller's own, which says what
/// the interrupt that fired it was set for (`SleepSeen`).
pub fn sleepSeen(n: u64) SleepSeen {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const on = percpu.current();
    var s: OwnSleep = .{ .sleeper = thread.current(), .on = on };
    const began = clock.nanos();
    timer.add(&s.timer, n + 1); // as `sleepTicks`: never shorter than asked
    while (!s.fired.load(.acquire)) thread.block();
    const took = clock.nanos() - began;
    const here = percpu.current();
    const ticks_now = @atomicLoad(u64, &here.sched_ticks, .monotonic);
    while (!s.finished.load(.acquire)) {
        ipi.poll();
        std.atomic.spinLoopHint();
    }
    return .{
        .took_ns = took,
        .due_ns = s.timer.deadline,
        .came_for_ns = s.came_for,
        .fired_on = s.fired_on,
        .ticks_to_run = if (here == on) ticks_now -% s.ticks_at_fire else null,
        .cpu_fresh = s.cpu_fresh,
    };
}

/// Yield until `t` waits (blocked), for at most ten seconds: a thread on
/// another CPU gets there when it gets there, which a loaded host can make
/// take ticks. False if it never did.
fn untilBlocked(t: *const thread.Thread) bool {
    const until = clock.nanos() + 10 * std.time.ns_per_s;
    while (@as(*const volatile thread.State, &t.state).* != .blocked) {
        if (clock.nanos() > until) return false;
        thread.yield();
    }
    return true;
}

// State of the timer test.
var tm_order: [8]u8 = undefined;
var tm_ticks: [8]u64 = undefined;
/// The tick each was armed for (`Timer.deadline`, in ticks).
var tm_due: [8]u64 = undefined;
var tm_len: usize = 0;

/// Timer callback: note which timer fired, and when.
fn tmFired(t: *timer.Timer) void {
    if (tm_len < tm_order.len) {
        tm_order[tm_len] = @intCast(t.context);
        tm_ticks[tm_len] = timer.now();
        tm_due[tm_len] = t.deadline / timer.NS_PER_TICK;
    }
    tm_len += 1;
}

var sleep_order: [2]u8 = undefined;
var sleep_len: usize = 0;
var sleep_done: WaitQueue = .{};
/// Timers a sleeper still had pending when its sleep had ended.
var sleep_left: usize = 0;

fn sleeper(ticks: u64, tag: u8) void {
    timer.sleepTicks(ticks);
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    const left = timer.pendingWakeTimersOf(thread.current());
    const held = test_lock.acquire();
    defer test_lock.release(held);
    sleep_left += left;
    sleep_order[sleep_len] = tag;
    sleep_len += 1;
    _ = sleep_done.wakeAll();
}

fn sleeperLong() void {
    sleeper(8, 'L');
}

fn sleeperShort() void {
    sleeper(2, 'S');
}

/// Check kernel timers: they fire at their tick, earliest first and in
/// arming order among equals; a cancelled timer never fires; a sleep lasts
/// at least as long as asked, by the tick counter and by the HPET, while
/// the CPU idles; and sleeping threads wake in deadline order. Returns 0,
/// or the number of the first failing check.
pub fn timerChecks() u32 {
    const before = footprint();
    // Its own timers, not `timer.pending()`: that counts the whole
    // kernel's, and a committer's, NVMe's or TCP's come and go meanwhile.
    const pending_before = timer.pendingOf(tmFired, null);
    var timers: [5]timer.Timer = undefined;
    for (&timers, 0..) |*t, i| t.* = .{ .callback = tmFired, .context = i };
    const delays = [5]u64{ 6, 2, 4, 2, 3 };
    tm_len = 0;

    const flags = cpu.saveAndDisableInterrupts();
    // All five armed within one tick, so that each is due at `start`
    // plus its delay: the tick is the clock's and goes on with
    // interrupts off, so the arming is done again where a tick's edge
    // fell inside it.
    var start = timer.now();
    while (true) {
        for (&timers, delays) |*t, d| timer.add(t, d);
        if (timer.now() == start) break;
        for (&timers) |*t| _ = timer.cancel(t);
        start = timer.now();
    }
    if (timer.pendingOf(tmFired, null) != pending_before + 5) return 1;
    // Timer 4 is cancelled before it is due.
    if (!timer.cancel(&timers[4]) or timer.cancel(&timers[4])) return 2;
    cpu.restoreInterrupts(flags);

    timer.sleepTicks(10); // nothing else is ready: the CPU idles meanwhile
    if (tm_len != 4) return 3; // the cancelled one never fired
    if (!std.mem.eql(u8, tm_order[0..4], &.{ 1, 3, 2, 0 })) return 4; // 2, 2 (arming order), 4, 6
    // Each for its own tick, and never before it. Not "on" it by the
    // clock: the ticks are the clock's (`timer.now`), and an interrupt
    // that comes late (a guest the host held up for more than a tick)
    // finds a later one.
    for (tm_order[0..4], tm_due[0..4], tm_ticks[0..4]) |index, due, tick| {
        if (due != start + delays[index] or tick < due) return 5;
    }
    if (timer.cancel(&timers[0])) return 6; // it has fired: nothing to cancel
    if (timer.pendingOf(tmFired, null) != pending_before) return 7;

    // A sleep is never shorter than asked, and the interrupt that ends it
    // is set for its deadline. (Not "at most 8 ticks, 200 ms" by the
    // clock: how late an interrupt comes is the host's.)
    const seen = sleepSeen(5);
    if (seen.took_ns / timer.NS_PER_TICK < 5 or !seen.onTime()) return 8;
    if (timer.msToTicks(0) != 0 or timer.msToTicks(1) != 1 or timer.msToTicks(10) != 1 or timer.msToTicks(11) != 2 or timer.msToTicks(1000) != timer.HZ) return 10;

    // Two sleepers: the one with the earlier deadline wakes first, though
    // it went to sleep second.
    sleep_len = 0;
    sleep_left = 0;
    {
        const irq = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(irq);
        _ = thread.spawn(sleeperLong, null) catch return 11;
        _ = thread.spawn(sleeperShort, null) catch return 11;
    }
    waitForDone(&sleep_len, 2, &sleep_done);
    if (!std.mem.eql(u8, &sleep_order, "SL")) return 12;
    if (sleep_left != 0) return 13; // a sleep left its timer behind

    // `set`: a timer that is not armed is armed; one that is armed is
    // moved, later and earlier, and is in the queue once and fires once,
    // on the tick it was last set for.
    tm_len = 0;
    const irq = cpu.saveAndDisableInterrupts();
    // Within one tick, as the arming above.
    var from = timer.now();
    while (true) {
        timer.set(&timers[0], 2);
        timer.set(&timers[0], 8);
        timer.set(&timers[0], 4);
        if (timer.now() == from) break;
        from = timer.now();
    }
    const once = timer.pendingOf(tmFired, null) == pending_before + 1;
    cpu.restoreInterrupts(irq);
    if (!once) return 15;
    timer.sleepTicks(10);
    if (tm_len != 1 or tm_order[0] != 0 or tm_due[0] != from + 4 or tm_ticks[0] < from + 4) return 16;
    if (timer.pendingOf(tmFired, null) != pending_before) return 17;
    quiesce();
    return if (footprint().eql(before)) 0 else 14;
}

// State of the mutex test.
var mx: Mutex = .{};
var mx_inside: usize = 0;
var mx_overlaps: usize = 0;
var mx_counter: u64 = 0;
var mx_done: usize = 0;
var mx_finished: WaitQueue = .{};
var mx_order: [3]usize = undefined;
var mx_order_len: usize = 0;
const MX_THREADS = 4;
const MX_ROUNDS = 40;

/// Take the mutex again and again, and do things inside that let other
/// threads run: spin (the timer preempts), yield, and sleep.
fn mxWorker() void {
    const me = thread.id();
    for (0..MX_ROUNDS) |round| {
        mx.lock();
        mx_inside += 1;
        if (mx_inside != 1 or !mx.heldByMe()) mx_overlaps += 1;
        const seen = mx_counter;
        switch ((round + me) % 4) {
            0 => thread.yield(),
            1 => timer.sleepTicks(1), // blocks while holding the mutex
            else => for (0..2000) |_| std.atomic.spinLoopHint(),
        }
        mx_counter = seen + 1;
        if (mx_inside != 1) mx_overlaps += 1;
        mx_inside -= 1;
        mx.unlock();
    }
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&mx_done, &mx_finished);
}

fn mxWaiting() usize {
    return mx.waiterCount();
}

/// Wait for the mutex once and note the order it was obtained in.
fn mxQueuer() void {
    mx.lock();
    mx_order[mx_order_len] = thread.id();
    mx_order_len += 1;
    mx.unlock();
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&mx_done, &mx_finished);
}

/// Check the mutex: only one thread is inside at a time, even though the
/// holder is preempted, yields and sleeps while it holds it; nothing is
/// lost; `unlock` wakes the thread that has waited longest, and waiters
/// have it in the order they waited when nobody comes first; a waiter is
/// not starved by a thread that takes it again and again
/// (`mutexNotStarved`); `tryLock` never waits. Must be called
/// with interrupts on. Returns 0, or the number of the first failing check.
pub fn mutexChecks() u32 {
    const before = footprint();
    if (!mx.tryLock()) return 1;
    if (!mx.heldByMe() or mx.tryLock()) return 2; // held: no second taker, not even its owner
    mx.unlock();
    if (mx.owner != null) return 3;

    // Exclusion under preemption, yielding and sleeping.
    mx_inside = 0;
    mx_overlaps = 0;
    mx_counter = 0;
    mx_done = 0;
    {
        const irq = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(irq);
        for (0..MX_THREADS) |_| _ = thread.spawn(mxWorker, null) catch return 4;
    }
    waitForDone(&mx_done, MX_THREADS, &mx_finished);
    if (mx_overlaps != 0) return 5;
    if (mx_counter != MX_THREADS * MX_ROUNDS) return 6;
    if (mx.owner != null or mx.waiterCount() != 0) return 7;

    // Hand-off: three threads queue up behind the holder, in a known order.
    mx.lock();
    mx_order_len = 0;
    mx_done = 0;
    var queued: [3]usize = undefined;
    const irq = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(irq);
    for (&queued, 0..) |*id, i| {
        const t = thread.spawn(mxQueuer, null) catch return 8;
        id.* = t.id;
        if (!untilCount(mxWaiting, i + 1)) return 9;
    }
    if (!mx.heldByMe()) return 10;
    mx.unlock();
    // Left free and the first waiter woken: free, or the first waiter's
    // (on another CPU it can be in, or all three through, by now). With
    // nobody else to take it first, they have it in the order they waited.
    if (@atomicLoad(?*thread.Thread, &mx.owner, .acquire)) |o| {
        if (o.id != queued[0] and @atomicLoad(usize, &mx_order_len, .acquire) == 0) return 11;
    }
    waitForDone(&mx_done, 3, &mx_finished);
    if (!std.mem.eql(usize, &mx_order, &queued)) return 13; // longest wait first
    if (mx.owner != null) return 14;
    quiesce();
    if (!footprint().eql(before)) return 15;
    const starved = mutexNotStarved();
    if (starved != 0) return starved;
    return mutexSpinRules();
}

var mx_late: ?*thread.Thread = null;
var mx_late_got: ?*thread.Thread = null;
var mx_starve_done: usize = 0;
var mx_starve_result = std.atomic.Value(u32).init(0);

/// The waiter: take the mutex once, noting who held it when it got in
/// (itself, if it was handed over).
fn mxLate() void {
    mx.lock();
    mx_late_got = @atomicLoad(?*thread.Thread, &mx.owner, .acquire);
    mx.unlock();
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&mx_starve_done, &mx_finished);
}

/// Yield until `waitingFor` holds, for a while at most.
fn mxYieldUntil(comptime waitingFor: fn () bool) bool {
    for (0..100_000) |_| {
        if (waitingFor()) return true;
        thread.yield();
    }
    return waitingFor();
}

fn mxOneWaiter() bool {
    return mx.waiterCount() == 1;
}

fn mxHandoffAsked() bool {
    const held = mx.guard.acquire();
    defer mx.guard.release(held);
    return mx.handoff;
}

/// The driver, on the same CPU as the waiter, so that they take turns in
/// a known order: it takes the mutex back as soon as it let go of it,
/// before the woken waiter runs (taken, not handed over), until the
/// waiter has waited the hand-over limit; then the next unlock hands it
/// over. Interrupts are off but where it yields.
fn mxDriver() void {
    mx_starve_result.store(mxDrive(), .release);
    if (mx.heldByMe()) mx.unlock(); // after a failed check: the waiter still gets in
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&mx_starve_done, &mx_finished);
}

fn mxDrive() u32 {
    const irq = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(irq);
    mx.lock();
    thread.start(mx_late.?);
    if (!mxYieldUntil(mxOneWaiter)) return 21; // the waiter sleeps on the queue
    // Let go and take it back before the woken waiter runs: it is free,
    // so the running thread takes it.
    mx.unlock();
    mx.lock();
    if (mx.owner != thread.current()) return 22;
    // Hold it past the hand-over limit; the waiter wakes, finds it taken
    // again, and asks for it.
    const until = clock.rdtsc() + 2 * kernel_root.kernel.sync.mutex.HANDOFF_CYCLES;
    while (clock.rdtsc() < until) std.atomic.spinLoopHint();
    if (!mxYieldUntil(mxHandoffAsked)) return 23;
    if (mx.waiterCount() != 1) return 24; // at the head of the queue again
    mx.unlock();
    // Handed over: the waiter owns it before it runs, and nobody else can take it.
    if (mx.owner != mx_late.? or mx.tryLock()) return 25;
    return 0;
}

/// A waiter is not starved by a thread that takes the mutex again each
/// time it let go of it: once it has waited `mutex.HANDOFF_CYCLES` (about 1 ms), the
/// mutex is handed to it. Needs a second CPU, to run the two threads on
/// alone (0 without it). Returns 0, or 20 and more.
fn mutexNotStarved() u32 {
    if (percpu.count() < 2 or thread.isParked(1)) return 0;
    const before = footprint();
    mx_starve_done = 0;
    mx_late_got = null;
    mx_starve_result.store(99, .release);
    const late = thread.create(mxLate, null) catch return 20;
    late.affinity = 1 << 1;
    mx_late = late;
    const driver = thread.create(mxDriver, null) catch {
        thread.destroy(late);
        return 20;
    };
    driver.affinity = 1 << 1;
    thread.start(driver);
    waitForDone(&mx_starve_done, 2, &mx_finished); // the driver starts the waiter first thing
    const result = mx_starve_result.load(.acquire);
    if (result != 0) return result;
    if (mx_late_got != late) return 26;
    if (mx.owner != null) return 27;
    quiesce();
    return if (footprint().eql(before)) 0 else 28;
}

// State of the spinning checks.
var ms_done: usize = 0;
var ms_stop = std.atomic.Value(bool).init(false);

/// Take the mutex once.
fn msTaker() void {
    mx.lock();
    mx.unlock();
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&ms_done, &mx_finished);
}

/// Take the mutex once, with interrupts off.
fn msTakerIrqOff() void {
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    mx.lock();
    mx.unlock();
    signalDone(&ms_done, &mx_finished);
}

/// Keep a CPU busy until told to stop.
fn msHog() void {
    while (!ms_stop.load(.acquire)) std.atomic.spinLoopHint();
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&ms_done, &mx_finished);
}

fn msSpinning() bool {
    return @atomicLoad(bool, &mx.spinner, .acquire);
}

/// Busy-wait (the caller owns the mutex and must stay on its CPU, so it
/// does not yield) until `cond`, for a second at most.
fn msUntil(comptime cond: fn () bool) bool {
    const until = clock.nanos() + std.time.ns_per_s;
    while (clock.nanos() < until) {
        if (cond()) return true;
        std.atomic.spinLoopHint();
    }
    return cond();
}

fn msOneSleeper() bool {
    return mx.waiterCount() == 1;
}

fn msOneSleeperNoSpinner() bool {
    return mx.waiterCount() == 1 and !msSpinning();
}

/// Start `entry` on CPU `n`.
fn msStart(entry: *const fn () void, n: usize) bool {
    const t = thread.create(entry, null) catch return false;
    t.affinity = @as(u64, 1) << @intCast(n);
    thread.start(t);
    return true;
}

/// Two CPUs other than this one that take threads, or null.
fn msOthers() ?[2]usize {
    var others: [2]usize = undefined;
    var found: usize = 0;
    for (0..percpu.count()) |n| {
        if (n == percpu.current().id or thread.isParked(n)) continue;
        others[found] = n;
        found += 1;
        if (found == 2) return others;
    }
    return null;
}

/// How a thread spins for a mutex whose owner runs, as Linux's
/// `mutex_optimistic_spin`: one spinner at a time, the others sleep; a
/// spinner stops for a thread that waits for its CPU; none spins with
/// interrupts off. The spin is made long (`mutex.spin_cycles`) so that
/// only those rules end it here; this thread owns the mutex and runs
/// throughout, with interrupts off so that it stays on its CPU. Needs
/// three CPUs (0 without them). Returns 0, or 30 and more.
fn mutexSpinRules() u32 {
    if (percpu.count() < 3) return 0;
    const irq = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(irq);
    if (msOthers() == null) return 0;
    const before = footprint();
    const mutex_mod = kernel_root.kernel.sync.mutex;
    const saved = mutex_mod.spin_cycles;
    mutex_mod.spin_cycles = std.math.maxInt(u64) / 2;
    defer mutex_mod.spin_cycles = saved;
    ms_done = 0;
    ms_stop.store(false, .release);
    var started: usize = 0;
    const result: u32 = check: {
        // One spinner: a second taker sleeps at once. (The CPUs are
        // picked again after each wait, which can move this thread.)
        var others = msOthers() orelse break :check 0;
        mx.lock();
        if (!msStart(msTaker, others[0])) break :check 30;
        started += 1;
        if (!msUntil(msSpinning)) break :check 31;
        if (!msStart(msTaker, others[1])) break :check 30;
        started += 1;
        if (!msUntil(msOneSleeper) or !msSpinning()) break :check 32;
        mx.unlock();
        waitForDone(&ms_done, started, &mx_finished);

        // A spinner stops, and sleeps, for a thread that waits for its CPU.
        others = msOthers() orelse break :check 0;
        mx.lock();
        if (!msStart(msTaker, others[0])) break :check 30;
        started += 1;
        if (!msUntil(msSpinning)) break :check 33;
        if (!msStart(msHog, others[0])) break :check 30;
        started += 1;
        if (!msUntil(msOneSleeperNoSpinner)) break :check 34;
        ms_stop.store(true, .release);
        mx.unlock();
        waitForDone(&ms_done, started, &mx_finished);

        // With interrupts off, no spinning: straight to sleep.
        others = msOthers() orelse break :check 0;
        mx.lock();
        if (!msStart(msTakerIrqOff, others[0])) break :check 30;
        started += 1;
        if (!msUntil(msOneSleeper)) break :check 35;
        mx.unlock();
        waitForDone(&ms_done, started, &mx_finished);
        break :check 0;
    };
    if (result != 0) {
        ms_stop.store(true, .release);
        if (mx.heldByMe()) mx.unlock();
        waitForDone(&ms_done, started, &mx_finished);
        return result;
    }
    if (mx.owner != null) return 36;
    quiesce();
    return if (footprint().eql(before)) 0 else 37;
}

// State of the reader-writer lock's checks.
var rwl: RwLock = .{};
var rw_readers_in = std.atomic.Value(u32).init(0);
var rw_writers_in = std.atomic.Value(u32).init(0);
var rw_overlaps = std.atomic.Value(u32).init(0);
var rw_counter: u64 = 0;
var rw_done: usize = 0;
const RW_ROUNDS = 400;

/// Read again and again: no writer is inside meanwhile.
fn rwReaderLoop() void {
    for (0..RW_ROUNDS) |round| {
        rwl.lockShared();
        _ = rw_readers_in.fetchAdd(1, .acq_rel);
        if (rw_writers_in.load(.acquire) != 0) _ = rw_overlaps.fetchAdd(1, .monotonic);
        if (round % 16 == 0) thread.yield() else for (0..300) |_| std.atomic.spinLoopHint();
        if (rw_writers_in.load(.acquire) != 0) _ = rw_overlaps.fetchAdd(1, .monotonic);
        _ = rw_readers_in.fetchSub(1, .acq_rel);
        rwl.unlockShared();
    }
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&rw_done, &mx_finished);
}

/// Write again and again: alone inside.
fn rwWriterLoop() void {
    for (0..RW_ROUNDS) |round| {
        rwl.lock();
        if (rw_writers_in.fetchAdd(1, .acq_rel) != 0 or rw_readers_in.load(.acquire) != 0) _ = rw_overlaps.fetchAdd(1, .monotonic);
        const seen = rw_counter;
        if (round % 16 == 0) thread.yield() else for (0..300) |_| std.atomic.spinLoopHint();
        rw_counter = seen + 1;
        if (rw_readers_in.load(.acquire) != 0) _ = rw_overlaps.fetchAdd(1, .monotonic);
        _ = rw_writers_in.fetchSub(1, .acq_rel);
        rwl.unlock();
    }
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&rw_done, &mx_finished);
}

fn rwReadOnce() void {
    rwl.lockShared();
    rwl.unlockShared();
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&ms_done, &mx_finished);
}

fn rwReadOnceIrqOff() void {
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    rwl.lockShared();
    rwl.unlockShared();
    signalDone(&ms_done, &mx_finished);
}

fn rwWriteOnce() void {
    rwl.lock();
    rwl.unlock();
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    signalDone(&ms_done, &mx_finished);
}

fn rwSpinning() bool {
    return @atomicLoad(bool, &rwl.spinner, .acquire);
}

fn rwReadersWaiting() u32 {
    const held = rwl.guard.acquire();
    defer rwl.guard.release(held);
    return rwl.readers_waiting;
}

fn rwOneReaderSleeps() bool {
    return rwReadersWaiting() == 1;
}

fn rwOneReaderSleepsNoSpinner() bool {
    return rwReadersWaiting() == 1 and !rwSpinning();
}

/// Check the reader-writer lock: on several CPUs, with readers and
/// writers that are preempted and yield inside, a writer is alone and
/// nothing is lost; then how it spins (`rwSpinRules`). Must be called with
/// interrupts on. Returns 0, or the number of the first failing check.
pub fn rwlockChecks() u32 {
    const before = footprint();
    rw_readers_in.store(0, .release);
    rw_writers_in.store(0, .release);
    rw_overlaps.store(0, .release);
    rw_counter = 0;
    rw_done = 0;
    {
        const irq = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(irq);
        for (0..2) |_| _ = thread.spawn(rwReaderLoop, null) catch return 1;
        for (0..2) |_| _ = thread.spawn(rwWriterLoop, null) catch return 1;
    }
    waitForDone(&rw_done, 4, &mx_finished);
    if (rw_overlaps.load(.acquire) != 0) return 2;
    if (rw_counter != 2 * RW_ROUNDS) return 3;
    if (rwl.writer != null or rwl.readers != 0 or rwl.readers_waiting != 0 or rwl.writers_waiting != 0) return 4;
    quiesce();
    if (!footprint().eql(before)) return 5;
    return rwSpinRules();
}

/// As `mutexSpinRules`, for the reader-writer lock (Linux's rwsem spins
/// so too): one spinner at a time, the others sleep; a spinner stops for
/// a thread that waits for its CPU; none spins with interrupts off; and a
/// writer spins while readers are inside, and is in once they are out.
/// Returns 0, or 30 and more.
fn rwSpinRules() u32 {
    if (percpu.count() < 3) return 0;
    const irq = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(irq);
    if (msOthers() == null) return 0;
    const before = footprint();
    const mutex_mod = kernel_root.kernel.sync.mutex;
    const saved = mutex_mod.spin_cycles;
    mutex_mod.spin_cycles = std.math.maxInt(u64) / 2;
    defer mutex_mod.spin_cycles = saved;
    ms_done = 0;
    ms_stop.store(false, .release);
    var started: usize = 0;
    var holds: enum { none, writer, reader } = .none;
    const result: u32 = check: {
        // One spinner: of two readers at a writer that runs, one sleeps.
        var others = msOthers() orelse break :check 0;
        rwl.lock();
        holds = .writer;
        if (!msStart(rwReadOnce, others[0])) break :check 30;
        started += 1;
        if (!msUntil(rwSpinning)) break :check 31;
        if (!msStart(rwReadOnce, others[1])) break :check 30;
        started += 1;
        if (!msUntil(rwOneReaderSleeps) or !rwSpinning()) break :check 32;
        rwl.unlock();
        holds = .none;
        waitForDone(&ms_done, started, &mx_finished);

        // A spinner stops, and sleeps, for a thread that waits for its CPU.
        others = msOthers() orelse break :check 0;
        rwl.lock();
        holds = .writer;
        if (!msStart(rwReadOnce, others[0])) break :check 30;
        started += 1;
        if (!msUntil(rwSpinning)) break :check 33;
        if (!msStart(msHog, others[0])) break :check 30;
        started += 1;
        if (!msUntil(rwOneReaderSleepsNoSpinner)) break :check 34;
        ms_stop.store(true, .release);
        rwl.unlock();
        holds = .none;
        waitForDone(&ms_done, started, &mx_finished);
        ms_stop.store(false, .release);

        // With interrupts off, no spinning: straight to sleep.
        others = msOthers() orelse break :check 0;
        rwl.lock();
        holds = .writer;
        if (!msStart(rwReadOnceIrqOff, others[0])) break :check 30;
        started += 1;
        if (!msUntil(rwOneReaderSleeps)) break :check 35;
        rwl.unlock();
        holds = .none;
        waitForDone(&ms_done, started, &mx_finished);

        // A writer spins while a reader is inside, and is in when it leaves.
        others = msOthers() orelse break :check 0;
        rwl.lockShared();
        holds = .reader;
        if (!msStart(rwWriteOnce, others[0])) break :check 30;
        started += 1;
        if (!msUntil(rwSpinning)) break :check 36;
        if (@atomicLoad(u32, &rwl.writers_waiting, .acquire) != 0) break :check 37;
        rwl.unlockShared();
        holds = .none;
        waitForDone(&ms_done, started, &mx_finished);
        break :check 0;
    };
    if (result != 0) {
        ms_stop.store(true, .release);
        switch (holds) {
            .writer => rwl.unlock(),
            .reader => rwl.unlockShared(),
            .none => {},
        }
        waitForDone(&ms_done, started, &mx_finished);
        return result;
    }
    if (rwl.writer != null or rwl.readers != 0) return 38;
    quiesce();
    return if (footprint().eql(before)) 0 else 39;
}

/// Check the terminal from ring 3: `/test/terminal` waits, and is typed
/// to, once each time; then Ctrl+C ends a foreground program that waits
/// for a line. Returns 0, or the number of the first failing check
/// (100 and more: the program's own check, plus 100).
pub fn terminalSession() u32 {
    tty.reset();
    defer tty.reset();
    const p = process.spawnPath("/test/terminal", .{}) catch return 1;
    const typed = [_][]const u8{ "helo\x7f\x7flo wrld\x15hello, world\n", "first\nsecond\n", "partial\x04", "\x04", "k" };
    for (typed) |keys| {
        // Until it waits for this; or it ended early (a failed check).
        var tries: usize = 0;
        while (tty.waitingReaders() == 0 and p.exit_code == null and tries < 500) : (tries += 1) timer.sleepTicks(1);
        if (p.exit_code != null) break;
        tty.inject(keys);
        // Until it has taken it (the next read, or the end).
        tries = 0;
        while (tty.available() != 0 and p.exit_code == null and tries < 500) : (tries += 1) timer.sleepTicks(1);
        timer.sleepTicks(1);
    }
    const code = waitUntilGone(p);
    if (code != 0) return @intCast(100 + code);
    // It left the terminal without line editing; nobody put it back, so
    // it is still so (the shell's `run` puts it back for its programs).
    if (tty.getAttributes().lflag & abi.TERMIOS.ICANON != 0) return 2;
    tty.reset();

    // Ctrl+C ends the foreground program, and only that.
    const waiter = process.spawnPath("/test/terminal", .{ .argv = &.{ "terminal", "wait" } }) catch return 3;
    var tries: usize = 0;
    while (tty.waitingReaders() == 0 and tries < 500) : (tries += 1) timer.sleepTicks(1);
    tty.inject("\x03"); // nobody is the foreground: only the line is gone
    timer.sleepTicks(2);
    if (waiter.exit_code != null) return 4;
    if (process.setForeground(waiter) != null) return 5;
    tty.inject("half a line\x03");
    const status = waitUntilGone(waiter);
    _ = process.setForeground(null);
    if (status != tty.INTERRUPTED) return 6;
    // The half line went with it.
    if (tty.available() != 0 or tty.readable()) return 7;

    // A program that catches SIGINT is told, and goes on.
    const catcher = process.spawnPath("/test/terminal", .{ .argv = &.{ "terminal", "catch" } }) catch return 8;
    tries = 0;
    while (tty.waitingReaders() == 0 and tries < 500) : (tries += 1) timer.sleepTicks(1);
    _ = process.setForeground(catcher);
    tty.inject("\x03");
    const caught = waitUntilGone(catcher);
    _ = process.setForeground(null);
    if (caught != 0) return @intCast(20 + caught);
    return 0;
}

/// The terminal without line editing and echo, with nothing typed: each
/// key typed is one `read`. `tty.reset` puts it back.
fn rawTerminal() void {
    tty.reset();
    var t = tty.getAttributes();
    t.lflag &= ~@as(u32, abi.TERMIOS.ICANON | kernel_root.abi.TERMIOS.ECHO);
    tty.setAttributes(t, true);
}

/// Check that keyboard readers wait on a queue: three programs each wait
/// for a key and get one each, in the order they started waiting; a key
/// typed with nobody waiting is kept for the next reader. Returns 0, or
/// the number of the first failing check.
pub fn keyboardReaders() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const before = footprint();
    rawTerminal(); // start with nothing typed, and a key is a read
    var readers: [3]*process.Process = undefined;
    for (&readers, 0..) |*r, i| {
        r.* = process.spawnPath("/test/getchar", .{}) catch return 1;
        if (!untilCount(tty.waitingReaders, i + 1)) return 2;
    }
    // One key wakes one reader: the first.
    tty.inject("a");
    if (process.wait(readers[0]) != 'a') return 3;
    if (!untilCount(tty.waitingReaders, 2)) return 4; // the others may be on their way back to waiting
    // Two keys at once: one each, in order.
    tty.inject("b");
    tty.inject("c");
    if (process.wait(readers[1]) != 'b') return 5;
    if (process.wait(readers[2]) != 'c') return 6;
    if (tty.waitingReaders() != 0) return 7;
    // A key with nobody waiting stays in the buffer.
    tty.inject("d");
    const late = process.spawnPath("/test/getchar", .{}) catch return 8;
    if (process.wait(late) != 'd') return 9;
    if (tty.available() != 0) return 10;
    tty.reset();
    quiesce();
    if (!footprint().eql(before)) {
        const now = footprint();
        kernel_root.print("  keyboard readers: before {any}, after {any}\n", .{ before, now });
        return 11;
    }
    return 0;
}

// The locking model on one CPU

const spinlock = kernel_root.kernel.sync.spinlock;

/// A thread for `lockingModelChecks` that is never started.
fn neverStarted() void {}

/// Timer callback for `lockingModelChecks`: the interrupt it runs in must
/// have found this CPU holding no lock.
var lm_locks_in_timer: ?usize = null;
fn lmTimerProbe(_: *timer.Timer) void {
    lm_locks_in_timer = spinlock.heldCount();
}

/// Check what the locking model promises and can be seen on one CPU: each
/// CPU knows the locks it holds; a wait hands its condition's lock back; a
/// thread switch and an interrupt happen with no lock held; a thread can be
/// created and taken back without ever running; a thread that blocks with
/// nothing else to run idles on its own stack and carries on there when it
/// is woken, without passing through the ready queue; a timer that wakes a
/// thread can be let go safely whether it fired, was cancelled or never
/// ran. Must be called with interrupts on. Returns 0, or the number of the
/// first failing check.
pub fn lockingModelChecks() u32 {
    if (!interruptsOn()) return 1;
    if (spinlock.heldCount() == null) return 2; // the test kernel always records
    const before = footprint();

    // The record follows the locks, also through tryAcquire.
    var outer: SpinLock = .{};
    var inner: SpinLock = .{ .rank = .timer };
    if (spinlock.heldCount() != 0) return 3;
    const held_outer = outer.acquire();
    if (spinlock.heldCount() != 1) return 4;
    const held_inner = inner.tryAcquire() orelse return 5;
    if (spinlock.heldCount() != 2) return 6;
    if (outer.tryAcquire() != null or spinlock.heldCount() != 2) return 7; // a failed try records nothing
    inner.release(held_inner);
    outer.release(held_outer);
    if (spinlock.heldCount() != 0 or !interruptsOn()) return 8;

    // A wait releases the condition's lock for the sleep and returns with
    // it: one lock held before and after, and the timer interrupt that ended
    // the wait saw none.
    lm_locks_in_timer = null;
    var probe: timer.Timer = .{ .callback = lmTimerProbe };
    {
        const held = wq_lock.acquire();
        defer wq_lock.release(held);
        timer.add(&probe, 1);
        if (wq.waitTimeout(&wq_lock, 3)) return 9;
        if (spinlock.heldCount() != 1 or !wq_lock.isHeld()) return 10;
    }
    if (lm_locks_in_timer != 0) return 11;
    // The kernel's own locks are all free again after sleeping and switching.
    thread.yield();
    timer.sleepTicks(1);
    if (spinlock.heldCount() != 0 or !interruptsOn()) return 12;

    // A thread that was created but never started leaves nothing behind
    // and is not counted.
    const spawned = thread.spawnedCount();
    const t = thread.create(neverStarted, null) catch return 13;
    if (t.id != 0 or t.on_cpu or t.link != .none) return 14;
    thread.destroy(t);
    if (thread.spawnedCount() != spawned or !footprint().eql(before)) return 15;

    // Blocking with nothing else ready: the CPU halts on this stack, and
    // the wake-up lets the thread carry on in place.
    {
        const irq = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(irq);
        const me = thread.current();
        if (!me.on_cpu or me.state != .running) return 16;
        // Another thread may get work in those two ticks (the network
        // card's, when a frame nobody asked for comes in): then the CPU
        // did switch, rightly. Tried again; it does not happen every time.
        var in_place = false;
        for (0..10) |_| {
            const halts = thread.haltCount();
            const switches = thread.switchCount();
            var alarm = timer.WakeTimer.init(me);
            timer.add(&alarm.timer, 2);
            while (!alarm.hasFired()) thread.block();
            alarm.finish();
            if (thread.haltCount() == halts) return 17; // it idled
            if (thread.switchCount() == switches) { // and was not switched away from
                in_place = true;
                break;
            }
        }
        if (!in_place) return 18;
        if (me.state != .running or me.link != .none or !me.on_cpu or me.wake_pending) return 19;
    }

    // A wake timer can be let go when it has fired (above), when it is
    // cancelled before it fires, and the cancelled one never wakes anybody.
    {
        // (Its own timers: `timer.pending()` counts the whole kernel's,
        // which others arm and let go meanwhile.)
        const pending = timer.pendingWakeTimersOf(thread.current());
        var alarm = timer.WakeTimer.init(thread.current());
        timer.add(&alarm.timer, 2);
        alarm.finish();
        if (timer.pendingWakeTimersOf(thread.current()) != pending or alarm.hasFired()) return 20;
        timer.sleepTicks(4);
        if (alarm.hasFired() or thread.current().wake_pending) return 21;
    }
    return if (footprint().eql(before)) 0 else 22;
}

/// For the `lock_order` scenario: take two spinlocks against the lock
/// order. Returns only if nothing noticed.
pub fn takeLocksOutOfOrder() void {
    var first: SpinLock = .{ .rank = .timer };
    var second: SpinLock = .{ .rank = .condition };
    const held_first = first.acquire();
    const held_second = second.acquire();
    second.release(held_second);
    first.release(held_first);
}

/// For the `sleep_with_lock` scenario: sleep while holding a spinlock.
/// Returns only if nothing noticed.
pub fn sleepHoldingSpinlock() void {
    var lock: SpinLock = .{};
    const held = lock.acquire();
    timer.sleepTicks(1);
    lock.release(held);
}

// Per-CPU state and the other CPUs

const smp = kernel_root.arch.x86_64.smp;

/// True if the byte ranges `a` and `b` share a byte.
fn overlap(a: []const u8, b: []const u8) bool {
    const a_low = @intFromPtr(a.ptr);
    const b_low = @intFromPtr(b.ptr);
    return a_low < b_low + b.len and b_low < a_low + a.len;
}

/// Park every CPU but this one (the boot CPU), or let them run threads
/// again. Parking returns when each of them has given up the thread it ran
/// and halted; false if one does not within a few seconds. Must be called
/// with interrupts on.
pub fn setOthersParked(parked: bool) bool {
    const n = percpu.count();
    for (1..n) |i| thread.setParked(i, parked);
    if (!parked) return true;
    for (0..500) |_| {
        var all = true;
        for (1..n) |i| {
            if (!thread.isParked(i)) all = false;
        }
        if (all) return true;
        timer.sleepTicks(1);
    }
    return false;
}

/// Check the speculation barriers at kernel entry: where the two paths of
/// the conditional `swapgs` meet, in the common and in the emergency entry
/// path, the next instruction is `lfence`, and a `swapgs` comes right
/// before it (so the barrier is on both paths, not after one of them).
/// Returns 0, or the number of the first failing check.
pub fn swapgsFences() u32 {
    const lfence = [3]u8{ 0x0f, 0xae, 0xe8 };
    const swapgs = [3]u8{ 0x0f, 0x01, 0xf8 };
    const wrmsr = [2]u8{ 0x0f, 0x30 };
    for (idt.swapgsFences(), 0..) |fence, n| {
        if (!std.mem.eql(u8, fence, &lfence)) return @intCast(1 + 2 * n);
        // The bytes before the join are the skipped path: in the common
        // entry it ends in the `swapgs`; in the emergency one (from ring
        // 0) in the `wrmsr` that loads this CPU's own GS base (from ring 3
        // it swaps and jumps to the common entry's fence).
        const before = @as([*]const u8, @ptrCast(fence)) - 8;
        var found = false;
        for (0..7) |at| { // by hand: `std.mem.indexOf` has a frame of 2.5 KiB in Debug builds
            if (n == 0 and at < 6 and std.mem.eql(u8, before[at..][0..3], &swapgs)) found = true;
            if (n == 1 and std.mem.eql(u8, before[at..][0..2], &wrmsr)) found = true;
        }
        if (!found) return @intCast(2 + 2 * n);
    }
    return 0;
}

/// Check the CPUs: `want` of them are up, which is all the machine has;
/// each has its own per-CPU structure, reachable by its number, its own
/// GDT, TSS and emergency stacks (guarded, except the boot CPU's), its own
/// kernel stack and its own thread; the control registers and `syscall`
/// MSRs every CPU must have are the same on all of them and each one's GS
/// base points at its own structure; every CPU takes timer interrupts,
/// with no lock left held; only the boot CPU runs threads, and time
/// advances once per tick however many CPUs there are. The other CPUs must
/// be parked (`setOthersParked`). Must be called with interrupts on. Returns 0, or the number of the first failing check.
/// What `cpuChecks` saw of its sleep of ten ticks, for the report of its
/// checks 9 and 10: how long it took by the ticks and by the HPET, the
/// CPU whose timer interrupt ended it and how much later than the sleep's
/// deadline that interrupt was set for, the CPU the sleeper woke on, and
/// the rate the CPUs' timers were measured at.
pub var cpu_sleep_seen: struct { ticks: u64 = 0, ms: u64 = 0, fired_on: usize = 0, set_late_us: u64 = 0, woke_on: usize = 0, apic_per_ms: u64 = 0 } = .{};
/// What `cpuChecks` saw of its timer against the clock, for the report of
/// its check 11.
pub var cpu_timer_rate: TimerRate = .{};

pub fn cpuChecks(want: usize) u32 {
    if (!interruptsOn()) return 1;
    const n = percpu.count();
    if (n != want or smp.detectedCount() != want) return 2;

    // This CPU, as its own code sees it.
    const mine = blk: {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        const c = percpu.current();
        if (c != percpu.get(0) or c.id != 0 or !c.runs_threads) return 3; // the tests run on the boot CPU
        if (c.thread != @as(?*anyopaque, thread.current())) return 4;
        if (c.apic_id != apic.id()) return 5;
        if (c.loaded_root != cpu.readCr3() & ~@as(u64, 0xFFF)) return 6;
        break :blk smp.readSetup();
    };
    if (mine.gs_base != @intFromPtr(percpu.get(0))) return 7;

    for (0..n) |i| {
        const c = percpu.get(i);
        const base: u32 = @intCast(100 * (i + 1));
        if (c.self != c or c.id != i) return base + 1;
        const tables = c.tables orelse return base + 2;
        const t: *thread.Thread = @ptrCast(@alignCast(c.thread orelse return base + 3));
        const stack = t.stack orelse return base + 4;
        // This thread runs; the other CPUs are parked, each halted in the thread it started in.
        if (!t.on_cpu or t.link != .none or t.cpu != c) return base + 5;
        if (i == 0 and t.state != .running) return base + 5;
        if (i != 0 and (c.thread != c.idle_thread or !thread.isParked(i))) return base + 5;
        // Its kernel stack is where `syscall` and interrupts from ring 3 would land.
        const top = @intFromPtr(stack.ptr) + stack.len;
        if (i != 0 and (c.kernel_rsp != top or tables.tss.rsp0 != top)) return base + 6;
        if (!kstack.owns(stack)) return base + 7;
        // Its emergency stacks: where its TSS says, and guarded on every
        // CPU that was started after memory management was up.
        for (gdt.IST_INDEXES) |index| {
            const ist = gdt.istStackOf(tables, index);
            if (tables.tss.ist[index - 1] != @intFromPtr(ist.ptr) + ist.len - 16) return base + 8;
            // The word at the top names the CPU, for `isr_paranoid`.
            if (@as(*const u64, @ptrCast(@alignCast(ist.ptr + ist.len - 8))).* != @intFromPtr(c)) return base + 8;
            if (i != 0 and (!kstack.owns(ist) or kernelMapped(@intFromPtr(ist.ptr) - 1))) return base + 9;
            if (overlap(ist, stack)) return base + 10;
        }
        // The same protections as the boot CPU, and its own GS base.
        if (!smp.sameSetup(c.setup, mine)) return base + 11;
        if (c.setup.gs_base != @intFromPtr(c) or c.setup.kernel_gs_base != 0) return base + 12;
        if (c.loaded_root != vmm.kernel_root and i != 0) return base + 13;
        if (c.runs_threads != (i == 0)) return base + 14; // parked for this test

        // Nothing is shared with another CPU.
        for (0..i) |j| {
            const o = percpu.get(j);
            if (o == c or o.apic_id == c.apic_id or o.tables == c.tables or o.thread == c.thread) return base + 15;
            const other: *thread.Thread = @ptrCast(@alignCast(o.thread.?));
            if (overlap(other.stack.?, stack)) return base + 16;
            for (gdt.IST_INDEXES) |index| {
                for (gdt.IST_INDEXES) |other_index| {
                    if (overlap(gdt.istStackOf(tables, index), gdt.istStackOf(o.tables.?, other_index))) return base + 17;
                }
            }
        }
    }

    // Timer interrupts: from ring 0, through the common entry path, on
    // the CPU's own stack, with its own GS base. Time is the clock: it advances by the tick
    // whoever takes the interrupts. A CPU with nothing to do takes none
    // (CPU 0 one at the timer's deadline), so idling through this sleep
    // they take no more than ticking would have.
    var ticks_before: [8]u64 = undefined;
    if (n > ticks_before.len) return 8;
    for (0..n) |i| ticks_before[i] = @atomicLoad(u64, &percpu.get(i).ticks, .monotonic);
    const seen = sleepSeen(10);
    const ticks = seen.took_ns / timer.NS_PER_TICK;
    const ms = seen.took_ns / 1_000_000;
    cpu_sleep_seen = .{
        .ticks = ticks,
        .ms = ms,
        .fired_on = seen.fired_on,
        .set_late_us = (seen.came_for_ns -| seen.due_ns) / 1000,
        .woke_on = percpu.current().id,
        .apic_per_ms = apic.ticks_per_ms,
    };
    // Never shorter; and the interrupt that ended it was set for its
    // deadline. (Not "at most 13 ticks, 150 ms" by the clock: a virtual
    // CPU the host holds up makes any sleep longer.)
    if (ticks < 10 or !seen.onTime()) return 9;
    if (ms < 100) return 10; // 10 ms a tick: nobody else advanced it
    for (0..n) |i| {
        const c = percpu.get(i);
        const took = @atomicLoad(u64, &c.ticks, .monotonic) - ticks_before[i];
        // (Not that every CPU has taken one: one that has never run a
        // thread for a whole tick, idle since it came up, has taken none.)
        if (took > 15) return @intCast(20 + i);
        if (i != 0 and c.halts == 0) return @intCast(40 + i); // it idles through the scheduler
    }
    // The timer against the clock, with the other CPUs parked: a rate
    // measured wrong at boot makes every sleep that long, which the
    // checks above, by what the kernel set its timer for, cannot see.
    if (timerAgainstClock(&cpu_timer_rate) != 0) return 11;
    return 0;
}

// Several CPUs at once. These tests run with every CPU taking
// threads, so everything they share is atomic or under a lock.

const ipi = kernel_root.arch.x86_64.ipi;
const Atomic = std.atomic.Value;

/// Which CPUs the threads of a test were seen running on, as a bit mask.
var seen_cpus: Atomic(u64) = .init(0);

/// Note the CPU the calling thread is on right now.
fn noteCpu() void {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    _ = seen_cpus.fetchOr(@as(u64, 1) << @intCast(percpu.current().id), .monotonic);
}

/// Number of CPUs that run threads.
fn schedulingCpus() usize {
    var n: usize = 0;
    for (0..percpu.count()) |i| {
        if (i == 0 or !thread.isParked(i)) n += 1;
    }
    return n;
}

/// Sleep until memory is back to `before` (threads that have exited are
/// freed by whichever CPU switches threads next). False if it never is.
pub fn untilFootprint(before: Footprint) bool {
    // False as soon as it has stood still, away from `before`, for ten
    // ticks: it is not on its way back then. (A case's first run, which
    // is there to have the kernel take what it keeps, waited out all 200
    // ticks before: four seconds of every such case.)
    var last = footprint();
    var still: usize = 0;
    for (0..200) |_| {
        if (last.eql(before)) return true;
        timer.sleepTicks(1);
        const now = footprint();
        still = if (now.eql(last)) still + 1 else 0;
        last = now;
        if (still >= 10) return last.eql(before);
    }
    return false;
}

var par_done: usize = 0;
var par_failures: Atomic(usize) = .init(0);
var par_first_failure: Atomic(usize) = .init(0);

/// Run a mix of programs one after the other and compare their exit statuses.
fn programRunner() void {
    const programs = [_]struct { path: []const u8, want: u64 }{
        .{ .path = "/test/fpu", .want = 0 }, // every x87/SSE/AVX register, across switches
        .{ .path = "/test/hello", .want = 0 },
        .{ .path = "/test/preempt", .want = 0 }, // long syscalls, registers checked after each
        .{ .path = "/test/open_count", .want = 201 },
        .{ .path = "/test/div_zero", .want = process.EXIT_KILLED }, // a fault kills it, wherever it runs
        .{ .path = "/test/syscall_abi", .want = 0 },
        .{ .path = "/test/zero_pages", .want = 0 }, // nothing of another process in fresh memory
    };
    for (programs, 1..) |program, n| {
        noteCpu();
        const code = runProgram(program.path);
        if (code != program.want) {
            _ = par_failures.fetchAdd(1, .monotonic);
            _ = par_first_failure.cmpxchgStrong(0, n, .monotonic, .monotonic);
        }
    }
    signalDone(&par_done, &done_queue);
}

/// Run programs on every CPU at once: six kernel threads each start and
/// wait for seven programs, so processes are created, run, preempted,
/// moved between CPUs, killed and torn down everywhere at the same time.
/// Every program must end the way it does alone, the work must really have
/// been spread over the CPUs, and afterwards no memory is missing: no
/// address space was freed while a CPU still used it, and none was leaked.
/// `first.*` is set to the number of the first program that ended wrong.
/// Must be called with interrupts on. Returns 0, or the number of the
/// first failing check.
pub fn parallelPrograms(first: *usize) u32 {
    const RUNNERS = 6;
    const live = process.liveCount();
    par_failures.store(0, .monotonic);
    par_first_failure.store(0, .monotonic);
    seen_cpus.store(0, .monotonic);
    const before = footprint();
    par_done = 0;
    for (0..RUNNERS) |_| _ = thread.spawn(programRunner, null) catch return 1;
    waitForDone(&par_done, RUNNERS, &done_queue);
    // A thread that has exited is freed, and its process with it, by
    // whichever CPU switches threads next: that may still be about to happen.
    if (!untilFootprint(before)) {
        const now = footprint();
        kernel_root.print("  parallel programs: memory before {any}, after {any}\n", .{ before, now });
        return 5;
    }
    first.* = par_first_failure.load(.monotonic);
    if (par_failures.load(.monotonic) != 0) return 2;
    // Eight threads that mostly sleep in `wait`, and their programs: with
    // more than one CPU taking threads, more than one took part.
    if (schedulingCpus() > 1 and @popCount(seen_cpus.load(.monotonic)) < 2) return 3;
    if (process.liveCount() != live) return 4;
    return if (pmm.consistent()) 0 else 6;
}

// State of the kernel stress test.
const STRESS_WORKERS = 8;
const STRESS_ROUNDS = 250;
var stress_done: usize = 0;
var stress_errors: Atomic(usize) = .init(0);
var stress_spin: SpinLock = .{};
var stress_spin_count: u64 = 0;
var stress_mutex: Mutex = .{};
var stress_mutex_count: u64 = 0;
var stress_inside: usize = 0;
var stress_lock: SpinLock = .{};
var stress_queue: WaitQueue = .{};
var stress_tokens: u64 = 0;
var stress_taken: u64 = 0;
var stress_timeouts: Atomic(u64) = .init(0);
var stress_next_tag: Atomic(u64) = .init(1);

fn stressError() void {
    _ = stress_errors.fetchAdd(1, .monotonic);
}

/// One worker of `kernelStress`: every round uses each shared part of the
/// kernel once, in a way that shows if another thread got in.
fn stressWorker() void {
    const tag = stress_next_tag.fetchAdd(1, .monotonic);
    var pages: [6]u64 = undefined;
    for (0..STRESS_ROUNDS) |round| {
        noteCpu();
        const stamp = (tag << 32) | round;

        // Page allocator: nobody else gets or scribbles on these pages.
        var n: usize = 0;
        while (n < pages.len) : (n += 1) {
            pages[n] = pmm.alloc() orelse break;
            @as(*volatile u64, @ptrCast(@alignCast(pmm.physToVirt(pages[n])))).* = stamp;
        }

        // Heap: a block keeps its contents until it is freed.
        const size = 24 + (round * 37 + tag * 101) % 700;
        const block = heap.allocator.alloc(u8, size) catch null;
        if (block) |b| @memset(b, @truncate(stamp));

        // Heap across CPUs: a block goes to a mailbox, and what was there
        // (another thread's, maybe from another CPU) is checked and freed
        // here. Small and large ones, every size class.
        {
            const len = if (round % 5 == 0) 2100 + (round * 53 + tag * 7) % 6000 else 16 + (round * 29 + tag * 13) % 2032;
            if (heap.allocator.alloc(u8, len)) |b| {
                std.mem.writeInt(u64, b[0..8], len, .little);
                @memset(b[8..], @truncate(stamp >> 3));
                const old = stress_mailbox[(tag * 7 + round) % stress_mailbox.len].swap(@intFromPtr(b.ptr), .acq_rel);
                if (old != 0) takeMail(old);
            } else |_| {}
        }

        // Spinlock: a read, a pause and a write lose no update.
        {
            const held = stress_spin.acquire();
            const seen = stress_spin_count;
            std.atomic.spinLoopHint();
            stress_spin_count = seen + 1;
            stress_spin.release(held);
        }

        // Mutex: one thread inside, also while the holder is switched away from.
        stress_mutex.lock();
        stress_inside += 1;
        if (stress_inside != 1) stressError();
        const seen = stress_mutex_count;
        if (round % 16 == 0) thread.yield();
        stress_mutex_count = seen + 1;
        stress_inside -= 1;
        stress_mutex.unlock();

        // Wait queue: hand a token to whoever waits, then wait for one,
        // with a timeout that often runs out at the moment a token comes:
        // the timer fires on the boot CPU, the waker runs on any.
        {
            const held = stress_lock.acquire();
            defer stress_lock.release(held);
            stress_tokens += 1;
            _ = stress_queue.wakeOne();
            var waited = false;
            while (stress_tokens == 0 and !waited) {
                waited = true;
                if (!stress_queue.waitTimeout(&stress_lock, 1)) _ = stress_timeouts.fetchAdd(1, .monotonic);
            }
            if (stress_tokens > 0) {
                stress_tokens -= 1;
                stress_taken += 1;
            }
            if (thread.current().wait_queue != null) stressError();
            // Its timeout's timer let go, whichever ended the wait. (Its own,
            // not `timer.pending()` over the whole run: others arm and let
            // go timers meanwhile.)
            if (timer.pendingWakeTimersOf(thread.current()) != 0) stressError();
        }

        // Kernel stacks: mapping one and unmapping it again reaches every
        // CPU's TLB, and a new stack is usable memory from top to bottom.
        if (round % 8 == tag % 8) {
            if (kstack.alloc()) |stack| {
                stack[0] = @truncate(stamp);
                stack[stack.len - 1] = @truncate(stamp >> 8);
                if (stack[0] != @as(u8, @truncate(stamp))) stressError();
                kstack.free(stack);
            }
        }
        if (round % 32 == tag % 32) {
            timer.sleepTicks(1);
            // Its sleep's timer let go too: the stress arms no timers but
            // its workers' wake timers, and each worker checks its own (what
            // `timer.pending()` before and after the run counted, without
            // the timers of the rest of the kernel).
            if (timer.pendingWakeTimersOf(thread.current()) != 0) stressError();
        }

        if (block) |b| {
            for (b) |byte| {
                if (byte != @as(u8, @truncate(stamp))) {
                    stressError();
                    break;
                }
            }
            heap.allocator.free(b);
        }
        for (pages[0..n], 0..) |page, i| {
            if (@as(*volatile u64, @ptrCast(@alignCast(pmm.physToVirt(page)))).* != stamp) stressError();
            for (pages[0..i]) |other| {
                if (other == page) stressError();
            }
            pmm.free(page);
        }
    }
    signalDone(&stress_done, &done_queue);
}

/// Use every shared part of the kernel from all CPUs at once: eight kernel
/// threads allocate and free pages, heap blocks and kernel stacks, count
/// under a spinlock and under a mutex, pass tokens through a wait queue
/// with timeouts, sleep and yield. Afterwards nothing was handed out
/// twice or overwritten, no update was lost, every token was taken once,
/// no timer is left armed, memory is back, and (with more than one CPU
/// running threads) the kernel stacks that were freed were flushed from
/// the other CPUs' TLBs by request. Must be called with interrupts on.
/// Returns 0, or the number of the first failing check.
/// Blocks left for another stress worker to free.
var stress_mailbox: [16]Atomic(usize) = @splat(.init(0));

/// Check a block from the mailbox (its length, then one byte throughout)
/// and free it.
fn takeMail(addr: usize) void {
    const p: [*]u8 = @ptrFromInt(addr);
    const len = std.mem.readInt(u64, p[0..8], .little);
    if (len < 16 or len > 8200) return stressError();
    for (p[8..len]) |b| {
        if (b != p[8]) return stressError();
    }
    heap.allocator.free(p[0..len]);
}

pub fn kernelStress() u32 {
    for (&stress_mailbox) |*m| {
        const old = m.swap(0, .acq_rel);
        if (old != 0) takeMail(old);
    }
    const before = footprint();
    const requests_before = ipi.requestsSent();
    stress_done = 0;
    stress_errors.store(0, .monotonic);
    stress_spin_count = 0;
    stress_mutex_count = 0;
    stress_inside = 0;
    stress_tokens = 0;
    stress_taken = 0;
    stress_timeouts.store(0, .monotonic);
    seen_cpus.store(0, .monotonic);
    for (0..STRESS_WORKERS) |_| _ = thread.spawn(stressWorker, null) catch return 1;
    waitForDone(&stress_done, STRESS_WORKERS, &done_queue);
    for (&stress_mailbox) |*m| {
        const old = m.swap(0, .acq_rel);
        if (old != 0) takeMail(old);
    }

    const total = STRESS_WORKERS * STRESS_ROUNDS;
    if (stress_errors.load(.monotonic) != 0) return 2;
    if (stress_spin_count != total) return 3;
    if (stress_mutex_count != total or stress_mutex.owner != null or stress_mutex.waiterCount() != 0) return 4;
    {
        const held = stress_lock.acquire();
        defer stress_lock.release(held);
        if (stress_taken + stress_tokens != total) return 5; // a token lost, or taken twice
        if (stress_queue.waiting() != 0) return 6;
    }
    const cpus = schedulingCpus();
    if (cpus > 1 and @popCount(seen_cpus.load(.monotonic)) < 2) return 8;
    if (percpu.count() > 1 and ipi.requestsSent() == requests_before) return 9;
    if (!pmm.consistent()) return 10;
    return if (untilFootprint(before)) 0 else 11;
}

// State of the TLB shootdown test.
const TLB_READERS = 8;
/// What the readers are to do: read the page and expect this value, or 0: keep off it.
var tlb_expect: Atomic(u64) = .init(0);
/// Per reader: the last value of `tlb_expect` it has acted on.
var tlb_acked: [TLB_READERS]Atomic(u64) = @splat(.init(0));
var tlb_stop: Atomic(bool) = .init(false);
var tlb_errors: Atomic(usize) = .init(0);
var tlb_next_reader: Atomic(usize) = .init(0);
var tlb_done: usize = 0;
/// An acknowledgement of "keep off": no value a page holds.
const TLB_OFF: u64 = ~@as(u64, 0);

/// Read the shared page whenever told to, so that this thread's CPU has it
/// in its TLB, and say so.
fn tlbReader() void {
    const me = tlb_next_reader.fetchAdd(1, .monotonic);
    const here: *volatile u64 = @ptrFromInt(SPARE_KERNEL_PAGE);
    while (!tlb_stop.load(.acquire)) {
        // Interrupts off around "look, then read": the page is only taken
        // away after this reader has said it keeps off, and it cannot be
        // switched away from in between and say so late.
        const flags = cpu.saveAndDisableInterrupts();
        const want = tlb_expect.load(.acquire);
        if (want != 0) {
            if (here.* != want) _ = tlb_errors.fetchAdd(1, .monotonic);
            _ = seen_cpus.fetchOr(@as(u64, 1) << @intCast(percpu.current().id), .monotonic);
            tlb_acked[me].store(want, .release);
        } else tlb_acked[me].store(TLB_OFF, .release);
        cpu.restoreInterrupts(flags);
        thread.yield();
    }
    signalDone(&tlb_done, &done_queue);
}

/// Let other threads run until every reader has acted on `value`. Bounded
/// by time (ten seconds), not by a number of yields: a reader on a
/// virtual CPU the host holds up acts when it runs again, and yields with
/// nothing else to run take a microsecond each.
fn tlbUntilAcked(value: u64) bool {
    const until = clock.nanos() + 10 * std.time.ns_per_s;
    while (true) {
        var all = true;
        for (&tlb_acked) |*a| {
            if (a.load(.acquire) != value) all = false;
        }
        if (all) return true;
        if (clock.nanos() > until) return false;
        thread.yield();
    }
}

/// Check that removing a kernel mapping reaches every CPU. Eight threads,
/// spread over the CPUs, read one page of kernel address space until each
/// has its translation cached; then the page is unmapped, its memory
/// overwritten, and another page mapped at the same address. A CPU that
/// still used the old translation would read the old page: its old
/// contents, or what it was overwritten with. Repeated many times, with
/// the readers moving between CPUs. Must be called with interrupts on.
/// Returns 0, or the number of the first failing check.
pub fn tlbShootdown() u32 {
    const ROUNDS = 60;
    const before = footprint();
    const requests_before = ipi.requestsSent();
    const kernel_rw = vmm.WRITABLE | vmm.NX;
    tlb_expect.store(0, .monotonic);
    tlb_stop.store(false, .monotonic);
    tlb_errors.store(0, .monotonic);
    tlb_next_reader.store(0, .monotonic);
    for (&tlb_acked) |*a| a.store(0, .monotonic);
    seen_cpus.store(0, .monotonic);
    tlb_done = 0;
    for (0..TLB_READERS) |_| _ = thread.spawn(tlbReader, null) catch return 1;

    var failed: u32 = 0;
    var previous: ?u64 = null;
    for (1..ROUNDS + 1) |round| {
        const value: u64 = 0x7100_0000 + round;
        const page = pmm.alloc() orelse {
            failed = 2;
            break;
        };
        @as(*volatile u64, @ptrCast(@alignCast(pmm.physToVirt(page)))).* = value;
        vmm.map(vmm.kernel_root, SPARE_KERNEL_PAGE, page, kernel_rw, false) catch {
            pmm.free(page);
            failed = 3;
            break;
        };
        // The page before this one is free to be reused only now, when the
        // address has stopped meaning it on every CPU.
        if (previous) |old| pmm.free(old);
        previous = page;

        tlb_expect.store(value, .release);
        if (!tlbUntilAcked(value)) failed = 4; // every reader has read it: it is in their CPUs' TLBs
        tlb_expect.store(0, .release);
        if (!tlbUntilAcked(TLB_OFF)) failed = 5; // and now nobody touches the address
        if (vmm.unmap(vmm.kernel_root, SPARE_KERNEL_PAGE) != page) failed = 6;
        // What a stale translation would now read instead of the next value.
        @as(*volatile u64, @ptrCast(@alignCast(pmm.physToVirt(page)))).* = 0xDEAD_0000 + round;
        if (failed != 0) break;
    }
    tlb_stop.store(true, .release);
    waitForDone(&tlb_done, TLB_READERS, &done_queue);
    if (previous) |old| pmm.free(old);
    if (failed != 0) return failed;
    if (tlb_errors.load(.monotonic) != 0) return 7; // a reader saw a page that had been unmapped
    if (schedulingCpus() > 1 and @popCount(seen_cpus.load(.monotonic)) < 2) return 8;
    if (percpu.count() > 1 and ipi.requestsSent() < requests_before + ROUNDS) return 9;
    return if (untilFootprint(before)) 0 else 10;
}

/// Thread body for the `panic_smp` scenario: print without end.
fn chatter() void {
    while (true) kernel_root.print("chatter from thread {d}\n", .{thread.id()});
}

/// For the `panic_smp` scenario: start a thread for every CPU that prints
/// without end, and give them time to get going. Returns the number
/// started, or null if one could not be.
pub fn startChatter() ?usize {
    const n = percpu.count();
    for (0..n) |_| _ = thread.spawn(chatter, null) catch return null;
    timer.sleepTicks(5);
    return n;
}

// Process and scheduler lifecycle

/// Sleep until `p` has exited and its thread has been freed, so that the
/// caller's reference is the only one left. False if that takes more than
/// a few seconds.
fn untilTornDown(p: *const process.Process) bool {
    for (0..500) |_| {
        if (p.exit_code != null and p.root == 0 and @atomicLoad(u32, &p.refs, .monotonic) == 1) return true;
        timer.sleepTicks(1);
    }
    return false;
}

/// Sleep until only `count` process structures exist. False on timeout.
fn untilLive(count: usize) bool {
    for (0..500) |_| {
        if (process.liveCount() == count) return true;
        timer.sleepTicks(1);
    }
    return false;
}

var second_waiter_code: ?u64 = null;
var second_waiter_target: ?*process.Process = null;
var second_waiter_done: WaitQueue = .{};

/// Wait for the same process as the test thread does, with its own reference.
fn secondWaiter() void {
    const code = process.wait(second_waiter_target.?);
    _ = cpu.saveAndDisableInterrupts(); // restored when the thread exits
    const held = test_lock.acquire();
    defer test_lock.release(held);
    second_waiter_code = code;
    _ = second_waiter_done.wakeAll();
}

/// Check the lifetime of a process as seen by whoever started it: its exit
/// status is there however late it is asked for; its files are closed and
/// its memory freed when it exits, not when it is waited for; several
/// threads can wait for it; and nobody has to. Must be called with
/// interrupts on. Returns 0, or the number of the first failing check.
pub fn processWaiting() u32 {
    const before = footprint();
    const live = process.liveCount();
    const threads_alive = thread.spawnedCount() - thread.reapedCount();

    // Exited long before the wait. It opens 13 files and leaves them open.
    const early = process.spawnPath("/test/open_count", .{ .limits = .{ .max_files = 16 } }) catch return 1;
    if (process.liveCount() != live + 1) return 2;
    if (!untilTornDown(early)) return 3;
    if (early.exit_code != 13) return 4;
    for (early.files) |f| {
        if (f != null) return 5; // closed at exit
    }
    // All it still holds is the structure and its name: no pages, no stack.
    const zombie = footprint();
    if (zombie.pages != before.pages or zombie.stacks != before.stacks) {
        kernel_root.print("  process wait: before {any}, with the exited process {any}\n", .{ before, zombie });
        return 6;
    }
    if (zombie.heap_bytes <= before.heap_bytes) return 7;
    // Its thread was freed: it held a reference until then (the count of
    // every thread is moved by a kernel thread started meanwhile, an I/O
    // thread of the page cache).
    if (early.thread_count != 0 or @atomicLoad(u32, &early.refs, .monotonic) != 1) return 8;
    if (early.refs != 1 or early.parent != null) return 9;
    if (process.wait(early) != 13) return 10; // returns at once
    if (process.liveCount() != live or !footprint().eql(before)) return 11;

    // Two threads wait for one process; both get the status.
    const shared = process.spawnPath("/test/open_count", .{ .limits = .{ .max_files = 7 } }) catch return 12;
    process.retain(shared);
    second_waiter_code = null;
    second_waiter_target = shared;
    {
        const irq = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(irq);
        _ = thread.spawn(secondWaiter, null) catch return 13;
        if (process.wait(shared) != 4) return 14;
        const held = test_lock.acquire();
        defer test_lock.release(held);
        while (second_waiter_code == null) second_waiter_done.wait(&test_lock);
    }
    if (second_waiter_code != 4) return 15;
    if (!untilLive(live)) return 16;

    // Nobody waits: the reference is given up while it runs, and it is
    // freed when it ends.
    const detached = process.spawnPath("/test/hello", .{}) catch return 17;
    process.release(detached);
    if (process.liveCount() != live + 1) return 18;
    if (!untilLive(live)) return 19;

    timer.sleepTicks(1);
    if (thread.spawnedCount() - thread.reapedCount() != threads_alive) return 20;
    return if (footprint().eql(before)) 0 else 21;
}

/// A process structure that stands in for a parent in the tests that need
/// to see what is counted against one. One test at a time uses it.
var stand_in_process: process.Process = .{ .root = 0, .entry = 0, .name = "stand-in" };

/// Check what happens when a parent exits before its child: the child is
/// handed to its grandparent, the counts of descendants stay right, and the
/// child still exits cleanly. A stand-in grandparent shows the counts.
/// Returns 0, or the number of the first failing check.
pub fn orphanedChild() u32 {
    const before = footprint();
    const live = process.liveCount();
    // A static: a process structure is too large for a kernel stack frame.
    const grandparent = &stand_in_process;
    grandparent.* = .{ .root = 0, .entry = 0, .name = "test grandparent" };

    // Parent and child each wait for a key; the parent has waited longer,
    // so the first key is its, and it exits first.
    rawTerminal();
    const parent = process.spawnPath("/test/getchar", .{ .parent = grandparent }) catch return 1;
    if (!untilCount(tty.waitingReaders, 1)) return 13;
    const child = process.spawnPath("/test/getchar", .{ .parent = parent }) catch return 2;
    if (!untilCount(tty.waitingReaders, 2)) return 13;
    if (grandparent.descendants != 2 or parent.descendants != 1 or
        grandparent.first_child != parent or parent.first_child != child or child.parent != parent) return 3;

    tty.inject("p");
    // The parent stays in the grandparent's list as a zombie until it is
    // collected, as `wait4` would.
    process.retain(parent);
    if (process.wait(parent) != 'p') return 4;
    process.reap(parent);
    process.release(parent); // `parent` is gone after this
    // The child is still running, and is now the grandparent's.
    if (child.exit_code != null) return 5; // it should have outlived its parent
    if (child.parent != grandparent) return 6;
    if (grandparent.first_child != child or child.next_sibling != null) return 7;
    if (grandparent.descendants != 1) return 8;

    tty.inject("k");
    process.retain(child);
    if (process.wait(child) != 'k') return 9;
    process.reap(child);
    process.release(child);
    tty.reset();
    if (grandparent.descendants != 0 or grandparent.first_child != null) return 10;
    if (!untilLive(live)) return 11;
    timer.sleepTicks(1);
    return if (footprint().eql(before)) 0 else 12;
}

/// Start and end processes many times in every way there is: waited for at
/// once, waited for late, in reverse order, never waited for, killed by a
/// fault, and failing to start for several reasons. Afterwards no process,
/// thread, stack, page or heap byte is left over, and every thread that
/// was created has been reaped. `rounds` is the number of repetitions.
/// Returns 0, or the number of the first failing check.
pub fn lifecycleStress(rounds: usize) u32 {
    const before = footprint();
    const live = process.liveCount();
    const threads_alive = thread.spawnedCount() - thread.reapedCount();
    const switches = thread.switchCount();

    for (0..rounds) |round| {
        // Waited for at once.
        if (runProgram("/test/entry_regs") != 0) return 1;
        // Two at a time, collected in reverse order: the first has usually
        // exited long before it is waited for.
        const a = process.spawnPath("/test/entry_regs", .{}) catch return 2;
        const b = process.spawnPath("/test/open_count", .{ .limits = .{ .max_files = 16 } }) catch return 3;
        if (process.wait(b) != 13) return 4;
        if (process.wait(a) != 0) return 5;
        // Never waited for.
        const detached = process.spawnPath("/test/entry_regs", .{}) catch return 6;
        process.release(detached);
        // A child that starts children of its own.
        if (runProgramLimited("/test/run_many", .{ .max_descendants = 1 }) != 8) return 7;
        // Starts that fail: no such file, not a program, over a limit.
        if (runProgram("/does/not/exist") != null) return 8;
        if (runProgram("/etc/motd") != null) return 9;
        if (spawnError("/test/hello", .{ .max_pages = 6 }) == null) return 10;
        // Killed by the kernel (one in ten rounds: each prints a fault report).
        if (round % 10 == 0 and runProgram("/test/div_zero") != process.EXIT_KILLED) return 11;
        // A chain that is cut off by a limit, each parent waiting on its child.
        if (round % 5 == 0 and runProgramLimited("/test/recurse", .{ .max_descendants = 3 }) != 103) return 12;
    }

    if (!untilLive(live)) return 13; // the detached ones have finished too
    timer.sleepTicks(1);
    if (thread.spawnedCount() - thread.reapedCount() != threads_alive) return 14; // every thread reaped
    if (thread.switchCount() == switches) return 15;
    if (!pmm.consistent()) return 16;
    return if (footprint().eql(before)) 0 else 17;
}

/// Turn interrupts on for a test that needs to be preempted or to see
/// interrupt state change. The test thread otherwise runs with them off.
/// Returns what to pass to `restoreInterrupts`.
pub fn enableInterrupts() u64 {
    const flags = cpu.readFlags();
    asm volatile ("sti");
    return flags;
}

/// Put the interrupt state back as `enableInterrupts` found it.
pub fn restoreInterrupts(flags: u64) void {
    if (flags & RFLAGS_IF == 0) asm volatile ("cli");
}

/// Turn interrupts off and return the flags they were in, for
/// `interruptsBack`: a case that counts what it allocates on its CPU
/// (`pmm.takenHere`, `heap.statsHere`) runs so, and nothing else runs on
/// the CPU meanwhile.
pub fn interruptsOff() u64 {
    return cpu.saveAndDisableInterrupts();
}

/// Put the interrupt state back as `interruptsOff` found it.
pub fn interruptsBack(flags: u64) void {
    cpu.restoreInterrupts(flags);
}

// Further hardening

var random_buf: [64 * 1024]u8 = undefined;

/// Check the kernel's random-number generator: it is seeded (from the CPU
/// where there is one), its output does not repeat and is balanced, bounded
/// values are in bounds and cover their range, and a seed from timing alone
/// still differs between two takes. Returns 0, or the number of the first
/// failing check.
pub fn randomChecks() u32 {
    if (!random.isReady()) return 1;
    // QEMU's `max` CPU has RDRAND and RDSEED; the boot log names the source.
    const leaf1 = cpu.cpuid(1, 0);
    if (random.hardwareSeeded() != (leaf1.ecx & (1 << 30) != 0 or cpu.cpuid(7, 0).ebx & (1 << 18) != 0)) return 2;

    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    random.bytes(&a);
    random.bytes(&b);
    if (std.mem.eql(u8, &a, &b) or std.mem.allEqual(u8, &a, a[0])) return 3;

    // 524 288 bits: half of them set, give or take (standard deviation 362).
    random.bytes(&random_buf);
    var ones: usize = 0;
    var seen: [256]bool = @splat(false);
    for (&random_buf) |byte| { // by reference: a copy would be 64 KiB of stack
        ones += @popCount(byte);
        seen[byte] = true;
    }
    if (ones < 262_144 - 3000 or ones > 262_144 + 3000) return 4;
    if (!std.mem.allEqual(bool, &seen, true)) return 5;

    // Bounded values: always below the bound, and every value of a small
    // range turns up.
    if (random.below(1) != 0) return 6;
    var hit: [10]bool = @splat(false);
    for (0..2000) |_| {
        const v = random.below(10);
        if (v >= 10) return 7;
        hit[v] = true;
    }
    if (!std.mem.allEqual(bool, &hit, true)) return 8;
    for ([_]u64{ 2, 3, 1 << 22, (1 << 63) + 12345, std.math.maxInt(u64) }) |bound| {
        for (0..50) |_| {
            if (random.below(bound) >= bound) return 9;
        }
    }
    if (random.int(u64) == random.int(u64)) return 10;

    // More than a megabyte has been produced by now, so the generator has
    // gone back to the hardware at least once; it must simply keep working.
    for (0..20) |_| random.bytes(&random_buf);
    random.addEntropy("anything at all");
    random.bytes(&a);
    random.bytes(&b);
    if (std.mem.eql(u8, &a, &b)) return 11;

    // Without RDSEED and RDRAND the seed rests on timing; two takes differ.
    const t1 = random.timingOnlyOutput();
    const t2 = random.timingOnlyOutput();
    if (std.mem.eql(u8, &t1, &t2)) return 12;

    // Interrupts (here the timer's, on every CPU) are mixed in: within a
    // few seconds some CPU has seen enough of them when it draws.
    const mixes = random.interrupt_mixes.load(.monotonic);
    var waited: u64 = 0;
    while (random.interrupt_mixes.load(.monotonic) == mixes) : (waited += 1) {
        if (waited > 3 * timer.HZ) return 13;
        timer.sleepTicks(1);
        random.bytes(&a);
    }
    return 0;
}

/// Check that freed memory is poisoned and that memory for user programs
/// is zeroed: a freed heap block and a freed page hold the poison bytes,
/// and `allocZeroed` hands out zeroes even for a page that was just full
/// of something else. Returns 0, or the number of the first failing check.
pub fn poisonAndZero() u32 {
    if (!heap.poison or !pmm.poison) return 1; // always on in the test kernel
    const flags = cpu.saveAndDisableInterrupts(); // nothing else may allocate in between
    defer cpu.restoreInterrupts(flags);

    // Heap: after the 16 bytes the free list uses, a freed block is poison.
    const block = heap.allocator.alloc(u8, 256) catch return 2;
    @memset(block, 0x77);
    const where = block.ptr;
    heap.allocator.free(block);
    for (where[16..256]) |byte| {
        if (byte != heap.POISON) return 3;
    }
    // Taking it again finds the poison intact (no panic) and gives the same block.
    const again = heap.allocator.alloc(u8, 256) catch return 4;
    if (again.ptr != where) return 5;
    heap.allocator.free(again);

    // Pages: a freed page is poison from end to end.
    const page = pmm.alloc() orelse return 6;
    const bytes = pmm.physToVirt(page)[0..pmm.PAGE_SIZE];
    @memset(bytes, 0x77);
    pmm.free(page);
    if (!std.mem.allEqual(u8, bytes, pmm.POISON)) return 7;
    // A poisoned pointer is not a canonical address: following it faults.
    const as_pointer = std.mem.readInt(u64, bytes[0..8], .little);
    if (as_pointer >> 47 == 0 or as_pointer >> 47 == 0x1FFFF) return 8;

    // The same page again, for a user: all zero.
    const zeroed = pmm.allocZeroed() orelse return 9;
    if (zeroed != page) return 10; // the allocator starts at the lowest free page
    if (!std.mem.allEqual(u8, bytes, 0)) return 11;
    pmm.free(zeroed);
    return 0;
}

/// Check that poisoning a large heap block costs a bounded amount: a
/// block up to `heap.POISON_ALL_MAX` is poisoned all through when freed,
/// a larger one only at its ends, and taking a large block from the free
/// list checks no more than its ends (and fills nothing again). TCP's
/// 64 KiB buffers had 64 KiB filled at every free and read at every
/// allocation, and what was left of the chunk a block was cut from was
/// filled again, as much as most of the heap. The cost is this CPU's
/// (`heap.poisonBytesHere`, interrupts off): another CPU's frees meanwhile
/// are not this case's. And what is poisoned is checked: a byte written
/// after the free in a block up to the limit, or in the ends of a larger
/// one, is found when the block is handed out again
/// (`heap.writeAfterFreeFound`), also a small block freed beside a large
/// one. Returns 0, or the number of the first failing check.
pub fn poisonBounded() u32 {
    if (!heap.poison) return 1; // always on in the test kernel
    const flags = cpu.saveAndDisableInterrupts(); // nothing else may allocate in between
    defer cpu.restoreInterrupts(flags);
    const BIG = 64 * 1024;
    const EDGE = heap.POISON_EDGE;
    const a: std.mem.Alignment = .@"16";

    // Up to the limit: poison all through.
    const mid = heap.allocator.rawAlloc(heap.POISON_ALL_MAX, a, 0) orelse return 2;
    @memset(mid[0..heap.POISON_ALL_MAX], 0x77);
    heap.allocator.rawFree(mid[0..heap.POISON_ALL_MAX], a, 0);
    for (mid[16..heap.POISON_ALL_MAX]) |byte| {
        if (byte != heap.POISON) return 3;
    }

    // Larger: its ends, not its middle.
    const big = heap.allocator.rawAlloc(BIG, a, 0) orelse return 4;
    @memset(big[0..BIG], 0x77);
    var before = heap.poisonBytesHere();
    heap.allocator.rawFree(big[0..BIG], a, 0);
    if (heap.poisonBytesHere() - before > 2 * EDGE + 2 * 16) return 5; // the ends, and headers merged away
    for (big[16..EDGE]) |byte| {
        if (byte != heap.POISON) return 6;
    }
    for (big[BIG - EDGE .. BIG]) |byte| {
        if (byte != heap.POISON) return 7;
    }
    if (big[BIG / 2] != 0x77) return 8;

    // Taken again (the block just freed fits, so the heap does not grow):
    // at most its ends are checked, and nothing is filled.
    before = heap.poisonBytesHere();
    const again = heap.allocator.rawAlloc(BIG, a, 0) orelse return 9;
    const cost = heap.poisonBytesHere() - before;
    heap.allocator.rawFree(again[0..BIG], a, 0);
    if (cost > 2 * EDGE) return 10;

    // What is poisoned is checked: all of a block up to the limit, the
    // ends of a larger one, not its middle.
    if (heap.writeAfterFreeFound(0, heap.POISON_ALL_MAX, heap.POISON_ALL_MAX / 2) != true) return 11;
    if (heap.writeAfterFreeFound(0, BIG, 24) != true) return 12;
    if (heap.writeAfterFreeFound(0, BIG, BIG - 8) != true) return 13;
    if (heap.writeAfterFreeFound(0, BIG, BIG / 2) != false) return 14;
    // A small block freed right after a large one, and merged with it:
    // still checked all through, the large one's middle aside.
    if (heap.writeAfterFreeFound(BIG, 4096, 2048) != true) return 15;
    return 0;
}

/// Fill every free page with a pattern (by taking them all and giving them
/// back), so a page that reaches a program without being cleared is noticed.
pub fn dirtyFreeMemory() void {
    _ = drainMemory(0);
    var page = drained_head;
    while (page != 0) {
        const bytes = pmm.physToVirt(page)[0..pmm.PAGE_SIZE];
        const next = std.mem.readInt(u64, bytes[0..8], .little);
        @memset(bytes[8..], 0xA5);
        page = next;
    }
    releaseDrained(); // with poisoning on, freeing fills them again; either way, not zero
}

// A value in kernel memory that the user-copy routines must never give out,
// and one they must never overwrite.
var clamp_secret: u64 = 0x5EC2_E75E_C2E7_5EC2;
var clamp_target: u64 = 0x7A26_E77A_26E7_7A26;

/// Check the speculation guards: the branch-free index clamp gives the
/// index inside the bounds and 0 outside, for every boundary; and the
/// user-copy routines clamp the user address the same way, so that even
/// called without the range check (which is what a mispredicted check
/// amounts to) they cannot read or write kernel memory: an address outside
/// user space is treated as address 0, and the copy fails. Returns 0, or the
/// number of the first failing check.
pub fn speculationGuards() u32 {
    const cases = [_]struct { i: usize, len: usize, want: usize }{
        .{ .i = 0, .len = 16, .want = 0 },
        .{ .i = 1, .len = 16, .want = 1 },
        .{ .i = 15, .len = 16, .want = 15 },
        .{ .i = 16, .len = 16, .want = 0 }, // one past the end
        .{ .i = 17, .len = 16, .want = 0 },
        .{ .i = std.math.maxInt(usize), .len = 16, .want = 0 },
        .{ .i = 1 << 63, .len = 16, .want = 0 }, // "negative"
        .{ .i = 0, .len = 0, .want = 0 },
        .{ .i = 5, .len = 0, .want = 0 },
        .{ .i = 0, .len = 1, .want = 0 },
        .{ .i = std.math.maxInt(usize) - 1, .len = std.math.maxInt(usize), .want = std.math.maxInt(usize) - 1 },
        .{ .i = std.math.maxInt(usize), .len = std.math.maxInt(usize), .want = 0 },
    };
    for (cases, 1..) |c, n| {
        // Through a volatile load, so the compiler cannot work the answer out itself.
        var i = c.i;
        var len = c.len;
        const pi: *volatile usize = &i;
        const pl: *volatile usize = &len;
        if (nospec.index(pi.*, pl.*) != c.want) return @intCast(n);
    }

    const flags = cpu.saveAndDisableInterrupts(); // one address space throughout
    defer cpu.restoreInterrupts(flags);
    const end = kernel_root.kernel.user_range.USER_END;
    var buf: u64 = 0x1111_1111_1111_1111;
    const buf_addr = @intFromPtr(&buf);
    const pbuf: *volatile u64 = &buf;
    const psecret: *volatile u64 = &clamp_secret;
    const ptarget: *volatile u64 = &clamp_target;
    const secret = psecret.*;
    const target = ptarget.*;

    // Reading from kernel addresses: readable memory, yet the copy fails
    // and brings nothing back.
    const kernel_sources = [_]u64{
        @intFromPtr(&clamp_secret), // kernel data
        @intFromPtr(pmm.physToVirt(vmm.kernel_root)), // the direct map
        end, // the first address that is not the user's
        end + 1,
        0xFFFF_8000_0000_0000,
        std.math.maxInt(u64) - 7,
    };
    for (kernel_sources, 0..) |src, n| {
        if (usercopy.copyFromUser(buf_addr, src, 8)) return 20 + @as(u32, @intCast(n));
        if (pbuf.* != 0x1111_1111_1111_1111) return 30 + @as(u32, @intCast(n));
    }
    // Writing to a kernel address: writable memory, yet nothing is written.
    if (usercopy.copyToUser(@intFromPtr(&clamp_target), buf_addr, 8)) return 40;
    if (ptarget.* != target or psecret.* != secret) return 41;
    if (usercopy.copyToUser(end, buf_addr, 8)) return 42;
    // An empty copy touches nothing, wherever it points.
    if (!usercopy.copyFromUser(buf_addr, @intFromPtr(&clamp_secret), 0)) return 43;
    if (!usercopy.copyToUser(end, buf_addr, 0)) return 44;
    // The last user address is not clamped away: it is simply not mapped.
    if (usercopy.copyFromUser(buf_addr, end - 8, 8)) return 45;
    // The user-access window is closed after every one of these.
    if (cpu.readFlags() & (1 << 18) != 0) return 46; // RFLAGS.AC
    return 0;
}

/// Check the Meltdown decision made at boot against this CPU: the kernel
/// is running, so either the CPU is not affected or the build allows it.
/// Returns 0, or the number of the first failing check.
pub fn meltdownDecision() u32 {
    const info = meltdown.thisCpu();
    if (meltdown.cpuAffected() != meltdown.affected(info)) return 1;
    // The test runs under QEMU's emulated CPU or a current host CPU;
    // neither is affected. (An affected one would not have booted.)
    if (meltdown.cpuAffected()) return 2;
    const fm = meltdown.familyModel(cpu.cpuid(1, 0).eax);
    if (fm.family != info.family or fm.model != info.model) return 3;
    return 0;
}

/// Check address randomization of user stacks: each new process gets a
/// page-aligned stack top somewhere in the 16 GiB range, a different one
/// nearly every time, and starts with a stack pointer on a 16-byte
/// boundary a varying distance below it, within the top page; with
/// randomization off, the stack is at the fixed top and the distance is
/// always the same. Returns 0, or the number of the first
/// failing check.
pub fn stackRandomization() u32 {
    const flags = cpu.saveAndDisableInterrupts(); // read each process before it runs
    defer cpu.restoreInterrupts(flags);
    var tops: [24]u64 = undefined;
    var offsets_differ = false;
    var first_offset: u64 = 0;
    for (&tops, 0..) |*top, n| {
        const p = process.spawnPath("/test/entry_regs", .{}) catch return 1;
        top.* = p.stack_top;
        const offset = p.stack_top - p.entry_rsp;
        const range = process.STACK_RANDOM_PAGES * pmm.PAGE_SIZE;
        const ok = p.stack_top % pmm.PAGE_SIZE == 0 and
            p.stack_top <= process.STACK_TOP_MAX and p.stack_top > process.STACK_TOP_MAX - range and
            p.entry_rsp % 16 == 0 and offset >= 16 and offset < pmm.PAGE_SIZE and
            vmm.translate(p.root, p.stack_top - 1) != null and vmm.translate(p.root, p.stack_top) == null;
        if (n == 0) first_offset = offset else if (offset != first_offset) offsets_differ = true;
        if (process.wait(p) != 0) return 2; // the program runs with that stack
        if (!ok) return 3;
    }
    // 24 draws from four million positions: two of them the same comes by
    // chance once in some 15 000 runs (276 pairs, each 1 in 2^22), so
    // one such pair is allowed; a second (some 2 in a billion) is a
    // broken generator, which repeats far more than that.
    var repeats: usize = 0;
    for (tops, 0..) |a, i| {
        for (tops[0..i]) |b| {
            if (a == b) repeats += 1;
        }
    }
    if (repeats > 1) return 4;
    if (!offsets_differ) return 5;
    // They are spread over the range, not bunched at one end.
    var low: u64 = std.math.maxInt(u64);
    var high: u64 = 0;
    for (tops) |t| {
        low = @min(low, t);
        high = @max(high, t);
    }
    if (high - low < 1 << 30) return 6; // 24 draws spanning under 1 GiB of 16

    var fixed_rsp: [2]u64 = undefined;
    for (&fixed_rsp) |*rsp| {
        const fixed = process.spawnPath("/test/entry_regs", .{ .randomize = false }) catch return 7;
        rsp.* = fixed.entry_rsp;
        const fixed_ok = fixed.stack_top == process.STACK_TOP_MAX and fixed.entry_rsp % 16 == 0 and fixed.entry_rsp < process.STACK_TOP_MAX;
        if (process.wait(fixed) != 0) return 8;
        if (!fixed_ok) return 9;
    }
    return if (fixed_rsp[0] == fixed_rsp[1]) 0 else 10;
}

/// How far the kernel was loaded from its link address.
pub fn kernelSlide() u64 {
    return backtrace.slide();
}

/// Check that the kernel runs correctly wherever it was loaded: the slide
/// is a whole number of pages inside the top 2 GiB, code and data are where
/// the slide says, and symbol lookup takes it into account. Returns 0, or
/// the number of the first failing check.
pub fn kernelRelocation() u32 {
    const slide = backtrace.slide();
    if (slide % pmm.PAGE_SIZE != 0) return 1;
    if (slide >= 0x8000_0000) return 2; // beyond the top 2 GiB
    const here = @intFromPtr(&kernelRelocation);
    // The image is near the top of the address space: compare distances, since
    // "base + 64 MiB" does not fit in 64 bits when the slide is large.
    if (here < backtrace.LINK_BASE + slide or here - (backtrace.LINK_BASE + slide) >= 64 * 1024 * 1024) return 3;
    // A function's own address is found under its own name.
    const sym = backtrace.symbolize(here) orelse return 4;
    if (sym.offset != 0 or !std.mem.endsWith(u8, sym.name, "kernelRelocation")) return 5;
    // Pointers stored in data (relocated by the bootloader) agree with
    // addresses computed by code (relative to the instruction pointer).
    const stored: *const volatile *const fn () u32 = &relocated_pointer;
    if (@intFromPtr(stored.*) != here) return 6;
    return 0;
}

/// A pointer in initialized data: the linker cannot know its final value,
/// so the bootloader has to fix it up when it moves the kernel.
var relocated_pointer: *const fn () u32 = &kernelRelocation;

/// For the `use_after_free` scenario: write to a heap block after freeing
/// it, then allocate again. The allocator must notice and panic.
pub noinline fn writeAfterFree() void {
    const block = heap.allocator.alloc(u8, 128) catch return;
    const stale = block.ptr;
    heap.allocator.free(block);
    stale[64] = 0x42; // the bug
    const again = heap.allocator.alloc(u8, 128) catch return;
    heap.allocator.free(again);
}

// Review follow-ups (docs/research.md, "Code review"): idling, global mappings, address spaces of kernel
// threads, and what in the kernel is writable.

const PTE_PRESENT: u64 = vmm.PRESENT;

/// A kernel address nothing else maps, for `kernelTlbFlush`.
const SPARE_KERNEL_PAGE: u64 = 0xFFFF_B000_0010_0000;

var hog_done: usize = 0;
var hog_halts: usize = 0;
/// Turns the idle thread of the hog's CPU took while the hog ran there.
var hog_idle_turns: u64 = 0;
/// How long the CPU-bound thread of `idleChecks` runs: several time slices.
const HOG_NS = 200_000_000;

/// Kernel thread for `idleChecks`: use the CPU for `HOG_NS` without ever
/// blocking, and note how often the CPU was halted in that time, and how
/// often its CPU switched to its idle thread (which another thread of the
/// kernel taking a turn is not, and which a halt would not show where the
/// idle thread spins).
fn hogWorker() void {
    const halts = thread.haltCount();
    const on = blk: {
        const flags = cpu.saveAndDisableInterrupts();
        defer cpu.restoreInterrupts(flags);
        break :blk percpu.current();
    };
    const idle: *thread.Thread = @ptrCast(@alignCast(on.idle_thread.?));
    const idle_before = @atomicLoad(u64, &idle.slices, .acquire);
    const until = clock.nanos() + HOG_NS;
    while (clock.nanos() < until) {}
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    hog_halts = thread.haltCount() - halts;
    // (Moved to another CPU, the first may rightly have idled after.)
    hog_idle_turns = if (percpu.current() == on) @atomicLoad(u64, &idle.slices, .acquire) - idle_before else 0;
    signalDone(&hog_done, &done_queue);
}

var retired_started = false;
var retired_returned = false;

/// Kernel thread for `idleChecks`: retire, as the boot thread does.
fn retiredWorker() void {
    retired_started = true;
    thread.retire();
    retired_returned = true; // unreachable: `retire` never returns
}

/// Check that the CPU is never left idle while a thread could run, and
/// sleeps when none can.
///
/// A thread retires for good, as the boot thread of the normal kernel does
/// once the system is up. Then, with this thread blocked, one CPU-bound
/// thread is the only thing that can run: over several time slices, and
/// from its start to this thread running again, the CPU must never be
/// halted (an idle thread that took turns would). Finally, with nothing
/// ready at all, the CPU does halt. Returns 0, or the number of the first
/// failing check.
///
/// The retired thread and its stack stay for the rest of the run: that is
/// what retiring means.
pub fn idleChecks() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);

    retired_started = false;
    const retired = thread.spawn(retiredWorker, null) catch return 1;
    // Let it run up to its `block`: here, or on an idle CPU it was given
    // to, which may still be on its way there when this one looks again.
    const until = clock.nanos() + 5 * std.time.ns_per_s;
    while (@atomicLoad(thread.State, &retired.state, .seq_cst) != .blocked and clock.nanos() < until) {
        thread.yield();
        std.atomic.spinLoopHint();
    }
    if (!retired_started or retired.state != .blocked or retired.link != .none) return 2;
    alive_at_start += 1; // it stays: `quiesce` is not to wait for it

    hog_done = 0;
    const halts_before = thread.haltCount();
    _ = thread.spawn(hogWorker, null) catch return 3;
    {
        // (Not `waitForDone`, whose `quiesce` may sleep.)
        const held = test_lock.acquire();
        defer test_lock.release(held);
        while (hog_done < 1) done_queue.wait(&test_lock);
    }
    // It started at once, and this thread ran again once it was done:
    // from the spawn to here the CPU never halted. (Not "within a tick of
    // its own run time" by the clock, which a virtual CPU the host holds
    // up makes longer; nor "never switched away from": the page cache's
    // worker, TCP's thread or the heap's keeper may take a turn on this
    // CPU, which is not idling. Never switched to its idle thread, which
    // is.)
    const halts_window = thread.haltCount() - halts_before;
    quiesce();
    if (hog_halts != 0) return 5; // the CPU slept while the thread was ready
    if (hog_idle_turns != 0) return 4; // its CPU went to its idle thread while it was ready
    if (halts_window != 0) return 6;
    if (retired.state != .blocked or retired_returned) return 7; // it never ran again

    // Nothing is ready now: sleeping halts the CPU instead of spinning.
    const halts = thread.haltCount();
    timer.sleepTicks(3);
    if (thread.haltCount() == halts) return 8;
    if (retired.state != .blocked or retired_returned) return 9;
    return 0;
}

/// The leaf entry that maps `addr` in the kernel's page tables, or 0.
fn kernelLeaf(addr: u64) u64 {
    return vmm.leafEntry(vmm.kernel_root, addr) orelse 0;
}

/// Check that kernel mappings are global and user mappings are not: CR4.PGE
/// is on; code, constants, data, the heap, a kernel stack and the direct
/// map all have the global bit, in the kernel's page tables and seen from
/// another address space; a user page has not, even if the caller asks for
/// it. Returns 0, or the number of the first failing check.
pub fn globalMappings() u32 {
    if (cpu.readCr4() & (1 << 7) == 0) return 1; // CR4.PGE
    const block = heap.allocator.alloc(u8, 64) catch return 2;
    defer heap.allocator.free(block);
    const stack = thread.current().stack orelse return 3;
    const page = pmm.alloc() orelse return 4;
    defer pmm.free(page);
    const kernel_addrs = [_]u64{
        @intFromPtr(&globalMappings), // code
        @intFromPtr("a string constant".ptr), // read-only data
        @intFromPtr(&hog_done), // data
        @intFromPtr(block.ptr), // heap
        @intFromPtr(stack.ptr), // kernel stack
        @intFromPtr(pmm.physToVirt(page)), // direct map
    };
    for (kernel_addrs, 0..) |addr, n| {
        const e = kernelLeaf(addr);
        if (e & PTE_PRESENT == 0 or e & vmm.GLOBAL == 0) return 10 + @as(u32, @intCast(n));
    }

    const root = vmm.createAddressSpace() catch return 5;
    defer vmm.destroyAddressSpace(root);
    for (kernel_addrs, 0..) |addr, n| {
        if (vmm.leafEntry(root, addr) != kernelLeaf(addr)) return 20 + @as(u32, @intCast(n));
    }
    const user_page = pmm.allocZeroed() orelse return 6;
    vmm.map(root, VM_A, user_page, USER_RW | vmm.GLOBAL, false) catch {
        pmm.free(user_page);
        return 7;
    };
    const user_leaf = vmm.leafEntry(root, VM_A) orelse return 8;
    if (user_leaf & vmm.GLOBAL != 0) return 9;
    return 0;
}

/// Check that `unmap` flushes a kernel address from the TLB although the
/// entry is global: after a page has been read through its mapping,
/// unmapping it and mapping another page there shows the new page, also
/// after loading another address space in between (which keeps global
/// entries). Returns 0, or the number of the first failing check.
///
/// Its last check counts pages, with those of the kernel's own pools
/// (`pagesBesidePools`): the heap's keeper may grow it on another CPU
/// while this runs (it did, by 24 pages, once the directories of /tmp
/// kept times and the heap was fuller at this point: free pages alone
/// then failed the check in every run of the whole suite).
pub fn kernelTlbFlush() u32 {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const start = pagesBesidePools();
    const p1 = pmm.alloc() orelse return 1;
    const p2 = pmm.alloc() orelse return 2;
    const root = vmm.createAddressSpace() catch return 3;
    const previous = vmm.loadedRoot();
    pmm.physToVirt(p1)[0] = 0x11;
    pmm.physToVirt(p2)[0] = 0x22;
    const here: *volatile u8 = @ptrFromInt(SPARE_KERNEL_PAGE);
    const kernel_rw = vmm.WRITABLE | vmm.NX;

    var failed: u32 = 0;
    for (0..50) |round| {
        vmm.map(vmm.kernel_root, SPARE_KERNEL_PAGE, p1, kernel_rw, false) catch return 4;
        if (kernelLeaf(SPARE_KERNEL_PAGE) & vmm.GLOBAL == 0) failed = 5;
        if (here.* != 0x11) failed = 6; // now cached in the TLB, as a global entry
        if (round % 2 == 1) vmm.loadRoot(root); // a CR3 load keeps it there
        if (here.* != 0x11) failed = 7;
        if (vmm.unmap(vmm.kernel_root, SPARE_KERNEL_PAGE) != p1) failed = 8;
        vmm.map(vmm.kernel_root, SPARE_KERNEL_PAGE, p2, kernel_rw, false) catch return 9;
        if (here.* != 0x22) failed = 10; // a stale entry would read 0x11
        here.* = 0x33; // and a write goes to the new page
        if (pmm.physToVirt(p2)[0] != 0x33 or pmm.physToVirt(p1)[0] != 0x11) failed = 11;
        pmm.physToVirt(p2)[0] = 0x22;
        if (vmm.unmap(vmm.kernel_root, SPARE_KERNEL_PAGE) != p2) failed = 12;
        if (round % 2 == 1) vmm.loadRoot(previous);
        if (failed != 0) break;
    }
    vmm.loadRoot(previous);
    vmm.destroyAddressSpace(root);
    pmm.free(p1);
    pmm.free(p2);
    if (failed != 0) return failed;
    if (kernelLeaf(SPARE_KERNEL_PAGE) != 0) return 14;
    const end = pagesBesidePools();
    if (end != start) kernel_root.print("  pages free with the kernel's pools': {d} -> {d}\n", .{ start, end });
    return if (end == start) 0 else 13;
}

/// Check which address space a kernel thread runs on. This thread (a kernel
/// thread) takes turns with a process for many switches: CR3 is loaded once
/// when the process first runs and never again while the two alternate,
/// because this thread keeps the process's address space loaded. When the
/// process has exited, its address space is still the loaded one; tearing
/// it down switches to the kernel's own page tables first. So the whole run
/// costs exactly two CR3 loads. Returns 0, or the number of the first
/// failing check.
pub fn kernelThreadAddressSpace() u32 {
    if (cpu.readCr3() & ~@as(u64, 0xFFF) != vmm.loadedRoot()) return 1;
    settle(); // (`pagesBesidePools`: nothing of an earlier case still on its way out)
    const pages = pagesBesidePools();
    const loads = vmm.rootLoads();
    const switches = thread.switchCount();
    // `/test/fpu` gives up the CPU with `sched_yield` 300 times and is preempted
    // by the timer a few times more; this thread takes every one of those turns.
    const p = process.spawnPath("/test/fpu", .{}) catch return 2;
    const root = p.root;
    var saw_process_root = false;
    while (true) {
        const flags = cpu.saveAndDisableInterrupts();
        const done = p.exit_code != null;
        // Whenever this thread runs after the process has, the process's
        // address space is what is loaded, in CR3 itself too.
        if (!done and vmm.loadedRoot() == root and cpu.readCr3() & ~@as(u64, 0xFFF) == root) saw_process_root = true;
        cpu.restoreInterrupts(flags);
        if (done) break;
        thread.yield();
    }
    const round_trips = (thread.switchCount() - switches) / 2;
    const loaded = vmm.rootLoads() - loads;
    if (process.wait(p) != 0) return 3;
    if (round_trips < 100) return 4; // too few switches to show anything
    if (!saw_process_root) return 5;
    if (loaded != 2) return 6; // into the process once, and away from it at teardown
    // The dead process's address space is gone and no longer loaded.
    if (vmm.loadedRoot() != vmm.kernel_root or cpu.readCr3() & ~@as(u64, 0xFFF) != vmm.kernel_root) return 7;
    // Its pages are back: counted with what the heap and the kept stacks
    // hold, since its way back to user mode may grow the heap (`keepAhead`)
    // and its kernel stack is kept for the next thread.
    settle();
    return if (pagesBesidePools() == pages) 0 else 8;
}

extern const __text_start: u8;
extern const __data_start: u8;

/// Walk the page table at `phys` (`level` 3 = PML4 ... 0 = PT) and count
/// the leaf entries that are writable and executable at once. `first` and
/// `last` select the entries of this table to look at.
fn writableExecutable(phys: u64, level: u6, first: usize, last: usize) usize {
    const entries: *const [512]u64 = @ptrCast(@alignCast(pmm.physToVirt(phys)));
    var n: usize = 0;
    for (entries[first..last]) |e| {
        if (e & PTE_PRESENT == 0) continue;
        if (level == 0 or e & vmm.HUGE != 0) {
            if (e & vmm.WRITABLE != 0 and e & vmm.NX == 0) n += 1;
        } else n += writableExecutable(e & 0x000F_FFFF_FFFF_F000, level - 1, 0, 512);
    }
    return n;
}

/// The address at which the direct map shows the physical page behind the
/// kernel address `addr`.
fn directMapAlias(addr: u64) ?u64 {
    const phys = vmm.translate(vmm.kernel_root, addr) orelse return null;
    return @intFromPtr(pmm.physToVirt(phys));
}

/// Check what in the kernel can be written: code and constants cannot, and
/// neither can the tables of addresses the bootloader relocated (the heap's
/// table of functions is one); data can and is not executable. The same
/// holds at the addresses where the direct map shows those physical pages.
/// No kernel mapping at all is writable and executable. Returns 0, or the
/// number of the first failing check.
pub fn kernelWriteProtection() u32 {
    const W = vmm.WRITABLE;
    const text = @intFromPtr(&kernelWriteProtection);
    const rodata = @intFromPtr("a string constant".ptr);
    const relocated = @intFromPtr(heap.allocator.vtable);
    const data = @intFromPtr(&hog_done);

    // Where the kernel runs.
    var e = kernelLeaf(text);
    if (e & PTE_PRESENT == 0 or e & W != 0 or e & vmm.NX != 0) return 1;
    e = kernelLeaf(rodata);
    if (e & PTE_PRESENT == 0 or e & W != 0 or e & vmm.NX == 0) return 2;
    e = kernelLeaf(relocated);
    if (e & PTE_PRESENT == 0 or e & W != 0 or e & vmm.NX == 0) return 3;
    e = kernelLeaf(data);
    if (e & PTE_PRESENT == 0 or e & W == 0 or e & vmm.NX == 0) return 4;
    // The relocated tables lie between the constants and the data.
    if (relocated < rodata or relocated >= @intFromPtr(&__data_start)) return 5;

    // The same physical pages in the direct map: never executable there,
    // and writable only where the image is.
    for ([_]u64{ text, rodata, relocated, @intFromPtr(&__text_start), @intFromPtr(&__data_start) - 1 }, 0..) |addr, n| {
        const alias = directMapAlias(addr) orelse return 10;
        if (alias == addr) return 11;
        e = kernelLeaf(alias);
        if (e & PTE_PRESENT == 0 or e & W != 0 or e & vmm.NX == 0 or e & vmm.HUGE != 0) return 20 + @as(u32, @intCast(n));
    }
    const data_alias = directMapAlias(data) orelse return 12;
    e = kernelLeaf(data_alias);
    if (e & PTE_PRESENT == 0 or e & W == 0 or e & vmm.NX == 0) return 13;
    // The first page of data follows the last read-only page directly.
    const boundary = directMapAlias(@intFromPtr(&__data_start)) orelse return 14;
    if (kernelLeaf(boundary) & W == 0) return 15;
    // Ordinary memory in the direct map is still writable, and works.
    const page = pmm.alloc() orelse return 16;
    defer pmm.free(page);
    if (kernelLeaf(@intFromPtr(pmm.physToVirt(page))) & W == 0) return 17;

    if (writableExecutable(vmm.kernel_root, 3, 256, 512) != 0) return 18;
    return 0;
}

/// For the `relro` scenario: overwrite an entry of the heap's table of
/// functions, which is what an attacker with a kernel write would do to
/// take over the next allocation. The table is read-only, so this faults.
pub noinline fn writeRelocatedTable() void {
    const table: *volatile usize = @ptrFromInt(@intFromPtr(heap.allocator.vtable));
    table.* = 0x4141_4141;
}

/// For the `text_alias` scenario: overwrite kernel code through the direct
/// map of physical memory, where it used to be writable. Faults.
pub noinline fn writeTextThroughDirectMap() void {
    const alias = directMapAlias(@intFromPtr(&writeTextThroughDirectMap)) orelse return;
    const code: *volatile u8 = @ptrFromInt(alias);
    code.* = 0xCC;
}

/// True if syscalls go through a pointer tests can replace. So in this
/// (test) kernel; the normal kernel calls the dispatcher directly, which
/// `scripts/check-dispatch.sh` checks in the kernel file itself.
pub fn syscallHandlerReplaceable() bool {
    return arch_syscall.replaceable;
}

// Wake-up latency

var lat_stop: Atomic(bool) = .init(false);
var lat_done: usize = 0;
var lat_seen: WakeLatency = .{};
const LAT_SLEEPS = 20;

fn latencySpinner() void {
    while (!lat_stop.load(.acquire)) std.atomic.spinLoopHint();
    signalDone(&lat_done, &done_queue);
}

fn latencySleeper() void {
    for (0..LAT_SLEEPS) |_| {
        // How many ticks its CPU took after the interrupt its timer fired
        // in until it ran again: the latency, counted where the slices
        // are counted. (Not ticks of the clock, which a virtual CPU the
        // host holds up advances while nothing can run; nor timer
        // interrupts, `SleepSeen.ticks_to_run`.) It is kept to its CPU,
        // so it wakes where it slept.
        const seen = sleepSeen(2);
        const ticks = seen.ticks_to_run orelse std.math.maxInt(u64);
        // A thread on the CPU that had not run the preempt window yet (`SleepSeen.cpu_fresh`):
        // the woken one waits for its first tick, by design.
        if (seen.cpu_fresh) {
            lat_seen.fresh += 1;
            lat_seen.worst_fresh = @max(lat_seen.worst_fresh, ticks);
        } else lat_seen.worst = @max(lat_seen.worst, ticks);
    }
    lat_stop.store(true, .release);
    signalDone(&lat_done, &done_queue);
}

var third_stop: Atomic(bool) = .init(false);
var third_done: usize = 0;
var third_go: [2]bool = .{ false, false };
var third_queue: WaitQueue = .{};
var third_ran_at: [2]u64 = .{ 0, 0 };
/// CPU 1's ticks when each ran, read before interrupts were on again
/// after the switch to it (`thirdWoken`).
var third_ran_ticks: [2]u64 = .{ 0, 0 };
var third_next: Atomic(usize) = .init(0);

fn thirdSpinner() void {
    while (!third_stop.load(.acquire)) std.atomic.spinLoopHint();
    signalDone(&third_done, &done_queue);
}

/// Waits to be told, says when it then ran, and ends.
fn thirdWoken() void {
    const me = third_next.fetchAdd(1, .monotonic);
    {
        const held = test_lock.acquire();
        defer test_lock.release(held);
        while (!third_go[me]) third_queue.wait(&test_lock);
        // Read with interrupts still off since the switch to this thread
        // (the lock keeps them off): the tick it was switched to in. Read
        // after the lock, it was once a tick later: CPU 1, held up by the
        // host after the switch, took its next tick first.
        third_ran_ticks[me] = @atomicLoad(u64, &percpu.current().sched_ticks, .monotonic);
    }
    third_ran_at[me] = clock.nanos();
    signalDone(&third_done, &done_queue);
}

fn thirdTell(i: usize) void {
    const held = test_lock.acquire();
    defer test_lock.release(held);
    third_go[i] = true;
    _ = third_queue.wakeAll();
}

/// A thread woken right after a third one took the CPU from a busy
/// thread for a moment does not wait the busy thread's slice out. On CPU
/// 1 (every thread here is kept to it; this one to CPU 0): a spinner, a
/// first sleeper woken once the spinner has run one tick of its slice (it
/// takes the CPU, and ends), then a second woken as soon as the spinner
/// is back. The spinner must be back with what was left of its slice,
/// not a new one, and the second must run when CPU 1 has taken two ticks
/// at most (the spinner's first, which it is left, and the next): it
/// used to wait the four or five of a new slice, the spinner having "not
/// run a tick yet" when it was woken, with nobody to ask again after.
/// Needs two CPUs (0 without them). Returns 0, or the first failing check.
pub fn wokenAfterThird() u32 {
    if (percpu.count() < 2 or thread.isParked(1) or thread.isParked(0)) return 0;
    // The case measures CPU 1 by its ticks while this thread, on CPU 0,
    // does the waking. A host that stops CPU 0 (a virtual CPU waiting for
    // a real one) while CPU 1 runs on lets CPU 1 tick through what CPU 0
    // was about to do: its spinner's slice runs out before the third is
    // woken (it then rightly gets a new one: check 5), or ticks pass
    // between counting and waking the last (check 7). One that holds CPU 1
    // up before it takes the request to switch for the third does the
    // same (`THIRD_LATE`). Such a try says nothing about the scheduler: it
    // is made again, up to 20 times. A failure is a failure the first
    // time; and a third late every time is one (a CPU that does not
    // switch when asked).
    var all_late = true;
    var all_new_slice = true;
    for (0..20) |_| {
        const result = wokenAfterThirdOnce();
        if (result != STALLED and result != THIRD_LATE and result != NEW_SLICE) return result;
        if (result != THIRD_LATE) all_late = false;
        if (result != NEW_SLICE) all_new_slice = false;
        third_stalls += 1;
    }
    if (all_late) {
        kernel_root.print("  woken after a third thread: the third got CPU 1 only at its next tick, 20 times\n", .{});
        return 8;
    }
    if (all_new_slice) {
        kernel_root.print("  woken after a third thread: the spinner came back to a new slice, 20 times; it does not keep the rest of its slice\n", .{});
        return 9;
    }
    kernel_root.print("  woken after a third thread: CPU 0 stopped mid-try 20 times; nothing measured\n", .{});
    return 0;
}

/// What a try that CPU 0 was stopped in returns.
const STALLED: u32 = 100;
/// What a try returns in which the third got CPU 1 only at a tick.
const THIRD_LATE: u32 = 101;
/// What a try returns in which the spinner came back to a new slice: a
/// host let its slice run out before the third was woken, so the try
/// measured nothing of the scheduler and is made again.
const NEW_SLICE: u32 = 102;
/// Tries made again for it, since boot: for the case's log.
pub var third_stalls: u64 = 0;
var third_waited: u64 = 0;

fn wokenAfterThirdOnce() u32 {
    const mine = thread.affinityOf(thread.current());
    thread.setAffinity(thread.current(), 1 << 0);
    thread.moveIfNotAllowed();
    defer thread.setAffinity(thread.current(), mine);
    // (Slices are counted by ticks, and a thread alone on a CPU takes none.)
    const no_tick = timer.no_tick_when_alone;
    @atomicStore(bool, &timer.no_tick_when_alone, false, .monotonic);
    defer @atomicStore(bool, &timer.no_tick_when_alone, no_tick, .monotonic);
    third_stop.store(false, .release);
    third_done = 0;
    third_go = .{ false, false };
    third_ran_at = .{ 0, 0 };
    third_ran_ticks = .{ 0, 0 };
    third_next.store(0, .monotonic);
    const one = percpu.get(1);
    var failed: u32 = 0;
    const spinner = thread.create(thirdSpinner, null) catch return 1;
    spinner.affinity = 1 << 1;
    thread.start(spinner);
    var started: usize = 1;
    for (0..2) |_| {
        const t = thread.create(thirdWoken, null) catch break;
        t.affinity = 1 << 1;
        thread.start(t);
        started += 1;
    }
    if (started != 3) failed = 2;
    // The two sleepers wait, and the spinner has run two ticks of a slice.
    // (CPU 1's thread and slice are read together, `thread.runningOn`: a
    // switch sets one and then the other, and read apart they were once
    // the spinner's and the third's, a new slice that was not the
    // spinner's.)
    const until = clock.nanos() + 3 * std.time.ns_per_s;
    var at_ready: u64 = 0;
    while (failed == 0) {
        const on = thread.runningOn(1);
        at_ready = @atomicLoad(u64, &one.sched_ticks, .monotonic);
        const ready = third_next.load(.monotonic) == 2 and on.thread == @as(?*anyopaque, @ptrCast(spinner));
        // Any part of the slice gone and some left: watched for exactly one
        // tick gone, a CPU 0 the host runs seldom missed it for seconds.
        // (And the preempt window run since it got the CPU: the third then
        // takes it at once, `ipi.preempt`, not at the window's end.)
        if (ready and !on.fresh and on.slice_left >= 1 and on.slice_left < thread.SLICE_TICKS) break;
        if (clock.nanos() > until) failed = 3;
        std.atomic.spinLoopHint();
    }
    if (failed == 0) {
        thirdTell(0); // the third: takes the CPU from the spinner, and ends
        // CPU 1 ticked while this CPU got there: it was stopped meanwhile.
        if (@atomicLoad(u64, &one.sched_ticks, .monotonic) != at_ready) failed = STALLED;
    }
    var back_left: u32 = 0;
    if (failed == 0) {
        while (true) {
            const on = thread.runningOn(1);
            if (third_ran_at[0] != 0 and on.thread == @as(?*anyopaque, @ptrCast(spinner))) {
                back_left = on.slice_left;
                break;
            }
            if (clock.nanos() > until) {
                failed = 4;
                break;
            }
            std.atomic.spinLoopHint();
        }
    }
    // The third got the CPU only at a tick of CPU 1, not when it was asked
    // to switch (`ipi.preempt`): CPU 1 was held up before it took the
    // request, and that tick may have ended the spinner's slice (it then
    // rightly comes back to a new one: check 5).
    if (failed == 0 and third_ran_ticks[0] != at_ready) failed = THIRD_LATE;
    if (failed == 0) {
        // Back to what was left (a tick may have passed: less, never a new
        // slice); a new slice means a host let the slice run out before the
        // third was woken, so the try is made again (`NEW_SLICE`).
        if (back_left >= thread.SLICE_TICKS) failed = NEW_SLICE;
        const told = @atomicLoad(u64, &one.sched_ticks, .monotonic);
        thirdTell(1);
        // A tick between counting and the wake: this CPU was stopped.
        const stalled = @atomicLoad(u64, &one.sched_ticks, .monotonic) != told;
        const after = thread.runningOn(1);
        while (third_ran_at[1] == 0) {
            if (clock.nanos() > until) {
                failed = 6;
                break;
            }
            std.atomic.spinLoopHint();
        }
        // (Counted in the ticks CPU 1 took meanwhile: the spinner had two at most.)
        third_waited = third_ran_ticks[1] -| told;
        if (failed == 0 and stalled) failed = STALLED;
        if (failed == 0 and third_waited > 2) {
            failed = 7;
            // What CPU 1 was doing just after the wake: for the log.
            kernel_root.print("  woken after a third thread: ran after {d} ticks of CPU 1; just after the wake its thread was {s} (slice left {d}, {s}, {s} switch asked, {d} queued)\n", .{
                third_waited,
                if (after.thread == @as(?*anyopaque, @ptrCast(spinner))) "the spinner" else "another",
                after.slice_left,
                if (after.fresh) "within the window" else "window run",
                if (after.switch_asked) "a" else "no",
                after.queued,
            });
        }
    }
    third_stop.store(true, .release);
    thirdTell(0);
    thirdTell(1);
    waitForDone(&third_done, started, &done_queue);
    return failed;
}

var end_stop: Atomic(bool) = .init(false);
var end_release: Atomic(bool) = .init(false);
var end_done: usize = 0;
var end_go: bool = false;
var end_queue: WaitQueue = .{};
var end_waiting: Atomic(bool) = .init(false);
/// CPU 1's ticks, one more (0: not yet): when the third began, when it
/// was let go, and when the woken one ran.
var end_third_from: Atomic(u64) = .init(0);
var end_third_to: Atomic(u64) = .init(0);
var end_woken_at: Atomic(u64) = .init(0);

fn endSpinner() void {
    while (!end_stop.load(.acquire)) std.atomic.spinLoopHint();
    signalDone(&end_done, &done_queue);
}

/// Holds the CPU from when it gets it until it is let go.
fn endThird() void {
    const c = percpu.current();
    end_third_from.store(@atomicLoad(u64, &c.sched_ticks, .monotonic) + 1, .release);
    while (!end_release.load(.acquire)) std.atomic.spinLoopHint();
    end_third_to.store(@atomicLoad(u64, &c.sched_ticks, .monotonic) + 1, .release);
    signalDone(&end_done, &done_queue);
}

/// Waits to be told, and says when it then ran.
fn endWoken() void {
    {
        const held = test_lock.acquire();
        defer test_lock.release(held);
        end_waiting.store(true, .release);
        while (!end_go) end_queue.wait(&test_lock);
        // Read before interrupts are on again after the switch to this
        // thread: the tick it was switched to in (`thirdWoken`).
        end_woken_at.store(@atomicLoad(u64, &percpu.current().sched_ticks, .monotonic) + 1, .release);
    }
    signalDone(&end_done, &done_queue);
}

fn endTell() void {
    const held = test_lock.acquire();
    defer test_lock.release(held);
    end_go = true;
    _ = end_queue.wakeAll();
}

/// A thread woken while a third has the CPU, which a busy thread's slice
/// ran out for, does not wait out the busy thread's next slice. On CPU 1
/// (every thread here is kept to it; this one to CPU 0): a spinner and a
/// sleeper; a third started while the spinner runs (started, not woken,
/// it asks for no switch: it waits for the spinner's slice to end, takes
/// the CPU at its last tick, and holds it); then the sleeper woken, while
/// the third still has the CPU; then the third let go. The spinner, first
/// in the queue, gets the CPU back with a new slice; the woken one must
/// run when CPU 1 has taken two ticks at most since (the spinner's first
/// and the next), not the five of the spinner's slice: the request to
/// switch for it used to be dropped as the spinner came back to a whole
/// slice. Needs two CPUs (0 without them). Returns 0, or the first
/// failing check.
pub fn wokenAtSliceEnd() u32 {
    if (percpu.count() < 2 or thread.isParked(1) or thread.isParked(0)) return 0;
    // As `wokenAfterThird`: a try in which CPU 0 was stopped while CPU 1
    // ticked on through what it was about to do is made again.
    for (0..20) |_| {
        const result = wokenAtSliceEndOnce();
        if (result != STALLED) return result;
        end_stalls += 1;
    }
    kernel_root.print("  woken at a slice's end: CPU 0 stopped mid-try 20 times; nothing measured\n", .{});
    return 0;
}

/// Tries made again (`STALLED`), since boot: for the case's log.
pub var end_stalls: u64 = 0;

fn wokenAtSliceEndOnce() u32 {
    const mine = thread.affinityOf(thread.current());
    thread.setAffinity(thread.current(), 1 << 0);
    thread.moveIfNotAllowed();
    defer thread.setAffinity(thread.current(), mine);
    // (Slices are counted by ticks, and a thread alone on a CPU takes none.)
    const no_tick = timer.no_tick_when_alone;
    @atomicStore(bool, &timer.no_tick_when_alone, false, .monotonic);
    defer @atomicStore(bool, &timer.no_tick_when_alone, no_tick, .monotonic);
    end_stop.store(false, .release);
    end_release.store(false, .release);
    end_done = 0;
    end_go = false;
    end_waiting.store(false, .release);
    end_third_from.store(0, .release);
    end_third_to.store(0, .release);
    end_woken_at.store(0, .release);
    const one = percpu.get(1);
    var failed: u32 = 0;
    var started: usize = 0;
    const spinner = thread.create(endSpinner, null) catch return 1;
    spinner.affinity = 1 << 1;
    thread.start(spinner);
    started += 1;
    var third: ?*thread.Thread = null;
    if (thread.create(endWoken, null)) |t| {
        t.affinity = 1 << 1;
        thread.start(t);
        started += 1;
        third = thread.create(endThird, null) catch null;
    } else |_| {}
    if (third == null) failed = 2;
    // The sleeper waits, and the spinner runs with nobody queued; its
    // slice has `left` ticks left. (Any number: the third, started, waits
    // for the slice's end. Watched for one tick left alone, a CPU 0 the
    // host held up missed it for seconds.)
    const until = clock.nanos() + 3 * std.time.ns_per_s;
    var at_ready: u64 = 0;
    var left: u64 = 0;
    while (failed == 0) {
        const on = thread.runningOn(1);
        at_ready = @atomicLoad(u64, &one.sched_ticks, .monotonic);
        left = on.slice_left;
        const ready = end_waiting.load(.acquire) and on.thread == @as(?*anyopaque, @ptrCast(spinner));
        if (ready and left >= 1 and !on.switch_asked and on.queued == 0) break;
        if (clock.nanos() > until) failed = 3;
        std.atomic.spinLoopHint();
    }
    if (failed == 0) {
        third.?.affinity = 1 << 1;
        thread.start(third.?);
        third = null;
        started += 1;
        while (end_third_from.load(.acquire) == 0) {
            if (clock.nanos() > until) {
                failed = 4;
                break;
            }
            std.atomic.spinLoopHint();
        }
    }
    // It took the CPU at the slice's last tick, not later (nor earlier:
    // CPU 1 ticked between the two readings above, or before the third
    // was there to take the CPU, CPU 0 held up meanwhile).
    const taken_at = at_ready + left;
    if (failed == 0 and end_third_from.load(.acquire) != taken_at + 1) failed = STALLED;
    if (failed == 0) {
        endTell(); // queued behind the spinner, while the third has the CPU
        // The third must not have had a tick of its own yet: with one it
        // is switched from for the woken one, `wokenAfterThird`'s path.
        const third_ticked = @atomicLoad(u64, &one.sched_ticks, .monotonic) != taken_at;
        end_release.store(true, .release);
        if (third_ticked) failed = STALLED;
    }
    if (failed == 0) {
        while (end_woken_at.load(.acquire) == 0 or end_third_to.load(.acquire) == 0) {
            if (clock.nanos() > until) {
                failed = 5;
                break;
            }
            std.atomic.spinLoopHint();
        }
    }
    if (failed == 0) {
        // In CPU 1's ticks after the third let it go.
        const waited = end_woken_at.load(.acquire) -| end_third_to.load(.acquire);
        if (waited > 2) {
            failed = 6;
            kernel_root.print("  woken at a slice's end: ran after {d} ticks of CPU 1 (a slice is {d})\n", .{ waited, thread.SLICE_TICKS });
        }
    }
    if (third) |t| thread.destroy(t);
    end_stop.store(true, .release);
    end_release.store(true, .release);
    endTell();
    waitForDone(&end_done, started, &done_queue);
    return failed;
}

/// What `wakeLatency` saw: the most ticks from a wake to running.
pub const WakeLatency = struct {
    /// Of the wakes that found the CPU's thread had had its tick.
    worst: u64 = 0,
    /// Of those that found it had not (`SleepSeen.cpu_fresh`), and how many.
    worst_fresh: u64 = 0,
    fresh: u64 = 0,
};

/// With a spinning thread on every CPU, a thread that sleeps 2 ticks over
/// and over, kept to a CPU: returns the most ticks that CPU took after the
/// interrupt its timer fired in until it ran again (null if a thread
/// could not be made), apart for the wakes that found the CPU's thread
/// without a tick of its own yet. Without preemption on wake-up that is
/// up to a time slice.
pub fn wakeLatency() ?WakeLatency {
    lat_stop.store(false, .release);
    lat_done = 0;
    lat_seen = .{};
    // A spinner kept to each CPU that takes threads, and the sleeper to
    // the last of them.
    var started: usize = 0;
    var last: usize = 0;
    for (0..percpu.count()) |i| {
        if (i != 0 and thread.isParked(i)) continue;
        const t = thread.create(latencySpinner, null) catch break;
        t.affinity = @as(u64, 1) << @intCast(i);
        thread.start(t);
        started += 1;
        last = i;
    }
    if (thread.create(latencySleeper, null)) |t| {
        t.affinity = @as(u64, 1) << @intCast(last);
        thread.start(t);
        started += 1;
    } else |_| lat_stop.store(true, .release);
    waitForDone(&lat_done, started, &done_queue);
    return if (started == schedulingCpus() + 1) lat_seen else null;
}

/// A kernel page whose permissions are widened without a flush, as
/// `spuriousKernelFault` expects can happen: mapped read-only and read, so
/// this CPU caches the read-only translation, then made writable in the
/// page table alone, then written. A CPU that faults on its stale entry
/// must be let through (`idt.spuriousKernelFault`), not reported. Returns
/// 0, or the number of the first failing check; `faults` says how many
/// spurious faults there were (none where the CPU looks at the tables again
/// before it faults, as QEMU and AMD CPUs do: so the decision itself is
/// checked too).
pub fn spuriousKernelFault(faults: *usize) u32 {
    const flags = cpu.saveAndDisableInterrupts(); // one CPU's TLB throughout
    defer cpu.restoreInterrupts(flags);
    const page = pmm.allocZeroed() orelse return 1;
    vmm.map(vmm.kernel_root, SPARE_KERNEL_PAGE, page, vmm.NX, false) catch {
        pmm.free(page);
        return 2;
    };
    const here: *volatile u64 = @ptrFromInt(SPARE_KERNEL_PAGE);
    var failed: u32 = 0;
    if (here.* != 0) failed = 3; // the read-only translation, cached
    const pte = vmm.leafEntryPtr(vmm.kernel_root, SPARE_KERNEL_PAGE) orelse return 4;
    const before = idt.spurious_faults;
    pte.* |= vmm.WRITABLE; // no flush: the TLB still says read-only
    here.* = 0x5917;
    faults.* = idt.spurious_faults - before;
    if (@as(*volatile u64, @ptrCast(@alignCast(pmm.physToVirt(page)))).* != 0x5917) failed = 5;
    // What the handler decides, asked directly (the CPU above may not have
    // faulted at all): allowed by the tables now is spurious; anything the
    // tables refuse is a real fault.
    const W: u64 = 2;
    const FETCH: u64 = 16;
    if (!idt.spuriousKernelFault(SPARE_KERNEL_PAGE + 8, W)) failed = 7; // writable now
    if (idt.spuriousKernelFault(SPARE_KERNEL_PAGE, FETCH)) failed = 8; // NX
    if (idt.spuriousKernelFault(SPARE_KERNEL_PAGE + pmm.PAGE_SIZE, 0)) failed = 9; // not mapped
    if (idt.spuriousKernelFault(0x40_0000, 0)) failed = 10; // a user address
    if (idt.spuriousKernelFault(SPARE_KERNEL_PAGE, W | 8)) failed = 11; // a reserved bit
    pte.* &= ~vmm.WRITABLE;
    vmm.flushLocal(SPARE_KERNEL_PAGE, 1);
    if (idt.spuriousKernelFault(SPARE_KERNEL_PAGE, W)) failed = 12; // read-only again
    if (vmm.unmap(vmm.kernel_root, SPARE_KERNEL_PAGE) != page) failed = 6;
    pmm.free(page);
    return failed;
}

/// `Process` structures that exist (running, or kept for their status).
pub fn processCount() usize {
    quiesce();
    return process.liveCount();
}

// Clocks

/// The latest reading any worker published: the time shifted left by 8,
/// the number of the CPU that read it in the low 8 bits (`fetchMax` keeps
/// the latest time all the same).
var clock_latest: Atomic(u64) = .init(0);
var clock_backwards: Atomic(u64) = .init(0);
/// The most any reading went back (ns), and on which CPUs: the one that
/// read it, and the one that had published the later time.
var clock_back_most: Atomic(u64) = .init(0);
var clock_back_cpus: Atomic(u64) = .init(0);
var clock_done: usize = 0;

/// Read the clock again and again, each reading after one that another
/// thread published: none may be earlier than what it saw published.
fn clockWorker() void {
    for (0..20000) |i| {
        // On one CPU from the load to the publishing, so that the CPU
        // named is the one that read.
        const flags = cpu.saveAndDisableInterrupts();
        const seen = clock_latest.load(.acquire);
        const t = clock_read();
        const me: u64 = percpu.current().id & 0xff;
        if (t < seen >> 8) {
            _ = clock_backwards.fetchAdd(1, .monotonic);
            const back = (seen >> 8) - t;
            if (clock_back_most.fetchMax(back, .monotonic) < back)
                clock_back_cpus.store(me << 8 | (seen & 0xff), .monotonic);
        }
        _ = clock_latest.fetchMax(t << 8 | me, .acq_rel);
        cpu.restoreInterrupts(flags);
        if (i % 500 == 0) thread.yield(); // and on another CPU, maybe
    }
    signalDone(&clock_done, &done_queue);
}

/// What `clockChecks` measured last (nanoseconds): the clock's and the
/// HPET's time over the sleep, and how far apart the readings of the two
/// could be (`clockBesideHpet`), for the report of a failure; for check
/// 3, how many readings went back, the most one did (ns), and the CPU
/// that read it and the one that had read the later time.
pub var clock_check_seen: struct {
    dc: u64 = 0,
    dh: u64 = 0,
    gaps: u64 = 0,
    backwards: u64 = 0,
    back_ns: u64 = 0,
    back_cpu: u64 = 0,
    ahead_cpu: u64 = 0,
} = .{};

const ClockPair = struct { clock: u64, ref: u64, gap: u64 };

/// The reference the clock is checked against: nanoseconds where there
/// is an HPET, else the PM timer's raw 24-bit counter (deltas of it are
/// taken modulo the counter and turned into nanoseconds; the window is
/// far below its ~4.7 s turn-over).
fn referenceRead() u64 {
    return if (hpet.present) hpet.nanos() else pm_timer.raw();
}

/// The distance between two reference readings, in nanoseconds.
fn refNs(r0: u64, r1: u64) u64 {
    if (hpet.present) return r1 - r0;
    return @as(u64, (r1 -% r0) & pm_timer.MASK) * 1_000_000_000 / pm_timer.HZ;
}

/// The clock and the reference read at one moment, as nearly as can be:
/// the clock between two readings of the reference, whose midpoint is
/// taken (where the reference is the HPET's nanoseconds; for the PM
/// timer's raw counter `r0` stands, the difference being a couple of
/// microseconds the slack below covers), and how far apart those two
/// were (`gap`). Read again, up to 64 times, while they are more than
/// 20 µs apart: the readings are not one instruction, and a virtual CPU
/// can be stopped by its host between them for a millisecond or more.
/// Read one after the other, as they were first, such a stop alone is
/// 1% of the 100 ms measured. The closest pair is kept.
fn clockBesideReference() ClockPair {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    var best: ClockPair = .{ .clock = 0, .ref = 0, .gap = std.math.maxInt(u64) };
    for (0..64) |_| {
        const r0 = referenceRead();
        const c = clock_read();
        const r1 = referenceRead();
        const gap = refNs(r0, r1);
        if (gap < best.gap) {
            best = .{ .clock = c, .ref = if (hpet.present) r0 + gap / 2 else r0, .gap = gap };
        }
        if (best.gap <= 20_000) break;
    }
    return best;
}

/// The clock `clockChecks` checks: the monotonic clock, or kvmclock.
var clock_read: *const fn () u64 = &clock.nanos;

fn kvmclockRead() u64 {
    return clock.kvmclockNanos().?;
}

/// kvmclock as `clockChecks` checks the monotonic clock, under KVM whatever
/// the clock is (`clock.kvmclockNanos`); 0 at once where there is none.
pub fn kvmclockChecks() u32 {
    if (clock.kvmclockNanos() == null) return 0;
    clock_read = &kvmclockRead;
    defer clock_read = &clock.nanos;
    return clockChecks();
}

/// The monotonic clock: it keeps time with the HPET (within 0.5% over
/// 100 ms), or with the PM timer where there is no HPET, and threads on
/// every CPU never see it go back. Returns 0, or the number of the first
/// failing check.
pub fn clockChecks() u32 {
    const a = clockBesideReference();
    timer.sleepMs(100);
    const b = clockBesideReference();
    const dc = b.clock - a.clock;
    const dh = refNs(a.ref, b.ref);
    // Within 0.5%, and what the two readings could be apart besides.
    const slack = dh / 200 + (a.gap + b.gap) / 2;
    clock_check_seen = .{ .dc = dc, .dh = dh, .gaps = a.gap + b.gap };
    if (dc + slack < dh or dc > dh + slack) return 1;
    clock_latest.store(0, .monotonic);
    clock_backwards.store(0, .monotonic);
    clock_back_most.store(0, .monotonic);
    clock_back_cpus.store(0, .monotonic);
    clock_done = 0;
    const n = @max(schedulingCpus(), 2);
    for (0..n) |_| _ = thread.spawn(clockWorker, null) catch return 2;
    waitForDone(&clock_done, n, &done_queue);
    const cpus = clock_back_cpus.load(.monotonic);
    clock_check_seen.backwards = clock_backwards.load(.monotonic);
    clock_check_seen.back_ns = clock_back_most.load(.monotonic);
    clock_check_seen.back_cpu = cpus >> 8;
    clock_check_seen.ahead_cpu = cpus & 0xff;
    if (clock_check_seen.backwards != 0) return 3;
    // The wall clock is a date after this code was written.
    if (clock.wallNanos() / 1_000_000_000 < 1_767_225_600) return 4;
    return 0;
}

// NVMe

/// Which NVMe disk the NVMe helpers use, and what they see of its driver.
pub const nvme_target = @import("nvme_target.zig");
const disk_target = nvme_target;

/// Fill `buf` (whole 512-byte blocks) with what a write to disk block
/// `first_lba` on pass `seed` puts there: each block names its own block
/// number and the pass, then bytes made from both, so a block that lands
/// one off, or one left from another pass, does not match.
pub fn diskPattern(buf: []u8, first_lba: u64, seed: u64) void {
    for (0..buf.len / 512) |i| {
        const b = buf[i * 512 ..][0..512];
        const lba = first_lba + i;
        std.mem.writeInt(u64, b[0..8], lba, .little);
        std.mem.writeInt(u64, b[8..16], seed, .little);
        for (b[16..], 16..) |*c, j| c.* = @truncate(lba *% 31 +% seed *% 7 +% j);
    }
}

/// True if `buf` holds what `diskPattern` writes.
pub fn isDiskPattern(buf: []const u8, first_lba: u64, seed: u64) bool {
    var want: [512]u8 = undefined;
    for (0..buf.len / 512) |i| {
        diskPattern(&want, first_lba + i, seed);
        if (!std.mem.eql(u8, buf[i * 512 ..][0..512], &want)) return false;
    }
    return true;
}

const NVME_WORKERS = 8;
const NVME_ROUNDS = 10;
/// Disk blocks each worker has to itself.
const NVME_SPAN = 256;
var nvme_first: u64 = 0;
var nvme_next_worker: Atomic(usize) = .init(0);
var nvme_errors: Atomic(usize) = .init(0);
var nvme_done: usize = 0;

/// One of `nvmeParallel`'s threads: writes runs of its own blocks of
/// every length up to its span, from buffers at different offsets in a
/// page, and reads each back.
fn nvmeWorker() void {
    defer signalDone(&nvme_done, &done_queue);
    const me = nvme_next_worker.fetchAdd(1, .monotonic);
    const d = blockDevice(disk_target.name("")) orelse {
        _ = nvme_errors.fetchAdd(1, .monotonic);
        return;
    };
    const len = NVME_SPAN * 512 + pmm.PAGE_SIZE;
    const w = heap.allocator.alloc(u8, len) catch return noteNvmeError();
    defer heap.allocator.free(w);
    const r = heap.allocator.alloc(u8, len) catch return noteNvmeError();
    defer heap.allocator.free(r);
    const base = nvme_first + me * NVME_SPAN;
    for (0..NVME_ROUNDS) |round| {
        const n: u32 = @intCast(1 + (me * 37 + round * 101) % NVME_SPAN);
        const off = ((me + round) % 8) * 512;
        const seed = (@as(u64, me) << 32) | round;
        const wb = w[off..][0 .. n * 512];
        const rb = r[(off + 512 * round) % pmm.PAGE_SIZE ..][0 .. n * 512];
        diskPattern(wb, base, seed);
        d.write(base, n, wb) catch return noteNvmeError();
        noteCpu();
        @memset(rb, 0xEE);
        d.read(base, n, rb) catch return noteNvmeError();
        if (!isDiskPattern(rb, base, seed)) return noteNvmeError();
        noteCpu();
    }
}

fn noteNvmeError() void {
    _ = nvme_errors.fetchAdd(1, .monotonic);
}

/// Eight threads write and read back blocks of the NVMe disk from
/// `first` on, each its own 256, at once: on several CPUs where there
/// are several, with several commands in flight on the queue. Returns
/// the number of the first check that failed, or 0.
pub fn nvmeParallel(first: u64) u32 {
    const before = footprint();
    disk_target.resetPeak();
    // The completions by interrupt (a driver process would look first).
    if (!disk_target.byInterruptOnly(true)) return 6;
    defer _ = disk_target.byInterruptOnly(false);
    const by_interrupt_before = disk_target.byInterrupt();
    nvme_first = first;
    nvme_next_worker.store(0, .monotonic);
    nvme_errors.store(0, .monotonic);
    nvme_done = 0;
    seen_cpus.store(0, .monotonic);
    var started: usize = 0;
    while (started < NVME_WORKERS) : (started += 1) {
        _ = thread.spawn(nvmeWorker, null) catch break;
    }
    if (started != NVME_WORKERS) {
        nvme_errors.store(1000, .monotonic);
        waitForDone(&nvme_done, started, &done_queue);
        return 1;
    }
    waitForDone(&nvme_done, NVME_WORKERS, &done_queue);
    if (nvme_errors.load(.monotonic) != 0) return 2;
    if (schedulingCpus() > 1 and @popCount(seen_cpus.load(.monotonic)) < 2) return 3;
    if (disk_target.peak() < 2) return 4; // commands of several threads were in flight together
    if (disk_target.byInterrupt() == by_interrupt_before) return 5;
    return if (untilFootprint(before)) 0 else 6;
}

// NVMe: recovery, queues

/// Workers of `nvmeResetUnderLoad`: how many there are,
/// how many have finished, and the errors they met.
var nvme_stop: Atomic(bool) = .init(false);
/// Rounds each worker has done.
var nvme_rounds: [NVME_WORKERS]Atomic(u32) = @splat(.init(0));

/// One of the workers of `nvmeResetUnderLoad`: writes and reads back its
/// own blocks, round after round, until told to stop and at least
/// `NVME_ROUNDS` rounds are done.
fn nvmeLoadWorker() void {
    defer signalDone(&nvme_done, &done_queue);
    const me = nvme_next_worker.fetchAdd(1, .monotonic);
    const d = blockDevice(disk_target.name("")) orelse return noteNvmeError();
    const len = 64 * 512;
    const w = heap.allocator.alloc(u8, len) catch return noteNvmeError();
    defer heap.allocator.free(w);
    const r = heap.allocator.alloc(u8, len) catch return noteNvmeError();
    defer heap.allocator.free(r);
    const base = nvme_first + me * NVME_SPAN;
    var round: u32 = 0;
    while (round < NVME_ROUNDS or !nvme_stop.load(.acquire)) : (round += 1) {
        const n: u32 = @intCast(1 + (me * 13 + round * 7) % 64);
        const lba = base + (round * 61) % (NVME_SPAN - 64);
        const seed = (@as(u64, me) << 32) | round | (1 << 31);
        diskPattern(w[0 .. n * 512], lba, seed);
        d.write(lba, n, w[0 .. n * 512]) catch return noteNvmeError();
        @memset(r[0 .. n * 512], 0xEE);
        d.read(lba, n, r[0 .. n * 512]) catch return noteNvmeError();
        if (!isDiskPattern(r[0 .. n * 512], lba, seed)) return noteNvmeError();
        nvme_rounds[me].store(round + 1, .release);
    }
}

/// Start `n` workers of `nvmeLoadWorker` on the blocks from `first`;
/// false if not all could be started (those that were are waited for).
fn startNvmeWorkers(first: u64, n: usize) bool {
    nvme_first = first;
    nvme_stop.store(false, .release);
    nvme_next_worker.store(0, .monotonic);
    nvme_errors.store(0, .monotonic);
    nvme_done = 0;
    for (&nvme_rounds) |*x| x.store(0, .monotonic);
    var started: usize = 0;
    while (started < n) : (started += 1) {
        _ = thread.spawn(nvmeLoadWorker, null) catch break;
    }
    if (started == n) return true;
    nvme_stop.store(true, .release);
    waitForDone(&nvme_done, started, &done_queue);
    return false;
}

/// The controller reset three times while eight threads write and read
/// the disk (`nvmeLoadWorker`), each time with commands of theirs held
/// unstarted in the queues (`nvme_target.hold`), so that the reset ends
/// commands in flight and they are sent again: every worker's every
/// round reads back what it wrote, no request fails, and nothing is left
/// allocated. Returns 0 or the first failing check.
pub fn nvmeResetUnderLoad(first: u64) u32 {
    const before = footprint();
    const resets = disk_target.resets();
    const retries = disk_target.retries();
    const failures = disk_target.failures();
    if (!startNvmeWorkers(first, NVME_WORKERS)) return 1;
    var asked = true;
    for (0..3) |_| {
        timer.sleepMs(30);
        asked = disk_target.hold(true) and asked;
        timer.sleepMs(30);
        asked = disk_target.resetNow(true) and asked; // the hold ends inside the reset: nothing held after it
    }
    nvme_stop.store(true, .release);
    waitForDone(&nvme_done, NVME_WORKERS, &done_queue);
    if (nvme_errors.load(.monotonic) != 0) return 2;
    if (!asked or disk_target.failed() or !disk_target.busMastering()) return 3;
    if (disk_target.resets() != resets + 3) return 4;
    // Commands were in flight (held) at each reset, and were sent again.
    if (disk_target.retries() < retries + 3) return 5;
    if (disk_target.failures() != failures) return 6;
    for (&nvme_rounds) |*x| if (x.load(.monotonic) < NVME_ROUNDS) return 7;
    return if (untilFootprint(before)) 0 else 8;
}

/// `len` bytes from the kernel heap, or null.
pub fn allocBytes(len: usize) ?[]u8 {
    return heap.allocator.alloc(u8, len) catch null;
}

/// Give back what `allocBytes` gave.
pub fn freeBytes(buf: []u8) void {
    heap.allocator.free(buf);
}

// The SYN cookie test's buffers (not on the kernel stack: it is 16 KiB).
var cookie_chunk: [2048]u8 = undefined;
var cookie_buf: [4096]u8 = undefined;

/// SYN cookies: a listener whose half-open connections are at their limit
/// (a flood of SYNs from an address that never answers, put in as if from
/// the wire) answers more SYNs with cookies and keeps nothing for them; a
/// connection over loopback then opens through a cookie, with its window
/// scale and SACK (carried by the timestamp), and carries data. When it
/// is all over, the table and the stack's heap (`stack.heldBytes`: the
/// heap's bytes in use are every user's) are as before. 0, or the first
/// failing check.
pub fn tcpSynCookies() u32 {
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    stack.tcp_config.time_wait = 200; // (as in `networkTcp`)
    stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    defer stack.tcp_config = .{};
    if (!networkTcpSettled()) return 1;
    const memory = stack.heldBytes();
    const count = stack.tcpCount();
    const nobody = ip(192, 0, 2, 1); // (TEST-NET-1)
    const loopback = ip(127, 0, 0, 1);
    stack.tcp_lose_to = nobody;
    defer stack.tcp_lose_to = 0;
    const port = stack.tcpFreePort();
    const listener = stack.tcpListen(port, 0) catch return 2;
    const limit = stack.halfOpenLimit(listener);
    const sent = stack.tcp_stats.cookies_sent;
    const taken = stack.tcp_stats.cookies_taken;

    const flood = 40;
    for (0..flood) |i| stack.tcpInject(nobody, loopback, .{
        .src_port = @intCast(1000 + i),
        .dst_port = port,
        .seq = @intCast(i * 77_777),
        .flags = .{ .syn = true },
        .window = 65535,
        .mss = 1460,
        .wscale = 7,
        .ts = .{ .val = 1, .ecr = 0 },
        .sack_permitted = true,
    });
    if (stack.tcpCount() != count + limit) return 3;
    if (stack.tcp_stats.cookies_sent - sent != flood - limit) return 4;
    // As many again: nothing more is kept.
    const flooded = stack.heldBytes();
    for (flood..2 * flood) |i| stack.tcpInject(nobody, loopback, .{ .src_port = @intCast(1000 + i), .dst_port = port, .seq = 5, .flags = .{ .syn = true }, .window = 65535, .mss = 1460 });
    if (stack.tcpCount() != count + limit or stack.heldBytes() != flooded) return 5;
    if (stack.tcp_stats.cookies_sent - sent != 2 * flood - limit) return 6;
    // An ACK with a cookie that is no cookie: answered with a reset, nothing kept.
    stack.tcpInject(nobody, loopback, .{ .src_port = 999, .dst_port = port, .seq = 1, .ack = 0x1234_5678, .flags = .{ .ack = true }, .window = 65535 });
    if (stack.tcpCount() != count + limit or stack.tcp_stats.cookies_taken != taken) return 7;

    // A connection of our own: through a cookie.
    {
        const client = stack.tcpConnect(loopback, port, 5000) catch return 10;
        defer stack.tcpClose(client);
        if (stack.tcp_stats.cookies_taken - taken != 1) return 11;
        const server = stack.tcpAccept(listener, 5000) catch return 12;
        defer stack.tcpClose(server);
        // Its options, as a handshake that was kept would have agreed.
        if (!server.c.ts_ok or !server.c.sack_ok or server.c.snd_wscale != client.c.rcv_wscale or server.c.rcv_wscale != client.c.snd_wscale) return 13;
        if (server.c.mss != client.c.mss) return 14;
        const chunk = &cookie_chunk;
        for (chunk, 0..) |*b, i| b.* = tcpPattern(i);
        for (0..16) |_| stack.tcpWrite(client, chunk, 5000) catch return 15;
        var got: usize = 0;
        const buf = &cookie_buf;
        while (got < 16 * chunk.len) {
            const n = stack.tcpRead(server, buf, 5000) catch return 16;
            if (n == 0) return 17;
            for (buf[0..n], 0..) |b, i| if (b != tcpPattern((got + i) % chunk.len)) return 18;
            got += n;
        }
        stack.tcpWrite(server, "made from a cookie", 5000) catch return 19;
        const n = stack.tcpRead(client, buf, 5000) catch return 20;
        if (!std.mem.eql(u8, buf[0..n], "made from a cookie")) return 21;
    }
    // The half-open ones go with the listener.
    stack.tcpUnlisten(listener);
    if (!networkTcpSettled()) return 30;
    if (stack.tcpCount() != count or stack.heldBytes() != memory) return 31;
    return 0;
}

/// One connection over loopback from `local_port` (0: any) to the
/// listener `l` on `port`: a few bytes each way, and the server closes
/// first, so that its side sits out TIME-WAIT with nobody holding it.
/// What that side had received by then (its `rcv_nxt`), or null if
/// anything failed.
fn connectAndClose(l: *kernel_root.kernel.net.stack.Listener, port: u16, local_port: u16) ?u32 {
    const stack = kernel_root.kernel.net.stack;
    const loopback = kernel_root.kernel.net.packet.ip(127, 0, 0, 1);
    const client = stack.tcpOpen(loopback, port, local_port) catch return null;
    stack.tcpAwaitOpen(client, 5000) catch {
        stack.tcpClose(client);
        return null;
    };
    const server = stack.tcpAccept(l, 5000) catch {
        stack.tcpClose(client);
        return null;
    };
    var buf: [16]u8 = undefined;
    var ok = true;
    stack.tcpWrite(client, "ask", 5000) catch {
        ok = false;
    };
    ok = ok and (stack.tcpRead(server, &buf, 5000) catch 0) == 3;
    stack.tcpWrite(server, "answer", 5000) catch {
        ok = false;
    };
    // (Read while the connection is still ours: once closed its slot may
    // go to another connection, a TIME-WAIT given up for a new one.)
    const received = server.c.rcv_nxt;
    stack.tcpClose(server); // first: TIME-WAIT is the server's
    ok = ok and (stack.tcpRead(client, &buf, 5000) catch 0) == 6;
    ok = ok and (stack.tcpRead(client, &buf, 5000) catch 1) == 0;
    stack.tcpClose(client);
    return if (ok) received else null;
}

/// Connections made and closed: a new SYN of the same two ends ends a
/// TIME-WAIT nobody holds (and opens at once, without the second a SYN
/// sent again would cost), an old SYN does not; and a table full of
/// TIME-WAIT takes new connections in the slots of the oldest.
pub fn tcpTimeWait() u32 {
    const stack = kernel_root.kernel.net.stack;
    if (!networkTcpSettled()) return 1;
    const memory = heap.stats().bytes_in_use;
    const port = stack.tcpFreePort();
    const listener = stack.tcpListen(port, 0) catch return 2;
    const result = timeWaitCases(listener, port);
    stack.tcpUnlisten(listener);
    stack.tcpEndTimeWaits();
    if (result != 0) return result;
    if (stack.tcpCount() != 0) return 3;
    if (heap.stats().bytes_in_use != memory) return 4;
    return 0;
}

/// A connection to the port of a listener that has just closed, from a
/// port chosen for it: refused, never connected to itself. Shown first:
/// a connection from that very port (asked for) takes its own SYN and is
/// open at once, as on Linux (`/test/sockets` check 83 got that, CI
/// 2026-12-09, from a port chosen for it). Then 2000 connections from
/// ports chosen for them to listeners' ports chosen for them: none from
/// the listener's port, each refused (`tcp.ephemeralPort`).
pub fn tcpNoSelfConnect() u32 {
    const stack = kernel_root.kernel.net.stack;
    const loopback = kernel_root.kernel.net.packet.ip(127, 0, 0, 1);
    if (!networkTcpSettled()) return 1;
    // From the port to itself: open.
    {
        const port = stack.tcpFreePort();
        const cn = stack.tcpOpen(loopback, port, port) catch return 2;
        defer stack.tcpRelease(cn, .reset);
        stack.tcpAwaitOpen(cn, 5000) catch return 3;
        const ends = stack.tcpEnds(cn);
        if (ends.local.port != ends.remote.port) return 4;
    }
    if (!networkTcpSettled()) return 5;
    for (0..2000) |_| {
        const port = stack.tcpFreePort();
        const l = stack.tcpListen(port, 0) catch return 6;
        stack.tcpUnlisten(l);
        const cn = stack.tcpOpen(loopback, port, 0) catch return 7;
        defer stack.tcpClose(cn);
        const ends = stack.tcpEnds(cn);
        if (ends.local.port == port) {
            kernel_root.print("  a connection to port {d} was made from that port\n", .{port});
            return 8;
        }
        // (Each half of the range its own: a listener's odd, a
        // connection's even, while there are free ones.)
        if (port % 2 != 1 or ends.local.port % 2 != 0) return 12;
        if (stack.tcpAwaitOpen(cn, 5000)) |_| return 9 else |e| if (e != error.Refused) return 10;
    }
    if (!networkTcpSettled()) return 11;
    return 0;
}

/// The connection table's hash: connections whose ends fall in one
/// bucket each find their own segments, also when one of them in the
/// middle of the bucket's chain is gone. Then the stack's memory
/// (`stack.heldBytes`) is as it was.
pub fn tcpHashChains() u32 {
    const stack = kernel_root.kernel.net.stack;
    const loopback = kernel_root.kernel.net.packet.ip(127, 0, 0, 1);
    if (!networkTcpSettled()) return 1;
    const memory = stack.heldBytes();
    const port = stack.tcpFreePort();
    const listener = stack.tcpListen(port, 0) catch return 2;
    const result = hashChainCases(listener, port, loopback);
    stack.tcpUnlisten(listener);
    stack.tcpEndTimeWaits();
    if (result != 0) return result;
    if (!networkTcpSettled()) return 3;
    if (stack.heldBytes() != memory) return 4;
    return 0;
}

/// Listeners that share a port (`SO_REUSEPORT`): which one a connection
/// goes to. With the stack's key set to one that is always the same and
/// 4096 ends that are always the same, so that nothing here is chance:
/// the same ends are given the same listener each time; the four get as
/// many each as the hash of `tcp.zig` says (so the stack picks by it,
/// over the listeners there are), each within 15% of a quarter; with
/// three, then one, left, every connection goes to one that is there.
pub fn tcpSharedPortPick() u32 {
    const stack = kernel_root.kernel.net.stack;
    const tcp = kernel_root.kernel.net.packet.tcp;
    const loopback = kernel_root.kernel.net.packet.ip(127, 0, 0, 1);
    if (!networkTcpSettled()) return 1;
    stack.tcpEndTimeWaits();
    const key: [16]u8 = "MyOS reuseport!!".*;
    const was = stack.tcpSetHashKey(key) orelse return 2; // (a connection is there)
    defer _ = stack.tcpSetHashKey(was);
    const port = stack.tcpFreePort();
    const N = 4;
    const ENDS = 4096;
    var group: [N]?*stack.Listener = @splat(null);
    defer for (group) |l| if (l) |one| stack.tcpUnlisten(one);
    for (&group) |*l| l.* = stack.tcpListenShared(port, 0, true) catch return 3;

    var got: [N]u32 = @splat(0);
    var said: [N]u32 = @splat(0);
    for (0..ENDS) |i| {
        const remote: tcp.Endpoint = .{ .addr = 0x0A00_0000 + @as(u32, @intCast(i % 7)), .port = @intCast(32768 + i) };
        const l = stack.tcpListenerFor(port, loopback, remote) orelse return 4;
        if (stack.tcpListenerFor(port, loopback, remote) != l) return 5; // the same ends, the same one
        const index = for (group, 0..) |g, k| {
            if (g == l) break k;
        } else return 6; // one of the group
        got[index] += 1;
        said[@intCast(tcp.pickAmong(tcp.endsHash(&key, .{ .addr = loopback, .port = port }, remote), N))] += 1;
    }
    // As many each as the hash says, in whatever order the stack keeps
    // its listeners; and each its share.
    std.sort.insertion(u32, &got, {}, std.sort.asc(u32)); // (four numbers: `std.mem.sort` keeps a buffer of kilobytes on the stack)
    std.sort.insertion(u32, &said, {}, std.sort.asc(u32));
    if (!std.mem.eql(u32, &got, &said)) return 7;
    for (got) |count| {
        if (count * 100 < (ENDS / N) * 85 or count * 100 > (ENDS / N) * 115) return 8;
    }
    // One gone: every connection to one of the three; then to the last.
    stack.tcpUnlisten(group[0].?);
    const gone = group[0];
    group[0] = null;
    var three: [N]u32 = @splat(0);
    for (0..ENDS) |i| {
        const remote: tcp.Endpoint = .{ .addr = 0x0A00_0000 + @as(u32, @intCast(i % 7)), .port = @intCast(32768 + i) };
        const l = stack.tcpListenerFor(port, loopback, remote) orelse return 9;
        if (l == gone) return 10;
        for (group, 0..) |g, k| {
            if (g == l) three[k] += 1;
        }
    }
    if (three[0] != 0 or three[1] + three[2] + three[3] != ENDS) return 11;
    for (three[1..]) |count| {
        if (count * 100 < (ENDS / 3) * 85 or count * 100 > (ENDS / 3) * 115) return 12;
    }
    stack.tcpUnlisten(group[1].?);
    group[1] = null;
    stack.tcpUnlisten(group[2].?);
    group[2] = null;
    for (0..64) |i| {
        const remote: tcp.Endpoint = .{ .addr = 0x0A00_0001, .port = @intCast(40000 + i) };
        if (stack.tcpListenerFor(port, loopback, remote) != group[3]) return 13;
    }
    return 0;
}

/// TCP from every CPU at once (`tcpConcurrency`): what the threads share.
const NetStress = struct {
    port: u16 = 0,
    listener: ?*kernel_root.kernel.net.stack.Listener = null,
    /// Connections the server thread is to take, and has taken.
    to_accept: usize = 0,
    /// The threads that are done, and the first error any of them had.
    done: usize = 0,
    failed: Atomic(u32) = .init(0),
    /// The listener has a half-open connection that never opens (the
    /// flood's), so the churners' SYNs are answered with cookies.
    flooded: Atomic(bool) = .init(false),
    churned: Atomic(usize) = .init(0),
};
var net_stress: NetStress = .{};
var net_stress_queue: WaitQueue = .{};
const STRESS_CHURN = 120;
const STRESS_CHURNERS = 3;
const NET_STRESS_ROUNDS = 300;

fn stressFail(code: u32) void {
    _ = net_stress.failed.cmpxchgStrong(0, code, .acq_rel, .acquire);
}

/// Accepts every connection the churners make and answers each in its
/// own way: an echo, closed first by the server (TIME-WAIT here) or
/// after the client; and one in eight closed with what came unread (a
/// reset).
fn stressServer() void {
    const stack = kernel_root.kernel.net.stack;
    var buf: [64]u8 = undefined;
    for (0..net_stress.to_accept) |i| {
        const cn = stack.tcpAccept(net_stress.listener.?, 10_000) catch {
            stressFail(100);
            break;
        };
        if (i % 8 == 7) {
            // Closed with the request unread: the peer is reset.
            while ((stack.tcpPending(cn)) == 0 and stack.tcpStatus(cn).failed == null and !stack.tcpStatus(cn).peer_closed) thread.yield();
            stack.tcpClose(cn);
            continue;
        }
        var have: usize = 0;
        while (have < buf.len) {
            const n = stack.tcpRead(cn, buf[have..], 5000) catch break;
            if (n == 0) break;
            have += n;
        }
        if (have != buf.len) stressFail(101);
        stack.tcpWrite(cn, &buf, 5000) catch stressFail(102);
        if (i % 2 == 0) {
            // The client closes first: wait for its end.
            _ = stack.tcpRead(cn, &buf, 5000) catch {};
        }
        stack.tcpClose(cn);
    }
    signalDone(&net_stress.done, &net_stress_queue);
}

/// Connections made, used and closed, one after the other.
fn stressChurner() void {
    const stack = kernel_root.kernel.net.stack;
    const loopback = kernel_root.kernel.net.packet.ip(127, 0, 0, 1);
    var msg: [64]u8 = undefined;
    var got: [64]u8 = undefined;
    while (!net_stress.flooded.load(.acquire)) thread.yield();
    defer _ = net_stress.churned.fetchAdd(1, .acq_rel);
    for (0..STRESS_CHURN) |i| {
        const cn = stack.tcpConnect(loopback, net_stress.port, 10_000) catch {
            stressFail(110);
            break;
        };
        for (&msg, 0..) |*b, k| b.* = @truncate(i *% 7 +% k);
        stack.tcpWrite(cn, &msg, 5000) catch {};
        var have: usize = 0;
        while (have < got.len) {
            const n = stack.tcpRead(cn, got[have..], 5000) catch break; // (a reset, one in eight)
            if (n == 0) break;
            have += n;
        }
        if (have == got.len and !std.mem.eql(u8, &got, &msg)) stressFail(111);
        stack.tcpClose(cn);
    }
    signalDone(&net_stress.done, &net_stress_queue);
}

fn stressPattern(round: usize, i: usize) u8 {
    return @truncate(round *% 13 +% i *% 31 +% (i >> 7));
}

/// Read exactly `buf.len` bytes from `cn`.
fn readFull(cn: *kernel_root.kernel.net.stack.Conn, buf: []u8) bool {
    const stack = kernel_root.kernel.net.stack;
    var have: usize = 0;
    while (have < buf.len) {
        const n = stack.tcpRead(cn, buf[have..], 5000) catch return false;
        if (n == 0) return false;
        have += n;
    }
    return true;
}

/// A connection that stays open, both its ends this thread's, with
/// keepalive on: data one way and back all the while, every byte checked.
fn stressSender() void {
    defer signalDone(&net_stress.done, &net_stress_queue);
    const stack = kernel_root.kernel.net.stack;
    const loopback = kernel_root.kernel.net.packet.ip(127, 0, 0, 1);
    const l = stack.tcpListen(stack.tcpFreePort(), 0) catch return stressFail(120);
    defer stack.tcpUnlisten(l);
    const client = stack.tcpConnect(loopback, l.port, 5000) catch return stressFail(121);
    defer stack.tcpClose(client);
    const server = stack.tcpAccept(l, 5000) catch return stressFail(122);
    defer stack.tcpClose(server);
    stack.tcpKeepalive(server, true);
    var out: [512]u8 = undefined;
    var in: [512]u8 = undefined;
    for (0..NET_STRESS_ROUNDS) |r| {
        for (&out, 0..) |*b, i| b.* = stressPattern(r, i);
        const from = if (r % 2 == 0) client else server;
        const to = if (r % 2 == 0) server else client;
        stack.tcpWrite(from, &out, 5000) catch return stressFail(123);
        if (!readFull(to, &in)) return stressFail(124);
        if (!std.mem.eql(u8, &in, &out)) return stressFail(125);
    }
}

/// The unusual ends, while the others run: a connection to a peer that
/// is not there times out; connections queued at a listener that closes
/// are reset; an idle connection is kept by keepalive probes.
fn stressEnds() void {
    defer signalDone(&net_stress.done, &net_stress_queue);
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    const loopback = ip(127, 0, 0, 1);
    // Nobody there (what goes to it is lost): given up by TCP's thread.
    if (stack.tcpConnect(ip(127, 0, 0, 2), 9, 20_000)) |cn| {
        stack.tcpClose(cn);
        return stressFail(130);
    } else |e| if (e != error.TimedOut) return stressFail(131);
    // Queued and never accepted: reset when the listener goes.
    const l = stack.tcpListen(stack.tcpFreePort(), 0) catch return stressFail(132);
    var queued: [4]*kernel_root.kernel.net.stack.Conn = undefined;
    var made: usize = 0;
    defer for (queued[0..made]) |cn| stack.tcpClose(cn);
    for (&queued) |*cn| {
        cn.* = stack.tcpConnect(loopback, l.port, 5000) catch break;
        made += 1;
    }
    stack.tcpUnlisten(l);
    if (made != queued.len) return stressFail(133);
    var buf: [8]u8 = undefined;
    for (queued[0..made]) |cn| {
        if (stack.tcpRead(cn, &buf, 5000)) |_| return stressFail(134) else |e| if (e != error.Reset) return stressFail(135);
    }
    // Idle with keepalive (30 ms, as the case set it): probed and
    // answered, still open after many of them.
    const l2 = stack.tcpListen(stack.tcpFreePort(), 0) catch return stressFail(136);
    defer stack.tcpUnlisten(l2);
    const client = stack.tcpConnect(loopback, l2.port, 5000) catch return stressFail(137);
    defer stack.tcpClose(client);
    const server = stack.tcpAccept(l2, 5000) catch return stressFail(138);
    defer stack.tcpClose(server);
    stack.tcpKeepalive(client, true);
    timer.sleepTicks(timer.msToTicks(300));
    const st = stack.tcpStatus(client);
    if (st.failed != null or st.closed) return stressFail(139);
}

/// UDP sockets made, bound, read from and closed over and over while
/// another thread sends to their port all the while.
fn stressUdpOpener() void {
    defer signalDone(&net_stress.done, &net_stress_queue);
    const stack = kernel_root.kernel.net.stack;
    var buf: [64]u8 = undefined;
    for (0..200) |_| {
        const u = stack.udpOpen() catch return stressFail(140);
        defer stack.udpClose(u);
        stack.udpBindSocket(u, 0, STRESS_UDP_PORT) catch continue; // (the last one's may not be gone yet)
        for (0..4) |_| _ = stack.udpRecv(u, &buf, false) catch {};
    }
}

const STRESS_UDP_PORT = 47_111;

/// SYNs to the churners' listener from a peer that is not there (what
/// goes to it is lost), one every 20 ms while the churners run: there
/// is always a half-open connection at the listener, past its limit of
/// one, and the churners' connections are made through SYN cookies,
/// from several CPUs at once.
fn stressFlood() void {
    defer signalDone(&net_stress.done, &net_stress_queue);
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    var i: u16 = 0;
    while (net_stress.churned.load(.acquire) < STRESS_CHURNERS) : (i +%= 1) {
        stack.tcpInject(ip(127, 0, 0, 2), ip(127, 0, 0, 1), .{ .src_port = 2000 + i % 1000, .dst_port = net_stress.port, .seq = @as(u32, i) * 99_991, .flags = .{ .syn = true }, .window = 65535, .mss = 1460 });
        net_stress.flooded.store(true, .release);
        timer.sleepTicks(@max(timer.msToTicks(20), 1));
    }
}

fn stressUdpSender() void {
    defer signalDone(&net_stress.done, &net_stress_queue);
    const stack = kernel_root.kernel.net.stack;
    const loopback = kernel_root.kernel.net.packet.ip(127, 0, 0, 1);
    for (0..2000) |i| {
        const data: [32]u8 = @splat(@truncate(i));
        stack.udpSend(loopback, 47_112, STRESS_UDP_PORT, &data) catch {};
        if (i % 64 == 0) thread.yield();
    }
}

/// TCP and UDP from every CPU at once, with the lock order checked all
/// the while: connections made, used and closed by several threads (one
/// in eight reset, half closed first by the server, so in TIME-WAIT here,
/// some through SYN cookies) while others send on connections that stay
/// open and a server accepts; a connection that times out, a listener
/// closed with connections queued, keepalive probes, TIME-WAIT running
/// out; UDP sockets made and closed while datagrams come for them. Then
/// nothing is left and the stack's memory (`stack.heldBytes`: the heap's
/// bytes in use are every user's) is as it was.
pub fn tcpConcurrency() u32 {
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    if (!networkTcpSettled()) return 1;
    // Warm: what the stack makes once (a CPU's loopback queue) is not
    // counted against the case.
    const memory = stack.heldBytes();
    const config = stack.tcp_config;
    const half_open = stack.tcp_half_open_limit;
    stack.tcp_config.time_wait = 100;
    stack.tcp_config.fin_timeout = 2000; // (and a peer that never ends its side)
    stack.tcp_config.rto_initial = 100;
    stack.tcp_config.syn_retries = 2;
    stack.tcp_config.keep_idle = 30;
    stack.tcp_config.keep_interval = 30;
    stack.tcp_config.keep_count = 3;
    stack.tcp_half_open_limit = 1; // (so that some of the churners' SYNs are answered with cookies)
    stack.tcp_lose_to = ip(127, 0, 0, 2);
    defer {
        stack.tcp_config = config;
        stack.tcp_half_open_limit = half_open;
        stack.tcp_lose_to = 0;
    }
    const cookies = stack.tcp_stats.cookies_taken;
    const l = stack.tcpListen(stack.tcpFreePort(), 0) catch return 2;
    net_stress = .{ .port = l.port, .listener = l, .to_accept = STRESS_CHURN * STRESS_CHURNERS };
    const workers = [_]*const fn () void{ stressServer, stressSender, stressSender, stressEnds, stressUdpOpener, stressUdpSender, stressFlood, stressChurner, stressChurner, stressChurner };
    comptime std.debug.assert(STRESS_CHURNERS == 3); // (the three above)
    var started: usize = 0;
    for (workers) |w| {
        _ = thread.spawn(w, null) catch break;
        started += 1;
    }
    waitForDone(&net_stress.done, started, &net_stress_queue);
    stack.tcpUnlisten(l);
    if (started != workers.len) return 3;
    const failed = net_stress.failed.load(.acquire);
    if (failed != 0) return failed;
    if (stack.tcp_stats.cookies_taken == cookies) return 4;
    if (!networkTcpSettled()) return 5;
    if (stack.heldBytes() != memory) return 6;
    return 0;
}

const CHAIN = 5;

/// Over the connection `from`, 8 bytes that name `tag`, read whole at
/// `to` and sent back: true if both came as sent.
fn echoTag(from: *kernel_root.kernel.net.stack.Conn, to: *kernel_root.kernel.net.stack.Conn, tag: u64) bool {
    const stack = kernel_root.kernel.net.stack;
    var msg: [8]u8 = undefined;
    std.mem.writeInt(u64, &msg, tag, .little);
    stack.tcpWrite(from, &msg, 5000) catch return false;
    var got: [8]u8 = undefined;
    var have: usize = 0;
    while (have < 8) {
        const n = stack.tcpRead(to, got[have..], 5000) catch return false;
        if (n == 0) return false;
        have += n;
    }
    if (!std.mem.eql(u8, &got, &msg)) return false;
    stack.tcpWrite(to, &got, 5000) catch return false;
    have = 0;
    while (have < 8) {
        const n = stack.tcpRead(from, got[have..], 5000) catch return false;
        if (n == 0) return false;
        have += n;
    }
    return std.mem.eql(u8, &got, &msg);
}

fn hashChainCases(listener: *kernel_root.kernel.net.stack.Listener, port: u16, loopback: u32) u32 {
    const stack = kernel_root.kernel.net.stack;
    // Local ports whose clients' ends all fall in one bucket: below the
    // range listeners' ports are chosen from, so never the listener's own
    // (a connection from it would open onto itself; see `timeWaitCases`).
    // The key is chosen at boot, so a bucket can have fewer than CHAIN
    // of these ports (about one boot in 700 for the first port's): then
    // the next port's bucket is taken.
    var ports: [CHAIN]u16 = undefined;
    const server: kernel_root.kernel.net.packet.tcp.Endpoint = .{ .addr = loopback, .port = port };
    var found: usize = 0;
    var first: u16 = 20_000;
    while (found < CHAIN and first < 20_064) : (first += 1) {
        ports[0] = first;
        const want = stack.tcpBucket(.{ .addr = loopback, .port = first }, server);
        found = 1;
        var p: u16 = first + 1;
        while (found < CHAIN and p < kernel_root.kernel.net.packet.tcp.PORT_FIRST) : (p += 1) {
            if (stack.tcpBucket(.{ .addr = loopback, .port = p }, server) == want) {
                ports[found] = p;
                found += 1;
            }
        }
    }
    if (found < CHAIN) return 10;
    var clients: [CHAIN]*kernel_root.kernel.net.stack.Conn = undefined;
    var servers: [CHAIN]*kernel_root.kernel.net.stack.Conn = undefined;
    var alive: [CHAIN]bool = @splat(false);
    defer for (0..CHAIN) |i| if (alive[i]) {
        stack.tcpClose(clients[i]);
        stack.tcpClose(servers[i]);
    };
    for (0..CHAIN) |i| {
        clients[i] = stack.tcpOpen(loopback, port, ports[i]) catch return 11;
        stack.tcpAwaitOpen(clients[i], 5000) catch {
            stack.tcpClose(clients[i]);
            return 12;
        };
        servers[i] = stack.tcpAccept(listener, 5000) catch {
            stack.tcpClose(clients[i]);
            return 13;
        };
        alive[i] = true;
        if (stack.tcpEnds(servers[i]).remote.port != ports[i]) return 14;
    }
    // The same ends again: no port for them.
    if (stack.tcpOpen(loopback, port, ports[1])) |cn| {
        stack.tcpClose(cn);
        return 15;
    } else |e| if (e != error.NoPorts) return 16; // (`EADDRNOTAVAIL`, as Linux)
    // Each gets what its own peer sent; then the one in the middle of
    // the chain goes, both its ends, and the others still find theirs.
    for (0..CHAIN) |i| if (!echoTag(clients[i], servers[i], @as(u64, ports[i]) << 8)) return 20;
    // (The server first: TIME-WAIT is its, and the client's end leaves
    // the chain at once.)
    const in_table = stack.tcpCount();
    stack.tcpClose(servers[2]);
    stack.tcpClose(clients[2]);
    alive[2] = false;
    if (stack.tcpCount() != in_table - 1) return 22;
    for (0..CHAIN) |i| if (alive[i] and !echoTag(clients[i], servers[i], @as(u64, ports[i]) << 8 | 1)) return 21;
    return 0;
}

fn timeWaitCases(listener: *kernel_root.kernel.net.stack.Listener, port: u16) u32 {
    const stack = kernel_root.kernel.net.stack;
    const loopback = kernel_root.kernel.net.packet.ip(127, 0, 0, 1);
    const reopened = stack.tcp_stats.time_wait_reopened;
    const recycled = stack.tcp_stats.time_wait_recycled;

    // The same two ends twice: the second SYN ends the first's TIME-WAIT.
    // From a port below the range listeners' ports are chosen from
    // (`tcpFreePort`), so never the listener's own: from that one the
    // connection would take its own SYN and open onto itself, and nothing
    // would come to accept (CI 2026-12-10: 40123, then in the range, came
    // up as the listener's port once).
    const local_port: u16 = 30_123;
    comptime std.debug.assert(local_port < kernel_root.kernel.net.packet.tcp.PORT_FIRST);
    _ = connectAndClose(listener, port, local_port) orelse return 10;
    if (stack.tcpCount() != 1) return 11; // the server's side, in TIME-WAIT
    const start = clock.nanos();
    const received = connectAndClose(listener, port, local_port) orelse return 12;
    if (clock.nanos() - start > 800 * std.time.ns_per_ms) return 13; // no SYN sent again
    if (stack.tcp_stats.time_wait_reopened - reopened != 1) return 14;
    if (stack.tcpCount() != 1) return 15;
    // A SYN from before (below what the old connection received): not a
    // new connection. (It is answered from TIME-WAIT; the reset that
    // answer gets from the port nobody has now ends the wait, as on Linux.)
    stack.tcpInject(loopback, loopback, .{ .src_port = local_port, .dst_port = port, .seq = received -% 100, .flags = .{ .syn = true }, .window = 65535 });
    if (stack.tcp_stats.time_wait_reopened - reopened != 1 or stack.tcpCount() > 1) return 16;

    // More connections than the table has slots: those in TIME-WAIT give
    // theirs up, oldest first, and every connection is made.
    const many = 1100;
    for (0..many) |i| {
        if (connectAndClose(listener, port, 0) == null) {
            kernel_root.print("  connection {d} of {d} failed\n", .{ i, many });
            return 20;
        }
    }
    if (stack.tcp_stats.time_wait_recycled == recycled) return 21;
    return 0;
}

// A record of block writes, for `tools/crash-replay`

/// One request's lines at a time: the page cache's I/O threads record
/// writes at once. A mutex, not a spinlock: a request's lines take a
/// while on the serial line.
var record_lock: Mutex = .{};
var record_line: [64 + 2 * 512]u8 = undefined;

/// Print `event` of a `block.recorder.Recorder` (blocks of 512 bytes) as
/// lines tagged `tag`: a flush as `F`, a write as `R <blocks>` and a `W
/// <lba> <hex>` line for each block, and after a write with Force Unit
/// Access a `D` line: it is on the medium (`tools/crash-replay/replay.zig`).
pub fn printRecord(tag: []const u8, event: kernel_root.kernel.block.recorder.Event) void {
    const serial = kernel_root.drivers.serial;
    record_lock.lock();
    defer record_lock.unlock();
    switch (event) {
        .flush => serial.puts(std.fmt.bufPrint(&record_line, "{s} F\n", .{tag}) catch unreachable),
        .write => |w| {
            serial.puts(std.fmt.bufPrint(&record_line, "{s} R {d}\n", .{ tag, w.count }) catch unreachable);
            for (0..w.count) |i| {
                serial.puts(std.fmt.bufPrint(&record_line, "{s} W {d} {x}\n", .{ tag, w.lba + i, w.block(i, 512) }) catch unreachable);
            }
            if (w.fua) serial.puts(std.fmt.bufPrint(&record_line, "{s} D\n", .{tag}) catch unreachable);
        },
    }
}

// The page cache (`src/kernel/pagecache.zig`)

const pagecache = kernel_root.kernel.pagecache;
pub const page_cache = pagecache;
const CACHE_PAGE = pagecache.PAGE_SIZE;
const block_device = kernel_root.kernel.block.device;

/// A disk in memory for the cache's cases, which fails writes or flushes
/// on command and counts what it was asked, in order: `last_write` and
/// `last_flush` are the numbers of the last write and flush among all its
/// calls, so a test can tell that a flush came after the writes.
const CacheDisk = struct {
    bytes: []u8 = &.{},
    fail_writes: Atomic(bool) = .init(false),
    fail_flush: Atomic(bool) = .init(false),
    /// A flush waits here while this is set (after it is counted).
    hold_flush: Atomic(bool) = .init(false),
    calls: Atomic(u64) = .init(0),
    writes: Atomic(u64) = .init(0),
    flushes: Atomic(u64) = .init(0),
    last_write: Atomic(u64) = .init(0),
    last_flush: Atomic(u64) = .init(0),

    const ops: block_device.Ops = .{ .read = read, .write = write, .flush = flush };

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block_device.Error!void {
        const d: *CacheDisk = @ptrCast(@alignCast(ctx));
        const at: usize = @intCast(lba * 512);
        @memcpy(buf, d.bytes[at..][0 .. @as(usize, count) * 512]);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block_device.Error!void {
        const d: *CacheDisk = @ptrCast(@alignCast(ctx));
        const n = d.calls.fetchAdd(1, .monotonic) + 1;
        _ = d.writes.fetchAdd(1, .monotonic);
        if (d.fail_writes.load(.monotonic)) return error.Io;
        const at: usize = @intCast(lba * 512);
        @memcpy(d.bytes[at..][0 .. @as(usize, count) * 512], data);
        _ = d.last_write.fetchMax(n, .monotonic);
    }

    fn flush(ctx: *anyopaque) block_device.Error!void {
        const d: *CacheDisk = @ptrCast(@alignCast(ctx));
        const n = d.calls.fetchAdd(1, .monotonic) + 1;
        _ = d.flushes.fetchAdd(1, .monotonic);
        while (d.hold_flush.load(.acquire)) thread.yield();
        if (d.fail_flush.load(.monotonic)) return error.Io;
        _ = d.last_flush.fetchMax(n, .monotonic);
    }

    /// Everything written has been flushed since.
    fn flushed(d: *const CacheDisk) bool {
        return d.last_flush.load(.monotonic) > d.last_write.load(.monotonic);
    }
};

var cache_disk: CacheDisk = .{};
var cache_dev: BlockDevice = undefined;

/// The test disk (`pages` pages, zeroed), as a cached object; null if
/// there is no memory.
fn openCacheDisk(pages: usize) ?*pagecache.Object {
    const bytes = heap.allocator.alloc(u8, pages * CACHE_PAGE) catch return null;
    @memset(bytes, 0);
    cache_disk = .{ .bytes = bytes };
    cache_dev = .{ .name = "cachetest", .block_size = 512, .blocks = pages * CACHE_PAGE / 512, .ctx = &cache_disk, .ops = &CacheDisk.ops };
    return pagecache.openDevice(&cache_dev) orelse {
        heap.allocator.free(bytes);
        return null;
    };
}

/// Its pages thrown away, its memory freed.
fn closeCacheDisk(o: *pagecache.Object) void {
    pagecache.closeDevice(o);
    heap.allocator.free(cache_disk.bytes);
}

/// Page `p` of the test disk holds what `diskPattern` writes with `seed`.
fn cacheDiskHas(p: usize, seed: u64) bool {
    return isDiskPattern(cache_disk.bytes[p * CACHE_PAGE ..][0..CACHE_PAGE], p * 8, seed);
}

var cache_page: [CACHE_PAGE]u8 = undefined;
var cache_page2: [CACHE_PAGE]u8 = undefined;

/// A second test disk, for a case that needs two objects.
var cache_disk2: CacheDisk = .{};
var cache_dev2: BlockDevice = undefined;

var away_thread: ?*thread.Thread = null;
var away_result: Atomic(u32) = .init(0);
var away_ended: Atomic(bool) = .init(false);
var away_object: *pagecache.Object = undefined;

fn awayAsker() void {
    away_result.store(if (pagecache.syncAway(away_object)) |_| 1 else |_| 2, .release);
    away_ended.store(true, .release);
}

fn awayFlushHeld() bool {
    return cache_disk.flushes.load(.monotonic) != 0;
}

fn awayAskerAsleep() bool {
    const t = away_thread orelse return false;
    return @as(*volatile thread.State, &t.state).* == .blocked;
}

fn awayAskerEnded() bool {
    return away_ended.load(.acquire);
}

/// A sync asked of a syncer (`pagecache.syncAway`) wakes the thread that
/// asked for it and no other: a thread whose own sync is held at its
/// disk's flush sleeps on while another's sync is asked and done (each
/// done sync woke every asker, which ran only to sleep again: half the
/// waits at the cache's lock while many small files were made). 0, or
/// the first failing check.
pub fn pageCacheSyncAway() u32 {
    const before = footprint();
    const saved = pagecache.limits();
    defer pagecache.setLimits(saved);
    pagecache.setLimits(quietLimits(saved));
    const o = openCacheDisk(8) orelse return 1;
    const bytes2 = heap.allocator.alloc(u8, 8 * CACHE_PAGE) catch {
        closeCacheDisk(o);
        return 2;
    };
    @memset(bytes2, 0);
    cache_disk2 = .{ .bytes = bytes2 };
    cache_dev2 = .{ .name = "cachetest2", .block_size = 512, .blocks = 8 * CACHE_PAGE / 512, .ctx = &cache_disk2, .ops = &CacheDisk.ops };
    const o2 = pagecache.openDevice(&cache_dev2) orelse {
        closeCacheDisk(o);
        heap.allocator.free(bytes2);
        return 3;
    };
    {
        defer {
            closeCacheDisk(o);
            pagecache.closeDevice(o2);
            heap.allocator.free(cache_disk2.bytes);
        }
        diskPattern(&cache_page, 0, 9);
        _ = pagecache.write(o, 0, &cache_page) catch return 4;
        _ = pagecache.write(o2, 0, &cache_page) catch return 5;
        cache_disk.hold_flush.store(true, .release);
        away_object = o;
        away_result.store(0, .release);
        away_ended.store(false, .release);
        away_thread = thread.spawn(awayAsker, null) catch {
            cache_disk.hold_flush.store(false, .release);
            return 6;
        };
        const ok_so_far: u32 = blk: {
            if (!waitFor(500, awayFlushHeld)) break :blk 7;
            if (!waitFor(500, awayAskerAsleep)) break :blk 8;
            const t = away_thread.?;
            const slices = @as(*volatile u64, &t.slices).*;
            // Another sync, asked and done while the first is held.
            pagecache.syncAway(o2) catch break :blk 9;
            if (!isDiskPattern(cache_disk2.bytes[0..CACHE_PAGE], 0, 9)) break :blk 10;
            timer.sleepTicks(2);
            if (away_ended.load(.acquire)) break :blk 11;
            // Not woken for it: no slice since.
            if (@as(*volatile u64, &t.slices).* != slices) break :blk 12;
            break :blk 0;
        };
        cache_disk.hold_flush.store(false, .release);
        const ended = waitFor(500, awayAskerEnded);
        away_thread = null;
        if (ok_so_far != 0) return ok_so_far;
        if (!ended) return 13;
        if (away_result.load(.acquire) != 1) return 14;
        if (!cacheDiskHas(0, 9)) return 15;
    }
    return if (untilFootprint(before)) 0 else 16;
}
/// Wait up to `ticks` for `cond()`.
fn waitFor(ticks: u64, comptime cond: fn () bool) bool {
    for (0..ticks) |_| {
        if (cond()) return true;
        timer.sleepTicks(1);
    }
    return cond();
}

/// Limits for a case: the kernel's, with nothing written back by age or
/// threshold unless the case says so.
fn quietLimits(saved: pagecache.Limits) pagecache.Limits {
    var l = saved;
    l.expire_ticks = 1 << 40;
    l.period_ticks = 1 << 30;
    l.background_pages = 1 << 20;
    l.hard_pages = 1 << 20;
    return l;
}

/// The page cache on a disk in memory: writes stay in memory until a
/// `sync`, which writes them back and flushes after the last write before
/// it returns; reads come from the cache; `/proc/meminfo`'s numbers count
/// it. A write-back that fails sticks: every `sync` after it fails, the
/// page is never dropped or made clean, and the device counts the error,
/// until the page is rewritten whole. A failed flush sticks too, until
/// the object is truncated. Then the disk is closed and the kernel's
/// memory is as before. 0, or the first failing check.
pub fn pageCacheBasics() u32 {
    const before = footprint();
    const saved = pagecache.limits();
    defer pagecache.setLimits(saved);
    pagecache.setLimits(quietLimits(saved));
    const o = openCacheDisk(16) orelse return 1;
    {
        defer closeCacheDisk(o);
        if (pagecache.openDevice(&cache_dev) != o) return 2; // one object per device
        for (0..8) |p| {
            diskPattern(&cache_page, p * 8, 1);
            if ((pagecache.write(o, p * CACHE_PAGE, &cache_page) catch return 3) != CACHE_PAGE) return 3;
        }
        if (cache_disk.writes.load(.monotonic) != 0) return 4; // all in memory still
        if (pagecache.stateOf(o, 3) != .dirty) return 5;
        const info = pagecache.meminfo();
        if (info.buffers < 8 or info.dirty < 8) return 6;
        // Read back from the cache, across pages.
        const r = pagecache.read(o, 3 * CACHE_PAGE + 100, &cache_page2) catch return 7;
        if (r != CACHE_PAGE) return 7;
        diskPattern(&cache_page, 3 * 8, 1);
        if (!std.mem.eql(u8, cache_page[100..], cache_page2[0 .. CACHE_PAGE - 100])) return 8;
        pagecache.sync(o) catch return 9;
        if (cache_disk.writes.load(.monotonic) != 8 or !cache_disk.flushed()) return 10;
        for (0..8) |p| if (!cacheDiskHas(p, 1)) return 11;
        if (pagecache.stateOf(o, 3) != .clean) return 12;

        // A write-back fails: every sync says so, and the page stays.
        diskPattern(&cache_page, 9 * 8, 2);
        _ = pagecache.write(o, 9 * CACHE_PAGE, &cache_page) catch return 13;
        cache_disk.fail_writes.store(true, .monotonic);
        if (pagecache.sync(o)) |_| return 14 else |_| {}
        cache_disk.fail_writes.store(false, .monotonic);
        for (0..3) |_| {
            if (pagecache.sync(o)) |_| return 15 else |e| if (e != error.Io) return 15;
        }
        if (pagecache.stateOf(o, 9) != .failed) return 16;
        if (pagecache.volumeOf(o).writeback_errors != 1) return 17;
        _ = pagecache.dropClean();
        if (pagecache.stateOf(o, 9) != .failed) return 18;
        if (pagecache.meminfo().dirty < 1) return 19;
        // Rewritten whole: an ordinary page again.
        diskPattern(&cache_page, 9 * 8, 3);
        _ = pagecache.write(o, 9 * CACHE_PAGE, &cache_page) catch return 20;
        pagecache.sync(o) catch return 21;
        if (!cacheDiskHas(9, 3)) return 22;

        // A flush fails: it sticks too, until the object is truncated.
        _ = pagecache.write(o, 10 * CACHE_PAGE, "x") catch return 23;
        cache_disk.fail_flush.store(true, .monotonic);
        if (pagecache.sync(o)) |_| return 24 else |_| {}
        cache_disk.fail_flush.store(false, .monotonic);
        if (pagecache.sync(o)) |_| return 25 else |_| {}
        if (pagecache.volumeOf(o).flush_errors != 1) return 26;
        pagecache.truncate(o, 16 * CACHE_PAGE);
        pagecache.sync(o) catch return 27;
        // Past the end is refused.
        if (pagecache.write(o, 16 * CACHE_PAGE, "y")) |_| return 28 else |_| {}
    }
    if (pagecache.stats().pages != 0) return 29;
    return if (untilFootprint(before)) 0 else 30;
}

fn cacheClean() bool {
    const s = pagecache.stats();
    return s.dirty == 0 and s.writeback == 0;
}

/// The write-back thread's passes when `pageCacheWriteback` began waiting.
var passes_before: u64 = 0;

fn passCounted() bool {
    return pagecache.passes.load(.monotonic) != passes_before;
}

fn cacheAtBackground() bool {
    const s = pagecache.stats();
    return s.dirty + s.writeback <= 3;
}

/// Write-back by the thread: on its timer (a short period, pages that
/// expire at once), and when a writer passes the background threshold;
/// a writer at the hard threshold writes back itself and the dirty pages
/// never grow past it. 0, or the first failing check.
pub fn pageCacheWriteback() u32 {
    const before = footprint();
    const saved = pagecache.limits();
    defer pagecache.setLimits(saved);
    var l = quietLimits(saved);
    const o = openCacheDisk(64) orelse return 1;
    {
        defer closeCacheDisk(o);
        // The timer: a pass every two ticks, every page due at once.
        l.period_ticks = 2;
        l.expire_ticks = 0;
        pagecache.setLimits(l);
        passes_before = pagecache.passes.load(.monotonic);
        diskPattern(&cache_page, 1 * 8, 4);
        _ = pagecache.write(o, CACHE_PAGE, &cache_page) catch return 2;
        if (!waitFor(500, cacheClean)) return 3;
        // The thread counts a pass after the pass and its trim: the page
        // can be seen clean a moment before that.
        if (!waitFor(500, passCounted)) return 4;
        if (!cacheDiskHas(1, 4)) return 5;
        if (cache_disk.flushes.load(.monotonic) != 0) return 6; // write-back is not a flush
        // The background threshold: nothing expires, the period is long,
        // and still the thread brings the dirty pages down to it at once.
        l = quietLimits(saved);
        l.background_pages = 3;
        pagecache.setLimits(l);
        for (0..12) |p| {
            diskPattern(&cache_page, p * 8, 5);
            _ = pagecache.write(o, p * CACHE_PAGE, &cache_page) catch return 7;
        }
        if (!waitFor(500, cacheAtBackground)) return 8;
        // The hard threshold: the writer itself writes back.
        l = quietLimits(saved);
        l.hard_pages = 4;
        pagecache.setLimits(l);
        const throttled = pagecache.stats().throttled;
        const big = heap.allocator.alloc(u8, 32 * CACHE_PAGE) catch return 9;
        defer heap.allocator.free(big);
        diskPattern(big, 16 * 8, 6);
        _ = pagecache.write(o, 16 * CACHE_PAGE, big) catch return 10;
        const s = pagecache.stats();
        if (s.dirty + s.writeback > 5) return 11;
        if (s.throttled < throttled + 20) return 12;
        pagecache.sync(o) catch return 13;
        for (16..48) |p| if (!cacheDiskHas(p, 6)) return 14;
    }
    if (pagecache.stats().pages != 0) return 15;
    return if (untilFootprint(before)) 0 else 16;
}

/// Under memory pressure: a cache bounded to 8 pages never holds more,
/// drops clean pages first, and writes back dirty ones rather than lose
/// them; with the machine short of memory, clean pages go before a new
/// one is taken. 0, or the first failing check.
pub fn pageCachePressure() u32 {
    const before = footprint();
    const saved = pagecache.limits();
    defer pagecache.setLimits(saved);
    var l = quietLimits(saved);
    l.max_pages = 8;
    pagecache.setLimits(l);
    const o = openCacheDisk(48) orelse return 1;
    {
        defer closeCacheDisk(o);
        const evictions = pagecache.stats().evictions;
        for (0..32) |p| {
            _ = pagecache.read(o, p * CACHE_PAGE, &cache_page) catch return 2;
            if (pagecache.stats().pages > 8) return 3;
        }
        if (pagecache.stats().evictions < evictions + 24) return 4;
        // Dirty pages beyond the bound: written back, never lost.
        for (0..32) |p| {
            diskPattern(&cache_page, p * 8, 7);
            _ = pagecache.write(o, p * CACHE_PAGE, &cache_page) catch return 5;
            if (pagecache.stats().pages > 8) return 6;
        }
        for (0..32) |p| {
            _ = pagecache.read(o, p * CACHE_PAGE, &cache_page) catch return 7;
            if (!isDiskPattern(&cache_page, p * 8, 7)) return 8;
        }
        // The machine short of memory: clean pages go first.
        pagecache.sync(o) catch return 9;
        l.max_pages = saved.max_pages;
        l.low_free = pmm.totalPages();
        pagecache.setLimits(l);
        _ = pagecache.read(o, 40 * CACHE_PAGE, &cache_page) catch return 10;
        // The new page, or none: woken by the new limits, the thread drops
        // clean pages too while memory is short, perhaps this one already.
        if (pagecache.stats().pages > 1) return 11;
    }
    return if (pagecache.stats().pages == 0 and untilFootprint(before)) 0 else 12;
}

const CACHE_WORKERS = 8;
const CACHE_WORKER_PAGES = 6;
const CACHE_ROUNDS = 12;
var cache_object: ?*pagecache.Object = null;
var cache_next_worker: Atomic(usize) = .init(0);
var cache_errors: Atomic(usize) = .init(0);
var cache_done: usize = 0;

/// Where worker `me`'s part of the shared page (the last one) is.
fn cacheShared(me: usize) usize {
    return CACHE_WORKERS * CACHE_WORKER_PAGES * CACHE_PAGE + me * 512;
}

/// One of `pageCacheParallel`'s threads: writes its own pages again and
/// again, and its part of one shared page, reads back, and syncs.
fn cacheWorker() void {
    defer signalDone(&cache_done, &done_queue);
    const me = cache_next_worker.fetchAdd(1, .monotonic);
    const o = cache_object.?;
    const buf = heap.allocator.alloc(u8, CACHE_PAGE + 512) catch return noteCacheError();
    defer heap.allocator.free(buf);
    for (0..CACHE_ROUNDS) |round| {
        const p = me * CACHE_WORKER_PAGES + round % CACHE_WORKER_PAGES;
        const seed = (@as(u64, me) << 32) | round;
        diskPattern(buf[0..CACHE_PAGE], p * 8, seed);
        _ = pagecache.write(o, p * CACHE_PAGE, buf[0..CACHE_PAGE]) catch return noteCacheError();
        noteCpu();
        diskPattern(buf[CACHE_PAGE..], 1000 + me, seed);
        _ = pagecache.write(o, cacheShared(me), buf[CACHE_PAGE..]) catch return noteCacheError();
        @memset(buf, 0xEE);
        _ = pagecache.read(o, p * CACHE_PAGE, buf[0..CACHE_PAGE]) catch return noteCacheError();
        if (!isDiskPattern(buf[0..CACHE_PAGE], p * 8, seed)) return noteCacheError();
        _ = pagecache.read(o, cacheShared(me), buf[CACHE_PAGE..]) catch return noteCacheError();
        if (!isDiskPattern(buf[CACHE_PAGE..], 1000 + me, seed)) return noteCacheError();
        if (round % 4 == 3) pagecache.sync(o) catch return noteCacheError();
        noteCpu();
    }
}

fn noteCacheError() void {
    _ = cache_errors.fetchAdd(1, .monotonic);
}

/// Eight threads at once on one cached disk, from several CPUs where
/// there are several: each its own pages and its own part of a shared
/// one, with the cache bounded below what they use (pages dropped and
/// written back while others copy), the write-back thread making a pass
/// every tick and syncs between. Everything is on the disk at the end,
/// and the memory is as before. 0, or the first failing check.
pub fn pageCacheParallel() u32 {
    const before = footprint();
    const saved = pagecache.limits();
    defer pagecache.setLimits(saved);
    var l = saved;
    l.max_pages = 20;
    l.period_ticks = 1;
    l.expire_ticks = 2;
    l.background_pages = 8;
    l.hard_pages = 14;
    pagecache.setLimits(l);
    const o = openCacheDisk(CACHE_WORKERS * CACHE_WORKER_PAGES + 1) orelse return 1;
    {
        defer closeCacheDisk(o);
        cache_object = o;
        cache_next_worker.store(0, .monotonic);
        cache_errors.store(0, .monotonic);
        cache_done = 0;
        seen_cpus.store(0, .monotonic);
        var started: usize = 0;
        while (started < CACHE_WORKERS) : (started += 1) {
            _ = thread.spawn(cacheWorker, null) catch break;
        }
        waitForDone(&cache_done, started, &done_queue);
        if (started != CACHE_WORKERS) return 2;
        if (cache_errors.load(.monotonic) != 0) return 3;
        if (schedulingCpus() > 1 and @popCount(seen_cpus.load(.monotonic)) < 2) return 4;
        pagecache.sync(o) catch return 5;
        for (0..CACHE_WORKERS) |me| {
            for (0..CACHE_WORKER_PAGES) |i| {
                // The last round that wrote the page.
                var last: usize = CACHE_ROUNDS - 1;
                while (last % CACHE_WORKER_PAGES != i) last -= 1;
                if (!cacheDiskHas(me * CACHE_WORKER_PAGES + i, (@as(u64, me) << 32) | last)) return 6;
            }
            const seed = (@as(u64, me) << 32) | (CACHE_ROUNDS - 1);
            if (!isDiskPattern(cache_disk.bytes[cacheShared(me)..][0..512], 1000 + me, seed)) return 7;
        }
        if (!cache_disk.flushed()) return 8;
    }
    return if (pagecache.stats().pages == 0 and untilFootprint(before)) 0 else 9;
}

/// The page cache on the NVMe disk's second partition, in blocks no
/// other case uses (from its block 5000: pages 625 on): the blocks there
/// saved, a pattern written through the cache, `sync` (write-back, then
/// the controller's Flush command before it returns), read back past the
/// cache and through it (from memory), and what was there put back the
/// same way. Everything dropped after, the memory as before. 0, or the
/// first failing check.
pub fn pageCacheNvme() u32 {
    const before = footprint();
    const d = blockDevice(disk_target.name("p2")) orelse return 1;
    const o = pagecache.openDevice(d) orelse return 2;
    const first: u64 = 625;
    const pages = 32;
    {
        const saved = heap.allocator.alloc(u8, pages * CACHE_PAGE) catch return 3;
        defer heap.allocator.free(saved);
        const buf = heap.allocator.alloc(u8, pages * CACHE_PAGE) catch return 4;
        defer heap.allocator.free(buf);
        d.read(first * 8, pages * 8, saved) catch return 5;
        diskPattern(buf, first * 8, 8);
        const flushes = disk_target.flushes();
        _ = pagecache.write(o, first * CACHE_PAGE, buf) catch return 6;
        pagecache.sync(o) catch return 7;
        if (disk_target.flushes() == flushes) return 8;
        @memset(buf, 0);
        d.read(first * 8, pages * 8, buf) catch return 9;
        if (!isDiskPattern(buf, first * 8, 8)) return 10;
        // Its own pages asked of the disk (`pagecache.askedOf`): the cache's
        // count of reads is every object's, which the page cache's threads
        // and a filesystem's committer move meanwhile.
        const asked = pagecache.askedOf(o);
        @memset(buf, 0);
        _ = pagecache.read(o, first * CACHE_PAGE, buf) catch return 11;
        if (!isDiskPattern(buf, first * 8, 8) or pagecache.askedOf(o) != asked) return 12;
        // Put back.
        _ = pagecache.write(o, first * CACHE_PAGE, saved) catch return 13;
        pagecache.sync(o) catch return 14;
        d.read(first * 8, pages * 8, buf) catch return 15;
        if (!std.mem.eql(u8, buf, saved)) return 16;
    }
    if (pagecache.dropAll() != 0) return 17;
    if (pagecache.volumeOf(o).writeback_errors != 0) return 18;
    return if (untilFootprint(before)) 0 else 19;
}

/// The NVMe commands sent so far, on every I/O queue.
fn nvmeCommands() u64 {
    return disk_target.commands();
}

const RUN_FIRST: u64 = 625;
const RUN_PAGES = 32;
const RUN_READERS = 4;
var run_object: ?*pagecache.Object = null;
var run_buf: []u8 = &.{};
var run_next: Atomic(usize) = .init(0);
var run_errors: Atomic(usize) = .init(0);
var run_done: usize = 0;

/// One of `pageCacheNvmeRuns`'s readers: its own pages, cold, in one call.
fn runReader() void {
    defer signalDone(&run_done, &done_queue);
    const me = run_next.fetchAdd(1, .monotonic);
    const per = RUN_PAGES / RUN_READERS;
    const at = me * per * CACHE_PAGE;
    _ = pagecache.read(run_object.?, RUN_FIRST * CACHE_PAGE + at, run_buf[at..][0 .. per * CACHE_PAGE]) catch {
        _ = run_errors.fetchAdd(1, .monotonic);
    };
}

/// The page cache's requests of many pages on the NVMe disk (the blocks
/// `pageCacheNvme` uses, saved and put back): 32 dirty pages in a row
/// are one write command and the flush after it; read back cold a page
/// at a time, a few requests, the rest read ahead; four threads reading
/// their own pages cold at once have their commands in flight together.
/// 0, or the first failing check.
pub fn pageCacheNvmeRuns() u32 {
    const before = footprint();
    const d = blockDevice(disk_target.name("p2")) orelse return 1;
    const o = pagecache.openDevice(d) orelse return 2;
    const bytes = RUN_PAGES * CACHE_PAGE;
    {
        const saved = heap.allocator.alloc(u8, bytes) catch return 3;
        defer heap.allocator.free(saved);
        const buf = heap.allocator.alloc(u8, bytes) catch return 4;
        defer heap.allocator.free(buf);
        d.read(RUN_FIRST * 8, RUN_PAGES * 8, saved) catch return 5;
        diskPattern(buf, RUN_FIRST * 8, 21);
        _ = pagecache.write(o, RUN_FIRST * CACHE_PAGE, buf) catch return 6;
        const s0 = pagecache.stats();
        const c0 = nvmeCommands();
        pagecache.sync(o) catch return 7;
        if (pagecache.stats().write_requests - s0.write_requests != 1) return 8;
        if (nvmeCommands() - c0 > 3) return 9; // the write and the flush (and one of someone else's, perhaps)
        // Cold, a page at a time: two pages read before the sequence is
        // seen, then windows read ahead.
        _ = pagecache.dropAll();
        @memset(buf, 0);
        const s1 = pagecache.stats();
        for (0..RUN_PAGES) |p| {
            _ = pagecache.read(o, (RUN_FIRST + p) * CACHE_PAGE, buf[p * CACHE_PAGE ..][0..CACHE_PAGE]) catch return 10;
        }
        if (!isDiskPattern(buf, RUN_FIRST * 8, 21)) return 11;
        const s2 = pagecache.stats();
        if (s2.read_requests - s1.read_requests > 8) return 12;
        if (s2.readahead_pages - s1.readahead_pages < RUN_PAGES / 2) return 13;
        // Four readers at once, each its own pages cold: commands in
        // flight together (tried a few times: the threads must overlap).
        var overlapped = false;
        for (0..10) |_| {
            _ = pagecache.dropAll();
            @memset(buf, 0);
            disk_target.resetPeak();
            run_object = o;
            run_buf = buf;
            run_next.store(0, .monotonic);
            run_errors.store(0, .monotonic);
            run_done = 0;
            var started: usize = 0;
            while (started < RUN_READERS) : (started += 1) {
                _ = thread.spawn(runReader, null) catch break;
            }
            waitForDone(&run_done, started, &done_queue);
            if (started != RUN_READERS or run_errors.load(.monotonic) != 0) return 14;
            if (!isDiskPattern(buf, RUN_FIRST * 8, 21)) return 15;
            if (disk_target.peak() >= 2) {
                overlapped = true;
                break;
            }
        }
        if (!overlapped) return 16;
        // Requests started and waited for by nobody: every other page
        // read first (plainly: nothing read ahead with it), then all of
        // them asked for at once, so the sixteen between are sixteen
        // requests waiting together; an I/O thread takes eight and starts
        // them all, waiting for none: each ends by its interrupt, which
        // takes every completion (no thread took one by waiting for it).
        _ = pagecache.dropAll();
        for (0..RUN_PAGES / 2) |p| {
            _ = pagecache.readPlain(o, (RUN_FIRST + 2 * p) * CACHE_PAGE, buf[2 * p * CACHE_PAGE ..][0..CACHE_PAGE]) catch return 23;
        }
        disk_target.resetPeak();
        const started_before = pagecache.stats().started;
        pagecache.prefetch(o, RUN_FIRST, RUN_PAGES);
        @memset(buf, 0);
        for (0..RUN_PAGES) |p| {
            _ = pagecache.read(o, (RUN_FIRST + p) * CACHE_PAGE, buf[p * CACHE_PAGE ..][0..CACHE_PAGE]) catch return 24;
        }
        if (!isDiskPattern(buf, RUN_FIRST * 8, 21)) return 25;
        if (pagecache.stats().started < started_before + 8) return 26;
        // (The driver looks at its queues on its way back to waiting, and
        // may find completions there before their interrupt: no thread of
        // the kernel's waits for them either way, so that is not counted.)
        // Put back.
        _ = pagecache.write(o, RUN_FIRST * CACHE_PAGE, saved) catch return 17;
        pagecache.sync(o) catch return 18;
        d.read(RUN_FIRST * 8, RUN_PAGES * 8, buf) catch return 19;
        if (!std.mem.eql(u8, buf, saved)) return 20;
    }
    if (pagecache.dropAll() != 0) return 21;
    return if (untilFootprint(before)) 0 else 22;
}

var tcp_poker_stop = std.atomic.Value(bool).init(false);
var tcp_poker_done: usize = 0;
var tcp_poker_waiter: WaitQueue = .{};

/// Wakes TCP's thread again and again, every few microseconds, until told
/// to stop: so that it is often taking in some CPU's loopback queue.
fn tcpPokerBody() void {
    while (!tcp_poker_stop.load(.acquire)) {
        kernel_root.kernel.net.stack.pokeTcp();
        // Ten microseconds to the next, given to whoever waits for this
        // CPU. (A megabyte over loopback took up to 15 s with this at
        // work, and once in CI more than the watchdog's 90: each round of
        // TCP's thread sets its timer again, and each time CPU 0 was
        // interrupted to set its own, `timer.addLocked`, so the program
        // on CPU 0 stood still until the timer's deadline. It is
        // interrupted now only if its timer is set too late.)
        const until = clock.nanos() + 10_000;
        while (clock.nanos() < until and !tcp_poker_stop.load(.acquire)) thread.yield();
    }
    signalDone(&tcp_poker_done, &tcp_poker_waiter);
}

/// Run `/test/sockets` `rounds` times while TCP's thread is woken every
/// few microseconds (`tcpPokerBody`): what a program sends to itself over
/// loopback is then often taken in by TCP's thread rather than by the
/// call that sent it. Returns the first failing check of a run (its exit
/// status), or 0. Needs two CPUs (0 without them).
pub fn socketsWhileTcpPoked(rounds: usize) u64 {
    if (percpu.count() < 2) return 0;
    tcp_poker_stop.store(false, .release);
    tcp_poker_done = 0;
    _ = thread.spawn(tcpPokerBody, null) catch return 1000;
    defer {
        tcp_poker_stop.store(true, .release);
        waitForDone(&tcp_poker_done, 1, &tcp_poker_waiter);
    }
    for (0..rounds) |_| {
        const code = runProgram("/test/sockets") orelse return 1001;
        if (code != 0) return code;
    }
    return 0;
}

// The completion core (`io.zig`)

const io = kernel_root.kernel.io;
const kpipe = kernel_root.kernel.pipe;
var rq_lock: SpinLock = .{ .rank = .condition };
var rq_queue: io.Queue = .{};
var rq_done: usize = 0;
var rq_done_q: WaitQueue = .{};
var rq_pipe: *kpipe.Pipe = undefined;
/// A page for the pipe test (not on the stack).
var rq_page: [kpipe.SIZE]u8 = undefined;

/// Ends the first request on `rq_queue` with 77 once there is one.
fn rqEnder() void {
    while (true) {
        {
            const held = rq_lock.acquire();
            defer rq_lock.release(held);
            if (rq_queue.endFirst(77) != null) break;
        }
        timer.sleepTicks(1);
    }
    signalDone(&rq_done, &rq_done_q);
}

/// Writes "abc" to `rq_pipe` once a reader waits on it.
fn rqPipeWriter() void {
    while (kpipe.waiting(rq_pipe) == 0) timer.sleepTicks(1);
    _ = kpipe.write(rq_pipe, "abc", false, true);
    signalDone(&rq_done, &rq_done_q);
}

/// Reads 100 bytes from `rq_pipe` once a writer waits on it.
fn rqPipeReader() void {
    while (kpipe.waiting(rq_pipe) == 0) timer.sleepTicks(1);
    var buf: [100]u8 = undefined;
    _ = kpipe.read(rq_pipe, &buf, false);
    signalDone(&rq_done, &rq_done_q);
}

/// Requests and their waiters (`io.zig`, `io_core.zig`): a request ended
/// by another thread brings its result; one whose deadline comes is
/// cancelled and leaves nothing behind (no request in the queue, no
/// timer); a pipe's reader that waits is handed the bytes by the write,
/// and a writer that waits has its bytes put in by the read that made the
/// room. Returns 0, or the first failing check.
pub fn ioRequests() u32 {
    rq_queue = .{};
    rq_done = 0;
    // Ended by another thread, with its result.
    _ = thread.spawn(rqEnder, null) catch return 1;
    {
        const held = rq_lock.acquire();
        defer rq_lock.release(held);
        var w = io.Waiter.init();
        if (w.wait(&rq_queue, &rq_lock, null, .never) != .ended) return 2;
        if (w.req.result != 77 or !w.req.ended()) return 3;
    }
    waitForDone(&rq_done, 1, &rq_done_q);
    // Its deadline comes first: cancelled, the queue empty, no timer left.
    {
        const held = rq_lock.acquire();
        defer rq_lock.release(held);
        var w = io.Waiter.init();
        if (w.wait(&rq_queue, &rq_lock, timer.now() + 3, .never) != .timed_out) return 4;
        if (!rq_queue.empty() or w.req.state.load(.acquire) != .cancelled) return 5;
        // A deadline already past: no wait at all.
        var late = io.Waiter.init();
        if (late.wait(&rq_queue, &rq_lock, timer.now(), .signal) != .timed_out) return 6;
        if (!rq_queue.empty()) return 7;
    }
    if (timer.pendingWakeTimersOf(thread.current()) != 0) return 8;
    // A pipe's waiting reader is handed the bytes.
    rq_pipe = kpipe.create() catch return 9;
    defer {
        kpipe.closeEnd(rq_pipe, .read);
        kpipe.closeEnd(rq_pipe, .write);
    }
    _ = thread.spawn(rqPipeWriter, null) catch return 10;
    var buf: [16]u8 = undefined;
    switch (kpipe.read(rq_pipe, &buf, false)) {
        .bytes => |n| if (n != 3 or !std.mem.eql(u8, buf[0..3], "abc")) return 11,
        else => return 12,
    }
    waitForDone(&rq_done, 2, &rq_done_q);
    if (kpipe.waiting(rq_pipe) != 0 or kpipe.state(rq_pipe).readable) return 13;
    // A waiting writer's bytes are put in by the read that makes room.
    const full = &rq_page;
    @memset(full, 1);
    if (kpipe.write(rq_pipe, full, true, true) != .bytes) return 14;
    _ = thread.spawn(rqPipeReader, null) catch return 15;
    switch (kpipe.write(rq_pipe, &(@as([50]u8, @splat(2))), false, true)) {
        .bytes => |n| if (n != 50) return 16,
        else => return 17,
    }
    waitForDone(&rq_done, 3, &rq_done_q);
    // What is left: the first page less 100, then the 50.
    const left = &rq_page;
    switch (kpipe.read(rq_pipe, left, true)) {
        .bytes => |n| if (n != kpipe.SIZE - 100 + 50 or left[n - 1] != 2 or left[0] != 1) return 18,
        else => return 19,
    }
    return 0;
}

/// The network's counters, printed when a check over a card fails: the
/// stack's, and for each card whose driver is a process its own and its
/// rings' counters, so a frame that went nowhere shows where it stopped.
pub fn printNetState() void {
    const stack = kernel_root.kernel.net.stack;
    const s = stack.stats;
    kernel_root.print("  stack: received {d} dropped {d} sent {d} arp_asked {d}\n", .{ s.received, s.dropped, s.sent, s.arp_asked });
    for (pcinet.all()) |*c| {
        if (c.claim == null) continue;
        const h = pcinet.header(c);
        kernel_root.print("  card: {any}\n  rings: tx {d}/{d} rx {d}/{d} up {}\n", .{
            c.stats,
            @atomicLoad(u32, &h.tx_head, .acquire),
            @atomicLoad(u32, &h.tx_tail, .acquire),
            @atomicLoad(u32, &h.rx_head, .acquire),
            @atomicLoad(u32, &h.rx_tail, .acquire),
            pcinet.isUp(c),
        });
    }
}

/// The card's driver waited for and the card given an address of its own
/// if it has none (QEMU's 10.0.2.15/24, through 10.0.2.2), for a case
/// that runs IP over another interface beside an addressed `eth0`:
/// whether one was set here (the caller takes it away after, with
/// `stack.setAddress(0, 0, 0)`).
pub fn cardAddressed() bool {
    const stack = kernel_root.kernel.net.stack;
    const ip = kernel_root.kernel.net.packet.ip;
    _ = driver_programs.waitCards(10_000);
    if (stack.card.address != 0) return false;
    stack.setAddress(ip(10, 0, 2, 15), ip(255, 255, 255, 0), ip(10, 0, 2, 2));
    return true;
}
