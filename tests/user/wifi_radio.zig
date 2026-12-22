//! `/test/wifi_radio <node> [bad|wpa3]`: a Wi-Fi radio's driver that runs as a
//! process, without a radio: the kernel's side of a radio whose driver is
//! a process (`kernel/pcradio.zig`) tested with QEMU's `edu` device behind
//! an IOMMU (the `userdriver` scenarios), which the test kernel made a
//! radio. The air is a socket pair to an access point in a child process
//! (`wifi_ap.zig`, the one `/test/wifi_join` joins), on 2412 MHz.
//!
//! It attaches as a radio that scans by itself, as a card's firmware
//! does, once the AP is set up. Then, until it is killed: a frame the
//! station sends goes to the AP when the radio is on the AP's channel;
//! each frame handed over is told as acknowledged, each lost as given
//! up, as a card's reports tell it;
//! what the AP sends is heard when the radio is there; a scan visits each
//! channel asked for, listening there a little longer than a beacon's
//! interval, and ends with its end told; a scan stopped ends at once,
//! told as stopped; the station's network, as the kernel tells it, is
//! checked and counted. An entry from the kernel that cannot be (a scan
//! or a network that is not one, a kind there is not) is counted. SIGUSR1
//! takes the air away, and gives it back the next time: nothing reaches
//! the AP and nothing of it is heard, as when the access point is out of
//! reach.
//!
//! Its counters, in the header the kernel reads (`counters`): frames
//! sent to the AP, frames sent on another channel (lost), frames heard,
//! scans, scans stopped, channels gone to, entries that cannot be, the
//! station's network told (a BSSID set or cleared, an association),
//! associations told, the rates and flags of the association last told,
//! how many times the kernel told an association's beacon interval and
//! DTIM period as the AP's beacons have them, how often the air was
//! taken away, the frames that end a network (deauthentications and
//! disassociations) handed over while the network was still the one
//! told and those that came after it was taken away (too late for a
//! card, which has forgotten the access point by then), and how often
//! it said the network failed.
//!
//! Before it attaches it asks once as a driver of another version of
//! the entries: refused, and told the kernel's. SIGUSR2 makes it say
//! that its card did not take the network it was told.
//!
//! With `bad`, it puts in entries that cannot be instead (`badEntries`).
//! With `wpa3`, its AP is WPA3's (SAE with an anti-clogging token,
//! management frame protection required) instead of WPA2's.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib;
}
const abi = lib.abi;
const Sys = lib.Sys;
const proc = @import("driver_proc");
const driver = proc.driver;
const uapi = proc.uapi;
const ap = @import("wifi_ap.zig");

/// The radio's address (the virtual pair's station is 02:00:00:00:00:00).
pub const ADDR = [6]u8{ 0x02, 0x00, 0x00, 0x00, 0x02, 0x00 };
const AP_FREQ = 2412;
const SIGNAL = -40;
/// How long a scan listens on each channel: past a beacon interval
/// (102.4 ms).
const DWELL_NS = 130 * std.time.ns_per_ms;

pub const C_SENT = 0;
pub const C_LOST = 1;
pub const C_HEARD = 2;
pub const C_SCANS = 3;
pub const C_ABORTED = 4;
pub const C_CHANNELS = 5;
pub const C_BAD = 6;
pub const C_LINKS = 7;
pub const C_ASSOCS = 8;
pub const C_RATES = 9;
pub const C_FLAGS = 10;
pub const C_BEACON_INFO = 11;
pub const C_SILENCES = 12;
pub const C_LEAVE_TOLD = 13;
pub const C_LEAVE_LATE = 14;
pub const C_LINK_FAILS = 15;

/// The air taken away (SIGUSR1 turns it).
var silent: bool = false;
var turn: bool = false;

fn onUsr1(_: i32) callconv(.c) void {
    @atomicStore(bool, &turn, true, .release);
}

fn restorer() callconv(.naked) void {
    asm volatile ("mov $15, %eax\nsyscall");
}

