//! The RTL8922AE's driver as a process:
//! `/usr/lib/myos/drivers/rtw89 /dev/bus/pci/<address>`, run by hand as
//! root. The kernel makes the card a radio a process drives
//! (`kernel/driver_programs.zig`, `kernel/pcradio.zig`) but does not start
//! this driver on its own: it has not yet run on the card.
//!
//! It claims the card through its node, maps its registers (BAR 2),
//! takes its DMA memory, reads the firmware from
//! `/usr/lib/firmware/rtw89/rtw8922a_fw-4.bin`, and brings the card up to
//! a running firmware and its MAC ready (`rtw89_driver.zig`). It logs what
//! it found and attaches to the kernel's station layer as its radio
//! (`WIFI_ATTACH`): scans run by the firmware, frames heard handed on.
//! Sending frames, and so joining a network, is still to come.

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const regs = @import("rtw89_regs.zig");
const rtw = @import("rtw89_driver.zig");
const pci = @import("rtw89_pci.zig");
const fw = @import("rtw89_fw.zig");
const efuse = @import("rtw89_efuse.zig");
const uapi = proc.uapi;

const IDS = [_]u16{ regs.DEVICE_8922AE, regs.DEVICE_8922AE_VS };
const MATCH: driver.Match = .{ .ids = .{ .vendor = regs.VENDOR_REALTEK, .ids = &IDS } };

export var myos_driver linksection(".myos_driver") = driver.descriptor(MATCH);

pub const panic = std.debug.FullPanic(proc.onPanic);

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call rtw89Main
        \\ ud2
    );
}

/// The card's registers, mapped.
const Mmio = struct {
    base: usize,

    fn ptr(m: *Mmio, comptime T: type, off: u32) *volatile T {
        return @ptrFromInt(m.base + off);
    }
    pub fn read8(m: *Mmio, off: u32) u8 {
        return m.ptr(u8, off).*;
    }
    pub fn read16(m: *Mmio, off: u32) u16 {
        return m.ptr(u16, off).*;
    }
    pub fn read32(m: *Mmio, off: u32) u32 {
        return m.ptr(u32, off).*;
    }
    pub fn write8(m: *Mmio, off: u32, v: u8) void {
        m.ptr(u8, off).* = v;
    }
    pub fn write16(m: *Mmio, off: u32, v: u16) void {
        m.ptr(u16, off).* = v;
    }
    pub fn write32(m: *Mmio, off: u32, v: u32) void {
        m.ptr(u32, off).* = v;
    }
    pub fn delayUs(_: *Mmio, us: u64) void {
        if (us >= 50) return proc.sleepUs(us);
        const end = nowUsFree() + us;
        while (nowUsFree() < end) std.atomic.spinLoopHint();
    }
    pub fn nowUs(_: *Mmio) u64 {
        return nowUsFree();
    }
};

fn nowUsFree() u64 {
    return proc.api.clock_ns() / 1000;
}

/// The registers' window the driver uses: up to the second CMAC's last.
const BAR_SIZE = 0x40000;
/// Room for the firmware file (1.8 MiB now).
var fw_buf: [4 << 20]u8 = undefined;
var efuse_buf: [regs.EFUSE_PHYSICAL_SIZE + efuse.BLOCK_RF.size]u8 = undefined;

var up = false;
var unusable = false;

fn region(size: usize) ?pci.Region {
    const r = proc.dmaAlloc(size) orelse return null;
    return .{ .iova = r.iova, .mem = @as([*]u8, @ptrFromInt(r.addr))[0..size] };
}

fn log(level: driver.Level, comptime f: []const u8, args: anytype) void {
    var buf: [200]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, f, args, 0) catch return;
    proc.api.log(level, s);
}

