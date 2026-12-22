//! The NVIDIA GB20x's driver as a process:
//! `/usr/lib/myos/drivers/nvidia /dev/bus/pci/<address>`, run by hand as
//! root. The kernel does not start it: it has not yet run on the card.
//!
//! It claims the card through its node, maps its registers (BAR 0, 16 MiB),
//! reads GSP-RM's firmware from `nvidia/gb202/gsp/` in
//! `/usr/lib/firmware/updates`, else in `/usr/lib/firmware` (fetched onto
//! the machine by `firmware fetch`, not shipped: docs/using.md), and brings the
//! card up to GSP-RM running (`nvidia_driver.zig`). It logs what it found
//! and checks the card's memory over GSP-RM (a block of VRAM written and
//! read back through BAR 1, and mapped into a GPU address space of its
//! own page tables). Then it serves the card (`nvidia_card.zig`): the
//! channels, the render node attached as nouveau's for NVK
//! (`/dev/dri/renderD<n>`), and the display behind the kernel's DRM card,
//! until the display fails or the driver is told to end (Ctrl+C,
//! `SIGTERM`, `SIGHUP`: `nvidia_cli.Stop`); it lets go of it all, stops
//! GSP-RM again and ends. Told to end while it brings the card up, it
//! stops at its next step and unloads what it loaded. A driver killed
//! outright (`SIGKILL`) does none of this: GSP-RM runs on, and the card
//! needs a reset before the next run.
//!
//! The memory the card reads by DMA is charged to the process's
//! `RLIMIT_MEMLOCK`, as Linux's VFIO charges it: about 62 MiB for the
//! 570.144 files, which the limit is raised to before the driver is
//! started (`ulimit -l`), unless it holds `CAP_IPC_LOCK` (root at
//! MyOS's prompt does).

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const nv = @import("nvidia_driver.zig");
const regs = nv.regs;
const io = nv.io;
const fw = nv.fw;
const gsp = nv.gsp;
const rm = nv.rm;
const present = nv.present;
const cli = nv.cli;

const IDS = [_]u16{regs.DEVICE_RTX_5070_TI};
const MATCH: driver.Match = .{ .ids = .{ .vendor = regs.VENDOR_NVIDIA, .ids = &IDS } };

export var myos_driver linksection(".myos_driver") = driver.descriptor(MATCH);

pub const panic = std.debug.FullPanic(proc.onPanic);

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call nvidiaMain
        \\ ud2
    );
}

