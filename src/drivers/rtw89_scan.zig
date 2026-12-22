//! Scanning by the RTL8922AE's firmware: the H2C commands Linux's `rtw89`
//! sends for a hardware scan on a BE chip (`rtw89_hw_scan_start`,
//! `rtw89_hw_scan_offload` in `fw.c`): each probe request the firmware is
//! to send, given to it once as a packet (`H2C_FUNC_PACKET_OFLD`), the
//! channels with how long to stay and which probes to send on each
//! (`H2C_FUNC_ADD_SCANOFLD_CH`, `struct rtw89_h2c_chinfo_elem_be`), and
//! the scan's start and stop (`H2C_FUNC_SCANOFLD_BE`). Their layouts
//! changed with the firmware's versions; which one a firmware takes is
//! `features`.

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const fw = @import("rtw89_fw.zig");

pub const H2C_CL_MAC_FW_OFLD: u32 = 0x9;
pub const H2C_FUNC_PACKET_OFLD: u32 = 0x1;
pub const H2C_FUNC_ADD_SCANOFLD_CH: u32 = 0x16;
pub const H2C_FUNC_SCANOFLD_BE: u32 = 0x2c;

pub const PKT_OFLD_ADD: u8 = 0;
pub const PKT_OFLD_DEL: u8 = 1;
pub const PKT_NONE: u8 = 0xFF;
/// Probes on one channel (`RTW89_SCANOFLD_MAX_SSID`).
pub const MAX_PROBES = 8;
/// Channels in one list command (`RTW89_SCAN_LIST_LIMIT_BE`): the rest
/// follow when the firmware says the first ones are done.
pub const LIST_LIMIT = 2048 / ELEM_SIZE - 4;
const ELEM_SIZE = 32;

/// The firmware's bands (`enum rtw89_band`).
pub const BAND_2G: u8 = 0;
pub const BAND_5G: u8 = 1;

/// How long a channel is listened on, in ms (`RTW89_CHANNEL_TIME`, and
/// `RTW89_DFS_CHAN_TIME` where it may not send first), and how long a
/// passive one waits for a beacon before probing (`RTW89_DWELL_TIME`).
const CHANNEL_TIME = 45;
const DFS_CHAN_TIME = 105;
const DWELL_TIME = 20;
/// What the firmware reports per channel (`RTW89_SCANOFLD_DEBUG_MASK`).
const NOTIFY_ALL = 0x1F;
/// The MLO mode the driver starts in (`MLO_1_PLUS_1_1RF`, Linux's for a BE
/// chip): one band on each of the two PHYs, one RF path each.
pub const MLO_1_PLUS_1_1RF: u32 = 1 << 12 | 1 << 4 | 1;

/// What a firmware's scan commands look like (`RTW89_FW_FEATURE_*`).
pub const Features = struct {
    /// The channel's time in its own word, 16 bits (not `CH_INFO_BE_V0`).
    chinfo_v1: bool,
    /// The scan command's version (`SCAN_OFFLOAD_BE_V0`..`_V2`).
    scan_ver: u8,
};

pub fn atLeast(v: fw.Version, minor: u8, sub: u8, idx: u8) bool {
    if (v.major != 0) return v.major > 0;
    if (v.minor != minor) return v.minor > minor;
    if (v.sub != sub) return v.sub > sub;
    return v.idx >= idx;
}

/// The layouts a firmware of version `v` takes, as Linux's table for the
/// RTL8922A gives them; null for one this driver has no layout for (a
/// later one, with SSIDs in the scan command).
pub fn features(v: fw.Version) ?Features {
    if (v.major != 0 or !atLeast(v, 34, 35, 0)) return null;
    const ver: u8 = if (!atLeast(v, 35, 21, 0)) 0 else if (!atLeast(v, 35, 109, 1)) 1 else if (!atLeast(v, 35, 113, 2)) 2 else return null;
    return .{ .chinfo_v1 = atLeast(v, 35, 47, 0), .scan_ver = ver };
}

/// A probe request from `sa`, to everyone, for `ssid` (empty: any), with
/// the band's rates and the elements asked for (`ieee80211_probereq_get`
/// and the scan's elements). Into `out`; null if it does not fit.
pub fn probeRequest(out: []u8, sa: [6]u8, ssid: []const u8, band: u8, ie: []const u8) ?[]u8 {
    const rates: []const u8 = if (band == BAND_2G)
        &.{ 0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24 }
    else
        &.{ 0x8c, 0x12, 0x98, 0x24, 0xb0, 0x48, 0x60, 0x6c };
    const len = 24 + 2 + ssid.len + 2 + rates.len + ie.len;
    if (ssid.len > 32 or len > out.len) return null;
    @memset(out[0..24], 0);
    out[0] = 0x40;
    @memset(out[4..10], 0xFF);
    @memcpy(out[10..16], &sa);
    @memset(out[16..22], 0xFF);
    var at: usize = 24;
    out[at] = 0;
    out[at + 1] = @intCast(ssid.len);
    @memcpy(out[at + 2 ..][0..ssid.len], ssid);
    at += 2 + ssid.len;
    out[at] = 1;
    out[at + 1] = @intCast(rates.len);
    @memcpy(out[at + 2 ..][0..rates.len], rates);
    at += 2 + rates.len;
    @memcpy(out[at..][0..ie.len], ie);
    return out[0..len];
}

