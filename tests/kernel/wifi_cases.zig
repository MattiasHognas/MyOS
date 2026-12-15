//! Kernel test cases of Wi-Fi's `nl80211` (`src/kernel/wireless.zig`):
//! a radio of the test's own, with 2.4 and 5 GHz, the ciphers a station
//! uses and SAE, whose scan finds two networks the test puts on the air;
//! `/test/nl80211` drives it from ring 3.

const std = @import("std");
const kernel_root = @import("root");
const wireless = kernel_root.kernel.wireless;
const thread = kernel_root.kernel.thread;
const timer = kernel_root.kernel.timer;
const radio = wireless.radio;

const PERM: radio.Addr = .{ 0x02, 0x4d, 0x79, 0x4f, 0x53, 0x00 };
const ciphers = [_]u32{ radio.CIPHER_CCMP, radio.CIPHER_GCMP, radio.CIPHER_GCMP_256, radio.CIPHER_CCMP_256, radio.CIPHER_BIP_CMAC_128, radio.CIPHER_BIP_GMAC_128, radio.CIPHER_BIP_GMAC_256, radio.CIPHER_BIP_CMAC_256 };

const desc: radio.Description = blk: {
    var d: radio.Description = .{
        .perm_addr = PERM,
        .ciphers = &ciphers,
        .interface_modes = 1 << 2 | 1 << 6, // a station, a monitor
        .features = 1 << 5, // SAE
        .max_scan_ie_len = 256,
        .available_antennas_tx = 1,
        .available_antennas_rx = 1,
    };
    d.bands[radio.BAND_2GHZ] = .{ .channels = &radio.channels_2ghz, .rates = &radio.rates_2ghz };
    d.bands[radio.BAND_5GHZ] = .{ .channels = &radio.channels_5ghz, .rates = &radio.rates_5ghz };
    break :blk d;
};

/// What the air holds: two networks, each an SSID element, on 2.4 and 5
/// GHz.
const home_ies = [_]u8{ 0, 9 } ++ "myos-home".*;
const office_ies = [_]u8{ 0, 11 } ++ "myos-office".*;
const heard = [_]radio.BssReport{
    .{ .bssid = .{ 0x02, 0, 0, 0, 0, 0x01 }, .freq = 2437, .tsf = 1000, .capability = 0x0411, .signal_mbm = -4500, .ies = &home_ies },
    .{ .bssid = .{ 0x02, 0, 0, 0, 0, 0x02 }, .freq = 5180, .tsf = 2000, .capability = 0x0011, .signal_mbm = -6000, .ies = &office_ies, .probe_response = true },
};

var wiphy: u32 = 0;
var scans = std.atomic.Value(u32).init(0);
var finished = std.atomic.Value(u32).init(0);
var asked: [64]u32 = undefined;
var n_asked: usize = 0;

fn scan(ctx: *anyopaque, req: *const radio.ScanRequest) radio.Error!void {
    _ = ctx;
    n_asked = @min(req.freqs.len, asked.len);
    @memcpy(asked[0..n_asked], req.freqs[0..n_asked]);
    // The answer comes later, from a thread of its own (as a radio's
    // interrupt would bring it), never from within this call.
    _ = thread.spawn(airTime, null) catch return error.NoMemory;
    _ = scans.fetchAdd(1, .acq_rel);
}

/// A scan's while on the air: what it heard on the channels asked for,
/// then its end.
fn airTime() void {
    defer _ = finished.fetchAdd(1, .acq_rel);
    timer.sleepMs(2);
    for (heard) |b| {
        if (std.mem.indexOfScalar(u32, asked[0..n_asked], b.freq) == null) continue;
        _ = wireless.scanResult(wiphy, b);
    }
    wireless.scanDone(wiphy, false);
}

var ctx_byte: u8 = 0;
const ops: radio.Ops = .{ .scan = scan };

/// The radio comes, its station interface up: its wiphy's number.
pub fn plugIn() ?u32 {
    const idx = wireless.addRadio(.{ .ctx = &ctx_byte, .ops = &ops, .desc = &desc }, "wlan0") orelse return null;
    wiphy = idx;
    _ = wireless.setUp(wireless.firstInterface(idx), true);
    return idx;
}

/// The radio goes, once its scans are over; whether they were (in a
/// second).
pub fn unplug(idx: u32) bool {
    var waited: usize = 0;
    while (finished.load(.acquire) != scans.load(.acquire)) : (waited += 1) {
        if (waited == 1000) return false;
        timer.sleepMs(1);
    }
    wireless.removeRadio(idx);
    return true;
}

pub fn scansMade() u32 {
    return scans.load(.acquire);
}