/// BAR 0, mapped, and the process's DMA memory.
const Mmio = struct {
    base: usize,

    fn ptr(m: *Mmio, off: u32) *volatile u32 {
        return @ptrFromInt(m.base + off);
    }
    pub fn read32(m: *Mmio, off: u32) u32 {
        const v = m.ptr(off).*;
        // A register read again with the same value (a wait) is said once.
        if (trace_regs and (off != seen_reg or v != seen_value)) {
            seen_reg = off;
            seen_value = v;
            log(.info, "TRACE r 0x{x:0>6} = 0x{x:0>8}", .{ off, v });
        }
        return v;
    }
    pub fn write32(m: *Mmio, off: u32, v: u32) void {
        if (trace_regs) {
            seen_reg = ~@as(u32, 0);
            log(.info, "TRACE w 0x{x:0>6} = 0x{x:0>8}", .{ off, v });
        }
        m.ptr(off).* = v;
    }
    /// What the driver tells as it goes (`io.Event`): each stage reached
    /// as a `STAGE` line, a wait that ran out, a refused write and a call
    /// GSP-RM refused always; every call, answer and message with
    /// `--trace`. An error GSP-RM reports is said as NVIDIA's driver says
    /// it, by its Xid.
    pub fn trace(_: *Mmio, ev: io.Event) void {
        switch (ev) {
            .stage => |s| {
                last_stage = s;
                log(.info, "STAGE {s} ok", .{s});
            },
            .rpc => |r| if (trace_calls) log(.info, "TRACE call {s} what 0x{x} object 0x{x}, {d} bytes", .{ gsp.functionName(r.function), r.what, r.object, r.len }),
            .answer => |a| if (a.status != 0)
                log(.warn, "CALL {s} what 0x{x} refused: status 0x{x}", .{ gsp.functionName(a.function), a.what, a.status })
            else if (trace_calls)
                log(.info, "TRACE answer {s} what 0x{x}, {d} bytes", .{ gsp.functionName(a.function), a.what, a.len }),
            .message => |msg| {
                if (msg.function == gsp.EVENT_OS_ERROR_LOG and msg.payload.len >= @sizeOf(gsp.OsErrorLog)) {
                    const e: *align(1) const gsp.OsErrorLog = @ptrCast(msg.payload.ptr);
                    log(.warn, "XID {d} (runlist {d}, channel {d}): {s}", .{ e.xid, e.runlist, e.chid, std.mem.sliceTo(e.text[0..160], 0) });
                } else if (trace_calls) log(.info, "TRACE message {s} (0x{x}), {d} bytes", .{ gsp.functionName(msg.function), msg.function, msg.payload.len });
            },
            .poll_timeout => |p| log(.err, "TIMEOUT register 0x{x:0>6}: waited for (value & 0x{x}) == 0x{x}, it holds 0x{x:0>8}", .{ p.reg, p.mask, p.want, p.got }),
            .refused => |r| log(.err, "REFUSED write 0x{x:0>6} = 0x{x:0>8}: not one the driver may make", .{ r.reg, r.value }),
        }
    }
    pub fn delayUs(_: *Mmio, us: u64) void {
        const end = nowUsFree() + us;
        // A sleep a signal ends early is slept again: the time holds.
        while (us >= 50) {
            const now = nowUsFree();
            if (now >= end) return;
            proc.sleepUs(end - now);
        }
        while (nowUsFree() < end) std.atomic.spinLoopHint();
    }
    /// Whether the driver was told to end (`io.Io.interrupted`).
    pub fn interrupted(_: *Mmio) bool {
        return stop.asked();
    }
    pub fn nowUs(_: *Mmio) u64 {
        return nowUsFree();
    }
    pub fn dmaAlloc(_: *Mmio, size: usize) ?io.Region {
        const r = proc.dmaAlloc(size) orelse return null;
        return .{ .iova = r.iova, .mem = @as([*]u8, @ptrFromInt(r.addr))[0..size] };
    }
};

/// What the command line asks beside the device: every call to GSP-RM
/// said (`--trace`), every register access too (`--trace-regs`), or the
/// card and the files only looked at (`--check`).
var trace_calls = false;
var trace_regs = false;
var check_only = false;
var pattern = false;
/// Set by the signals that end the driver (`onEndSignal`).
var stop: cli.Stop = .{};

fn onEndSignal(sig: i32) callconv(.c) void {
    stop.ask(@intCast(sig & 0x7f));
}

/// Said once the driver goes on to let go of the card because it was
/// told to end.
fn sayStopped() void {
    log(.info, "told to end ({s}): letting go of the card", .{cli.signalName(stop.by())});
}
var seen_reg: u32 = ~@as(u32, 0);
var seen_value: u32 = 0;
/// The last stage reached, and what the driver last did to the card,
/// for the lines a failure is told with.
var last_stage: []const u8 = "none";
var last: ?*const io.Last = null;

/// A failure of `part` told so that the log says where it stopped: the
/// last stage reached, the last register touched, the last call to
/// GSP-RM and whether it was answered.
fn fail(comptime part: []const u8, e: anyerror) void {
    log(.err, "FAIL " ++ part ++ ": {s} after STAGE {s}", .{ @errorName(e), last_stage });
    const l = last orelse return;
    log(.err, "FAIL last register: {s} 0x{x:0>6} = 0x{x:0>8}", .{ if (l.write) "wrote" else "read", l.reg, l.value });
    if (l.sent != 0) {
        if (l.rpc_answered)
            log(.err, "FAIL last call: {s} what 0x{x} object 0x{x}, answered with status 0x{x} ({d} sent, {d} messages taken)", .{ gsp.functionName(l.rpc), l.rpc_what, l.rpc_object, l.rpc_status, l.sent, l.taken })
        else
            log(.err, "FAIL last call: {s} what 0x{x} object 0x{x}, not answered ({d} sent, {d} messages taken)", .{ gsp.functionName(l.rpc), l.rpc_what, l.rpc_object, l.sent, l.taken });
    }
}