/// A packet offload's body (`H2C_FUNC_PACKET_OFLD`): its id, the
/// operation, the packet's length, the packet (none to delete).
pub fn pktOfld(out: []u8, id: u8, op: u8, pkt: []const u8) ?[]u8 {
    if (4 + pkt.len > out.len) return null;
    const w = @as(u32, id) | regs.field(regs.genmask(10, 8), op) | regs.field(regs.genmask(31, 16), @intCast(pkt.len));
    std.mem.writeInt(u32, out[0..4], w, .little);
    @memcpy(out[4..][0..pkt.len], pkt);
    return out[0 .. 4 + pkt.len];
}

/// A channel to scan.
pub const Channel = struct {
    ch: u8,
    band: u8,
    /// Not to send before hearing an access point there (Linux's DFS
    /// type, also for channels where sending first is not allowed).
    passive: bool,
};

/// The channel number and band of a frequency in MHz (2.4 and 5 GHz).
pub fn channelOf(freq: u32) ?Channel {
    if (freq == 2484) return .{ .ch = 14, .band = BAND_2G, .passive = false };
    if (freq >= 2412 and freq <= 2472 and (freq - 2407) % 5 == 0) return .{ .ch = @intCast((freq - 2407) / 5), .band = BAND_2G, .passive = false };
    if (freq >= 5180 and freq <= 5885 and (freq - 5000) % 5 == 0) return .{ .ch = @intCast((freq - 5000) / 5), .band = BAND_5G, .passive = false };
    return null;
}

/// The frequency of a channel in a band.
pub fn freqOf(ch: u8, band: u8) u32 {
    if (band == BAND_2G) return if (ch == 14) 2484 else 2407 + 5 * @as(u32, ch);
    return 5000 + 5 * @as(u32, ch);
}

/// The channel list's body (`rtw89_fw_h2c_scan_list_offload_be`): a
/// 4-byte head and each channel's 32 bytes. `probes[band]`: the ids of
/// the probes to send there; `n_ssids`: the SSIDs (not empty) asked for.
pub fn chanList(out: []u8, chans: []const Channel, probes: *const [2][]const u8, n_ssids: u8, f: Features) ?[]u8 {
    const len = 4 + chans.len * ELEM_SIZE;
    if (chans.len == 0 or chans.len > LIST_LIMIT or len > out.len) return null;
    @memset(out[0..len], 0);
    out[0] = @intCast(chans.len);
    out[1] = ELEM_SIZE / 4;
    for (chans, 0..) |c, i| {
        const e = out[4 + i * ELEM_SIZE ..][0..ELEM_SIZE];
        const period: u32 = if (c.passive) DFS_CHAN_TIME else CHANNEL_TIME;
        const dwell: u32 = if (c.passive) DWELL_TIME else 0;
        var w0 = regs.field(regs.genmask(15, 8), dwell) | regs.field(regs.genmask(23, 16), c.ch) | regs.field(regs.genmask(31, 24), c.ch);
        if (!f.chinfo_v1) w0 |= regs.field(regs.genmask(7, 0), period);
        // 20 MHz, the band, DFS where passive, data paused, every report;
        // the probes are the listed ones (the firmware sends no wildcard of
        // its own: `SCAN_OFFLOAD_BE_V0`..`V2`).
        var w1 = regs.field(regs.genmask(4, 3), c.band) | regs.bit(6) | regs.field(regs.genmask(13, 9), NOTIFY_ALL);
        if (c.passive) w1 |= regs.bit(5);
        var ids: [MAX_PROBES]u8 = @splat(PKT_NONE);
        const list = probes[c.band];
        for (list[0..@min(list.len, MAX_PROBES)], 0..) |id, k| ids[k] = id;
        std.mem.writeInt(u32, e[0..4], w0, .little);
        std.mem.writeInt(u32, e[4..8], w1, .little);
        @memcpy(e[12..20], &ids);
        const mask: u32 = if (n_ssids != 0 and list.len != 0) (@as(u32, 1) << @intCast(@min(n_ssids, 16))) - 1 else 0;
        std.mem.writeInt(u32, e[20..24], regs.field(regs.genmask(31, 16), mask), .little);
        if (f.chinfo_v1) std.mem.writeInt(u32, e[28..32], period, .little);
    }
    return out[0..len];
}

