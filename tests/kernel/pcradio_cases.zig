//! Kernel test cases of a Wi-Fi radio whose driver is a process
//! (`src/kernel/pcradio.zig`), on QEMU's `edu` device behind VT-d or
//! AMD-Vi (the `userdriver` scenarios): the kernel makes the device a
//! radio, and `/test/wifi_radio` drives it from ring 3, an access point
//! on the other end of its air. In order: the station and `wlan0` come
//! with the attach; `/test/wifi_join radio` scans (by the radio, as a
//! card's firmware does), joins with WPA2 and sends and takes data
//! through it, the radio told of the network it joins (its rates, slot
//! time, and once a beacon gave them its beacon interval and DTIM
//! period) and telling how each frame went; the access point out of
//! reach (`/test/wifi_join lost`): the station probes it and leaves by
//! itself, and joins again once it is back; the driver saying its card
//! did not take the network (`/test/wifi_join failed`): the station
//! leaves; a frame that ends a network handed to the driver before the
//! network is taken away from it, never after; a driver of another
//! version of the entries refused; the driver killed, the
//! station and its wiphy gone with it; a driver started again, its
//! access point WPA3's, attaches again and is joined with SAE and
//! management frame protection (`/test/wifi_join radio3`); entries that
//! cannot be, and a counter that cannot be, refused. Returns 0, or the
//! number of the first failing check; null where there is no edu device.

const std = @import("std");
const kernel_root = @import("root");
const pcidev = kernel_root.kernel.pcidev;
const pcradio = kernel_root.kernel.pcradio;
const wlan = kernel_root.kernel.wlan;
const wireless = kernel_root.kernel.wireless;
const process = kernel_root.kernel.process;
const timer = kernel_root.kernel.timer;
const helpers = @import("helpers.zig");

const PROGRAM = "/test/wifi_radio";
const KILLED: u64 = 128 + 9;

/// The fake radio's counters (`wifi_radio.zig`).
const C_SENT = 0;
const C_LOST = 1;
const C_HEARD = 2;
const C_SCANS = 3;
const C_BAD = 6;
const C_LINKS = 7;
const C_ASSOCS = 8;
const C_RATES = 9;
const C_FLAGS = 10;
const C_BEACON_INFO = 11;
const C_SILENCES = 12;
const C_LEAVE_TOLD = 13;
const C_LEAVE_LATE = 14;
const C_LINK_FAILS = 15;
/// `uapi.WIFI_RATES_ALL` and `uapi.WIFI_LINK_SHORT_SLOT`.
const RATES_ALL = 0x0FFF;
const SHORT_SLOT = 1;

/// The check `/test/wifi_join radio` failed, when it did.
pub var join_failed: u64 = 0;

var slot: *pcidev.Slot = undefined;
var radio: *pcradio.Radio = undefined;
var path_buf: [32]u8 = undefined;
var path: []const u8 = undefined;

fn eduSlot() ?*pcidev.Slot {
    for (pcidev.all()) |*s| {
        if (s.dev.vendor == 0x1234 and s.dev.device == 0x11e8) return s;
    }
    return null;
}

fn start(mode: ?[]const u8) ?*process.Process {
    const args: []const []const u8 = if (mode) |m| &.{ PROGRAM, path, m } else &.{ PROGRAM, path };
    return process.spawnPath(PROGRAM, .{ .argv = args }) catch null;
}

fn kill(p: *process.Process) u64 {
    _ = process.signalPid(p.pid, 9);
    return helpers.waitUntilGone(p);
}

fn waitFor(ms: u64, comptime cond: fn () bool) bool {
    var waited: u64 = 0;
    while (!cond()) : (waited += 10) {
        if (waited >= ms) return false;
        timer.sleepMs(10);
    }
    return true;
}

/// The fake radio's counter `i` at `want` or above, waited for: the
/// driver takes the kernel's entries in its own time.
fn counted(i: usize, want: u64) bool {
    var waited: u64 = 0;
    while (true) : (waited += 10) {
        const c = counterOf(i) orelse return false;
        if (c >= want) return true;
        if (waited >= 10_000) return false;
        timer.sleepMs(10);
    }
}

