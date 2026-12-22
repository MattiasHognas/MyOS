//! The driver interface (`driver.zig`) for a driver that runs as a
//! process: the same `Api` a driver in the kernel is handed, with system
//! calls on a PCI device's descriptor (`pcidev_uapi.zig`) behind it. A
//! driver written against the interface runs in ring 3 with this, and
//! in ring 0 with `kernel/driver_impl.zig`.
//!
//! In a process the interface's addresses are the process's terms:
//!
//! - `pci_bar` gives the BAR's offset in the descriptor, and
//!   `map_registers` maps what that names, so a driver that maps
//!   `pci_bar(d, i) + off` gets the registers it would in the kernel;
//! - `alloc_page` gives the bus address the device is told (translated
//!   by the IOMMU), and `page_address` the process's address of it;
//! - `msix_setup`'s handlers (entries 0 and 1, each on a vector of its
//!   own) are called from `wait_while`, the one place a driver waits: it
//!   reads the descriptor, which says how many interrupts of each entry
//!   came, and calls the handler of each that had one, then asks the
//!   driver's check again; while a disk has requests its driver
//!   has not ended, the wait also ends every 10 ms (`BLOCK_TICK_MS`), so
//!   that the driver can watch their time.
//!
//! One device a process, one thread: its locks are nothing, and the one
//! thread it may start (`thread_spawn`) is the process's own, run by
//! `run` once the probe has returned. A network card it registers is the
//! kernel's card for the device, behind the memory the two share
//! (`pcidev_uapi.zig`, "A network card whose driver is the process"):
//! frames the driver receives are put in it and told of in batches,
//! and frames the kernel put in are handed to the driver's `send` each
//! time the driver comes to wait, after which it looks once at what it
//! received (the driver's `poll`). Each input device it registers (up
//! to `uapi.INPUT_DEVICES`) is an event device of the kernel's, behind a
//! page the two share: the events of all of them are put in and told of
//! together each time the driver comes to wait, and once the probe is
//! done the kernel is told every device found is there (`INPUT_READY`).
//! A disk it registers is the kernel's disk for the device, behind the
//! rings the two share (`pcidev_uapi.zig`, "A disk whose driver is the
//! process"): each time the driver comes to wait, the ends it put in are
//! told of in one call, and every request the kernel put in is handed
//! to the driver's `submit`, for as long as it takes them.
//! A display it registers is the kernel's display for the device
//! (`pcidev_uapi.zig`, "A display whose driver is the process") in the
//! same way: its requests handed to its `submit`, its ends told of in
//! one call before it waits, and while it has requests the device has
//! not answered it looks for a while first (`pollGpu`). What its
//! outputs are goes to the kernel in a call of its own (`gpu_outputs`).
//! Freestanding: it makes its own system calls and imports nothing but
//! the two files beside it.

/// The interface, and the device's calls, for the driver that uses this.
const std = @import("std");
pub const driver = @import("driver.zig");
pub const uapi = @import("pcidev_uapi.zig");

const SYS_READ = 0;
const SYS_WRITE = 1;
const SYS_OPEN = 2;
const SYS_CLOSE = 3;
const SYS_MMAP = 9;
const SYS_IOCTL = 16;
const SYS_NANOSLEEP = 35;
const SYS_SCHED_YIELD = 24;
const SYS_EXIT_GROUP = 231;
const SYS_CLOCK_GETTIME = 228;
const SYS_PPOLL = 271;
const SYS_RT_SIGACTION = 13;

const PollFd = extern struct { fd: i32, events: i16, revents: i16 = 0 };
const POLLIN: i16 = 1;

/// How often the wait ends while a disk has requests in flight.
pub const BLOCK_TICK_MS = 10;
/// How long the driver looks again and again before it waits, while a
/// disk has requests in flight (`pollBlock`): about a cold read's time
/// under QEMU, so that its end is taken as it comes, without the
/// interrupt's wake-up.
pub const BLOCK_POLL_NS = 100 * 1000;

/// Whether the driver looks before it waits (`pollBlock`): its program
/// may say not, for the tests of its interrupt.
pub var block_look: *const fn () bool = &alwaysLook;

/// Whether the device has commands it has not answered, for a driver
/// that must tell it of them again when it does not (its program says
/// so): while it does, the wait ends every `BLOCK_TICK_MS`, as a disk's
/// does, so that the driver's check can look at their time.
pub var device_busy: ?*const fn () bool = null;

fn alwaysLook() bool {
    return true;
}

