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
//! for, the station's network followed as the kernel tells it, and
//! every two seconds what Linux's driver looks after while it runs. A
//! firmware that halts with an error it cannot recover from, alone or
//! with the driver, or whose watchdog runs out, ends the program with
//! the card powered off (Linux restarts the card there): the kernel
//! then takes the radio's station away, and starting the driver again
//! is the restart. SIGTERM or SIGINT ends it in order: the network
//! left, the station taken off the firmware, the card powered off.
//!
//! Every step of the bring-up is a line of the log, `stage <name>`, so
//! that the last one says where a card stopped. With the word `trace`
//! after the device's node every command to the firmware and every
//! message from it is a line too.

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
    trace_all = proc.hasArg("trace");
    d.tracer = &tracer;
    // SIGTERM and SIGINT only noted from here on: the bring-up looks
    // between its stages and powers the card off itself. Taken at once
    // they would end the process in the middle of the firmware's
    // download or a calibration, the card left powered with its DMA on.
    proc.catchTerm();
    d.stop_asked = &proc.stop_asked;
    const res = d.start(fw_buf[0..n]);
    const r = &d.report;
    log(.info, "chip cv {d} acv {d} cid 0x{x} aid 0x{x}; efuse cv {?d}, thermal {?d}, secure boot {}", .{
        r.chip.cv, r.chip.acv, r.chip.cid, r.chip.aid, r.ecv, r.thermal_k, r.secure.secure_boot,
    });
    res catch |e| {
        if (e == error.Stopped) {
            log(.info, "stopped after stage {s}: the card powered off; register writes refused by the efuse guard: {d}", .{ @tagName(d.stage), d.io.refused });
            proc.exit(0);
        }
        log(.err, "bring-up failed in stage {s}: {s}; register writes refused by the efuse guard: {d}", .{ @tagName(d.stage), @errorName(e), d.io.refused });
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
    if (@atomicLoad(bool, &proc.stop_asked, .acquire)) {
        d.powerOffEarly();
        log(.info, "stopped before the radio was attached: the card powered off", .{});
        proc.exit(0);
    }
    const flags: u8 = if (d.features != null) uapi.WIFI_F_SCAN else 0;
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
    d.enter(.running);
    up = true;
    log(.info, "radio attached, wiphy {d}; paths' commands answered {d} of {d}; register writes refused by the efuse guard: {d}", .{
        radio.wiphy, d.stats_assoc.trx_protect - d.stats_assoc.trx_protect_unanswered, d.stats_assoc.trx_protect, d.io.refused,
    });
    serveRadio(&d, &radio);
}

/// Whether commands and messages are logged, not only stages and the
/// firmware's errors.
var trace_all = false;

/// What the driver tells of itself, as lines of the log.
fn tracer(t: rtw.Trace) void {
    switch (t) {
        .stage => |s| log(.info, "stage {s}", .{@tagName(s)}),
        .h2c => |h| if (trace_all) log(.info, "h2c cat {d} class 0x{x} func 0x{x} len {d}", .{ h.cat, h.class, h.func, h.len }),
        .c2h => |c| if (trace_all) log(.info, "c2h cat {d} class 0x{x} func 0x{x} len {d}", .{ c.cat, c.class, c.func, c.len }),
        .ser => |s| if (s.outcome) |o| {
            log(if (o == .recovered) .warn else .err, "firmware error 0x{x}: recovery {s}", .{ s.err, @tagName(o) });
        } else log(.warn, "firmware error 0x{x}: recovering with the firmware", .{s.err}),
    }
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

/// How often the driver looks after the link while it runs
/// (`RTW89_TRACK_WORK_PERIOD`), and how long a received frame waits for
/// its PPDU's status when nothing more comes.
const TRACK_NS: u64 = 2 * std.time.ns_per_s;
const HOLD_US: u64 = 2 * std.time.us_per_ms;

/// The radio served: the kernel's requests (a frame to send, the channel,
/// a scan, its stop, the station's network), then the card's interrupt
/// taken (the RX queue and the release reports read), the counters put
/// where the kernel reads them, then a wait for either. A halt the card
/// must stop for ends the program.
fn serveRadio(d: *Drv, radio: *proc.Radio) noreturn {
    var sink: Sink = .{ .radio = radio };
    var bad: u32 = 0;
    var next_track = proc.api.clock_ns() + TRACK_NS;
    var logged: Logged = .{};
    var next_fast: ?u64 = null;
    while (true) {
        if (@atomicLoad(bool, &proc.stop_asked, .acquire)) {
            d.stop(&sink);
            radio.kick();
            log(.info, "stopped: the network left, the card powered off; register writes refused by the efuse guard: {d}", .{d.io.refused});
            proc.exit(0);
        }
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
                    if (e == error.BadLink) {
                        bad += 1;
                        log(.warn, "network change not taken: {s}", .{@errorName(e)});
                    } else {
                        // The firmware did not follow: the kernel is
                        // told, its station leaves the network, and
                        // the change that follows does the step again.
                        log(.warn, "network change failed: {s}; the kernel is told", .{@errorName(e)});
                        if (!radio.linkFailed()) sink.lost += 1;
                    }
                },
                else => bad += 1,
            }
            radio.done();
        }
        // Taken whether the wait ended for it or for the kernel: a status
        // left set raises no new MSI until it is cleared.
        _ = d.serviceInterrupt(&sink);
        if (d.halt) |h| {
            putCounters(d, radio, sink.lost, bad);
            log(.err, "firmware halted: error 0x{x} ({s}); the card is powered off", .{ h.err, @tagName(h.level) });
            d.stopAfterHalt();
            proc.exit(1);
        }
        // How the frames sent went, a count at a time the entry holds.
        if (d.txStatus()) |s| {
            var acked = s.acked;
            var failed = s.failed;
            while (acked != 0 or failed != 0) {
                const a = @min(acked, uapi.WIFI_STATUS_MAX);
                const f = @min(failed, uapi.WIFI_STATUS_MAX);
                if (!radio.txStatus(a, f)) sink.lost += 1;
                acked -= a;
                failed -= f;
            }
        }
        const now = proc.api.clock_ns();
        if (now >= next_track) {
            d.track(&sink);
            next_track = now + TRACK_NS;
            next_fast = null;
        }
        // The frequency offset's own step while much is sent.
        if (d.fastTrackMs()) |ms| {
            if (next_fast == null) next_fast = now + @as(u64, ms) * std.time.ns_per_ms;
            if (now >= next_fast.?) {
                d.trackFast();
                next_fast = if (d.fastTrackMs()) |m| now + @as(u64, m) * std.time.ns_per_ms else null;
            }
        } else next_fast = null;
        logChanges(d, &logged);
        putCounters(d, radio, sink.lost, bad);
        // A frame kept for its PPDU's status goes on 2 ms after it was
        // kept, whatever else came meanwhile (each round looks; the
        // wait ends when the first is due).
        const held_due = d.flushHeld(HOLD_US, &sink);
        var until = @min(next_track, next_fast orelse next_track);
        if (held_due) |us| until = @min(until, us * std.time.ns_per_us);
        _ = radio.wait(until -| proc.api.clock_ns() + 1);
    }
}