fn probe(api: *const driver.Api, dev: driver.Device, _: driver.Boot) void {
    const bar = api.pci_bar(dev, regs.BAR);
    if (bar == 0) {
        log(.err, "no register BAR", .{});
        unusable = true;
        return;
    }
    const base = api.map_registers(bar, BAR_SIZE);
    if (base == 0) return log(.err, "cannot map the registers", .{});
    api.pci_bus_master(dev);

    const n = proc.readFile("/usr/lib/firmware/" ++ fw.FILE_NAME, &fw_buf) orelse {
        log(.err, "cannot read /usr/lib/firmware/{s}", .{fw.FILE_NAME});
        unusable = true;
        return;
    };
    const mem: rtw.Memory = .{
        .rings = region(pci.RINGS_SIZE) orelse return log(.err, "no DMA memory", .{}),
        .rx_bufs = region(pci.RX_BUFS_SIZE) orelse return log(.err, "no DMA memory", .{}),
        .h2c = region(pci.H2C_SIZE) orelse return log(.err, "no DMA memory", .{}),
        .efuse_map = &efuse_buf,
    };
    var bus: Mmio = .{ .base = base };
    var d = Drv.init(&bus, mem);
    const res = d.start(fw_buf[0..n]);
    const r = &d.report;
    log(.info, "chip cv {d} acv {d} cid 0x{x} aid 0x{x}; efuse cv {?d}, thermal {?d}, secure boot {}", .{
        r.chip.cv, r.chip.acv, r.chip.cid, r.chip.aid, r.ecv, r.thermal_k, r.secure.secure_boot,
    });
    res catch |e| {
        log(.err, "bring-up failed: {s}", .{@errorName(e)});
        if (e == error.EfuseGuard) unusable = true;
        return;
    };
    log(.info, "firmware {d}.{d}.{d}.{d} runs (tries {d}), MAC ready; rfe {d}, mac {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{
        r.fw_version.major, r.fw_version.minor, r.fw_version.sub, r.fw_version.idx,
        r.download_tries,   r.rf.rfe_type,      r.mac_addr[0],    r.mac_addr[1],
        r.mac_addr[2],      r.mac_addr[3],      r.mac_addr[4],    r.mac_addr[5],
    });
    const flags: u16 = if (d.features != null) uapi.WIFI_F_SCAN else 0;
    if (d.features == null) log(.warn, "no scan layout for this firmware: scans in software", .{});
    var radio = proc.Radio.attach(r.mac_addr, flags, uapi.WIFI_BAND_2GHZ | uapi.WIFI_BAND_5GHZ) orelse {
        log(.err, "cannot attach the radio", .{});
        d.powerOff();
        return;
    };
    up = true;
    log(.info, "radio attached, wiphy {d}", .{radio.wiphy});
    serveRadio(&d, &radio);
}

const Drv = rtw.Driver(Mmio);

/// Where the driver's frames and scan ends go: the kernel's ring.
const Sink = struct {
    radio: *proc.Radio,
    lost: u32 = 0,

    pub fn frame(s: *Sink, f: []const u8, freq: u32, signal: i8) void {
        if (!s.radio.heard(f, freq, signal)) s.lost += 1;
    }
    pub fn scanDone(s: *Sink, aborted: bool) void {
        if (!s.radio.scanDone(aborted)) s.lost += 1;
    }
};

/// The radio served: the kernel's requests (a scan, its stop, the
/// channel), the RX queue read. The card's interrupts are not set up
/// yet: the queue is looked at every 2 ms. Frames to send are not sent
/// yet (the TX descriptors of data come with joining).
fn serveRadio(d: *Drv, radio: *proc.Radio) noreturn {
    var sink: Sink = .{ .radio = radio };
    var not_sent: u32 = 0;
    while (true) {
        while (radio.next()) |req| {
            switch (req.kind) {
                uapi.WIFI_TX_FRAME => not_sent += 1,
                uapi.WIFI_TX_CHANNEL => {
                    d.home_freq = req.freq;
                    if (!d.scanning) d.freq = req.freq;
                },
                uapi.WIFI_TX_SCAN => startScan(d, req.data, &sink),
                uapi.WIFI_TX_SCAN_ABORT => d.scanAbort(&sink),
                else => {},
            }
            radio.done();
        }
        _ = d.poll(&sink);
        _ = radio.wait(2_000_000);
    }
}

/// A scan the kernel asked for, handed to the firmware; one it refuses
/// ends at once, as aborted.
fn startScan(d: *Drv, data: []const u8, sink: *Sink) void {
    var s: uapi.WifiScan = .{};
    if (data.len < @sizeOf(uapi.WifiScan)) return sink.scanDone(true);
    @memcpy(std.mem.asBytes(&s), data[0..@sizeOf(uapi.WifiScan)]);
    if (!s.valid()) return sink.scanDone(true);
    var ssids: [uapi.WIFI_SCAN_SSIDS][]const u8 = undefined;
    for (0..s.n_ssids) |k| ssids[k] = s.ssid(k);
    var passive: u64 = 0;
    for (0..s.n_freqs) |k| {
        if (s.isPassive(k)) passive |= @as(u64, 1) << @intCast(k);
    }
    const req: Drv.ScanRequest = .{
        .freqs = s.freqs[0..s.n_freqs],
        .passive = passive,
        .ssids = ssids[0..s.n_ssids],
        .ie = s.ie[0..s.ie_len],
        .sa = d.report.mac_addr,
    };
    d.scanStart(&req, sink) catch |e| {
        log(.warn, "scan refused: {s}", .{@errorName(e)});
        sink.scanDone(true);
    };
}

fn isUp() bool {
    return up;
}

export fn rtw89Main(sp: [*]const usize) callconv(.c) noreturn {
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.serve(sp, "rtw89", probe, isUp, &unusable);
}