fn nowUsFree() u64 {
    return proc.api.clock_ns() / 1000;
}

fn log(level: driver.Level, comptime f: []const u8, args: anytype) void {
    var buf: [240]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, f, args, 0) catch return;
    proc.api.log(level, s);
}

/// The largest file read: GSP-RM's image is 61 MiB.
const FILE_MAX = 96 << 20;
var scratch: [gsp.MAX_ELEMENT]u8 = undefined;
var small: [2][512 << 10]u8 = undefined;
var rm_buf: [rm.RPC_BUF]u8 = undefined;

/// Where firmware is read from, in Linux's order: `updates/` first, where
/// MyOS's `firmware fetch` puts what it fetches (MyOS's own directory,
/// seen under every userland), then the directory itself.
const DIRS = [_][:0]const u8{ "/usr/lib/firmware/updates/", "/usr/lib/firmware/" };

fn readInto(comptime name: []const u8, buf: []u8) ?[]const u8 {
    inline for (DIRS) |dir| {
        if (proc.readFile(dir ++ name, buf)) |n| return buf[0..n];
    }
    log(.err, "cannot read " ++ name ++ " in " ++ DIRS[0] ++ " or " ++ DIRS[1] ++ " (`firmware fetch` brings it: see docs/using.md)", .{});
    return null;
}

/// A BAR's physical address from configuration space (64-bit when its
/// type says so).
fn barAddress(api: *const driver.Api, dev: driver.Device, offset: u16) u64 {
    const lo = api.pci_config_read(dev, offset, 4);
    if (lo == 0xffff_ffff) return 0;
    var a: u64 = lo & 0xffff_fff0;
    if ((lo >> 1) & 3 == 2) a |= @as(u64, api.pci_config_read(dev, offset + 4, 4)) << 32;
    return a;
}