/// What was last told in the log of the link's steps.
const Logged = struct {
    assocs: u32 = 0,
    disassocs: u32 = 0,
    scans: u32 = 0,
    first_frame: bool = false,
    first_done: bool = false,
};

/// A line of the log for each step of a link seen for the first time or
/// again: a scan's start, an association with what the firmware was told
/// of it, its end, the first frame heard and the first frame the card
/// said it sent.
fn logChanges(d: *Drv, l: *Logged) void {
    if (d.stats.scans != l.scans) {
        l.scans = d.stats.scans;
        log(.info, "link: scan {d} started, {d} channels entered so far", .{ l.scans, d.stats.scan_channels });
    }
    if (!l.first_frame and d.stats.frames != 0) {
        l.first_frame = true;
        log(.info, "link: first frame heard on {d} MHz", .{d.freq});
    }
    if (!l.first_done and d.txq.stats.done != 0) {
        l.first_done = true;
        log(.info, "link: first frame sent and acknowledged ({d} sent, {d} given up)", .{ d.txq.stats.sent, d.txq.stats.retry_limit + d.txq.stats.life_time + d.txq.stats.dropped });
    }
    if (d.stats_join.assocs != l.assocs) {
        l.assocs = d.stats_join.assocs;
        log(.info, "link: associated, aid {d} on {d} MHz, rates 0x{x}, beacon interval {d}, DTIM {d}; signal {d} dBm", .{
            d.link.aid, d.home_freq, d.bss.rates, d.bss.beacon_int, d.bss.dtim_period, @as(i32, d.rssiRaw() >> 1) - 110,
        });
    }
    if (d.stats_join.disassocs != l.disassocs) {
        l.disassocs = d.stats_join.disassocs;
        log(.info, "link: association ended ({d} so far)", .{l.disassocs});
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
pub const C_FW_L1 = 11;
pub const C_TRACKS = 12;
pub const C_RA = 13;

fn putCounters(d: *Drv, radio: *proc.Radio, lost: u32, bad: u32) void {
    const c = &radio.header().counters;
    const t = &d.txq.stats;
    const vals = [_]u64{
        t.sent,         t.full + t.bad,                           t.done,         t.retry_limit,    t.life_time + t.dropped,
        d.stats.frames, d.stats.rx_errors + d.stats.rx_decrypted, lost,           bad + t.bad_rpp,  d.stats_join.assocs,
        d.stats.fw_l0,  d.stats.fw_l1_recovered,                  d.stats.tracks, d.stats_assoc.ra,
    };
    for (vals, 0..) |v, i| @atomicStore(u64, &c[i], v, .monotonic);
}

/// The station's network as the kernel's `WIFI_TX_LINK` says it, copied
/// out of the slot and checked, then followed.
fn setLink(d: *Drv, data: []const u8, sink: *Sink) !void {
    var l: uapi.WifiLink = undefined;
    if (data.len != @sizeOf(uapi.WifiLink)) return error.BadLink;
    @memcpy(std.mem.asBytes(&l), data);
    if (!l.valid()) return error.BadLink;
    try d.setLink(.{
        .bssid = l.bssid,
        .aid = l.aid,
        .assoc = l.assoc == 1,
        .freq = l.freq,
        .rates = l.rates,
        .short_slot = l.flags & uapi.WIFI_LINK_SHORT_SLOT != 0,
        .beacon_int = l.beacon_int,
        .dtim_period = l.dtim_period,
    }, sink);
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