fn turned() void {
    if (@atomicRmw(bool, &link_fails, .Xchg, false, .acq_rel)) {
        counter(C_LINK_FAILS).* += 1;
        if (!radio.linkFailed()) fail(44);
    }
    if (!@atomicRmw(bool, &turn, .Xchg, false, .acq_rel)) return;
    silent = !silent;
    if (silent) counter(C_SILENCES).* += 1;
}

/// The network said failed (SIGUSR2).
var link_fails: bool = false;

fn onUsr2(_: i32) callconv(.c) void {
    @atomicStore(bool, &link_fails, true, .release);
}

/// A driver of another version of the entries: refused before anything
/// is made, the kernel's version written back.
fn otherVersion() void {
    var req: uapi.WifiAttach = .{ .mac = ADDR, .flags = uapi.WIFI_F_SCAN, .bands = uapi.WIFI_BAND_2GHZ };
    req.version = 0;
    const r = lib.syscall(Sys.ioctl, proc.descriptor(), uapi.WIFI_ATTACH, @intFromPtr(&req));
    if (r != @as(u64, @bitCast(@as(i64, -93)))) fail(13); // EPROTONOSUPPORT
    if (req.version != uapi.WIFI_VERSION) fail(14);
    req.version = uapi.WIFI_VERSION + 1;
    if (lib.syscall(Sys.ioctl, proc.descriptor(), uapi.WIFI_ATTACH, @intFromPtr(&req)) != @as(u64, @bitCast(@as(i64, -93)))) fail(15);
    if (req.version != uapi.WIFI_VERSION) fail(16);
}

fn fail(code: u8) noreturn {
    lib.print("wifi_radio: check {d} failed\n", .{code});
    lib.exit(code);
}

fn onIrq() callconv(.c) void {}

fn nowNs() u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

var radio: proc.Radio = undefined;
var air: u64 = 0;
/// The channel the radio is on, and the scan under way: its channels,
/// the one it is on and until when.
var channel: u32 = AP_FREQ;
var assoc: bool = false;
/// A network told (its BSSID), not taken away since.
var network: bool = false;
var scan: ?uapi.WifiScan = null;
var scan_at: usize = 0;
var dwell_until: u64 = 0;

fn counter(i: usize) *u64 {
    return &radio.header().counters[i];
}

/// The channel the radio listens on now.
fn listening() u32 {
    if (scan) |*s| return s.freqs[scan_at];
    return channel;
}

fn scanEnd(aborted: bool) void {
    scan = null;
    if (aborted) counter(C_ABORTED).* += 1;
    if (!radio.scanDone(aborted)) fail(40);
}

/// What the kernel asked, each done.
fn requests() void {
    while (radio.next()) |rq| {
        switch (rq.kind) {
            uapi.WIFI_TX_FRAME => {
                // A frame that ends the network: before the network is
                // taken away, or too late.
                if (rq.data.len >= 24 and (rq.data[0] == 0xC0 or rq.data[0] == 0xA0)) {
                    counter(if (network) C_LEAVE_TOLD else C_LEAVE_LATE).* += 1;
                }
                if (listening() == AP_FREQ and !silent) {
                    _ = lib.syscall6(Sys.sendto, air, @intFromPtr(rq.data.ptr), rq.data.len, abi.MSG.DONTWAIT, 0, 0);
                    counter(C_SENT).* += 1;
                    if (!radio.txStatus(1, 0)) fail(42);
                } else {
                    counter(C_LOST).* += 1;
                    if (!radio.txStatus(0, 1)) fail(43);
                }
            },
            uapi.WIFI_TX_CHANNEL => {
                channel = rq.freq;
                counter(C_CHANNELS).* += 1;
            },
            uapi.WIFI_TX_SCAN => {
                // Copied out of the kernel's slot, then checked.
                var s: uapi.WifiScan = undefined;
                if (rq.data.len != @sizeOf(uapi.WifiScan)) {
                    counter(C_BAD).* += 1;
                } else {
                    @memcpy(std.mem.asBytes(&s), rq.data);
                    if (!s.valid() or scan != null) {
                        counter(C_BAD).* += 1;
                        if (scan == null and !radio.scanDone(true)) fail(41);
                    } else {
                        scan = s;
                        scan_at = 0;
                        dwell_until = nowNs() + DWELL_NS;
                        counter(C_SCANS).* += 1;
                    }
                }
            },
            uapi.WIFI_TX_SCAN_ABORT => if (scan != null) scanEnd(true),
            uapi.WIFI_TX_LINK => {
                // Copied out of the kernel's slot, then checked.
                var l: uapi.WifiLink = undefined;
                if (rq.data.len != @sizeOf(uapi.WifiLink)) {
                    counter(C_BAD).* += 1;
                } else {
                    @memcpy(std.mem.asBytes(&l), rq.data);
                    if (!l.valid() or (l.assoc == 1 and l.freq != AP_FREQ)) {
                        counter(C_BAD).* += 1;
                    } else {
                        counter(C_LINKS).* += 1;
                        if (l.assoc == 1) {
                            // (Told again for what a beacon gave: one
                            // association.)
                            if (!assoc) counter(C_ASSOCS).* += 1;
                            lib.print("wifi_radio: associated: aid {d} rates 0x{x} flags {d} beacon interval {d} DTIM {d}\n", .{ l.aid, l.rates, l.flags, l.beacon_int, l.dtim_period });
                            counter(C_RATES).* = l.rates;
                            counter(C_FLAGS).* = l.flags;
                            if (l.beacon_int == ap.BEACON_INTERVAL and l.dtim_period == ap.DTIM_PERIOD) counter(C_BEACON_INFO).* += 1;
                        }
                        assoc = l.assoc == 1;
                        network = !std.mem.eql(u8, &l.bssid, &@as([6]u8, @splat(0)));
                    }
                }
            },
            else => counter(C_BAD).* += 1,
        }
        radio.done();
    }
}