/// What the driver ends with: 0 when GSP-RM ran, `uapi.DRIVER_UNUSABLE`
/// for a card it does not drive, 1 for any other failure.
fn run(api: *const driver.Api, dev: driver.Device) u8 {
    const bar = api.pci_bar(dev, regs.BAR);
    if (bar == 0) {
        log(.err, "no register BAR", .{});
        return proc.uapi.DRIVER_UNUSABLE;
    }
    const base = api.map_registers(bar, regs.BAR_SIZE);
    if (base == 0) {
        log(.err, "cannot map the registers", .{});
        return 1;
    }

    const fmc = readInto(fw.FMC_FILE, &small[0]) orelse return 1;
    const bootloader = readInto(fw.BOOTLOADER_FILE, &small[1]) orelse return 1;
    const big = proc.mapAnonymous(FILE_MAX) orelse {
        log(.err, "no memory for GSP-RM's image", .{});
        return 1;
    };
    const image = readInto(fw.GSP_FILE, big) orelse return 1;

    const id = api.pci_config_read(dev, 0x2c, 4);
    const pci: nv.PciInfo = .{
        .bar0 = barAddress(api, dev, 0x10),
        .bar1 = barAddress(api, dev, 0x14),
        .bar3 = barAddress(api, dev, 0x1c),
        .bus = dev.bus,
        .devfn = (dev.dev << 3) | dev.func,
        .vendor = dev.vendor,
        .device = dev.device,
        .subvendor = @truncate(id),
        .subdevice = @truncate(id >> 16),
        .revision = @truncate(api.pci_config_read(dev, 0x08, 1)),
    };
    var bus: Mmio = .{ .base = base };
    var d = nv.Driver(Mmio).init(&bus, pci, &scratch);
    last = &d.x.last;
    const r = &d.report;
    const files: nv.Files = .{ .fmc = fmc, .bootloader = bootloader, .gsp = image };
    if (check_only) {
        // Reads only: nothing is written to the card, no DMA is set up.
        d.check(files) catch |e| {
            fail("check", e);
            return if (e == error.UnknownChip or e == error.VgpuMode or e == error.BadFbSize) proc.uapi.DRIVER_UNUSABLE else 1;
        };
        log(.info, "CHECK ok: boot0 0x{x:0>8} boot42 0x{x:0>8}: {s} rev {x}{x}; framebuffer {d} MiB, GSP-RM's heap {d} MiB; the files are 570.144's and the FMC's signature holds; RLIMIT_MEMLOCK needed: {d} KiB", .{
            r.boot0, r.boot42, r.chip, r.rev_major, r.rev_minor, r.fb_size >> 20, r.heap_size >> 20, gsp.alignUp(r.pinned, gsp.MiB) >> 10,
        });
        log(.info, "CHECK BAR 0 at 0x{x}, BAR 1 at 0x{x} ({d} MiB), BAR 3 at 0x{x}; nothing was written to the card", .{ pci.bar0, pci.bar1, proc.barSize(1) >> 20, pci.bar3 });
        return 0;
    }
    // From here the card is written: a signal that would end the process
    // sets `stop` instead, and the card is let go of first.
    for (cli.END_SIGNALS) |sig| {
        if (!proc.onSignal(sig, onEndSignal)) log(.warn, "signal {d} not caught: it would end the driver with the card running", .{sig});
    }
    api.pci_bus_master(dev);
    const res = d.start(files);
    log(.info, "boot0 0x{x:0>8} boot42 0x{x:0>8}: {s} rev {x}{x}; framebuffer {d} MiB, GSP-RM's heap {d} MiB", .{
        r.boot0, r.boot42, r.chip, r.rev_major, r.rev_minor, r.fb_size >> 20, r.heap_size >> 20,
    });
    res catch |e| {
        if (e == error.Interrupted) {
            sayStopped();
            log(.info, "the bring-up ended after STAGE {s}", .{last_stage});
        } else fail("bring-up", e);
        if (d.mem) |m| {
            // LibOS's three logs: how far each was written (its first word).
            var put: [3]u64 = undefined;
            for (&put, 0..) |*p, i| p.* = std.mem.readInt(u64, m.logs.mem[i * nv.LOG_SIZE ..][0..8], .little);
            log(.err, "FAIL LibOS logs written: LOGINIT {d}, LOGINTR {d}, LOGRM {d} words; GSP mailbox0 0x{x:0>8}", .{ put[0], put[1], put[2], bus.ptr(regs.GSP_MAILBOX0).* });
        }
        switch (e) {
            error.NoMemory => log(.err, "the card's DMA memory needs RLIMIT_MEMLOCK of {d} KiB (or CAP_IPC_LOCK, which root at MyOS's prompt holds): `ulimit -l {d}` in the shell that starts the driver", .{
                gsp.alignUp(r.pinned, gsp.MiB) >> 10, gsp.alignUp(r.pinned, gsp.MiB) >> 10,
            }),
            error.FmcFailed => log(.err, "FAIL the FMC's error (GSP mailbox0): 0x{x}", .{r.fmc_error}),
            error.FspRejected => log(.err, "FAIL the FSP's answer to the Chain of Trust: error 0x{x}", .{d.x.last.fsp_error}),
            error.AlreadyRunning => log(.err, "GSP-RM runs already: reset the card (or the machine) first", .{}),
            error.WriteGuard => log(.err, "{d} writes off the driver's list refused: stopped", .{d.x.refused}),
            else => {},
        }
        if (d.unload()) |_| {
            if (@backingInt(r.stage) >= @backingInt(nv.Stage.fmc_booted)) log(.info, "GSP-RM stopped, its core halted", .{});
        } else |u| log(.err, "FAIL unload: {s}: the card needs a reset before the next run", .{@errorName(u)});
        return switch (e) {
            error.UnknownChip, error.VgpuMode, error.BadFbSize => proc.uapi.DRIVER_UNUSABLE,
            else => 1,
        };
    };
    log(.info, "GSP-RM 570.144 runs: \"{s}\" ({d} messages on the way, {d} KiB pinned)", .{ r.name(), r.events, r.pinned >> 10 });
    const ok = serve(api, dev, &d);
    d.unload() catch |e| {
        log(.err, "FAIL unload: {s}: the card needs a reset before the next run", .{@errorName(e)});
        return 1;
    };
    log(.info, "GSP-RM stopped, its core halted", .{});
    return if (ok) 0 else 1;
}

