//! The NVIDIA GB20x's driver as a process:
//! `/usr/lib/myos/drivers/nvidia /dev/bus/pci/<address>`, run by hand as
//! root. The kernel does not start it: it has not yet run on the card.
//!
//! It claims the card through its node, maps its registers (BAR 0, 16 MiB),
//! reads GSP-RM's firmware from `nvidia/gb202/gsp/` in
//! `/usr/lib/firmware/updates`, else in `/usr/lib/firmware` (fetched onto
//! the machine by `firmware fetch`, not shipped: docs/using.md), and brings the
//! card up to GSP-RM running (`nvidia_driver.zig`). It logs what it found,
//! stops GSP-RM again and ends: nothing more is driven yet.
//!
//! The memory the card reads by DMA is charged to the process's
//! `RLIMIT_MEMLOCK`, as Linux's VFIO charges it: about 62 MiB for the
//! 570.144 files, which root raises the limit to before it starts the
//! driver (`ulimit -l`), unless it holds `CAP_IPC_LOCK`.

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const nv = @import("nvidia_driver.zig");
const regs = nv.regs;
const io = nv.io;
const fw = nv.fw;
const gsp = nv.gsp;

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
        return m.ptr(off).*;
    }
    pub fn write32(m: *Mmio, off: u32, v: u32) void {
        m.ptr(off).* = v;
    }
    pub fn delayUs(_: *Mmio, us: u64) void {
        if (us >= 50) return proc.sleepUs(us);
        const end = nowUsFree() + us;
        while (nowUsFree() < end) std.atomic.spinLoopHint();
    }
    pub fn nowUs(_: *Mmio) u64 {
        return nowUsFree();
    }
    pub fn dmaAlloc(_: *Mmio, size: usize) ?io.Region {
        const r = proc.dmaAlloc(size) orelse return null;
        return .{ .iova = r.iova, .mem = @as([*]u8, @ptrFromInt(r.addr))[0..size] };
    }
};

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
    api.pci_bus_master(dev);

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
    const res = d.start(.{ .fmc = fmc, .bootloader = bootloader, .gsp = image });
    const r = &d.report;
    log(.info, "boot0 0x{x:0>8} boot42 0x{x:0>8}: {s} rev {x}{x}; framebuffer {d} MiB, GSP-RM's heap {d} MiB", .{
        r.boot0, r.boot42, r.chip, r.rev_major, r.rev_minor, r.fb_size >> 20, r.heap_size >> 20,
    });
    res catch |e| {
        log(.err, "bring-up failed at {s}: {s}", .{ @tagName(r.stage), @errorName(e) });
        switch (e) {
            error.NoMemory => log(.err, "the card's DMA memory needs RLIMIT_MEMLOCK of {d} KiB: `ulimit -l {d}` before the driver, as root", .{
                gsp.alignUp(r.pinned, gsp.MiB) >> 10, gsp.alignUp(r.pinned, gsp.MiB) >> 10,
            }),
            error.FmcFailed => log(.err, "the FMC's error: 0x{x}", .{r.fmc_error}),
            error.AlreadyRunning => log(.err, "GSP-RM runs already: reset the card (or the machine) first", .{}),
            error.WriteGuard => log(.err, "{d} writes off the driver's list refused: stopped", .{d.x.refused}),
            else => {},
        }
        d.unload() catch |u| log(.warn, "unload: {s}", .{@errorName(u)});
        return switch (e) {
            error.UnknownChip, error.VgpuMode, error.BadFbSize => proc.uapi.DRIVER_UNUSABLE,
            else => 1,
        };
    };
    log(.info, "GSP-RM 570.144 runs: \"{s}\" ({d} messages on the way, {d} KiB pinned)", .{ r.name(), r.events, r.pinned >> 10 });
    d.unload() catch |e| {
        log(.err, "unload: {s}", .{@errorName(e)});
        return 1;
    };
    log(.info, "GSP-RM stopped, its core halted", .{});
    return 0;
}

export fn nvidiaMain(sp: [*]const usize) callconv(.c) noreturn {
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.name = "nvidia";
    const argc = sp[0];
    const argv: [*]const [*:0]const u8 = @ptrCast(sp + 1);
    if (argc < 2) {
        proc.api.log(.err, "usage: nvidia /dev/bus/pci/<address>");
        proc.exit(1);
    }
    const dev = proc.openWaiting(argv[1], 300) orelse {
        proc.api.log(.err, "cannot claim the device");
        proc.exit(1);
    };
    proc.exit(run(&proc.api, dev));
}
