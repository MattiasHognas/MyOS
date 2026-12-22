//! A Wi-Fi radio as `nl80211` (`nl80211.zig`) sees it: what it is (its
//! bands and channels, ciphers, features) and what it is asked to do.
//! The shape Linux's cfg80211 gives a driver (`struct wiphy`, `struct
//! cfg80211_ops`), cut to a station's needs: a radio describes itself
//! once, is asked to scan and to make or take away interfaces, and tells
//! of what it found (`nl80211.Cfg.scanResult`, `scanDone`).
//!
//! What fills it in is the 802.11 station layer below `nl80211`
//! (`wlan.zig` on `station.zig`: joining, the data path, keys in
//! software) over a radio that sends and takes frames as they are (the
//! virtual pair CI tests with, `hwsim.zig`). Its joining commands are
//! `Ops.mlme`; a radio without them has `nl80211` check those requests
//! as Linux does and answer `EOPNOTSUPP`.

const std = @import("std");

pub const Addr = [6]u8;

/// A channel (`struct ieee80211_channel`): its centre frequency in MHz,
/// the most power it sends in dBm, and what it cannot do; what the
/// regulatory domain forbids is added where it is read (`regdom.channel`).
pub const Channel = struct {
    freq: u32,
    max_power: u8 = 20,
    flags: u32 = 0,

    pub const DISABLED: u32 = 1 << 0;
    /// No initiating radiation (no active scan, no beaconing): passive only.
    pub const NO_IR: u32 = 1 << 1;
    pub const RADAR: u32 = 1 << 3;
};

/// A rate in units of 100 kbit/s and whether a short preamble is allowed
/// (`IEEE80211_RATE_SHORT_PREAMBLE`).
pub const Rate = struct { rate: u16, short_preamble: bool = false };

pub const Band = struct {
    channels: []const Channel,
    rates: []const Rate,
};

/// Linux's bands, as `enum nl80211_band` numbers them.
pub const BAND_2GHZ = 0;
pub const BAND_5GHZ = 1;
pub const NUM_BANDS = 6;

/// What a radio is (the parts of `struct wiphy` a station's programs
/// read through `nl80211`).
pub const Description = struct {
    perm_addr: Addr,
    /// Indexed by band.
    bands: [NUM_BANDS]?Band = @splat(null),
    /// The cipher suites it does (`WLAN_CIPHER_SUITE_*`, OUI and type).
    ciphers: []const u32,
    /// The interface types it can be (a bit per `NL80211_IFTYPE_*`).
    interface_modes: u16,
    /// `NL80211_FEATURE_*` and the extended features (a bit per
    /// `NL80211_EXT_FEATURE_*`).
    features: u32 = 0,
    ext_features: [9]u8 = @splat(0),
    max_scan_ssids: u8 = 4,
    max_scan_ie_len: u16 = 0,
    max_num_pmkids: u8 = 0,
    retry_short: u8 = 7,
    retry_long: u8 = 4,
    frag_threshold: u32 = 0xFFFF_FFFF,
    rts_threshold: u32 = 0xFFFF_FFFF,
    available_antennas_tx: u32 = 0,
    available_antennas_rx: u32 = 0,
    /// The management frames it can send and take, per interface type (a
    /// bit per subtype), as mac80211 gives them (`mgmt_stypes`).
    mgmt_tx: [13]u16 = @splat(0),
    mgmt_rx: [13]u16 = @splat(0),
    /// `WIPHY_FLAG_CONTROL_PORT_PROTOCOL`: another EAPOL ethertype may be
    /// asked for.
    control_port_protocol: bool = false,

    pub fn extFeature(d: *const Description, f: u32) bool {
        return d.ext_features[f / 8] & (@as(u8, 1) << @intCast(f % 8)) != 0;
    }

    /// The channel of `freq` MHz on any band, with its band.
    pub fn channel(d: *const Description, freq: u32) ?Channel {
        for (d.bands) |b| {
            const band = b orelse continue;
            for (band.channels) |c| if (c.freq == freq) return c;
        }
        return null;
    }
};

/// A scan as asked (`struct cfg80211_scan_request`): the channels, the
/// SSIDs to probe for (none: a passive scan), elements to add to the
/// probes, and the flags.
pub const ScanRequest = struct {
    freqs: []const u32,
    ssids: []const []const u8,
    ie: []const u8,
    flags: u32,
    /// The BSSID probed for (broadcast: any).
    bssid: Addr,
};

/// A BSS heard (a beacon's or a probe response's), as a radio reports it
/// (`cfg80211_inform_bss`): the elements are copied.
pub const BssReport = struct {
    bssid: Addr,
    freq: u32,
    tsf: u64 = 0,
    beacon_interval: u16 = 100,
    capability: u16 = 0,
    /// Its signal in mBm (100 times dBm).
    signal_mbm: i32 = -5000,
    ies: []const u8,
    /// Heard in a probe response (else a beacon).
    probe_response: bool = false,
};