export fn nvidiaMain(sp: [*]const usize) callconv(.c) noreturn {
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.name = "nvidia";
    const argc = sp[0];
    const argv: [*]const [*:0]const u8 = @ptrCast(sp + 1);
    var words: [8][]const u8 = undefined;
    const n = @min(argc, words.len);
    for (words[0..n], argv[0..n]) |*w, a| w.* = std.mem.span(a);
    const opts = (if (argc > words.len) null else cli.parse(words[0..n])) orelse {
        proc.api.log(.err, cli.USAGE);
        proc.exit(1);
    };
    trace_calls = opts.trace_calls;
    trace_regs = opts.trace_regs;
    check_only = opts.check;
    pattern = opts.pattern;
    const dev = proc.openWaiting(argv[opts.path], 300) orelse {
        proc.api.log(.err, "cannot claim the device");
        proc.exit(1);
    };
    proc.exit(run(&proc.api, dev));
}

// The card once GSP-RM runs.

/// The driver interface as this program imports it.
const Abi = struct {
    pub const driver = proc.driver;
    pub const uapi = proc.uapi;
};
const CardT = nv.card.Card(Mmio, Abi);

var card: CardT = undefined;
var outputs: driver.GpuOutputs = .{};
var gpu: ?*anyopaque = null;
var failed: bool = false;

/// The memory checked, then the channels, the render node and the
/// display started and served until the display fails (or the driver is
/// ended); everything let go of after. Whether the memory held and the
/// end left nothing behind.
fn serve(api: *const driver.Api, dev: driver.Device, d: *nv.Driver(Mmio)) bool {
    const bar1_size = proc.barSize(1);
    const bar1_at = if (bar1_size != 0) api.map_registers(api.pci_bar(dev, 1), bar1_size) else 0;
    if (bar1_at == 0) {
        log(.err, "cannot map BAR 1 ({d} MiB)", .{bar1_size >> 20});
        return false;
    }
    const bar1 = @as([*]u8, @ptrFromInt(bar1_at))[0..bar1_size];
    card.startMemory(d, &rm_buf, bar1) catch |e| {
        fail("memory", e);
        return false;
    };
    d.x.stage("vram");
    log(.info, "VRAM heap {d} MiB below {d} MiB, BAR 1 {d} MiB", .{ card.memory.heap.total >> 20, card.memory.layout.floor >> 20, bar1_size >> 20 });
    var ok = memoryRoundTrip(bar1) catch |e| blk: {
        fail("memory check", e);
        break :blk false;
    };
    if (ok) {
        d.x.stage("vram_round_trip");
        if (card.startChannels(d)) |copies| {
            d.x.stage("channels");
            if (copies) d.x.stage("copy_engine");
            log(.info, "channels: {d} engines; copies {s}", .{ card.fifo.n_engines, if (copies) "by a copy engine" else "not offered" });
            if (!pattern and !stop.asked()) startNode(d);
        } else |e| {
            fail("channels", e);
            log(.err, "channels: no render node", .{});
        }
        if (stop.asked()) {
            // Told to end already: nothing more is started.
        } else if (pattern) {
            ok = showPattern(d);
        } else startDisplay(d);
        if (!pattern and !stop.asked() and (card.on.node or card.on.display)) {
            proc.device_busy = busy;
            api.wait_while(look, null);
            proc.device_busy = null;
            if (failed) ok = false;
        }
    }
    if (stop.asked()) sayStopped();
    card.stop() catch |e| {
        fail("the end", e);
        ok = false;
    };
    if (ok) d.x.stage("released");
    return ok;
}

