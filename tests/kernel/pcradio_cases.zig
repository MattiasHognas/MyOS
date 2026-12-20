//! Kernel test cases of a Wi-Fi radio whose driver is a process
//! (`src/kernel/pcradio.zig`), on QEMU's `edu` device behind VT-d or
//! AMD-Vi (the `userdriver` scenarios): the kernel makes the device a
//! radio, and `/test/wifi_radio` drives it from ring 3, an access point
//! on the other end of its air. In order: the station and `wlan0` come
//! with the attach; `/test/wifi_join radio` scans (by the radio, as a
//! card's firmware does), joins with WPA2 and sends and takes data
//! through it, the radio told of the network it joins; the driver killed, the station and its wiphy gone with
//! it; a driver started again attaches again; entries that cannot be,
//! and a counter that cannot be, refused. Returns 0, or the number of the
//! first failing check; null where there is no edu device.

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

    // The driver: the station and wlan0 with the attach.
    var p = start(null) orelse return 10;
    if (!waitFor(20_000, up)) return 11;
    if (s.attaches != attaches + 1) return 12;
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
    if (c[C_LINKS] < 2 or c[C_ASSOCS] == 0) return 27;
    _ = c[C_LOST];

    // Killed: the station and its wiphy go with the claim.
    if (kill(p) != KILLED) return 30;
    if (!waitFor(10_000, gone)) return 31;
    if (wireless.firstInterface(wiphy) != 0 or wlan.counters() != null) return 32;

    // Started again: attached again, a wiphy of its own.
    p = start(null) orelse return 40;
    if (!waitFor(20_000, up)) return 41;
    if (s.attaches != attaches + 2 or radio.wiphy == wiphy) return 42;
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