/// What a radio or the station layer answers: each is an errno of
/// Linux's (`nl80211.errnoOf`).
pub const Error = error{
    Busy,
    NotSupported,
    NoMemory,
    /// `EINVAL`: the request does not fit the state or the radio.
    Invalid,
    /// `ENOTCONN`: no connection to act on.
    NotConnected,
    /// `EALREADY`: connected there already.
    Already,
    /// `ENOENT`: no such key or station.
    NotFound,
    /// `ENOLINK`: the interface is not on that channel or BSS.
    NoLink,
};

/// What the station layer is to do for `AUTHENTICATE`, `ASSOCIATE`,
/// `DEAUTHENTICATE`, `DISASSOCIATE`, the keys, the station's port and
/// the frames programs send (`FRAME`, `CONTROL_PORT_FRAME`), each
/// request checked as Linux checks it first. A command whose entry is
/// missing is not offered (`SUPPORTED_COMMANDS`) and answers
/// `EOPNOTSUPP`. What the requests lead to comes back later, from the
/// station layer's own thread (`nl80211.Cfg.mlmeFrame`, `connected`,
/// `disconnected`, `controlPortRx`), never from within these calls.
pub const Mlme = struct {
    auth: ?*const fn (ctx: *anyopaque, req: *const AuthRequest) Error!void = null,
    assoc: ?*const fn (ctx: *anyopaque, req: *const AssocRequest) Error!void = null,
    /// Leave BSS `bssid` (deauthenticate, or with `disassoc` only
    /// disassociate) with `reason`; `local` tells nobody on the air.
    deauth: ?*const fn (ctx: *anyopaque, ifindex: u32, bssid: Addr, reason: u16, local: bool, disassoc: bool) Error!void = null,
    add_key: ?*const fn (ctx: *anyopaque, req: *const KeyRequest) Error!void = null,
    del_key: ?*const fn (ctx: *anyopaque, ifindex: u32, idx: u8, mac: ?Addr) Error!void = null,
    /// The station `mac` (the AP) authorized or not: whether data other
    /// than the control port's passes.
    authorize: ?*const fn (ctx: *anyopaque, ifindex: u32, mac: Addr, authorized: bool) Error!void = null,
    /// What is known of the station `mac` (the AP), null if it is not one.
    station: ?*const fn (ctx: *anyopaque, ifindex: u32, mac: Addr) ?StationInfo = null,
    /// Send a management frame as it is, on channel `freq` (0: the one it
    /// is on).
    mgmt_tx: ?*const fn (ctx: *anyopaque, ifindex: u32, freq: u32, frame: []const u8) Error!void = null,
    /// Send a frame of the control port (`EAPOL`) to `dest`.
    control_port_tx: ?*const fn (ctx: *anyopaque, req: *const ControlPortTx) Error!void = null,
};

/// `AUTHENTICATE` (`struct cfg80211_auth_request`).
pub const AuthRequest = struct {
    ifindex: u32,
    bssid: Addr,
    freq: u32,
    ssid: []const u8,
    /// `NL80211_AUTHTYPE_*`.
    auth_type: u32,
    /// Elements to add.
    ie: []const u8,
    /// For SAE: the transaction number, the status and the fields after
    /// them, as the frame carries them (`NL80211_ATTR_SAE_DATA`).
    auth_data: []const u8 = &.{},
};

/// `ASSOCIATE` (`struct cfg80211_assoc_request`).
pub const AssocRequest = struct {
    ifindex: u32,
    bssid: Addr,
    freq: u32,
    ssid: []const u8,
    /// Elements to add (the RSN element the supplicant chose, ...).
    ie: []const u8,
    /// Protected management frames are to be used.
    use_mfp: bool = false,
    /// The port is closed to all but the control port's frames until
    /// the station is authorized (`NL80211_ATTR_CONTROL_PORT`).
    control_port: bool = false,
    control_port_ethertype: u16 = 0x888E,
    /// The control port's frames go to `owner_port` through `nl80211`
    /// rather than to the network device.
    control_port_over_nl80211: bool = false,
    owner_port: u32 = 0,
    /// The pairwise and group ciphers chosen (0: none).
    pairwise: u32 = 0,
    group: u32 = 0,
    /// The BSS asks for encryption (its capability's privacy bit).
    privacy: bool = false,
    /// What the scan heard of the BSS: its elements and its beacon
    /// interval in TUs (valid for the call).
    bss_ies: []const u8 = &.{},
    beacon_interval: u16 = 0,
};