/// A block of VRAM written and read back through BAR 1, mapped into a
/// GPU address space of the driver's own tables, and freed again.
fn memoryRoundTrip(bar1: []u8) !bool {
    const memory = &card.memory;
    const size = 64 << 10;
    const block = try memory.allocVram(size, size);
    const win = try memory.mapBar1(block, true);
    const words: [*]volatile u32 = @ptrCast(@alignCast(bar1.ptr + win.offset));
    var i: u32 = 0;
    while (i < size / 4) : (i += 1) words[i] = i *% 0x9e37_79b9 ^ 0x5a5a_0000;
    var bad: u32 = 0;
    i = 0;
    while (i < size / 4) : (i += 1) bad += @intFromBool(words[i] != i *% 0x9e37_79b9 ^ 0x5a5a_0000);
    log(if (bad == 0) .info else .err, "VRAM at 0x{x} through BAR 1 at 0x{x}: {d} of {d} words read back wrong", .{ block.addr, win.offset, bad, size / 4 });
    try memory.unmapBar1(win);
    const v = try memory.newVaspace();
    try memory.map(v, 1 << 32, size, .k64, .{ .vram = block.addr }, .{});
    const found = try v.space.lookup(1 << 32);
    const mapped = found != null and found.?.target.vram == block.addr;
    try memory.unmap(v, 1 << 32, size, .k64);
    try memory.freeVaspace(v);
    try memory.freeVram(block);
    log(if (mapped) .info else .err, "a GPU address space of the driver's tables: {s}", .{if (mapped) "mapped and freed" else "the map did not read back"});
    return bad == 0 and mapped;
}

fn nodeIoctl(_: ?*anyopaque, cmd: u32, arg: ?*anyopaque) i64 {
    return proc.ioctl(cmd, @intFromPtr(arg));
}

/// The render node attached as nouveau's and served from its rings.
fn startNode(d: *nv.Driver(Mmio)) void {
    var a = CardT.NodeT.attachArgs();
    const res = proc.ioctl(proc.uapi.DRM_ATTACH, @intFromPtr(&a));
    if (res != 0) {
        log(.err, "render node: the kernel took none ({d})", .{res});
        return;
    }
    const shared = proc.mapShared(a.size, a.offset) orelse {
        log(.err, "render node: its rings not mapped", .{});
        return;
    };
    card.startNode(d, .{ .ctx = null, .ioctl = nodeIoctl }, shared, a.window);
    d.x.stage("render_node");
    log(.info, "render node: /dev/dri/renderD{d}, nouveau {d}.{d}.{d}, {d} MiB of buffers", .{ a.node_minor, a.major, a.minor, a.patchlevel, a.window >> 20 });
}

fn complete(_: *anyopaque, tag: u32, status: u32) void {
    proc.api.gpu_complete(gpu, tag, status, 0);
}

fn submit(req: *const driver.GpuRequest) callconv(.c) bool {
    return card.presenter.submit(req);
}

/// The display brought up and registered with the kernel as its DRM card.
fn startDisplay(d: *nv.Driver(Mmio)) void {
    card.startDisplay(.{ .ctx = &card, .complete = complete }) catch |e| {
        fail("display", e);
        return;
    };
    card.presenter.outputs(&outputs) catch |e| {
        fail("display outputs", e);
        return;
    };
    sayOutputs();
    const desc = card.presenter.description();
    gpu = proc.api.gpu_register(&desc, submit) orelse {
        log(.err, "FAIL display: the kernel took no display (is a program holding /dev/dri/card0 open? another display driver attached?)", .{});
        return;
    };
    proc.api.gpu_outputs(gpu, &outputs);
    d.x.stage("display.served");
    log(.info, "display: {d} heads, {d} outputs, served", .{ card.display.num_heads, card.presenter.n_outputs });
}