fn up() bool {
    return pcradio.isUp(radio);
}

fn gone() bool {
    return !radio.plugged.load(.acquire) and @atomicLoad(?*pcidev.Claim, &slot.claim, .acquire) == null;
}

pub fn run() ?u32 {
    slot = eduSlot() orelse return null;
    path = std.fmt.bufPrint(&path_buf, "{s}", .{slot.path[0..slot.path_len]}) catch return 1;
    radio = pcradio.make(slot) orelse return 2;
    // No station of another radio in the way.
    if (wlan.counters() != null) return 3;
    return steps();
}

fn steps() u32 {
    const s = &radio.stats;
    const attaches = s.attaches;
    const bad_versions = s.bad_versions;

    // The driver: the station and wlan0 with the attach.
    const p = start(null) orelse return 10;
    if (!waitFor(20_000, up)) return 11;
    if (s.attaches != attaches + 1) return 12;
    // What it asked first, as a driver of other versions: refused.
    if (s.bad_versions != bad_versions + 2) return 14;
    const wiphy = radio.wiphy;
    if (wireless.firstInterface(wiphy) == 0) return 13;

    // A scan by the radio, a join, data through it.
    const scans_done = s.scans_done;
    const code = helpers.runProgramArgs("/test/wifi_join", &.{ "/test/wifi_join", "radio" }, &.{}) orelse return 20;
    if (code != 0) {
        join_failed = code;
        return 21;
    }
    const st = wlan.scanStats() orelse return 22;
    if (st.offloaded == 0 or st.probes != 0 or s.scans_done == scans_done) return 23;
    const c = pcradio.counters(radio) orelse return 24;
    if (c[C_SCANS] == 0 or c[C_SENT] == 0 or c[C_HEARD] == 0 or c[C_BAD] != 0) return 25;
    if (s.bad_entries != 0 or s.bad_counters != 0 or s.full != 0) return 26;
    // The BSSID told before the join's first frame, the association after.
    if (c[C_LINKS] < 2 or c[C_ASSOCS] != 1) return 27;
    _ = c[C_LOST];
    // The association with the rates both have (every one of 802.11b
    // and g), the short slot the AP's capabilities tell, and told again
    // with the beacon interval and DTIM period of its first beacon.
    if (c[C_RATES] != RATES_ALL or c[C_FLAGS] != SHORT_SLOT) return 28;
    if (c[C_BEACON_INFO] == 0) return 29;
    // The deauthentication of the leave: handed over while the radio
    // still had the network, not after it was taken away.
    if (!counted(C_LEAVE_TOLD, 1)) return 61;
    if (counterOf(C_LEAVE_LATE) != 0) return 61;
    // How each frame went, told by the radio and counted by the
    // station: all acknowledged. (No beacon is asked for: a join this
    // short may begin and end between two of the access point's.)
    if (s.statuses == 0) return 33;
    const joined = wlan.counters() orelse return 34;
    if (joined.tx_acked == 0 or joined.connections_lost != 0) return 35;

    const r = lostAndBack(p);
    if (r != 0) return r;
    const f = failed(p);
    if (f != 0) return f;

    // Killed: the station and its wiphy go with the claim.
    if (kill(p) != KILLED) return 30;
    if (!waitFor(10_000, gone)) return 31;
    if (wireless.firstInterface(wiphy) != 0 or wlan.counters() != null) return 32;

    return again(attaches, wiphy);
}