fn syscall6(n: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, a6: u64) u64 {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [n] "{rax}" (n),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
          [a5] "{r8}" (a5),
          [a6] "{r9}" (a6),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

fn failed(r: u64) bool {
    return r > @as(u64, @bitCast(@as(i64, -4096)));
}

/// The device's descriptor, what it is, and its interrupts' handlers (by
/// MSI-X entry; MSI's is the first).
var fd: u64 = 0;
var info: uapi.Info = undefined;
var handlers: [uapi.IRQ_ENTRIES]?*const fn () callconv(.c) void = @splat(null);

const Page = struct { iova: u64, addr: usize };
var pages: [uapi.DMA_PAGES]Page = undefined;
var n_pages: usize = 0;

/// What the log's lines begin with: the driver's name.
pub var name: []const u8 = "driver";

/// The program's arguments, its name first (`serve` sets them): what
/// follows the device's node is the driver's own to read.
pub var args: []const [*:0]const u8 = &.{};

/// Whether the word `word` is among the arguments after the device's
/// node.
pub fn hasArg(word: []const u8) bool {
    if (args.len < 3) return false;
    for (args[2..]) |a| {
        if (std.mem.eql(u8, std.mem.span(a), word)) return true;
    }
    return false;
}

/// Set once the process was asked to end (`catchTerm`).
pub var stop_asked: bool = false;

fn onTerm(_: c_int) callconv(.c) void {
    @atomicStore(bool, &stop_asked, true, .release);
}

fn sigReturn() callconv(.naked) noreturn {
    asm volatile (
        \\ mov $15, %%eax
        \\ syscall
    );
}

/// SIGTERM and SIGINT only noted from now on (`stop_asked`), for a
/// driver that leaves its device in order before it ends: a wait they
/// interrupt returns, and the driver's loop looks. Without this either
/// ends the process at once, and the kernel takes its device back as it
/// is.
pub fn catchTerm() void {
    const Sigaction = extern struct { handler: usize, flags: u64, restorer: usize, mask: u64 };
    const SA_RESTORER = 0x0400_0000;
    const sa: Sigaction = .{ .handler = @intFromPtr(&onTerm), .flags = SA_RESTORER, .restorer = @intFromPtr(&sigReturn), .mask = 0 };
    for ([_]u64{ 15, 2 }) |sig| _ = syscall6(SYS_RT_SIGACTION, sig, @intFromPtr(&sa), 0, 8, 0, 0);
}

/// Claim the device whose node is `path` for this process: its
/// descriptor and the `Device` its probe is called with. Null if it
/// cannot be opened (another has it, no right) or asked what it is.
pub fn open(path: [*:0]const u8) ?driver.Device {
    const r = syscall6(SYS_OPEN, @intFromPtr(path), 2, 0, 0, 0, 0); // O_RDWR
    if (failed(r)) return null;
    fd = r;
    n_pages = 0;
    handlers = @splat(null);
    if (failed(syscall6(SYS_IOCTL, fd, uapi.INFO, @intFromPtr(&info), 0, 0, 0))) return null;
    return .{
        .bus = info.bus,
        .dev = info.dev,
        .func = info.func,
        .vendor = info.vendor,
        .device = info.device,
        .class = info.class,
        .subclass = info.subclass,
        .progif = info.progif,
    };
}

/// `open`, tried again for up to `tries` times 10 ms while the device is
/// still another's (`EBUSY`): a driver started again as soon as the
/// last one ended may come before the kernel has taken the device back.
pub fn openWaiting(path: [*:0]const u8, tries: usize) ?driver.Device {
    var n: usize = 0;
    while (true) : (n += 1) {
        if (open(path)) |d| return d;
        if (n + 1 >= tries) return null;
        const ts = [2]u64{ 0, 10_000_000 };
        _ = syscall6(SYS_NANOSLEEP, @intFromPtr(&ts), 0, 0, 0, 0, 0);
    }
}

/// End the process with `code`.
pub fn exit(code: u8) noreturn {
    _ = syscall6(SYS_EXIT_GROUP, code, 0, 0, 0, 0, 0);
    unreachable;
}

/// The descriptor `open` made, for the calls the interface has no
/// function for (the IOMMU's faults, a word of configuration space).
pub fn descriptor() u64 {
    return fd;
}

/// `size` bytes of DMA memory in one piece (`DMA_ALLOC`, then mapped):
/// its bus address and where the process sees it. Null when the device
/// may pin no more (its `RLIMIT_MEMLOCK`, `uapi.DMA_PAGES`). For drivers whose
/// rings outgrow `alloc_page`'s pages.
pub fn dmaAlloc(size: usize) ?struct { iova: u64, addr: usize } {
    var req: uapi.DmaAlloc = .{ .size = size };
    if (failed(syscall6(SYS_IOCTL, fd, uapi.DMA_ALLOC, @intFromPtr(&req), 0, 0, 0))) return null;
    const len = (size + 4095) & ~@as(usize, 4095);
    const addr = syscall6(SYS_MMAP, 0, len, 3, 1, fd, req.offset); // read, write; shared
    if (failed(addr)) return null;
    return .{ .iova = req.iova, .addr = @intCast(addr) };
}

/// An `ioctl` on the device's descriptor, for the node's calls the
/// interface has no function for (a DRM node's, served by the driver
/// itself): its result, or a negative error number.
pub fn ioctl(cmd: u32, arg: usize) i64 {
    return @bitCast(syscall6(SYS_IOCTL, fd, cmd, arg, 0, 0, 0));
}

/// `len` bytes of the descriptor's memory at `offset` mapped shared (a
/// node's rings), or null.
pub fn mapShared(len: usize, offset: u64) ?[*]u8 {
    const addr = syscall6(SYS_MMAP, 0, len, 3, 1, fd, offset); // read, write; shared
    if (failed(addr)) return null;
    return @ptrFromInt(addr);
}

/// The size of the device's BAR `idx` as the kernel found it, 0 for
/// none (or one that is not memory).
pub fn barSize(idx: u8) u64 {
    if (idx >= 6 or info.bars[idx].flags & uapi.BAR_MEM == 0) return 0;
    return info.bars[idx].size;
}

/// The device's MSI on (`IRQ_ENABLE` with 0; MSI-X entry 0 where it has
/// only that), for a driver that waits for it itself (`Radio.wait`):
/// whether it is on.
pub fn irqEnable() bool {
    return !failed(syscall6(SYS_IOCTL, fd, uapi.IRQ_ENABLE, 0, 0, 0, 0));
}

/// The file at `path` read into `buf`: how many bytes, or null when it
/// cannot be opened or does not fit. For a driver's firmware.
pub fn readFile(path: [*:0]const u8, buf: []u8) ?usize {
    const f = syscall6(SYS_OPEN, @intFromPtr(path), 0, 0, 0, 0, 0); // O_RDONLY
    if (failed(f)) return null;
    defer _ = syscall6(SYS_CLOSE, f, 0, 0, 0, 0, 0);
    var n: usize = 0;
    while (true) {
        if (n == buf.len) return null;
        const r = syscall6(SYS_READ, f, @intFromPtr(buf.ptr + n), buf.len - n, 0, 0, 0);
        if (failed(r)) return null;
        if (r == 0) return n;
        n += @intCast(r);
    }
}

/// `len` bytes of the process's own memory (an anonymous private
/// mapping, its pages made as they are touched), or null. For a file too
/// large for a buffer in the program, as GPU firmware is.
pub fn mapAnonymous(len: usize) ?[]u8 {
    const addr = syscall6(SYS_MMAP, 0, len, 3, 0x22, @bitCast(@as(i64, -1)), 0); // read, write; private, anonymous
    if (failed(addr)) return null;
    return @as([*]u8, @ptrFromInt(addr))[0..len];
}

/// Sleep at least `us` microseconds.
pub fn sleepUs(us: u64) void {
    const ts = [2]u64{ us / 1_000_000, (us % 1_000_000) * 1000 };
    _ = syscall6(SYS_NANOSLEEP, @intFromPtr(&ts), 0, 0, 0, 0, 0);
}

/// `handler` run when signal `sig` comes, on the driver's one thread,
/// in place of the signal's own effect (the process's end). A call the
/// driver waits in ends early for it (`EINTR`): `wait_while` runs the
/// driver's check again. False when the kernel refused.
pub fn onSignal(sig: u6, handler: *const fn (i32) callconv(.c) void) bool {
    const SA_RESTORER: u64 = 0x0400_0000;
    const act = [4]u64{ @intFromPtr(handler), SA_RESTORER, @intFromPtr(&signalReturn), 0 };
    return !failed(syscall6(SYS_RT_SIGACTION, sig, @intFromPtr(&act), 0, 8, 0, 0));
}

/// Where a signal's handler returns to: `rt_sigreturn`.
fn signalReturn() callconv(.naked) noreturn {
    asm volatile (
        \\ mov $15, %%eax
        \\ syscall
        \\ ud2
    );
}

/// The interface as a driver in a process receives it.
pub const api: driver.Api = .{
    .version = driver.VERSION,
    .pci_bar = &pciBar,
    .pci_bus_master = &pciBusMaster,
    .map_registers = &mapRegisters,
    .msix_setup = &msixSetup,
    .alloc_page = &allocPage,
    .page_address = &pageAddress,
    .lock_new = &lockNew,
    .lock_acquire = &lockAcquire,
    .lock_release = &lockRelease,
    .thread_spawn = &threadSpawn,
    .thread_wake = &threadWake,
    .wait_while = &waitWhile,
    .thread_yield = &threadYield,
    .log = &logLine,
    .netdev_register = &netdevRegister,
    .netdev_deliver = &netdevDeliver,
    .netdev_link_changed = &netdevLinkChanged,
    .pci_config_read = &pciConfigRead,
    .netdev_counters = &netdevCounters,
    .input_register = &inputRegister,
    .input_report = &inputReport,
    .clock_ns = &clockNs,
    .block_register = &blockRegister,
    .block_complete = &blockComplete,
    .block_ready = &blockReady,
    .block_counters = &blockCounters,
    .gpu_register = &gpuRegister,
    .gpu_complete = &gpuComplete,
    .gpu_outputs = &gpuOutputs,
    .gpu_data = &gpuData,
    .gpu_counters = &gpuCounters,
};

fn pciBar(_: driver.Device, idx: u8) callconv(.c) u64 {
    if (idx >= 6 or info.bars[idx].flags & uapi.BAR_MEM == 0) return 0;
    return uapi.barOffset(idx);
}

fn pciBusMaster(_: driver.Device) callconv(.c) void {
    _ = syscall6(SYS_IOCTL, fd, uapi.BUS_MASTER, 0, 0, 0, 0);
}

fn mapRegisters(at: u64, size: usize) callconv(.c) usize {
    const base = at & ~@as(u64, 4095);
    const len = (at - base + size + 4095) & ~@as(u64, 4095);
    const r = syscall6(SYS_MMAP, 0, len, 3, 1, fd, base); // read, write; shared
    if (failed(r)) return 0;
    return @intCast(r + (at - base));
}

fn msixSetup(_: driver.Device, entry: u16, h: *const fn () callconv(.c) void) callconv(.c) bool {
    if (entry >= uapi.IRQ_ENTRIES) return false;
    if (failed(syscall6(SYS_IOCTL, fd, uapi.IRQ_ENABLE, uapi.IRQ_MSIX | @as(u64, entry) << 8, 0, 0, 0))) return false;
    handlers[entry] = h;
    return true;
}

fn allocPage() callconv(.c) u64 {
    if (n_pages == pages.len) return 0;
    var req: uapi.DmaAlloc = .{ .size = 4096 };
    if (failed(syscall6(SYS_IOCTL, fd, uapi.DMA_ALLOC, @intFromPtr(&req), 0, 0, 0))) return 0;
    const addr = syscall6(SYS_MMAP, 0, 4096, 3, 1, fd, req.offset);
    if (failed(addr)) return 0;
    pages[n_pages] = .{ .iova = req.iova, .addr = @intCast(addr) };
    n_pages += 1;
    return req.iova;
}

fn pageAddress(iova: u64) callconv(.c) usize {
    for (pages[0..n_pages]) |p| {
        if (iova >= p.iova and iova - p.iova < 4096) return p.addr + @as(usize, @intCast(iova - p.iova));
    }
    return 0;
}

// One thread: a lock is never contended, and waiting is `wait_while`.

var the_lock: u8 = 0;

fn lockNew(_: driver.Rank) callconv(.c) ?*anyopaque {
    return &the_lock;
}

fn lockAcquire(_: ?*anyopaque) callconv(.c) u64 {
    return 0;
}

fn lockRelease(_: ?*anyopaque, _: u64) callconv(.c) void {}

/// The thread the driver asked for: run by `run`, on the process's own.
var thread_entry: ?*const fn () callconv(.c) void = null;

fn threadSpawn(entry: *const fn () callconv(.c) void) callconv(.c) ?*anyopaque {
    if (thread_entry != null) return null; // one
    thread_entry = entry;
    return @ptrCast(&thread_entry);
}

/// After the probe: the thread the driver started, on this one (it
/// never returns), or the end of the process when it started none.
pub fn run() noreturn {
    const entry = thread_entry orelse exit(1);
    entry();
    exit(0);
}

fn threadWake(_: ?*anyopaque) callconv(.c) void {}

fn waitWhile(check: *const fn (?*anyopaque) callconv(.c) bool, arg: ?*anyopaque) callconv(.c) void {
    while (true) {
        // What the driver received told of, and what the kernel gave it to
        // send handed to it, before it waits.
        netService();
        tellInput();
        const refused = blockService();
        gpuService();
        if (check(arg)) return;
        // Requests the driver would not take (a reset under way), with
        // none of its own out: nothing would wake it for them, the kernel
        // telling only of a ring it finds emptied. Handed to it again.
        if (refused and block_stats.requests == block_stats.ends) {
            _ = syscall6(SYS_SCHED_YIELD, 0, 0, 0, 0, 0, 0);
            continue;
        }
        // While the display has requests the driver has not ended, it
        // looks for their answers a while before it waits (`pollGpu`).
        if (gpu != null and gpu_stats.requests != gpu_stats.ends and pollGpu(check, arg)) return;
        // Requests the display's driver would not take (its queue was
        // full), with none of its own out any more: the answers that made
        // room were taken in by the check after the requests were refused,
        // and nothing would wake it for them, the kernel telling only of a
        // ring it finds emptied. Handed to it again.
        if (gpuLeft() and gpu_stats.requests == gpu_stats.ends) {
            _ = syscall6(SYS_SCHED_YIELD, 0, 0, 0, 0, 0, 0);
            continue;
        }
        // While the disk has requests the driver has not ended, or the
        // device commands it has not answered (`device_busy`), the wait
        // ends at least every `BLOCK_TICK_MS`, so that the driver's check
        // can watch their time (a command its device never ends); and
        // before it, a disk's driver looks for a while (`pollBlock`).
        if (block != null and block_stats.requests != block_stats.ends) {
            if (block_look() and pollBlock(check, arg)) return;
        }
        // The ends the check put in told of before the wait.
        _ = tellGpuEnded();
        const tick = (block != null and block_stats.requests != block_stats.ends) or
            (if (device_busy) |busy| busy() else false);
        if (tick) {
            var pfd = [1]PollFd{.{ .fd = @intCast(fd), .events = POLLIN }};
            const ts = [2]u64{ 0, BLOCK_TICK_MS * 1_000_000 };
            const n = syscall6(SYS_PPOLL, @intFromPtr(&pfd), 1, @intFromPtr(&ts), 0, 8, 0);
            if (n == 0) continue; // the tick: the check again
        }
        // Each entry's interrupts since the last read.
        var counts: [uapi.IRQ_ENTRIES]u64 = @splat(0);
        const r = syscall6(SYS_READ, fd, @intFromPtr(&counts), @sizeOf(@TypeOf(counts)), 0, 0, 0);
        if (failed(r)) {
            _ = syscall6(SYS_SCHED_YIELD, 0, 0, 0, 0, 0, 0); // interrupted, or no interrupt on
            continue;
        }
        for (counts, handlers) |n, handler| {
            if (n != 0) if (handler) |h| h();
        }
    }
}

/// Looks again and again, for up to `BLOCK_POLL_NS`, at what the kernel
/// put in and what the device ended (the driver's check, which takes its
/// completions): true as soon as the check says something ended, false
/// when the time is up. It keeps its CPU while it looks, as `pollGpu`
/// does: a `sched_yield` to a program that keeps the CPUs busy left the
/// driver ready but not running until that program's time slice ran out,
/// its device's interrupt waking nothing, and an answer then came a
/// slice late (`docs/development.md`, "A disk whose driver is a
/// process"). Bounded so, it costs the others at most `BLOCK_POLL_NS`
/// of the CPU a wait. NAPI's way: while requests come and go, their ends
/// are taken without an interrupt's wake-up each.
fn pollBlock(check: *const fn (?*anyopaque) callconv(.c) bool, arg: ?*anyopaque) bool {
    const start = clockNs();
    const c = blockCounters(null).?;
    defer c.poll_ns += clockNs() -| start;
    while (block_stats.requests != block_stats.ends) {
        _ = blockService();
        if (check(arg)) {
            c.poll_found += 1;
            return true;
        }
        if (clockNs() -| start > BLOCK_POLL_NS) return false;
        asm volatile ("pause");
    }
    return false;
}

fn threadYield() callconv(.c) void {
    netService();
    tellInput();
    _ = blockService();
    gpuService();
    _ = syscall6(SYS_SCHED_YIELD, 0, 0, 0, 0, 0, 0);
}

fn logLine(level: driver.Level, msg: [*:0]const u8) callconv(.c) void {
    const prefix = switch (level) {
        .err => ": error: ",
        .warn => ": warning: ",
        .info => ": ",
        .debug => ": debug: ",
    };
    // One write, so the line comes out whole among the kernel's.
    var line: [256]u8 = undefined;
    var len: usize = 0;
    for ([_][]const u8{ name, prefix }) |part| {
        const n = @min(part.len, line.len - 1 - len);
        @memcpy(line[len..][0..n], part[0..n]);
        len += n;
    }
    var i: usize = 0;
    while (msg[i] != 0 and len < line.len - 1) : (i += 1) {
        line[len] = msg[i];
        len += 1;
    }
    line[len] = '\n';
    _ = syscall6(SYS_WRITE, 2, @intFromPtr(&line), len + 1, 0, 0, 0);
}

// A network card: the kernel's, the driver behind the shared memory.

/// The shared memory (null: no card registered), and the driver's send.
var net: ?[*]u8 = null;
var net_send: ?*const fn (data: [*]const u8, len: usize) callconv(.c) bool = null;
/// The driver's look at what it received, without its interrupt.
var net_poll: ?*const fn () callconv(.c) void = null;
/// The frames received put in and not yet told of (`NET_KICK`).
var rx_untold: u32 = 0;

/// What the card did, counted from its start.
pub var net_stats: struct {
    /// Frames received put in, `NET_KICK`s that told of them, frames
    /// received dropped because the kernel had not taken the ring in.
    received: u64 = 0,
    kicks: u64 = 0,
    rx_dropped: u64 = 0,
    /// Frames the kernel gave to send handed to the driver, and dropped
    /// because the device's own ring stayed full.
    sent: u64 = 0,
    tx_dropped: u64 = 0,
} = .{};

fn netHeader() *uapi.NetHeader {
    return @ptrCast(@alignCast(net.?));
}

fn netdevRegister(
    _: [*:0]const u8,
    mac: [*]const u8,
    send: *const fn (data: [*]const u8, len: usize) callconv(.c) bool,
    link_up: *const fn () callconv(.c) bool,
    poll: *const fn () callconv(.c) void,
) callconv(.c) ?*anyopaque {
    if (net != null) return null; // one card
    var req: uapi.NetAttach = .{ .mac = mac[0..6].*, .link = @intFromBool(link_up()) };
    if (failed(syscall6(SYS_IOCTL, fd, uapi.NET_ATTACH, @intFromPtr(&req), 0, 0, 0))) return null;
    const at = syscall6(SYS_MMAP, 0, req.size, 3, 1, fd, req.offset); // read, write; shared
    if (failed(at)) return null;
    net = @ptrFromInt(at);
    net_send = send;
    net_poll = poll;
    return @ptrCast(&net);
}

/// A frame the driver received, put in the ring for the kernel: told of
/// the next time the driver waits, or now when the ring is full.
fn netdevDeliver(_: ?*anyopaque, data: [*]const u8, len: usize) callconv(.c) void {
    const base = net orelse return;
    if (len < uapi.NET_MIN_FRAME or len > uapi.NET_BUF) return;
    const h = netHeader();
    const head = @atomicLoad(u32, &h.rx_head, .monotonic);
    if (rxFull(h, head)) {
        // Full: what is in it told of now (the kernel takes it all in at
        // once), then the frame goes in as any other.
        tellReceived();
        if (rxFull(h, head)) {
            net_stats.rx_dropped += 1;
            return;
        }
    }
    @memcpy((base + uapi.netRxBuf(head))[0..len], data[0..len]);
    @atomicStore(u32, &h.rx_len[head % uapi.NET_SLOTS], @intCast(len), .monotonic);
    @atomicStore(u32, &h.rx_head, head +% 1, .release);
    rx_untold += 1;
    net_stats.received += 1;
}

/// Whether the ring of frames received has no slot free (or counters that
/// cannot be, which the kernel refuses).
fn rxFull(h: *uapi.NetHeader, head: u32) bool {
    const n = uapi.netFilled(head, @atomicLoad(u32, &h.rx_tail, .acquire)) orelse return true;
    return n >= uapi.NET_SLOTS;
}

fn tellReceived() void {
    if (rx_untold == 0) return;
    rx_untold = 0;
    net_stats.kicks += 1;
    _ = syscall6(SYS_IOCTL, fd, uapi.NET_KICK, 0, 0, 0, 0);
}

fn netdevLinkChanged(_: ?*anyopaque, up: bool) callconv(.c) void {
    if (net == null) return;
    _ = syscall6(SYS_IOCTL, fd, uapi.NET_LINK, @intFromBool(up), 0, 0, 0);
}

/// The counters in the header the kernel reads (`uapi.NetHeader.counters`).
fn netdevCounters(_: ?*anyopaque) callconv(.c) ?*driver.NetCounters {
    if (net == null) return null;
    return @ptrCast(&netHeader().counters);
}

comptime {
    if (@sizeOf(driver.NetCounters) > uapi.NET_COUNTERS * 8) @compileError("the counters fit their place in the header");
}

fn pciConfigRead(_: driver.Device, offset: u16, size: u8) callconv(.c) u32 {
    var req: uapi.ConfigRead = .{ .offset = offset, .size = size };
    if (failed(syscall6(SYS_IOCTL, fd, uapi.CONFIG_READ, @intFromPtr(&req), 0, 0, 0))) return 0xFFFF_FFFF;
    return req.value;
}

/// Before the driver waits: the frames received told of, in one call for
/// them all, and every frame the kernel put in to send handed to the
/// driver. A frame its device has no room for yet is tried again after
/// a yield, and dropped after some tries (as a full queue drops it; TCP
/// sends it again).
fn netService() void {
    if (net == null) return;
    tellReceived();
    const base = net.?;
    const h = netHeader();
    var tail = @atomicLoad(u32, &h.tx_tail, .monotonic);
    var sent = false;
    while (true) {
        const head = @atomicLoad(u32, &h.tx_head, .acquire);
        if (head == tail) {
            // Empty as far as it was seen: the counter written, then read
            // again (the kernel writes its own, then reads this one, and
            // tells only when it finds the ring emptied).
            @atomicStore(u32, &h.tx_tail, tail, .seq_cst);
            asm volatile ("mfence" ::: .{ .memory = true });
            if (@atomicLoad(u32, &h.tx_head, .seq_cst) == tail) {
                if (sent) answerSoon();
                return;
            }
            continue;
        }
        if (uapi.netFilled(head, tail) == null) {
            // A counter that cannot be: what the kernel wrote is all there
            // is to go by, so start from it.
            tail = head;
            continue;
        }
        const len = @atomicLoad(u32, &h.tx_len[tail % uapi.NET_SLOTS], .monotonic);
        if (len != 0 and len <= uapi.NET_BUF) {
            var tries: usize = 0;
            while (!net_send.?(base + uapi.netTxBuf(tail), len)) : (tries += 1) {
                if (tries == 100) {
                    net_stats.tx_dropped += 1;
                    break;
                }
                _ = syscall6(SYS_SCHED_YIELD, 0, 0, 0, 0, 0, 0);
            } else net_stats.sent += 1;
        }
        sent = true;
        tail +%= 1;
        // The slot given back at once: its frame was copied to the device.
        @atomicStore(u32, &h.tx_tail, tail, .release);
    }
}

/// Frames just sent: a look at the receive ring before the driver waits,
/// and what it found told of at once. An answer to them that came while
/// the device's registers were being written is taken now, not when
/// its interrupt comes (which a device may hold back: its interrupt
/// moderation; it is what a driver in the kernel's own thread gets by
/// looking once more before it waits, while the answer is on its way).
fn answerSoon() void {
    if (net_poll) |poll| poll();
    tellReceived();
}

// Input devices: the kernel's input layer, the driver behind a shared
// page for each.

/// The shared page of each device registered, and the events put in, in
/// all of them, not yet told of (`INPUT_KICK`).
var inputs: [uapi.INPUT_DEVICES]*uapi.InputHeader = undefined;
var n_inputs: usize = 0;
var input_untold: u32 = 0;

/// What the input device did, counted from its start.
pub var input_stats: struct {
    /// Events put in, `INPUT_KICK`s that told of them, events dropped
    /// because the kernel had not taken the ring in.
    events: u64 = 0,
    kicks: u64 = 0,
    dropped: u64 = 0,
} = .{};

fn inputRegister(desc: *const driver.InputDescription) callconv(.c) ?*anyopaque {
    if (n_inputs == inputs.len) return null;
    var req: uapi.InputAttach = .{ .description = @intFromPtr(desc) };
    if (failed(syscall6(SYS_IOCTL, fd, uapi.INPUT_ATTACH, @intFromPtr(&req), 0, 0, 0))) return null;
    const at = syscall6(SYS_MMAP, 0, req.size, 3, 1, fd, req.offset); // read, write; shared
    if (failed(at)) return null;
    inputs[n_inputs] = @ptrFromInt(at);
    n_inputs += 1;
    return @ptrCast(inputs[n_inputs - 1]);
}

/// An event put in the ring for the kernel: told of the next time the
/// driver waits (a packet's events go together), or now when the ring is
/// full.
fn inputReport(dev: ?*anyopaque, typ: u16, code: u16, value: i32) callconv(.c) void {
    const h: *uapi.InputHeader = @ptrCast(@alignCast(dev orelse return));
    const head = @atomicLoad(u32, &h.head, .monotonic);
    if (inputFull(h, head)) {
        tellInput();
        if (inputFull(h, head)) {
            input_stats.dropped += 1;
            return;
        }
    }
    h.events[head % uapi.INPUT_SLOTS] = .{ .type = typ, .code = code, .value = value };
    @atomicStore(u32, &h.head, head +% 1, .release);
    input_untold += 1;
    input_stats.events += 1;
}

fn inputFull(h: *uapi.InputHeader, head: u32) bool {
    const n = uapi.inputFilled(head, @atomicLoad(u32, &h.tail, .acquire)) orelse return true;
    return n >= uapi.INPUT_SLOTS;
}

fn tellInput() void {
    if (input_untold == 0) return;
    input_untold = 0;
    input_stats.kicks += 1;
    _ = syscall6(SYS_IOCTL, fd, uapi.INPUT_KICK, 0, 0, 0, 0);
}

fn clockNs() callconv(.c) u64 {
    var ts: [2]i64 = .{ 0, 0 };
    _ = syscall6(SYS_CLOCK_GETTIME, 1, @intFromPtr(&ts), 0, 0, 0, 0); // CLOCK_MONOTONIC
    return @as(u64, @intCast(ts[0])) * 1_000_000_000 + @as(u64, @intCast(ts[1]));
}

/// What a driver program's entry does with the stack the kernel started
/// it on (`argc`, `argv`): claim the device whose node is its argument,
/// probe it, and run the driver's thread for as long as the process
/// lives. A driver whose device cannot be driven as it is (`unusable`)
/// ends with `uapi.DRIVER_UNUSABLE`, and is not started again.
pub fn serve(
    sp: [*]const usize,
    comptime program: []const u8,
    probe: *const fn (*const driver.Api, driver.Device, driver.Boot) void,
    is_up: *const fn () bool,
    unusable: *const bool,
) noreturn {
    name = program;
    const argc = sp[0];
    const argv: [*]const [*:0]const u8 = @ptrCast(sp + 1);
    args = argv[0..argc];
    if (argc < 2) {
        api.log(.err, "usage: " ++ program ++ " /dev/bus/pci/<address>");
        exit(1);
    }
    // The last driver's claim may not be given back yet.
    const d = openWaiting(argv[1], 300) orelse {
        api.log(.err, "cannot claim the device");
        exit(1);
    };
    probe(&api, d, .{ .cpus = 1 });
    if (!is_up()) exit(if (unusable.*) uapi.DRIVER_UNUSABLE else 1);
    // Every input device it found is attached: the kernel is told (a
    // network card's driver is refused this, and nothing changes).
    tellInput();
    _ = syscall6(SYS_IOCTL, fd, uapi.INPUT_READY, 0, 0, 0, 0);
    run();
}

/// A driver program's panic: its line in the log, and its end (it is
/// started again).
pub fn onPanic(msg: []const u8, _: ?usize) noreturn {
    var buf: [160]u8 = undefined;
    var len: usize = 0;
    for ([_][]const u8{ "panic: ", msg }) |part| {
        const n = @min(part.len, buf.len - 1 - len);
        @memcpy(buf[len..][0..n], part[0..n]);
        len += n;
    }
    buf[len] = 0;
    api.log(.err, buf[0..len :0]);
    exit(2);
}

// A disk: the kernel's block device, the driver behind its rings.

/// The shared memory (null: no disk registered), and the driver's
/// function each request is handed to.
var block: ?[*]u8 = null;
var block_submit: ?*const fn (req: *const driver.BlockRequest) callconv(.c) bool = null;
/// Ends put in and not yet told of (`BLOCK_KICK`).
var block_untold: u32 = 0;

/// What the disk did, counted from its start.
pub var block_stats: struct {
    /// Requests handed to the driver, ends put in, `BLOCK_KICK`s, and
    /// those the kernel refused (an end it found wrong).
    requests: u64 = 0,
    ends: u64 = 0,
    kicks: u64 = 0,
    refused_kicks: u64 = 0,
} = .{};

/// The disk's shared header, for a test that writes what a driver must not.
pub fn blockHeader() *uapi.BlockHeader {
    return @ptrCast(@alignCast(block.?));
}

fn blockRegister(desc: *const driver.BlockDescription, submit: *const fn (req: *const driver.BlockRequest) callconv(.c) bool) callconv(.c) ?*anyopaque {
    if (block != null) return null; // one disk
    var req: uapi.BlockAttach = .{ .block_size = desc.block_size, .max_blocks = desc.max_blocks, .blocks = desc.blocks, .model = desc.model };
    if (failed(syscall6(SYS_IOCTL, fd, uapi.BLOCK_ATTACH, @intFromPtr(&req), 0, 0, 0))) return null;
    const at = syscall6(SYS_MMAP, 0, req.size, 3, 1, fd, req.offset); // read, write; shared
    if (failed(at)) return null;
    block = @ptrFromInt(at);
    block_submit = submit;
    return @ptrCast(&block);
}

/// A request's end put in the ring: told of the next time the driver
/// waits. The ring holds as many ends as the driver can have requests,
/// so it is never full while the kernel takes them in.
fn blockComplete(_: ?*anyopaque, tag: u32, status: u16) callconv(.c) void {
    if (block == null) return;
    const h = blockHeader();
    const head = @atomicLoad(u32, &h.cq_head, .monotonic);
    if ((uapi.blockFilled(head, @atomicLoad(u32, &h.cq_tail, .acquire)) orelse uapi.BLOCK_SLOTS) >= uapi.BLOCK_SLOTS) _ = tellEnded();
    const slot: *u64 = @ptrCast(&h.cq[head % uapi.BLOCK_SLOTS]);
    @atomicStore(u64, slot, @as(u64, status) << 32 | tag, .monotonic);
    @atomicStore(u32, &h.cq_head, head +% 1, .release);
    block_untold += 1;
    block_stats.ends += 1;
}

/// The ends put in told of, in one call: the kernel's answer (0, or
/// `EINVAL` when it found one wrong).
pub fn tellEnded() u64 {
    if (block_untold == 0) return 0;
    block_untold = 0;
    block_stats.kicks += 1;
    const r = syscall6(SYS_IOCTL, fd, uapi.BLOCK_KICK, 0, 0, 0, 0);
    if (failed(r)) block_stats.refused_kicks += 1;
    return r;
}

fn blockReady(_: ?*anyopaque) callconv(.c) void {
    if (block == null) return;
    _ = syscall6(SYS_IOCTL, fd, uapi.BLOCK_READY, 0, 0, 0, 0);
}

/// The counters in the header the kernel reads (`uapi.BlockHeader.counters`).
fn blockCounters(_: ?*anyopaque) callconv(.c) ?*driver.BlockCounters {
    if (block == null) return null;
    return @ptrCast(&blockHeader().counters);
}

comptime {
    if (@sizeOf(driver.BlockCounters) > uapi.BLOCK_COUNTERS * 8) @compileError("the disk's counters fit their place in the header");
}

/// Before the driver waits: its ends told of, and every request the
/// kernel put in handed to it while it takes them. True when it refused
/// one, which is left in the ring.
fn blockService() bool {
    const base = block orelse return false;
    _ = tellEnded();
    const h = blockHeader();
    var tail = @atomicLoad(u32, &h.sq_tail, .monotonic);
    while (true) {
        const head = @atomicLoad(u32, &h.sq_head, .acquire);
        if (head == tail) {
            // Empty as far as it was seen: the counter written, then read
            // again (the kernel tells only when it finds the ring emptied).
            @atomicStore(u32, &h.sq_tail, tail, .seq_cst);
            asm volatile ("mfence" ::: .{ .memory = true });
            if (@atomicLoad(u32, &h.sq_head, .seq_cst) == tail) return false;
            continue;
        }
        if (uapi.blockFilled(head, tail) == null) {
            // A counter that cannot be: start from what the kernel wrote.
            tail = head;
            continue;
        }
        const e: *const uapi.BlockSqe = @ptrCast(@alignCast(base + uapi.blockSqe(tail)));
        const req: driver.BlockRequest = .{ .tag = e.tag, .op = @fromBackingInt(@intCast(e.op)), .count = e.count, .bytes = e.bytes, .lba = e.lba, .iova = e.iova };
        if (!block_submit.?(&req)) {
            // No room in the driver now: what it took given back, the
            // rest handed to it the next time it waits.
            @atomicStore(u32, &h.sq_tail, tail, .release);
            return true;
        }
        block_stats.requests += 1;
        tail +%= 1;
        @atomicStore(u32, &h.sq_tail, tail, .release);
    }
}

// A display: DRM's card of the kernel's, the driver behind its rings.

/// The shared memory (null: no display registered), and the driver's
/// function each request is handed to.
var gpu: ?[*]u8 = null;
var gpu_submit: ?*const fn (req: *const driver.GpuRequest) callconv(.c) bool = null;
/// Ends put in and not yet told of (`GPU_KICK`).
var gpu_untold: u32 = 0;

/// What the display did, counted from its start.
pub var gpu_stats: struct {
    /// Requests handed to the driver, ends put in, `GPU_KICK`s, and those
    /// the kernel refused (an end it found wrong).
    requests: u64 = 0,
    ends: u64 = 0,
    kicks: u64 = 0,
    refused_kicks: u64 = 0,
} = .{};

/// How long the driver looks for its device's answers before it waits
/// for their interrupt, while it has requests not ended (`pollGpu`): a
/// 2D command's answer under QEMU comes in some tens of microseconds,
/// and a flip took 121 µs with 50 here, 92 with 150.
pub const GPU_POLL_NS = 150 * 1000;

fn gpuHeader() *uapi.GpuHeader {
    return @ptrCast(@alignCast(gpu.?));
}

comptime {
    if (@sizeOf(driver.GpuRequest) > uapi.GPU_REQUEST) @compileError("a display's request fits its slot");
    if (@sizeOf(driver.GpuCounters) > uapi.GPU_COUNTERS * 8) @compileError("the display's counters fit their place in the header");
    if (@sizeOf(driver.GpuDescription) + 16 != @sizeOf(uapi.GpuAttach)) @compileError("a display's description is its attach's");
}

fn gpuRegister(desc: *const driver.GpuDescription, submit: *const fn (req: *const driver.GpuRequest) callconv(.c) bool) callconv(.c) ?*anyopaque {
    if (gpu != null) return null; // one display
    var req: uapi.GpuAttach = .{ .outputs = desc.outputs, .features = desc.features, .n_capsets = desc.n_capsets, .dma_bits = desc.dma_bits };
    for (&req.capsets, desc.capsets) |*o, c| o.* = .{ .id = c.id, .max_version = c.max_version, .max_size = c.max_size };
    if (failed(syscall6(SYS_IOCTL, fd, uapi.GPU_ATTACH, @intFromPtr(&req), 0, 0, 0))) return null;
    const at = syscall6(SYS_MMAP, 0, req.size, 3, 1, fd, req.offset); // read, write; shared
    if (failed(at)) return null;
    gpu = @ptrFromInt(at);
    gpu_submit = submit;
    return @ptrCast(&gpu);
}

/// A request's end put in the ring, its answer in its slot: told of the
/// next time the driver waits. The ring holds as many ends as the driver
/// can have requests, so it is never full while the kernel takes them in.
fn gpuComplete(_: ?*anyopaque, tag: u32, status: u32, value: u64) callconv(.c) void {
    const base = gpu orelse return;
    const h = gpuHeader();
    const slot: *driver.GpuRequest = @ptrCast(@alignCast(base + uapi.gpuSlot(tag & 0xFFFF)));
    @atomicStore(u64, &slot.value, value, .monotonic);
    const head = @atomicLoad(u32, &h.cq_head, .monotonic);
    if ((uapi.gpuFilled(head, @atomicLoad(u32, &h.cq_tail, .acquire)) orelse uapi.GPU_SLOTS) >= uapi.GPU_SLOTS) _ = tellGpuEnded();
    const entry: *u64 = @ptrCast(&h.cq[head % uapi.GPU_SLOTS]);
    @atomicStore(u64, entry, @as(u64, status) << 32 | tag, .monotonic);
    @atomicStore(u32, &h.cq_head, head +% 1, .release);
    gpu_untold += 1;
    gpu_stats.ends += 1;
}

/// The ends put in told of, in one call: the kernel's answer (0, or
/// `EINVAL` when it found one wrong).
pub fn tellGpuEnded() u64 {
    if (gpu_untold == 0) return 0;
    gpu_untold = 0;
    gpu_stats.kicks += 1;
    const r = syscall6(SYS_IOCTL, fd, uapi.GPU_KICK, 0, 0, 0, 0);
    if (failed(r)) gpu_stats.refused_kicks += 1;
    return r;
}

fn gpuOutputs(_: ?*anyopaque, outputs: *const driver.GpuOutputs) callconv(.c) void {
    if (gpu == null) return;
    _ = syscall6(SYS_IOCTL, fd, uapi.GPU_OUTPUTS, @intFromPtr(outputs), 0, 0, 0);
}

fn gpuData(_: ?*anyopaque) callconv(.c) ?[*]u8 {
    const base = gpu orelse return null;
    return base + uapi.gpuData();
}

/// The counters in the header the kernel reads (`uapi.GpuHeader.counters`).
fn gpuCounters(_: ?*anyopaque) callconv(.c) ?*driver.GpuCounters {
    if (gpu == null) return null;
    return @ptrCast(&gpuHeader().counters);
}

/// Whether the kernel has requests in the display's ring the driver has
/// not taken (it refused them for want of room).
fn gpuLeft() bool {
    if (gpu == null) return false;
    const h = gpuHeader();
    return @atomicLoad(u32, &h.sq_head, .acquire) != @atomicLoad(u32, &h.sq_tail, .monotonic);
}

/// Before the driver waits: its ends told of, and every request the
/// kernel put in handed to it while it takes them.
fn gpuService() void {
    const base = gpu orelse return;
    _ = tellGpuEnded();
    const h = gpuHeader();
    var tail = @atomicLoad(u32, &h.sq_tail, .monotonic);
    while (true) {
        const head = @atomicLoad(u32, &h.sq_head, .acquire);
        if (head == tail) {
            // Empty as far as it was seen: the counter written, then read
            // again (the kernel tells only when it finds the ring emptied).
            @atomicStore(u32, &h.sq_tail, tail, .seq_cst);
            asm volatile ("mfence" ::: .{ .memory = true });
            if (@atomicLoad(u32, &h.sq_head, .seq_cst) == tail) return;
            continue;
        }
        if (uapi.gpuFilled(head, tail) == null) {
            // A counter that cannot be: start from what the kernel wrote.
            tail = head;
            continue;
        }
        const tag = @atomicLoad(u32, &h.sq[tail % uapi.GPU_SLOTS], .monotonic);
        // A copy: the kernel's slot is not read twice.
        var req: driver.GpuRequest = undefined;
        const bytes: *[@sizeOf(driver.GpuRequest)]u8 = @ptrCast(&req);
        @memcpy(bytes, (base + uapi.gpuSlot(tag & 0xFFFF))[0..@sizeOf(driver.GpuRequest)]);
        req.tag = tag;
        if (!gpu_submit.?(&req)) {
            // No room in the driver now: the rest handed to it the next
            // time it waits.
            @atomicStore(u32, &h.sq_tail, tail, .release);
            return;
        }
        gpu_stats.requests += 1;
        tail +%= 1;
        @atomicStore(u32, &h.sq_tail, tail, .release);
    }
}

/// Looks again and again, for up to `GPU_POLL_NS`, at what the kernel put
/// in and what the device answered (the driver's check). As
/// `pollBlock`, it does not give its CPU away between looks: a `sched_yield`
/// to a program that draws (glmark2, its compositor) left the driver ready
/// but not running until that program waited, its device's interrupt
/// waking nothing, and every answer then came about a millisecond late
/// (`docs/development.md`, "A display whose driver is a process").
fn pollGpu(check: *const fn (?*anyopaque) callconv(.c) bool, arg: ?*anyopaque) bool {
    const start = clockNs();
    while (gpu_stats.requests != gpu_stats.ends) {
        gpuService();
        if (check(arg)) return true;
        if (clockNs() -| start > GPU_POLL_NS) return false;
        asm volatile ("pause");
    }
    return false;
}

// A Wi-Fi radio: the kernel's station on the other side of the shared
// memory (`uapi`, "A Wi-Fi radio whose driver is the process"). Driven
// by the driver's own loop, not through `driver.Api`.

/// What the kernel asked: its kind (`uapi.WIFI_TX_*`), channel, and the
/// bytes of its slot (a frame, or a `uapi.WifiScan`), valid until `done`.
pub const RadioRequest = struct { kind: u16, freq: u32, data: []const u8 };

pub const Radio = struct {
    base: [*]u8,
    wiphy: u32,
    /// The kernel's entries taken so far, and the process's put in and
    /// not yet told of (`WIFI_KICK`).
    tx_tail: u32 = 0,
    untold: u32 = 0,

    /// Attach to the device's radio: its address, `uapi.WIFI_F_*` and
    /// bands. Null if the device is not one, another driver has it, or
    /// the kernel's entries are of another version than this driver's
    /// (logged: the two were not built together).
    pub fn attach(mac: [6]u8, flags: u8, bands: u32) ?Radio {
        var req: uapi.WifiAttach = .{ .mac = mac, .flags = flags, .bands = bands };
        if (failed(syscall6(SYS_IOCTL, fd, uapi.WIFI_ATTACH, @intFromPtr(&req), 0, 0, 0))) {
            if (req.version != uapi.WIFI_VERSION) {
                var buf: [96]u8 = undefined;
                if (std.fmt.bufPrintSentinel(&buf, "the kernel's radio entries are version {d}, this driver's {d}", .{ req.version, uapi.WIFI_VERSION }, 0)) |line| api.log(.err, line) else |_| {}
            }
            return null;
        }
        const at = syscall6(SYS_MMAP, 0, req.size, 3, 1, fd, req.offset); // read, write; shared
        if (failed(at)) return null;
        return .{ .base = @ptrFromInt(at), .wiphy = req.wiphy };
    }

    pub fn header(r: *Radio) *uapi.WifiHeader {
        return @ptrCast(@alignCast(r.base));
    }

    /// The kernel's next entry, or null when it has none (the kernel then
    /// ends a `read` when it puts one in). A counter that cannot be is
    /// none.
    pub fn next(r: *Radio) ?RadioRequest {
        const h = r.header();
        const head = @atomicLoad(u32, &h.tx_head, .acquire);
        const n = uapi.wifiFilled(head, r.tx_tail) orelse return null;
        if (n == 0) return null;
        const e = h.tx[r.tx_tail % uapi.WIFI_SLOTS];
        const len = @min(e.len, uapi.WIFI_BUF);
        return .{ .kind = e.kind, .freq = e.freq, .data = (r.base + uapi.wifiTxBuf(r.tx_tail))[0..len] };
    }

    /// The entry `next` gave is done with: its slot given back.
    pub fn done(r: *Radio) void {
        r.tx_tail +%= 1;
        @atomicStore(u32, &r.header().tx_tail, r.tx_tail, .seq_cst);
    }

    /// Put an entry of the driver's in: whether there was room (the ring
    /// full is told of first, and looked at again).
    fn put(r: *Radio, kind: u16, flags: u16, freq: u32, signal: i32, data: []const u8) bool {
        if (data.len > uapi.WIFI_BUF) return false;
        const h = r.header();
        const head = @atomicLoad(u32, &h.rx_head, .monotonic);
        if (r.full(head)) {
            r.kick();
            if (r.full(head)) return false;
        }
        @memcpy((r.base + uapi.wifiRxBuf(head))[0..data.len], data);
        h.rx[head % uapi.WIFI_SLOTS] = .{ .kind = kind, .flags = flags, .len = @intCast(data.len), .freq = freq, .signal = signal };
        @atomicStore(u32, &h.rx_head, head +% 1, .release);
        r.untold += 1;
        return true;
    }

    fn full(r: *Radio, head: u32) bool {
        const n = uapi.wifiFilled(head, @atomicLoad(u32, &r.header().rx_tail, .acquire)) orelse return true;
        return n >= uapi.WIFI_SLOTS;
    }

    /// A frame heard on channel `freq` with `signal` dBm.
    pub fn heard(r: *Radio, frame: []const u8, freq: u32, signal: i32) bool {
        return r.put(uapi.WIFI_RX_FRAME, 0, freq, signal, frame);
    }

    /// The scan asked for ended (stopped, with `aborted`).
    pub fn scanDone(r: *Radio, aborted: bool) bool {
        return r.put(uapi.WIFI_RX_SCAN_DONE, if (aborted) uapi.WIFI_SCAN_ABORTED else 0, 0, 0, &.{});
    }

    /// How the frames sent since the last such entry went: `acked` the
    /// peer acknowledged, `given_up` were not (each at most
    /// `uapi.WIFI_STATUS_MAX`; the rest is the next entry's).
    pub fn txStatus(r: *Radio, acked: u32, given_up: u32) bool {
        if (acked > uapi.WIFI_STATUS_MAX or given_up > uapi.WIFI_STATUS_MAX) return false;
        return r.put(uapi.WIFI_RX_TX_STATUS, 0, acked, @intCast(given_up), &.{});
    }

    /// The network last told could not be followed.
    pub fn linkFailed(r: *Radio) bool {
        return r.put(uapi.WIFI_RX_LINK_FAILED, 0, 0, 0, &.{});
    }

    /// What was put in told of.
    pub fn kick(r: *Radio) void {
        if (r.untold == 0) return;
        r.untold = 0;
        _ = syscall6(SYS_IOCTL, fd, uapi.WIFI_KICK, 0, 0, 0, 0);
    }

    /// Wait for the kernel's next entry or an interrupt, up to `timeout_ns`
    /// (0: no limit): each MSI-X entry's interrupts since the last wait,
    /// all 0 when the kernel put something in or the time ran out. What was
    /// put in is told of first.
    pub fn wait(r: *Radio, timeout_ns: u64) [uapi.IRQ_ENTRIES]u64 {
        r.kick();
        var counts: [uapi.IRQ_ENTRIES]u64 = @splat(0);
        if (r.next() != null) return counts;
        if (timeout_ns != 0) {
            var pfd = [1]PollFd{.{ .fd = @intCast(fd), .events = POLLIN }};
            const ts = [2]u64{ timeout_ns / 1_000_000_000, timeout_ns % 1_000_000_000 };
            const n = syscall6(SYS_PPOLL, @intFromPtr(&pfd), 1, @intFromPtr(&ts), 0, 8, 0);
            if (n == 0 or failed(n)) return counts;
        }
        const got = syscall6(SYS_READ, fd, @intFromPtr(&counts), @sizeOf(@TypeOf(counts)), 0, 0, 0);
        if (failed(got)) counts = @splat(0);
        return counts;
    }
};
