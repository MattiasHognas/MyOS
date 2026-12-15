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
//!   driver's check again.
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
//! Freestanding: it makes its own system calls and imports nothing but
//! the two files beside it.

/// The interface, and the device's calls, for the driver that uses this.
pub const driver = @import("driver.zig");
pub const uapi = @import("pcidev_uapi.zig");

const SYS_READ = 0;
const SYS_WRITE = 1;
const SYS_OPEN = 2;
const SYS_MMAP = 9;
const SYS_IOCTL = 16;
const SYS_NANOSLEEP = 35;
const SYS_SCHED_YIELD = 24;
const SYS_EXIT_GROUP = 231;
const SYS_CLOCK_GETTIME = 228;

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
        if (check(arg)) return;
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

fn threadYield() callconv(.c) void {
    netService();
    tellInput();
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