/// The access point out of reach: probed, then left; the frames sent
/// meanwhile told as given up. Then back in reach. (Functions of their
/// own for the size of the frames.)
noinline fn lostAndBack(p: *process.Process) u32 {
    var pid_buf: [20]u8 = undefined;
    const pid = std.fmt.bufPrint(&pid_buf, "{d}", .{p.pid}) catch return 36;
    const lost = helpers.runProgramArgs("/test/wifi_join", &.{ "/test/wifi_join", "lost", pid }, &.{}) orelse return 37;
    if (lost != 0) {
        join_failed = lost;
        return 38;
    }
    const after = wlan.counters() orelse return 39;
    // (Five probes to the silent access point; one more where a slow
    // run kept its beacons away for seven intervals, answered. The
    // count itself is the host tests'.)
    if (after.connections_lost != 1 or after.probes_sent < 5 or after.tx_failed < 5) return 45;
    if ((counterOf(C_SILENCES) orelse return 46) != 1 or counterOf(C_BAD) != 0) return 47;
    // Back in reach: joined again, data through it.
    const back = helpers.runProgramArgs("/test/wifi_join", &.{ "/test/wifi_join", "radio" }, &.{}) orelse return 48;
    if (back != 0) {
        join_failed = back;
        return 49;
    }
    if ((counterOf(C_ASSOCS) orelse return 55) != 3 or counterOf(C_BAD) != 0) return 56;
    return 0;
}

/// The driver says its card did not take the network: the station
/// leaves it (its deauthentication first, then the radio told there is
/// no network), and whoever joined is told.
noinline fn failed(p: *process.Process) u32 {
    const s = &radio.stats;
    const before = linkCounts() orelse return 62;
    const link_failures = s.link_failures;
    const told = counterOf(C_LEAVE_TOLD) orelse return 63;
    var pid_buf: [20]u8 = undefined;
    const pid = std.fmt.bufPrint(&pid_buf, "{d}", .{p.pid}) catch return 64;
    const code = helpers.runProgramArgs("/test/wifi_join", &.{ "/test/wifi_join", "failed", pid }, &.{}) orelse return 65;
    if (code != 0) {
        join_failed = code;
        return 66;
    }
    const after = linkCounts() orelse return 67;
    if (after[0] != before[0] + 1 or after[1] != before[1]) return 68;
    if (s.link_failures != link_failures + 1 or s.bad_entries != 0) return 69;
    // The deauthentication came to the driver with the network still
    // told (one that came after would be counted late instead).
    if (!counted(C_LEAVE_TOLD, told + 1)) return 72;
    if (counterOf(C_LINK_FAILS) != 1 or counterOf(C_BAD) != 0 or counterOf(C_ASSOCS) != 4) return 71;
    if (counterOf(C_LEAVE_TOLD) != told + 1 or counterOf(C_LEAVE_LATE) != 0) return 72;
    return 0;
}

/// The station's count of networks its radio did not take, and of
/// connections lost. (Functions of their own for the size of the
/// frames.)
noinline fn linkCounts() ?[2]u64 {
    const c = wlan.counters() orelse return null;
    return .{ c.link_failures, c.connections_lost };
}

noinline fn counterOf(i: usize) ?u64 {
    const c = pcradio.counters(radio) orelse return null;
    return c[i];
}

/// Started again, its access point WPA3's: attached again, a wiphy of
/// its own; joined with SAE and management frame protection, data
/// through it. Then the entries and the counter that cannot be.
noinline fn again(attaches: u64, wiphy: u32) u32 {
    const s = &radio.stats;
    var p = start("wpa3") orelse return 40;
    if (!waitFor(20_000, up)) return 41;
    if (s.attaches != attaches + 2 or radio.wiphy == wiphy) return 42;
    const sae = helpers.runProgramArgs("/test/wifi_join", &.{ "/test/wifi_join", "radio3" }, &.{}) orelse return 57;
    if (sae != 0) {
        join_failed = sae;
        return 58;
    }
    const c4 = pcradio.counters(radio) orelse return 59;
    if (c4[C_ASSOCS] != 1 or c4[C_BAD] != 0 or c4[C_RATES] != RATES_ALL) return 60;
    if (kill(p) != KILLED) return 43;
    if (!waitFor(10_000, gone)) return 44;

    // Entries and a counter that cannot be.
    const bad_entries = s.bad_entries;
    const bad_counters = s.bad_counters;
    p = start("bad") orelse return 50;
    if (helpers.waitUntilGone(p) != 0) return 51;
    if (s.bad_entries != bad_entries + 2 or s.bad_counters != bad_counters + 1) return 52;
    if (!waitFor(10_000, gone)) return 53;
    if (s.unplugged != s.attaches) return 54;
    return 0;
}
