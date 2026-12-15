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
//! - `msix_setup`'s handler is called from `wait_while`, the one place a
//!   driver waits: it reads the descriptor, which says how many
//!   interrupts came, and calls the handler for them, then asks the
//!   driver's check again.
//!
//! One device a process, one thread: its locks are nothing, it starts no
//! thread, and it registers no network device (what a moved network
//! driver needs comes with it). Freestanding: it makes its own system
//! calls and imports nothing but the two files beside it.

/// The interface, and the device's calls, for the driver that uses this.
pub const driver = @import("driver.zig");
pub const uapi = @import("pcidev_uapi.zig");

const SYS_READ = 0;
const SYS_WRITE = 1;
const SYS_OPEN = 2;
const SYS_MMAP = 9;
const SYS_IOCTL = 16;
const SYS_SCHED_YIELD = 24;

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

/// The device's descriptor, what it is, and its interrupt's handler.
var fd: u64 = 0;
var info: uapi.Info = undefined;
var handler: ?*const fn () callconv(.c) void = null;

const Page = struct { iova: u64, addr: usize };
var pages: [64]Page = undefined;
var n_pages: usize = 0;

/// Claim the device whose node is `path` for this process: its
/// descriptor and the `Device` its probe is called with. Null if it
/// cannot be opened (another has it, no right) or asked what it is.
pub fn open(path: [*:0]const u8) ?driver.Device {
    const r = syscall6(SYS_OPEN, @intFromPtr(path), 2, 0, 0, 0, 0); // O_RDWR
    if (failed(r)) return null;
    fd = r;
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

/// The descriptor `open` made, for the calls the interface has no
/// function for (the IOMMU's faults, a word of configuration space).
pub fn descriptor() u64 {
    return fd;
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
    if (entry != 0) return false; // one interrupt for a device in a process
    if (failed(syscall6(SYS_IOCTL, fd, uapi.IRQ_ENABLE, 0, 0, 0, 0))) return false;
    handler = h;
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

fn threadSpawn(_: *const fn () callconv(.c) void) callconv(.c) ?*anyopaque {
    return null;
}

fn threadWake(_: ?*anyopaque) callconv(.c) void {}

fn waitWhile(check: *const fn (?*anyopaque) callconv(.c) bool, arg: ?*anyopaque) callconv(.c) void {
    while (!check(arg)) {
        var count: u64 = 0;
        const r = syscall6(SYS_READ, fd, @intFromPtr(&count), 8, 0, 0, 0);
        if (failed(r)) {
            _ = syscall6(SYS_SCHED_YIELD, 0, 0, 0, 0, 0, 0); // interrupted, or no interrupt on
            continue;
        }
        if (count != 0) if (handler) |h| h();
    }
}

fn threadYield() callconv(.c) void {
    _ = syscall6(SYS_SCHED_YIELD, 0, 0, 0, 0, 0, 0);
}

fn logLine(level: driver.Level, msg: [*:0]const u8) callconv(.c) void {
    const prefix = switch (level) {
        .err => "driver: error: ",
        .warn => "driver: warning: ",
        .info => "driver: ",
        .debug => "driver: debug: ",
    };
    var len: usize = 0;
    while (msg[len] != 0) len += 1;
    _ = syscall6(SYS_WRITE, 2, @intFromPtr(prefix.ptr), prefix.len, 0, 0, 0);
    _ = syscall6(SYS_WRITE, 2, @intFromPtr(msg), len, 0, 0, 0);
    _ = syscall6(SYS_WRITE, 2, @intFromPtr("\n"), 1, 0, 0, 0);
}

fn netdevRegister(
    _: [*:0]const u8,
    _: [*]const u8,
    _: *const fn (data: [*]const u8, len: usize) callconv(.c) bool,
    _: *const fn () callconv(.c) bool,
    _: *const fn () callconv(.c) void,
) callconv(.c) ?*anyopaque {
    return null;
}

fn netdevDeliver(_: ?*anyopaque, _: [*]const u8, _: usize) callconv(.c) void {}

fn netdevLinkChanged(_: ?*anyopaque, _: bool) callconv(.c) void {}