/// The scan's next channel when its time on this one is up.
fn scanStep() void {
    const s = &(scan orelse return);
    if (nowNs() < dwell_until) return;
    scan_at += 1;
    if (scan_at == s.n_freqs) return scanEnd(false);
    dwell_until = nowNs() + DWELL_NS;
}

/// What the AP sent, heard if the radio is on its channel.
fn fromAir() void {
    var buf: [2400]u8 = undefined;
    while (true) {
        const got = lib.syscall6(Sys.recvfrom, air, @intFromPtr(&buf), buf.len, abi.MSG.DONTWAIT, 0, 0);
        if (lib.isError(got)) return;
        if (listening() != AP_FREQ or silent) continue;
        if (radio.heard(buf[0..got], AP_FREQ, SIGNAL)) counter(C_HEARD).* += 1;
    }
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len < 2) lib.exit(100);
    const api = &proc.api;
    proc.name = "wifi_radio";
    const d = proc.openWaiting(args[1], 300) orelse fail(2);
    if (!api.msix_setup(d, 0, &onIrq)) fail(3);
    const wpa3 = args.len > 2 and std.mem.eql(u8, std.mem.span(args[2]), "wpa3");
    const act = abi.SigAction{ .handler = @intFromPtr(&onUsr1), .flags = 0x0400_0000, .restorer = @intFromPtr(&restorer) };
    if (lib.syscall6(Sys.rt_sigaction, 10, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) != 0) fail(12);
    const act2 = abi.SigAction{ .handler = @intFromPtr(&onUsr2), .flags = 0x0400_0000, .restorer = @intFromPtr(&restorer) };
    if (lib.syscall6(Sys.rt_sigaction, 12, @intFromPtr(&act2), 0, abi.SIGSET_SIZE, 0, 0) != 0) fail(12);

    // The AP, in a child of its own, on the other end of the air.
    var pair: [2]i32 = undefined;
    if (lib.syscall6(Sys.socketpair, abi.AF.UNIX, abi.SOCK.SEQPACKET | abi.SOCK.CLOEXEC, 0, @intFromPtr(&pair), 0, 0) != 0) fail(4);
    var ready: [2]i32 = undefined;
    var stop: [2]i32 = undefined;
    if (lib.syscall(Sys.pipe2, @intFromPtr(&ready), abi.O.CLOEXEC, 0) != 0) fail(5);
    if (lib.syscall(Sys.pipe2, @intFromPtr(&stop), abi.O.CLOEXEC, 0) != 0) fail(6);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (lib.isError(child)) fail(7);
    if (child == 0) {
        _ = lib.syscall(Sys.prctl, 1, 9, 0); // PR_SET_PDEATHSIG, SIGKILL
        if (wpa3) {
            _ = ap.run(@intCast(pair[1]), @intCast(stop[0]), @intCast(ready[1]), .wpa3, ap.SSID, ap.PASSPHRASE, AP_FREQ, .{ .clogging = true }) orelse lib.exit(8);
        } else {
            _ = ap.run(@intCast(pair[1]), @intCast(stop[0]), @intCast(ready[1]), .wpa2, ap.SSID, ap.PASSPHRASE, AP_FREQ, .{}) orelse lib.exit(8);
        }
        lib.exit(0);
    }
    air = @intCast(pair[0]);
    _ = lib.syscall(Sys.close, @intCast(ready[1]), 0, 0);
    var r: [1]u8 = undefined;
    if (lib.syscall(Sys.read, @intCast(ready[0]), @intFromPtr(&r), 1) != 1) fail(9);

    otherVersion();
    radio = proc.Radio.attach(ADDR, uapi.WIFI_F_SCAN, uapi.WIFI_BAND_2GHZ | uapi.WIFI_BAND_5GHZ) orelse fail(10);
    lib.print("wifi_radio: attached, wiphy {d}\n", .{radio.wiphy});
    if (args.len > 2 and std.mem.eql(u8, std.mem.span(args[2]), "bad")) badEntries();

    const dev = proc.descriptor();
    while (true) {
        turned();
        requests();
        scanStep();
        fromAir();
        radio.kick();
        if (radio.next() != null) continue;
        // Until the kernel puts something in, the AP sends, or the scan
        // moves on.
        const wait_ns: u64 = if (scan != null) dwell_until -| nowNs() + 1 else 1_000 * std.time.ns_per_ms;
        var p = [2]abi.PollFd{
            .{ .fd = @intCast(dev), .events = abi.POLL.IN, .revents = 0 },
            .{ .fd = @intCast(air), .events = abi.POLL.IN, .revents = 0 },
        };
        const ts: abi.TimeSpec = .{ .sec = @intCast(wait_ns / std.time.ns_per_s), .nsec = @intCast(wait_ns % std.time.ns_per_s) };
        const n = lib.syscall6(Sys.ppoll, @intFromPtr(&p), 2, @intFromPtr(&ts), 0, 8, 0);
        if (lib.isError(n)) continue;
        if (p[0].revents & abi.POLL.IN != 0) {
            // The kernel's word (and the interrupts, none here) taken.
            var counts: [uapi.IRQ_ENTRIES]u64 = undefined;
            _ = lib.syscall(Sys.read, dev, @intFromPtr(&counts), @sizeOf(@TypeOf(counts)));
        }
    }
}