/// Each output as the display found it, one `OUTPUT` line each: what it
/// is, whether a monitor is on it, its EDID's size and preferred mode,
/// and on DisplayPort what the sink says its link carries.
fn sayOutputs() void {
    for (0..card.presenter.n_outputs) |i| {
        const o = card.display.output(card.presenter.out[i]);
        const kind = switch (o.protocol) {
            .dp => "DisplayPort",
            .tmds => "TMDS",
            .none => "none",
        };
        if (!o.connected) {
            log(.info, "OUTPUT {d}: {s} (display id 0x{x}, connector {d}.{d}): nothing connected", .{ i, kind, o.displayId(), o.connector_type, o.connector_index });
        } else if (o.protocol == .dp) {
            log(.info, "OUTPUT {d}: {s} (display id 0x{x}, connector {d}.{d}): connected, EDID {d} bytes, {d}x{d}; sink DPCD {x}.{x}, {d} lanes at up to {d} kHz", .{
                i,                   kind,                 o.displayId(), o.connector_type, o.connector_index, o.edid_len, outputs.outputs[i].width, outputs.outputs[i].height,
                o.sink.dpcd[0] >> 4, o.sink.dpcd[0] & 0xf, o.sink.lanes,  o.sink.max_rate,
            });
        } else {
            log(.info, "OUTPUT {d}: {s} (display id 0x{x}, connector {d}.{d}): connected, EDID {d} bytes, {d}x{d}", .{ i, kind, o.displayId(), o.connector_type, o.connector_index, o.edid_len, outputs.outputs[i].width, outputs.outputs[i].height });
        }
    }
}

// The driver's own picture (`--pattern`).

/// How long a mode set and its first picture may take, and how long the
/// picture is held to be looked at.
const PATTERN_WAIT_US: u64 = 5_000_000;
const PATTERN_HOLD_US: u64 = 15_000_000;
var pattern_status: [4 * 16]?u32 = @splat(null);

fn patternComplete(_: *anyopaque, tag: u32, status: u32) void {
    if (tag < pattern_status.len) pattern_status[tag] = status;
}

fn statusName(s: ?u32) []const u8 {
    const v = s orelse return "not ended";
    return switch (v) {
        proc.uapi.GPU_OK => "ok",
        proc.uapi.GPU_REFUSED => "refused",
        proc.uapi.GPU_NO_DEVICE => "failed",
        else => "unknown",
    };
}