/// `NEW_KEY` (`struct key_params` with its index and address).
pub const KeyRequest = struct {
    ifindex: u32,
    idx: u8,
    cipher: u32,
    data: []const u8,
    /// The receive sequence counter to start from (least significant
    /// octet first; empty: 0).
    seq: []const u8 = &.{},
    /// The peer of a pairwise key; null for a group key.
    mac: ?Addr = null,
    pairwise: bool,
};

/// `CONTROL_PORT_FRAME`'s frame.
pub const ControlPortTx = struct {
    ifindex: u32,
    dest: Addr,
    ethertype: u16,
    /// Sent without encryption even with a key in place.
    unencrypted: bool,
    payload: []const u8,
};

/// What `GET_STATION` tells of a station (`struct station_info`).
pub const StationInfo = struct {
    inactive_ms: u32 = 0,
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
    rx_packets: u32 = 0,
    tx_packets: u32 = 0,
    signal_dbm: i8 = 0,
    /// The running mean of the signal, and the frames sent that were
    /// given up (a radio that cannot tell: 0).
    signal_avg_dbm: i8 = 0,
    tx_failed: u32 = 0,
    /// In 100 kbit/s.
    tx_rate: u16 = 0,
    connected_s: u32 = 0,
    authorized: bool = false,
    authenticated: bool = false,
    associated: bool = false,
    mfp: bool = false,
};

/// What a radio is asked to do (`struct cfg80211_ops`, a station's part).
pub const Ops = struct {
    /// Start a scan; what is heard comes back through `Cfg.scanResult`,
    /// its end through `Cfg.scanDone`, later and never from within this
    /// call (which runs with `nl80211`'s state held).
    scan: *const fn (ctx: *anyopaque, req: *const ScanRequest) Error!void,
    /// Stop a scan early (`Cfg.scanDone` with `aborted` follows).
    abort_scan: ?*const fn (ctx: *anyopaque) void = null,
    /// The joining commands, for the station layer to fill in.
    mlme: ?*const Mlme = null,
};

/// A radio: what it is, and what does its work.
pub const Radio = struct {
    ctx: *anyopaque,
    ops: *const Ops,
    desc: *const Description,
};

/// The 2.4 GHz band's channels 1 to 13 (14 is Japan's, 802.11b only) and
/// 802.11b/g's rates, as Linux's drivers give them.
pub const channels_2ghz = blk: {
    var list: [13]Channel = undefined;
    for (&list, 0..) |*c, i| c.* = .{ .freq = 2412 + 5 * @as(u32, i) };
    break :blk list;
};
pub const rates_2ghz = [_]Rate{
    .{ .rate = 10 },
    .{ .rate = 20, .short_preamble = true },
    .{ .rate = 55, .short_preamble = true },
    .{ .rate = 110, .short_preamble = true },
    .{ .rate = 60 },
    .{ .rate = 90 },
    .{ .rate = 120 },
    .{ .rate = 180 },
    .{ .rate = 240 },
    .{ .rate = 360 },
    .{ .rate = 480 },
    .{ .rate = 540 },
};
/// The 5 GHz band's channels of UNII-1 to UNII-3 and 802.11a's rates.
pub const channels_5ghz = blk: {
    const numbers = [_]u32{ 36, 40, 44, 48, 52, 56, 60, 64, 100, 104, 108, 112, 116, 120, 124, 128, 132, 136, 140, 144, 149, 153, 157, 161, 165 };
    var list: [numbers.len]Channel = undefined;
    for (&list, numbers) |*c, n| c.* = .{ .freq = 5000 + 5 * n };
    break :blk list;
};
pub const rates_5ghz = [_]Rate{
    .{ .rate = 60 },  .{ .rate = 90 },  .{ .rate = 120 }, .{ .rate = 180 },
    .{ .rate = 240 }, .{ .rate = 360 }, .{ .rate = 480 }, .{ .rate = 540 },
};

/// Cipher suites (`WLAN_CIPHER_SUITE_*`): 00-0F-AC and the type.
pub const CIPHER_CCMP: u32 = 0x000FAC04;
pub const CIPHER_BIP_CMAC_128: u32 = 0x000FAC06;
pub const CIPHER_GCMP: u32 = 0x000FAC08;
pub const CIPHER_GCMP_256: u32 = 0x000FAC09;
pub const CIPHER_CCMP_256: u32 = 0x000FAC0A;
pub const CIPHER_BIP_GMAC_128: u32 = 0x000FAC0B;
pub const CIPHER_BIP_GMAC_256: u32 = 0x000FAC0C;
pub const CIPHER_BIP_CMAC_256: u32 = 0x000FAC0D;

test "the bands" {
    try std.testing.expectEqual(@as(u32, 2472), channels_2ghz[12].freq);
    try std.testing.expectEqual(@as(u32, 5825), channels_5ghz[channels_5ghz.len - 1].freq);
}
