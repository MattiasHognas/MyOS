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
//! (`WIFI_ATTACH`), makes its station on the firmware, and serves it on
//! the card's interrupt (MSI, asked for before the bring-up as Linux
//! asks for it at probe): scans run by the firmware, frames heard handed
//! on, frames sent, the radio put on the channel the station layer asks
//! for, the station's network followed as the kernel tells it. A
//! firmware that halts with an error it cannot recover from alone, or
//! whose watchdog runs out, ends the program with the card powered off
//! (Linux restarts the card there): the kernel then takes the radio's
//! station away, and starting the driver again is the restart.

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
        .tx_bufs = region(rtw.tx.SIZE) orelse return log(.err, "no DMA memory", .{}),
    };
    // Without its interrupt the card is not driven (Linux's probe fails
    // the same way): there is nothing to poll in its place.
    if (!proc.irqEnable()) {
        log(.err, "cannot enable the card's interrupt", .{});
        unusable = true;
        return;
    }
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
    const rd = &d.radio;
    log(.info, "radio: country {c}{c}, table faults {d}, RF faults {d}; calibrations: notice {s}, DACK {s}, RX DCK {s}", .{
        rd.tx.regd.alpha2[0],                                               rd.tx.regd.alpha2[1],                                           rd.phy.table_faults,                                              rd.phy.rf_faults,
        @tagName(rd.rfk.results[@backingInt(rtw.radio.rfk.Kind.pre_ntfy)]), @tagName(rd.rfk.results[@backingInt(rtw.radio.rfk.Kind.dack)]), @tagName(rd.rfk.results[@backingInt(rtw.radio.rfk.Kind.rx_dck)]),
    });
    const flags: u16 = if (d.features != null) uapi.WIFI_F_SCAN else 0;
    if (d.features == null) log(.warn, "no scan layout for this firmware: scans in software", .{});
    var radio = proc.Radio.attach(r.mac_addr, flags, uapi.WIFI_BAND_2GHZ | uapi.WIFI_BAND_5GHZ) orelse {
        log(.err, "cannot attach the radio", .{});
        d.powerOff();
        return;
    };
    d.addStation(r.mac_addr) catch |e| {
        log(.err, "the firmware did not take the station: {s}", .{@errorName(e)});
        d.powerOff();
        return;
    };
    if (d.txq.mem == null) log(.warn, "no DMA memory the descriptors reach: frames are not sent", .{});
    d.enableInterrupts();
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

/// The radio served: the kernel's requests (a frame to send, the channel,
/// a scan, its stop, the station's network), then the card's interrupt
/// taken (the RX queue and the release reports read), the counters put
/// where the kernel reads them, then a wait for either. A halt the card
/// must stop for ends the program.
fn serveRadio(d: *Drv, radio: *proc.Radio) noreturn {
    var sink: Sink = .{ .radio = radio };
    var bad: u32 = 0;
    while (true) {
        while (radio.next()) |req| {
            switch (req.kind) {
                // (A frame not taken is lost, as on the air; counted.)
                uapi.WIFI_TX_FRAME => d.send(req.data) catch {},
                uapi.WIFI_TX_CHANNEL => {
                    // The radio put on it; while the firmware scans (or
                    // for a frequency of no channel) only noted.
                    if (!d.setChannelFreq(req.freq, &sink)) {
                        d.home_freq = req.freq;
                        if (!d.scanning) d.freq = req.freq;
                    }
                },
                uapi.WIFI_TX_SCAN => startScan(d, req.data, &sink),
                uapi.WIFI_TX_SCAN_ABORT => d.scanAbort(&sink),
                uapi.WIFI_TX_LINK => setLink(d, req.data, &sink) catch |e| {
                    bad += 1;
                    log(.warn, "network change not taken: {s}", .{@errorName(e)});
                },
                else => bad += 1,
            }
            radio.done();
        }
        // Taken whether the wait ended for it or for the kernel: a status
        // left set raises no new MSI until it is cleared.
        _ = d.serviceInterrupt(&sink);
        if (d.halt) |h| {
            log(.err, "firmware halted: error 0x{x} ({s}); the card is powered off", .{ h.err, @tagName(h.level) });
            d.stopAfterHalt();
            proc.exit(1);
        }
        putCounters(d, radio, sink.lost, bad);
        _ = radio.wait(0);
    }
}

/// The driver's counters in the shared memory's header (`counters`),
/// for the kernel's tests and its log.
pub const C_SENT = 0;
pub const C_TX_FULL = 1;
pub const C_TX_DONE = 2;
pub const C_TX_RETRY = 3;
pub const C_TX_DROPPED = 4;
pub const C_FRAMES = 5;
pub const C_RX_ERRORS = 6;
pub const C_LOST = 7;
pub const C_BAD = 8;
pub const C_ASSOCS = 9;
pub const C_FW_L0 = 10;

fn putCounters(d: *Drv, radio: *proc.Radio, lost: u32, bad: u32) void {
    const c = &radio.header().counters;
    const t = &d.txq.stats;
    const vals = [_]u64{ t.sent, t.full + t.bad, t.done, t.retry_limit, t.life_time + t.dropped, d.stats.frames, d.stats.rx_errors + d.stats.rx_decrypted, lost, bad + t.bad_rpp, d.stats_join.assocs, d.stats.fw_l0 };
    for (vals, 0..) |v, i| @atomicStore(u64, &c[i], v, .monotonic);
}

/// The station's network as the kernel's `WIFI_TX_LINK` says it, copied
/// out of the slot and checked, then followed.
fn setLink(d: *Drv, data: []const u8, sink: *Sink) !void {
    var l: uapi.WifiLink = undefined;
    if (data.len != @sizeOf(uapi.WifiLink)) return error.BadLink;
    @memcpy(std.mem.asBytes(&l), data);
    if (!l.valid()) return error.BadLink;
    try d.setLink(.{ .bssid = l.bssid, .aid = l.aid, .assoc = l.assoc == 1, .freq = l.freq }, sink);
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