/// The channel a scan returns to between the others, for a station that
/// has a network (`struct rtw89_h2c_scanofld_be_opch`'s values): the
/// station's MAC ID, port and band, the channel (20 MHz) and its band,
/// and whether the two PHYs have a path each.
pub const OpChannel = struct {
    mac_id: u8,
    port: u8,
    band: u8,
    ch_band: u8,
    ch: u8,
    one_plus_one: bool,
};

/// The station a scan is for: its MAC ID, port and MAC band.
pub const Owner = struct { mac_id: u8 = 0, port: u8 = 0, band: u8 = 0 };

/// The scan command's longest body: its words and one operating channel.
pub const CMD_MAX = 40 + OPCH_SIZE;
const OPCH_SIZE = 20;
/// `RTW89_OFF_CHAN_TIME`: how long the firmware stays away from the
/// operating channel at a time, in ms.
const OFF_CHAN_TIME = 100;
/// `RTW89_SCAN_OPMODE_INTV`.
const OPMODE_INTV: u32 = 2;

/// The scan command's body (`rtw89_fw_h2c_scan_offload_be`): started (or
/// stopped), alone, on the station's band, the end told; the wildcard
/// probes per band; no channel of 6 GHz (none is described). For a
/// station that has a network (`op`), the channel the firmware returns
/// to every `OFF_CHAN_TIME`, where it stays a channel's time and tells
/// the access point by null frames; else none.
pub fn scanCmd(out: []u8, start: bool, wildcard: [2]u8, f: Features, mlo_mode: u32, who: Owner, op: ?OpChannel) ?[]u8 {
    const cfg_len: usize = switch (f.scan_ver) {
        0 => 36,
        else => 40,
    };
    const len = cfg_len + (if (op != null) @as(usize, OPCH_SIZE) else 0);
    if (len > out.len) return null;
    @memset(out[0..len], 0);
    const w0 = @as(u32, @intFromBool(start)) | regs.bit(6) | regs.bit(7) |
        regs.field(regs.genmask(23, 8), who.mac_id) | regs.field(regs.genmask(26, 24), who.port) | regs.field(regs.genmask(28, 27), who.band);
    var w2 = regs.field(regs.genmask(31, 24), 0xFF);
    if (op) |o| {
        std.mem.writeInt(u32, out[4..8], regs.field(regs.genmask(15, 8), 1), .little);
        w2 = 0;
        const e = out[cfg_len..][0..OPCH_SIZE];
        const e0 = @as(u32, o.mac_id) | regs.field(regs.genmask(17, 16), o.band) | regs.field(regs.genmask(20, 18), o.port) |
            regs.field(regs.genmask(22, 21), OPMODE_INTV) | regs.bit(23) | regs.field(regs.genmask(31, 24), OFF_CHAN_TIME / 10);
        var e1 = regs.field(regs.genmask(9, 8), o.ch_band) | regs.field(regs.genmask(14, 13), 0x3) |
            regs.field(regs.genmask(23, 16), o.ch) | regs.field(regs.genmask(31, 24), o.ch);
        if (!f.chinfo_v1) e1 |= CHANNEL_TIME;
        std.mem.writeInt(u32, e[0..4], e0, .little);
        std.mem.writeInt(u32, e[4..8], e1, .little);
        std.mem.writeInt(u32, e[8..12], regs.field(regs.genmask(18, 16), if (o.one_plus_one) 1 else 2), .little);
        std.mem.writeInt(u32, e[12..16], 0xFFFF_FFFF, .little);
        if (f.chinfo_v1) std.mem.writeInt(u32, e[16..20], CHANNEL_TIME, .little);
    }
    const w3 = regs.field(regs.genmask(31, 24), wildcard[BAND_2G]);
    const w4 = @as(u32, wildcard[BAND_5G]) | regs.field(regs.genmask(15, 8), PKT_NONE);
    std.mem.writeInt(u32, out[0..4], w0, .little);
    std.mem.writeInt(u32, out[8..12], w2, .little);
    std.mem.writeInt(u32, out[12..16], w3, .little);
    std.mem.writeInt(u32, out[16..20], w4, .little);
    std.mem.writeInt(u32, out[20..24], mlo_mode, .little);
    std.mem.writeInt(u32, out[24..28], 0xFFFF_FFFF, .little);
    std.mem.writeInt(u32, out[28..32], 0xFFFF_FFFF, .little);
    if (f.scan_ver >= 1) {
        // The sizes, in words: the command, an MACC role, an operating
        // channel.
        const w9 = @as(u32, @intCast(cfg_len / 4)) | 1 << 8 | 5 << 16;
        std.mem.writeInt(u32, out[36..40], w9, .little);
    }
    return out[0..len];
}