/// The display brought up and a test picture shown on every output with
/// a monitor, at its preferred size, by the requests the kernel's DRM
/// card would send (a resource of system memory, a scanout, a transfer,
/// a flush): the whole way to a picture with nothing but the driver, the
/// kernel's card and the render node left out. Each output's result is a
/// `PATTERN` line; the picture is held `PATTERN_HOLD_US`, hot-plugs
/// told meanwhile. Whether every monitor showed it.
fn showPattern(d: *nv.Driver(Mmio)) bool {
    card.startDisplay(.{ .ctx = &card, .complete = patternComplete }) catch |e| {
        fail("display", e);
        return false;
    };
    card.presenter.outputs(&outputs) catch |e| {
        fail("display outputs", e);
        return false;
    };
    sayOutputs();
    const R = driver.GpuRequest;
    var tried: u32 = 0;
    var shown: u32 = 0;
    for (0..card.presenter.n_outputs) |i| {
        const out = &outputs.outputs[i];
        if (out.enabled == 0 or out.width == 0 or out.height == 0) continue;
        tried += 1;
        const w = out.width;
        const h = out.height;
        const bytes: usize = @as(usize, w) * h * 4;
        const mem = proc.dmaAlloc(bytes) orelse {
            log(.err, "FAIL pattern: no memory for a picture of {d}x{d}: {d} KiB more of RLIMIT_MEMLOCK, or of the display's window of bus addresses", .{ w, h, (bytes + 1023) >> 10 });
            continue;
        };
        present.testPattern(@as([*]u32, @ptrFromInt(mem.addr))[0 .. bytes / 4], w, h);
        const tag: u32 = @intCast(4 * i);
        const res: u32 = @intCast(i + 1);
        const head: u32 = @intCast(i);
        _ = card.presenter.submit(&R{ .tag = tag, .op = proc.uapi.GPU_CREATE_2D, .resource = res, .w = w, .h = h, .iova = mem.iova, .bytes = bytes });
        _ = card.presenter.submit(&R{ .tag = tag + 1, .op = proc.uapi.GPU_SCANOUT, .head = head, .resource = res, .w = w, .h = h });
        _ = card.presenter.submit(&R{ .tag = tag + 2, .op = proc.uapi.GPU_TRANSFER_2D, .resource = res, .w = w, .h = h });
        _ = card.presenter.submit(&R{ .tag = tag + 3, .op = proc.uapi.GPU_FLUSH, .resource = res, .w = w, .h = h });
        const end = nowUsFree() + PATTERN_WAIT_US;
        while (pattern_status[tag + 3] == null and nowUsFree() < end and !stop.asked()) {
            _ = card.look() catch |e| {
                fail("display", e);
                return false;
            };
            proc.sleepUs(10_000);
        }
        const st = pattern_status[tag .. tag + 4];
        const ok = for (st) |s| {
            if (s == null or s.? != proc.uapi.GPU_OK) break false;
        } else true;
        log(if (ok) .info else .err, "PATTERN output {d}: {d}x{d}: surface {s}, mode set {s}, copy {s}, shown at a vblank {s}", .{ i, w, h, statusName(st[0]), statusName(st[1]), statusName(st[2]), statusName(st[3]) });
        if (stop.asked()) return false;
        if (!ok) {
            fail("pattern", error.NotShown);
            continue;
        }
        shown += 1;
        const o = card.display.output(card.presenter.out[i]);
        const t = card.display.heads[card.presenter.head[i]].timings;
        if (o.link) |l| {
            log(.info, "MODE output {d}: {d}x{d}, {d} kHz, total {d}x{d}, on SOR {d}; DisplayPort link {d} lanes at {d} kHz", .{ i, t.hdisplay, t.vdisplay, t.clock, t.htotal, t.vtotal, o.sor orelse 0, l.lanes, l.rate });
        } else {
            log(.info, "MODE output {d}: {d}x{d}, {d} kHz, total {d}x{d}, on SOR {d}", .{ i, t.hdisplay, t.vdisplay, t.clock, t.htotal, t.vtotal, o.sor orelse 0 });
        }
    }
    if (tried == 0) {
        log(.err, "FAIL pattern: no monitor found on any output", .{});
        return false;
    }
    if (shown != 0) {
        d.x.stage("pattern.shown");
        log(.info, "PATTERN held for {d} s: eight colour bars over a grey ramp, a white line around the edge", .{PATTERN_HOLD_US / 1_000_000});
        const end = nowUsFree() + PATTERN_HOLD_US;
        while (nowUsFree() < end and !stop.asked()) {
            const changed = card.look() catch |e| {
                fail("display", e);
                return false;
            };
            if (changed) {
                card.presenter.outputs(&outputs) catch {};
                log(.info, "HOTPLUG the outputs changed", .{});
                sayOutputs();
            }
            proc.sleepUs(10_000);
        }
    }
    return shown == tried;
}

/// While the card has work in flight, the wait ends every tick to look.
fn busy() bool {
    return card.busy();
}

/// What came in served; the outputs told again after a hot-plug. True
/// when the display failed or the driver was told to end.
fn look(_: ?*anyopaque) callconv(.c) bool {
    if (stop.asked()) return true;
    const changed = card.look() catch |e| {
        if (e == error.QueueBroken) fail("GSP-RM's messages", e) else fail("display", e);
        failed = true;
        return true;
    };
    if (changed and gpu != null) {
        card.presenter.outputs(&outputs) catch |e| {
            fail("display outputs", e);
            failed = true;
            return true;
        };
        log(.info, "HOTPLUG the outputs changed", .{});
        sayOutputs();
        outputs.announce = 1;
        proc.api.gpu_outputs(gpu, &outputs);
    }
    return failed or stop.asked();
}