/// `bad`: an entry of a kind there is not, taken in and counted by the
/// kernel (the kick ends well), then a counter that cannot be (the kick
/// is `EINVAL`), put right again. Ends with 0, or the failing check's
/// number.
fn badEntries() noreturn {
    const h = radio.header();
    const head = h.rx_head;
    h.rx[head % uapi.WIFI_SLOTS] = .{ .kind = 99, .len = 0 };
    @atomicStore(u32, &h.rx_head, head +% 1, .release);
    if (lib.syscall(Sys.ioctl, proc.descriptor(), uapi.WIFI_KICK, 0) != 0) fail(60);
    if (@atomicLoad(u32, &h.rx_tail, .acquire) != head +% 1) fail(61);
    @atomicStore(u32, &h.rx_head, head +% 1 +% uapi.WIFI_SLOTS + 1, .release);
    if (lib.syscall(Sys.ioctl, proc.descriptor(), uapi.WIFI_KICK, 0) != @as(u64, @bitCast(@as(i64, -22)))) fail(62);
    @atomicStore(u32, &h.rx_head, head +% 1, .release);
    if (lib.syscall(Sys.ioctl, proc.descriptor(), uapi.WIFI_KICK, 0) != 0) fail(63);
    // A frame too short to be one: counted too.
    if (!radio.heard(&.{ 0x80, 0 }, AP_FREQ, SIGNAL)) fail(64);
    radio.kick();
    lib.exit(0);
}
