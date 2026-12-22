//! `nl80211`: the generic netlink family through which programs drive
//! Wi-Fi (`wpa_supplicant`, `iw`), as Linux's cfg80211 answers it. What a
//! station needs: the wiphys (radios) and what they can do, their
//! interfaces, scanning and its results, the regulatory domain, the
//! registrations for management frames, and the joining commands, which
//! go to the station layer below (`radio.Mlme`).
//!
//! No kernel dependencies: `Cfg` holds the state (Linux's
//! `cfg80211_registered_device`s, `wireless_dev`s and BSS lists) and
//! answers each request into a `genl.Out`, with the events it causes
//! collected in an `Events` for the caller to send once its lock is let
//! go. The messages are Linux 6.12's to the byte: the same attributes in
//! the same order, the same nesting, the wiphy dump cut into the same
//! parts when the program asks for it split (`NL80211_ATTR_SPLIT_WIPHY_DUMP`,
//! `nl80211_send_wiphy`'s states), and the same errors. The numbers are
//! `linux/nl80211.h`'s; `tests/host/nl80211_test.zig` holds both against
//! it.
//!
//! The joining commands, the keys and the frames programs send go to the
//! radio's station layer (`radio.Mlme`; `EOPNOTSUPP`, as Linux answers
//! for a driver without them, where it has none), which tells what
//! follows (`mlmeFrame`, `connectResult`, `disconnected`, `controlPortRx`)
//! on `mlme`, or to the socket that owns the connection.

const std = @import("std");
pub const genl = @import("genetlink.zig");
pub const radio = @import("radio.zig");
pub const regdom = @import("regdom.zig");

pub const Writer = genl.Writer;
pub const Out = genl.Out;
pub const Result = genl.Result;
pub const Request = genl.Request;
const E = genl.E;

/// The family's number: the first a family of its own gets on Linux.
pub const FAMILY_ID: u16 = genl.GENL_START_ALLOC;
pub const VERSION = 1;

/// Its multicast groups and their numbers (the first free ones after
/// the controller's, as Linux hands them out).
pub const GROUP_CONFIG: u32 = 2;
pub const GROUP_SCAN: u32 = 3;
pub const GROUP_REGULATORY: u32 = 4;
pub const GROUP_MLME: u32 = 5;
pub const GROUP_VENDOR: u32 = 6;
pub const GROUP_NAN: u32 = 7;

pub const CMD = struct {
    pub const GET_WIPHY = 1;
    pub const NEW_WIPHY = 3;
    pub const DEL_WIPHY = 4;
    pub const GET_INTERFACE = 5;
    pub const SET_INTERFACE = 6;
    pub const NEW_INTERFACE = 7;
    pub const DEL_INTERFACE = 8;
    pub const GET_KEY = 9;
    pub const SET_KEY = 10;
    pub const NEW_KEY = 11;
    pub const DEL_KEY = 12;
    pub const GET_STATION = 17;
    pub const SET_STATION = 18;
    pub const NEW_STATION = 19;
    pub const REQ_SET_REG = 27;
    pub const GET_REG = 31;
    pub const GET_SCAN = 32;
    pub const TRIGGER_SCAN = 33;
    pub const NEW_SCAN_RESULTS = 34;
    pub const SCAN_ABORTED = 35;
    pub const REG_CHANGE = 36;
    pub const AUTHENTICATE = 37;
    pub const ASSOCIATE = 38;
    pub const DEAUTHENTICATE = 39;
    pub const DISASSOCIATE = 40;
    pub const CONNECT = 46;
    pub const DISCONNECT = 48;
    pub const GET_SURVEY = 50;
    pub const SET_PMKSA = 52;
    pub const DEL_PMKSA = 53;
    pub const FLUSH_PMKSA = 54;
    pub const REGISTER_FRAME = 58;
    pub const FRAME = 59;
    pub const FRAME_TX_STATUS = 60;
    pub const UNPROT_DEAUTHENTICATE = 70;
    pub const UNPROT_DISASSOCIATE = 71;
    pub const GET_WOWLAN = 73;
    pub const SET_REKEY_OFFLOAD = 79;
    pub const GET_PROTOCOL_FEATURES = 95;
    pub const ABORT_SCAN = 114;
    pub const CONTROL_PORT_FRAME = 129;
};

pub const ATTR = struct {
    pub const WIPHY = 1;
    pub const WIPHY_NAME = 2;
    pub const IFINDEX = 3;
    pub const IFNAME = 4;
    pub const IFTYPE = 5;
    pub const MAC = 6;
    pub const KEY_DATA = 7;
    pub const KEY_IDX = 8;
    pub const KEY_CIPHER = 9;
    pub const KEY_SEQ = 10;
    pub const KEY_DEFAULT = 11;
    pub const STA_FLAGS = 17;
    pub const STA_INFO = 21;
    pub const SUPPORTED_IFTYPES = 32;
    pub const REG_ALPHA2 = 33;
    pub const REG_RULES = 34;
    pub const WIPHY_BANDS = 22;
    pub const WIPHY_FREQ = 38;
    pub const KEY_DEFAULT_MGMT = 40;
    pub const IE = 42;
    pub const MAX_NUM_SCAN_SSIDS = 43;
    pub const SCAN_FREQUENCIES = 44;
    pub const SCAN_SSIDS = 45;
    pub const GENERATION = 46;
    pub const BSS = 47;
    pub const REG_INITIATOR = 48;
    pub const REG_TYPE = 49;
    pub const SUPPORTED_COMMANDS = 50;
    pub const FRAME = 51;
    pub const SSID = 52;
    pub const AUTH_TYPE = 53;
    pub const REASON_CODE = 54;
    pub const KEY_TYPE = 55;
    pub const MAX_SCAN_IE_LEN = 56;
    pub const CIPHER_SUITES = 57;
    pub const WIPHY_RETRY_SHORT = 61;
    pub const WIPHY_RETRY_LONG = 62;
    pub const WIPHY_FRAG_THRESHOLD = 63;
    pub const WIPHY_RTS_THRESHOLD = 64;
    pub const TIMED_OUT = 65;
    pub const USE_MFP = 66;
    pub const STA_FLAGS2 = 67;
    pub const CONTROL_PORT = 68;
    pub const PRIVACY = 70;
    pub const DISCONNECTED_BY_AP = 71;
    pub const STATUS_CODE = 72;
    pub const CIPHER_SUITES_PAIRWISE = 73;
    pub const CIPHER_SUITE_GROUP = 74;
    pub const WPA_VERSIONS = 75;
    pub const AKM_SUITES = 76;
    pub const REQ_IE = 77;
    pub const RESP_IE = 78;
    pub const PREV_BSSID = 79;
    pub const KEY = 80;
    pub const @"4ADDR" = 83;
    pub const PMKID = 85;
    pub const MAX_NUM_PMKIDS = 86;
    pub const DURATION = 87;
    pub const COOKIE = 88;
    pub const WIPHY_COVERAGE_CLASS = 89;
    pub const FRAME_MATCH = 91;
    pub const ACK = 92;
    pub const LOCAL_STATE_CHANGE = 95;
    pub const FRAME_TYPE = 101;
    pub const CONTROL_PORT_ETHERTYPE = 102;
    pub const CONTROL_PORT_NO_ENCRYPT = 103;
    pub const OFFCHANNEL_TX_OK = 108;
    pub const KEY_DEFAULT_TYPES = 110;
    pub const WIPHY_ANTENNA_AVAIL_TX = 113;
    pub const WIPHY_ANTENNA_AVAIL_RX = 114;
    pub const SOFTWARE_IFTYPES = 121;
    pub const REKEY_DATA = 122;
    pub const INTERFACE_COMBINATIONS = 120;
    pub const MAX_NUM_SCHED_SCAN_SSIDS = 123;
    pub const MAX_SCHED_SCAN_IE_LEN = 124;
    pub const TX_FRAME_TYPES = 99;
    pub const RX_FRAME_TYPES = 100;
    pub const MAX_MATCH_SETS = 133;
    pub const TX_NO_CCK_RATE = 135;
    pub const DONT_WAIT_FOR_ACK = 142;
    pub const FEATURE_FLAGS = 143;
    pub const WDEV = 153;
    pub const AUTH_DATA = 156;
    pub const SCAN_FLAGS = 158;
    pub const PROTOCOL_FEATURES = 173;
    pub const SPLIT_WIPHY_DUMP = 174;
    pub const SOCKET_OWNER = 204;
    pub const EXT_FEATURES = 217;
    pub const MAX_NUM_SCHED_SCAN_PLANS = 222;
    pub const MAX_SCAN_PLAN_INTERVAL = 223;
    pub const MAX_SCAN_PLAN_ITERATIONS = 224;
    pub const BANDS = 239;
    pub const BSSID = 245;
    pub const CONTROL_PORT_OVER_NL80211 = 264;
    pub const CONTROL_PORT_NO_PREAUTH = 286;
    pub const MAX_NUM_AKM_SUITES = 316;
    pub const MAX = 332;
};

pub const BAND_ATTR = struct {
    pub const FREQS = 1;
    pub const RATES = 2;
};

pub const FREQUENCY_ATTR = struct {
    pub const FREQ = 1;
    pub const DISABLED = 2;
    pub const NO_IR = 3;
    /// `__NL80211_FREQUENCY_ATTR_NO_IBSS`, sent beside `NO_IR` still.
    pub const NO_IBSS = 4;
    pub const RADAR = 5;
    pub const MAX_TX_POWER = 6;
    pub const DFS_STATE = 7;
    pub const DFS_TIME = 8;
    pub const DFS_CAC_TIME = 13;
    pub const OFFSET = 20;
};

pub const BITRATE_ATTR = struct {
    pub const RATE = 1;
    pub const SHORT_PREAMBLE_2GHZ = 2;
};

/// A key's attributes nested in `NL80211_ATTR_KEY` (`enum nl80211_key_attributes`).
pub const KEY = struct {
    pub const DATA = 1;
    pub const IDX = 2;
    pub const CIPHER = 3;
    pub const SEQ = 4;
    pub const DEFAULT = 5;
    pub const DEFAULT_MGMT = 6;
    pub const TYPE = 7;
    pub const DEFAULT_TYPES = 8;
    pub const MODE = 9;
};

pub const KEYTYPE_GROUP = 0;
pub const KEYTYPE_PAIRWISE = 1;

pub const AUTHTYPE_OPEN_SYSTEM = 0;
pub const AUTHTYPE_SAE = 4;
pub const AUTHTYPE_MAX = 8;

pub const MFP_NO = 0;
pub const MFP_REQUIRED = 1;
pub const MFP_OPTIONAL = 2;

/// A station's flags (`enum nl80211_sta_flags`) and what `STA_INFO`
/// nests (`enum nl80211_sta_info`).
pub const STA_FLAG_AUTHORIZED = 1;
pub const STA_FLAG_MFP = 4;
pub const STA_FLAG_AUTHENTICATED = 5;
pub const STA_FLAG_ASSOCIATED = 7;

pub const STA_INFO = struct {
    pub const INACTIVE_TIME = 1;
    pub const RX_BYTES = 2;
    pub const TX_BYTES = 3;
    pub const SIGNAL = 7;
    pub const TX_BITRATE = 8;
    pub const RX_PACKETS = 9;
    pub const TX_PACKETS = 10;
    pub const TX_FAILED = 12;
    pub const SIGNAL_AVG = 13;
    pub const CONNECTED_TIME = 16;
    pub const STA_FLAGS = 17;
    pub const RX_BYTES64 = 23;
    pub const TX_BYTES64 = 24;
};

pub const RATE_INFO_BITRATE = 1;
pub const RATE_INFO_BITRATE32 = 5;

/// The most pairwise ciphers and AKMs an association may name
/// (`NL80211_MAX_NR_CIPHER_SUITES`, `NL80211_MAX_NR_AKM_SUITES`).
pub const MAX_NR_CIPHER_SUITES = 5;
pub const MAX_NR_AKM_SUITES = 2;

pub const BSS = struct {
    pub const BSSID = 1;
    pub const FREQUENCY = 2;
    pub const TSF = 3;
    pub const BEACON_INTERVAL = 4;
    pub const CAPABILITY = 5;
    pub const INFORMATION_ELEMENTS = 6;
    pub const SIGNAL_MBM = 7;
    pub const STATUS = 9;
    pub const SEEN_MS_AGO = 10;
    pub const BEACON_IES = 11;
    pub const BEACON_TSF = 13;
    pub const PRESP_DATA = 14;
    pub const LAST_SEEN_BOOTTIME = 15;
    pub const FREQUENCY_OFFSET = 20;
    pub const USE_FOR = 23;
    pub const USE_FOR_NORMAL: u32 = 1;
};

pub const IFTYPE = struct {
    pub const UNSPECIFIED = 0;
    pub const ADHOC = 1;
    pub const STATION = 2;
    pub const AP = 3;
    pub const MONITOR = 6;
    pub const P2P_CLIENT = 8;
    pub const P2P_DEVICE = 10;
    pub const NAN = 12;
    pub const MAX = 12;
    pub const COUNT = 13;
};

pub const FEATURE = struct {
    pub const SAE: u32 = 1 << 5;
    pub const LOW_PRIORITY_SCAN: u32 = 1 << 6;
    pub const ADVERTISE_CHAN_LIMITS: u32 = 1 << 14;
    pub const SCAN_RANDOM_MAC_ADDR: u32 = 1 << 29;
};

pub const PROTOCOL_FEATURE_SPLIT_WIPHY_DUMP: u32 = 1;

pub const SCAN_FLAG = struct {
    pub const LOW_PRIORITY: u32 = 1 << 0;
    pub const FLUSH: u32 = 1 << 1;
    pub const RANDOM_ADDR: u32 = 1 << 3;
};

pub const REG_RULE = struct {
    pub const FLAGS = 1;
    pub const FREQ_RANGE_START = 2;
    pub const FREQ_RANGE_END = 3;
    pub const FREQ_RANGE_MAX_BW = 4;
    pub const POWER_RULE_MAX_ANT_GAIN = 5;
    pub const POWER_RULE_MAX_EIRP = 6;
    pub const DFS_CAC_TIME = 7;
};

pub const RRF = struct {
    pub const NO_OFDM: u32 = 1 << 0;
    pub const DFS: u32 = 1 << 4;
    pub const NO_IR: u32 = 1 << 7;
    pub const AUTO_BW: u32 = 1 << 11;
};

pub const ATTR_DFS_REGION = 146;
pub const ATTR_USER_REG_HINT_TYPE = 154;
/// `enum nl80211_user_reg_hint_type`.
pub const USER_REG_HINT_USER = 0;
pub const USER_REG_HINT_INDOOR = 2;
pub const REGDOM_TYPE_WORLD = 1;

/// An 802.11 management frame's type as `NL80211_ATTR_FRAME_TYPE` has it
/// (the frame control field's type and subtype bits).
pub const FTYPE_MGMT: u16 = 0x0000;
pub const FCTL_FTYPE: u16 = 0x000c;
pub const FCTL_STYPE: u16 = 0x00f0;
pub const STYPE_AUTH: u16 = 0x00b0;
pub const STYPE_ACTION: u16 = 0x00d0;

/// The attributes `nl80211` reads and how they are checked before any
/// command sees them (`nl80211_policy`, the part used here).
pub const policy = [_]genl.Rule{
    .{ .type = ATTR.WIPHY, .kind = .u32 },
    .{ .type = ATTR.WIPHY_NAME, .kind = .nul_string, .len = 19 },
    .{ .type = ATTR.IFINDEX, .kind = .u32 },
    .{ .type = ATTR.IFNAME, .kind = .nul_string, .len = 15 },
    .{ .type = ATTR.IFTYPE, .kind = .u32, .max = IFTYPE.MAX },
    .{ .type = ATTR.MAC, .kind = .binary, .len = 6, .min_len = 6 },
    .{ .type = ATTR.KEY, .kind = .nested },
    .{ .type = ATTR.KEY_DATA, .kind = .binary, .len = 32 },
    .{ .type = ATTR.KEY_IDX, .kind = .u8, .max = 7 },
    .{ .type = ATTR.KEY_CIPHER, .kind = .u32 },
    .{ .type = ATTR.KEY_DEFAULT, .kind = .flag },
    .{ .type = ATTR.KEY_SEQ, .kind = .binary, .len = 16 },
    .{ .type = ATTR.KEY_TYPE, .kind = .u32, .max = 3 },
    .{ .type = ATTR.WIPHY_FREQ, .kind = .u32 },
    .{ .type = ATTR.IE, .kind = .binary, .len = 2304, .elements = true },
    .{ .type = ATTR.SCAN_FREQUENCIES, .kind = .nested },
    .{ .type = ATTR.SCAN_SSIDS, .kind = .nested },
    .{ .type = ATTR.SSID, .kind = .binary, .len = 32 },
    .{ .type = ATTR.AUTH_TYPE, .kind = .u32 },
    .{ .type = ATTR.REASON_CODE, .kind = .u16 },
    .{ .type = ATTR.USE_MFP, .kind = .u32, .max = 2 },
    .{ .type = ATTR.STA_FLAGS2, .kind = .binary, .len = 8, .min_len = 8 },
    .{ .type = ATTR.CONTROL_PORT, .kind = .flag },
    .{ .type = ATTR.CONTROL_PORT_ETHERTYPE, .kind = .u16 },
    .{ .type = ATTR.CONTROL_PORT_NO_ENCRYPT, .kind = .flag },
    .{ .type = ATTR.@"4ADDR", .kind = .u8 },
    .{ .type = ATTR.FRAME, .kind = .binary, .len = 2304 },
    .{ .type = ATTR.FRAME_MATCH, .kind = .binary },
    .{ .type = ATTR.FRAME_TYPE, .kind = .u16 },
    .{ .type = ATTR.WDEV, .kind = .u64 },
    .{ .type = ATTR.SCAN_FLAGS, .kind = .u32 },
    .{ .type = ATTR.SPLIT_WIPHY_DUMP, .kind = .flag },
    .{ .type = ATTR.SOCKET_OWNER, .kind = .flag },
    .{ .type = ATTR.BSSID, .kind = .binary, .len = 6, .min_len = 6 },
    .{ .type = ATTR.KEY_DEFAULT_MGMT, .kind = .flag },
    .{ .type = ATTR.KEY_DEFAULT_TYPES, .kind = .nested },
    .{ .type = ATTR.STA_FLAGS, .kind = .nested },
    .{ .type = ATTR.PRIVACY, .kind = .flag },
    .{ .type = ATTR.CIPHER_SUITES_PAIRWISE, .kind = .binary },
    .{ .type = ATTR.CIPHER_SUITE_GROUP, .kind = .u32 },
    .{ .type = ATTR.WPA_VERSIONS, .kind = .u32 },
    .{ .type = ATTR.AKM_SUITES, .kind = .binary },
    .{ .type = ATTR.PREV_BSSID, .kind = .binary, .len = 6, .min_len = 6 },
    .{ .type = ATTR.PMKID, .kind = .binary, .len = 16, .min_len = 16 },
    .{ .type = ATTR.DURATION, .kind = .u32 },
    .{ .type = ATTR.LOCAL_STATE_CHANGE, .kind = .flag },
    .{ .type = ATTR.OFFCHANNEL_TX_OK, .kind = .flag },
    .{ .type = ATTR.REKEY_DATA, .kind = .nested },
    .{ .type = ATTR.TX_NO_CCK_RATE, .kind = .flag },
    .{ .type = ATTR.DONT_WAIT_FOR_ACK, .kind = .flag },
    .{ .type = ATTR.AUTH_DATA, .kind = .binary },
    .{ .type = ATTR.CONTROL_PORT_OVER_NL80211, .kind = .flag },
    .{ .type = ATTR.CONTROL_PORT_NO_PREAUTH, .kind = .flag },
};

/// What `NL80211_ATTR_KEY` nests, checked (`nl80211_key_policy`).
pub const key_policy = [_]genl.Rule{
    .{ .type = KEY.DATA, .kind = .binary, .len = 32 },
    .{ .type = KEY.IDX, .kind = .u8 },
    .{ .type = KEY.CIPHER, .kind = .u32 },
    .{ .type = KEY.SEQ, .kind = .binary, .len = 16 },
    .{ .type = KEY.DEFAULT, .kind = .flag },
    .{ .type = KEY.DEFAULT_MGMT, .kind = .flag },
    .{ .type = KEY.TYPE, .kind = .u32, .max = 3 },
    .{ .type = KEY.DEFAULT_TYPES, .kind = .nested },
    .{ .type = KEY.MODE, .kind = .u8, .max = 2 },
};

const U = genl.GENL_UNS_ADMIN_PERM;

/// The commands, in the order of Linux's table, with their flags.
pub const ops = [_]genl.Op{
    .{ .cmd = CMD.GET_WIPHY, .dump = true },
    .{ .cmd = CMD.GET_INTERFACE, .dump = true },
    .{ .cmd = CMD.SET_INTERFACE, .flags = U },
    .{ .cmd = CMD.NEW_INTERFACE, .flags = U },
    .{ .cmd = CMD.DEL_INTERFACE, .flags = U },
    .{ .cmd = CMD.GET_KEY, .flags = U },
    .{ .cmd = CMD.SET_KEY, .flags = U },
    .{ .cmd = CMD.NEW_KEY, .flags = U },
    .{ .cmd = CMD.DEL_KEY, .flags = U },
    .{ .cmd = CMD.GET_STATION, .dump = true },
    .{ .cmd = CMD.SET_STATION, .flags = U },
    .{ .cmd = CMD.GET_REG, .dump = true },
    .{ .cmd = CMD.REQ_SET_REG, .flags = genl.GENL_ADMIN_PERM },
    .{ .cmd = CMD.TRIGGER_SCAN, .flags = U },
    .{ .cmd = CMD.ABORT_SCAN, .flags = U },
    .{ .cmd = CMD.GET_SCAN, .do = false, .dump = true },
    .{ .cmd = CMD.GET_SURVEY, .do = false, .dump = true },
    .{ .cmd = CMD.AUTHENTICATE, .flags = U },
    .{ .cmd = CMD.ASSOCIATE, .flags = U },
    .{ .cmd = CMD.DEAUTHENTICATE, .flags = U },
    .{ .cmd = CMD.DISASSOCIATE, .flags = U },
    .{ .cmd = CMD.DISCONNECT, .flags = U },
    .{ .cmd = CMD.SET_PMKSA, .flags = U },
    .{ .cmd = CMD.DEL_PMKSA, .flags = U },
    .{ .cmd = CMD.FLUSH_PMKSA, .flags = U },
    .{ .cmd = CMD.REGISTER_FRAME, .flags = U },
    .{ .cmd = CMD.FRAME, .flags = U },
    .{ .cmd = CMD.GET_WOWLAN },
    .{ .cmd = CMD.SET_REKEY_OFFLOAD, .flags = U },
    .{ .cmd = CMD.GET_PROTOCOL_FEATURES },
    .{ .cmd = CMD.CONTROL_PORT_FRAME, .flags = U },
};

pub const family: genl.Family = .{
    .name = "nl80211",
    .id = FAMILY_ID,
    .version = VERSION,
    .maxattr = ATTR.MAX,
    .ops = &ops,
    .groups = &.{ "config", "scan", "regulatory", "mlme", "vendor", "nan" },
    .first_group = GROUP_CONFIG,
};

// The state.

pub const MAX_WIPHYS = 4;
pub const MAX_IFACES = 8;
/// BSSs remembered at once (cfg80211 keeps 1000 a wiphy, cut to its
/// memory; a station's neighbourhood is tens).
pub const MAX_BSS = 64;
pub const MAX_REGISTRATIONS = 64;
/// How long a BSS not heard again is kept: 30 s, as
/// `IEEE80211_SCAN_RESULT_EXPIRE`.
pub const BSS_EXPIRE_NS: u64 = 30 * std.time.ns_per_s;
const MAX_SCAN_FREQS = 64;
const MAX_SCAN_SSIDS = 8;
const MAX_SCAN_IE = 512;

const ScanState = struct {
    /// The interface that asked (its identifier).
    wdev: u32,
    freqs: [MAX_SCAN_FREQS]u32 = undefined,
    n_freqs: usize = 0,
    ssids: [MAX_SCAN_SSIDS][32]u8 = undefined,
    ssid_lens: [MAX_SCAN_SSIDS]u8 = undefined,
    n_ssids: usize = 0,
    ie: [MAX_SCAN_IE]u8 = undefined,
    ie_len: usize = 0,
    flags: u32 = 0,
};

pub const Wiphy = struct {
    idx: u32,
    radio: radio.Radio,
    /// The scan running (the allocator's), if any.
    scan: ?*ScanState = null,
    bss_generation: u32 = 0,
    devlist_generation: u32 = 0,
    /// The next interface's identifier (from 1).
    next_wdev: u32 = 1,
    /// Interfaces made so far, for their addresses.
    made: u32 = 0,
};

pub const Iface = struct {
    wiphy: u32,
    identifier: u32,
    ifindex: u32,
    name: [16]u8 = @splat(0),
    name_len: usize = 0,
    iftype: u32,
    addr: radio.Addr,
    /// Up (`IFF_UP`): what the station's network device will set.
    up: bool = false,
    /// The socket whose closing takes it away (`SOCKET_OWNER`; 0: none).
    owner_port: u32 = 0,
    /// Associated with `bssid` (`wdev->connected`), as the station layer
    /// told.
    connected: bool = false,
    bssid: radio.Addr = @splat(0),
    /// The socket that associated with `SOCKET_OWNER` (`conn_owner_nlportid`):
    /// the control port's frames go to it, and its closing ends the
    /// connection (0: none).
    conn_owner: u32 = 0,

    pub fn nameOf(i: *const Iface) []const u8 {
        return i.name[0..i.name_len];
    }
    /// `wdev_id`: the wiphy's number and the interface's identifier.
    pub fn id(i: *const Iface) u64 {
        return @as(u64, i.wiphy) << 32 | i.identifier;
    }
};

pub const Bss = struct {
    wiphy: u32,
    bssid: radio.Addr,
    freq: u32,
    tsf: u64,
    beacon_interval: u16,
    capability: u16,
    signal_mbm: i32,
    /// From a probe response (`PRESP_DATA`), else from a beacon; the
    /// allocator's.
    ies: []u8,
    probe_response: bool,
    /// When it was last heard (boot time, ns).
    ts: u64,
};

/// A program's registration for management frames (`REGISTER_FRAME`).
pub const Registration = struct {
    port: u32,
    wiphy: u32,
    wdev: u32,
    frame_type: u16,
    match: [64]u8 = undefined,
    match_len: usize = 0,
};

/// What is sent once a request is answered: to a group, or to one port.
pub const Event = struct { group: u32, port: u32, bytes: []u8 };

pub const Events = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(Event) = .empty,

    pub fn deinit(e: *Events) void {
        for (e.list.items) |x| e.allocator.free(x.bytes);
        e.list.deinit(e.allocator);
    }

    /// One message, made by `write`, to `group` (or to `port`).
    fn emit(e: *Events, group: u32, port: u32, ctx: anytype, comptime write: fn (@TypeOf(ctx), *Writer) bool) void {
        const buf = e.allocator.alloc(u8, genl.REPLYSIZE) catch return;
        var w: Writer = .{ .buf = buf };
        if (!write(ctx, &w)) {
            e.allocator.free(buf);
            return;
        }
        const exact = e.allocator.realloc(buf, w.len) catch buf[0..w.len];
        e.list.append(e.allocator, .{ .group = group, .port = port, .bytes = exact }) catch e.allocator.free(exact);
    }
};

pub const Cfg = struct {
    allocator: std.mem.Allocator,
    wiphys: [MAX_WIPHYS]?Wiphy = @splat(null),
    ifaces: [MAX_IFACES]?Iface = @splat(null),
    bss: [MAX_BSS]?Bss = @splat(null),
    regs: [MAX_REGISTRATIONS]?Registration = @splat(null),
    /// `cfg80211_rdev_list_generation`.
    rdev_generation: u32 = 0,
    /// The last cookie a frame sent was given (`FRAME`).
    next_cookie: u64 = 0,
    next_wiphy: u32 = 0,
    /// The number the next interface gets, after the stack's own.
    next_ifindex: u32 = 3,
    /// Where interface numbers come from in the kernel, shared with its
    /// other interfaces (`links.newIndex`); null: `next_ifindex` (the host
    /// tests).
    new_ifindex: ?*const fn () u32 = null,
    /// The regulatory domain that holds every radio's channels, and the
    /// one a program set (`REQ_SET_REG`; the world's until then), which
    /// an access point's Country element narrows for as long as the
    /// station is connected to it.
    reg: regdom.Domain = regdom.world,
    user_reg: regdom.Domain = regdom.world,

    /// `ch` of a radio as the regulatory domain allows it.
    pub fn regulated(c: *const Cfg, ch: radio.Channel) radio.Channel {
        return regdom.channel(&c.reg, ch);
    }

    /// The channel at `freq` of the radio `idx`, as the regulatory domain
    /// allows it; null if the radio has none there.
    pub fn channelOf(c: *Cfg, idx: u32, freq: u32) ?radio.Channel {
        const w = c.wiphy(idx) orelse return null;
        return c.regulated(w.radio.desc.channel(freq) orelse return null);
    }

    /// The domain becomes `d`, asked for by `initiator`: told on
    /// `regulatory` (`nl80211_send_reg_change_event`) when it changed.
    fn setReg(c: *Cfg, d: regdom.Domain, initiator: u8, ev: *Events) void {
        if (c.reg.eql(&d)) return;
        c.reg = d;
        const Ctx = struct { d: *const regdom.Domain, initiator: u8 };
        ev.emit(GROUP_REGULATORY, 0, Ctx{ .d = &c.reg, .initiator = initiator }, struct {
            fn g(x: Ctx, wr: *Writer) bool {
                return writeRegChange(wr, x.d, x.initiator);
            }
        }.g);
    }

    pub fn deinit(c: *Cfg) void {
        for (&c.wiphys) |*w| if (w.*) |*x| if (x.scan) |s| {
            c.allocator.destroy(s);
            x.scan = null;
        };
        for (&c.bss) |*b| if (b.*) |x| {
            c.allocator.free(x.ies);
            b.* = null;
        };
    }

    pub fn wiphy(c: *Cfg, idx: u32) ?*Wiphy {
        for (&c.wiphys) |*w| if (w.*) |*x| if (x.idx == idx) return x;
        return null;
    }

    pub fn iface(c: *Cfg, ifindex: u32) ?*Iface {
        for (&c.ifaces) |*i| if (i.*) |*x| if (x.ifindex == ifindex) return x;
        return null;
    }

    fn ifaceById(c: *Cfg, wiphy_idx: u32, identifier: u32) ?*Iface {
        for (&c.ifaces) |*i| if (i.*) |*x| if (x.wiphy == wiphy_idx and x.identifier == identifier) return x;
        return null;
    }

    /// A radio comes (`wiphy_register`): it becomes `phy<n>` with its
    /// first interface, a station named `name` (`wlan0`), as a driver
    /// makes it; `NEW_WIPHY` and `NEW_INTERFACE` go to `config`. Its
    /// number, or null with no room.
    pub fn addRadio(c: *Cfg, r: radio.Radio, name: []const u8, ev: *Events) ?u32 {
        const slot = for (&c.wiphys) |*w| {
            if (w.* == null) break w;
        } else return null;
        const idx = c.next_wiphy;
        c.next_wiphy += 1;
        slot.* = .{ .idx = idx, .radio = r };
        c.rdev_generation +%= 1;
        notifyWiphy(c, &slot.*.?, CMD.NEW_WIPHY, ev);
        _ = c.makeIface(&slot.*.?, name, IFTYPE.STATION, 0, ev) catch {};
        return idx;
    }

    /// A radio goes: its interfaces and BSSs with it, each told.
    pub fn removeRadio(c: *Cfg, idx: u32, ev: *Events) void {
        const w = c.wiphy(idx) orelse return;
        if (w.scan != null) c.scanDone(idx, true, ev);
        for (&c.ifaces) |*i| if (i.*) |*x| if (x.wiphy == idx) c.dropIface(w, x, ev);
        for (&c.bss) |*b| if (b.*) |x| if (x.wiphy == idx) {
            c.allocator.free(x.ies);
            b.* = null;
        };
        for (&c.regs) |*g| if (g.*) |x| if (x.wiphy == idx) {
            g.* = null;
        };
        c.rdev_generation +%= 1;
        notifyWiphy(c, w, CMD.DEL_WIPHY, ev);
        for (&c.wiphys) |*s| if (s.*) |*x| if (x.idx == idx) {
            s.* = null;
        };
    }

    fn makeIface(c: *Cfg, w: *Wiphy, name: []const u8, iftype: u32, owner: u32, ev: *Events) error{ Full, Exists }!*Iface {
        for (&c.ifaces) |*i| if (i.*) |*x| if (std.mem.eql(u8, x.nameOf(), name)) return error.Exists;
        const slot = for (&c.ifaces) |*i| {
            if (i.* == null) break i;
        } else return error.Full;
        var addr = w.radio.desc.perm_addr;
        // The first interface has the radio's address; the others one of
        // their own, locally administered, as mac80211 makes them when a
        // radio has a single address.
        if (w.made != 0) {
            addr[0] |= 0x02;
            addr[5] +%= @truncate(w.made);
        }
        w.made += 1;
        slot.* = .{ .wiphy = w.idx, .identifier = w.next_wdev, .ifindex = if (c.new_ifindex) |f| f() else c.next_ifindex, .iftype = iftype, .addr = addr, .owner_port = owner };
        w.next_wdev += 1;
        c.next_ifindex += 1;
        const i = &slot.*.?;
        @memcpy(i.name[0..name.len], name);
        i.name_len = name.len;
        w.devlist_generation +%= 1;
        notifyIface(c, w, i, CMD.NEW_INTERFACE, ev);
        return i;
    }

    fn dropIface(c: *Cfg, w: *Wiphy, i: *Iface, ev: *Events) void {
        if (w.scan) |s| if (s.wdev == i.identifier) c.scanDone(w.idx, true, ev);
        for (&c.regs) |*g| if (g.*) |x| if (x.wiphy == w.idx and x.wdev == i.identifier) {
            g.* = null;
        };
        notifyIface(c, w, i, CMD.DEL_INTERFACE, ev);
        w.devlist_generation +%= 1;
        for (&c.ifaces) |*s| if (s.*) |*x| if (x == i) {
            s.* = null;
            return;
        };
    }

    /// The interface `ifindex` is up or down (its network device's
    /// `IFF_UP`); a scan it runs ends when it goes down, and a station
    /// connected leaves with a deauthentication sent, reason 3
    /// (`DEAUTH_LEAVING`), as `cfg80211_leave` has it.
    pub fn setUp(c: *Cfg, ifindex: u32, up: bool, ev: *Events) bool {
        const i = c.iface(ifindex) orelse return false;
        i.up = up;
        if (!up and i.connected) c.leaveNow(i, 3, false);
        if (!up) if (c.wiphy(i.wiphy)) |w| if (w.scan) |s| if (s.wdev == i.identifier) c.scanDone(w.idx, true, ev);
        return true;
    }

    /// Leave the BSS `i` is connected to (`cfg80211_disconnect`): what
    /// follows comes back from the station layer as for a request.
    fn leaveNow(c: *Cfg, i: *Iface, reason: u16, local: bool) void {
        const w = c.wiphy(i.wiphy) orelse return;
        const m = w.radio.ops.mlme orelse return;
        const f = m.deauth orelse return;
        f(w.radio.ctx, i.ifindex, i.bssid, reason, local, false) catch {};
    }

    /// The socket of `port` is closed (`NETLINK_URELEASE`): its frame
    /// registrations go, the interfaces it owns, and the connection it
    /// owns ends.
    pub fn portClosed(c: *Cfg, port: u32, ev: *Events) void {
        for (&c.ifaces) |*s| if (s.*) |*x| if (x.conn_owner == port) {
            x.conn_owner = 0;
            if (x.connected) c.leaveNow(x, 3, false);
        };
        for (&c.regs) |*g| if (g.*) |x| if (x.port == port) {
            g.* = null;
        };
        for (&c.ifaces) |*s| if (s.*) |*x| if (x.owner_port == port) {
            if (c.wiphy(x.wiphy)) |w| c.dropIface(w, x, ev);
        };
    }

    // What a radio tells.

    /// A BSS was heard (`cfg80211_inform_bss`): kept or brought up to
    /// date in the wiphy's list. False without room or memory.
    pub fn scanResult(c: *Cfg, idx: u32, r: radio.BssReport, now: u64) bool {
        const w = c.wiphy(idx) orelse return false;
        if (w.radio.desc.channel(r.freq) == null) return false;
        const ies = c.allocator.dupe(u8, r.ies) catch return false;
        var slot: ?*?Bss = null;
        for (&c.bss) |*b| {
            if (b.*) |x| {
                if (x.wiphy == idx and std.mem.eql(u8, &x.bssid, &r.bssid) and x.freq == r.freq) {
                    c.allocator.free(x.ies);
                    slot = b;
                    break;
                }
            } else if (slot == null) slot = b;
        }
        const s = slot orelse {
            c.allocator.free(ies);
            return false;
        };
        s.* = .{
            .wiphy = idx,
            .bssid = r.bssid,
            .freq = r.freq,
            .tsf = r.tsf,
            .beacon_interval = r.beacon_interval,
            .capability = r.capability,
            .signal_mbm = r.signal_mbm,
            .ies = ies,
            .probe_response = r.probe_response,
            .ts = now,
        };
        w.bss_generation +%= 1;
        return true;
    }

    /// The scan ended (`cfg80211_scan_done`): `NEW_SCAN_RESULTS`, or
    /// `SCAN_ABORTED`, to `scan`, with what was asked.
    pub fn scanDone(c: *Cfg, idx: u32, aborted: bool, ev: *Events) void {
        const w = c.wiphy(idx) orelse return;
        const s = w.scan orelse return;
        defer c.allocator.destroy(s);
        if (c.ifaceById(idx, s.wdev)) |i| {
            const Ctx = struct { w: *const Wiphy, i: *const Iface, s: *const ScanState, cmd: u8 };
            ev.emit(GROUP_SCAN, 0, Ctx{ .w = w, .i = i, .s = s, .cmd = if (aborted) CMD.SCAN_ABORTED else CMD.NEW_SCAN_RESULTS }, struct {
                fn f(x: Ctx, wr: *Writer) bool {
                    return writeScanEvent(wr, x.w, x.i, x.s, x.cmd);
                }
            }.f);
        }
        w.scan = null;
    }

    /// Forget BSSs not heard for 30 s (`cfg80211_bss_expire`).
    fn expire(c: *Cfg, idx: u32, now: u64) void {
        const w = c.wiphy(idx) orelse return;
        var gone = false;
        for (&c.bss) |*b| if (b.*) |x| if (x.wiphy == idx and now -| x.ts > BSS_EXPIRE_NS) {
            c.allocator.free(x.ies);
            b.* = null;
            gone = true;
        };
        if (gone) w.bss_generation +%= 1;
    }

    // Requests.

    /// Answer `r`, which `port` sent (`who` may change the machine's
    /// network or not, checked already by `genl.route`), into `out`; what
    /// it causes into `ev`. `now` is the boot time in ns.
    pub fn request(c: *Cfg, r: Request, port: u32, out: *Out, opts: genl.AckOptions, ev: *Events, now: u64) Result {
        var ext: genl.ExtAck = .{};
        if (!r.dump) {
            const e = genl.validate(r, r.attrs, &policy, &ext);
            if (e != 0) return .{ .errno = e, .ext = ext };
        }
        const a: Args = .{ .r = r, .port = port, .out = out, .opts = opts, .ev = ev, .now = now };
        // (One call through a pointer, as in `stationCommand`.)
        const h: *const fn (*Cfg, *const Args) Result = switch (r.cmd) {
            CMD.GET_PROTOCOL_FEATURES => Cmd.protocolFeatures,
            CMD.GET_WIPHY => Cmd.wiphy,
            CMD.GET_INTERFACE => Cmd.iface,
            CMD.NEW_INTERFACE => Cmd.newIface,
            CMD.DEL_INTERFACE => Cmd.delIface,
            CMD.SET_INTERFACE => Cmd.setIface,
            CMD.TRIGGER_SCAN => Cmd.triggerScan,
            CMD.ABORT_SCAN => Cmd.abortScan,
            CMD.GET_SCAN => Cmd.dumpScan,
            CMD.GET_REG => Cmd.reg,
            CMD.REQ_SET_REG => Cmd.reqSetReg,
            CMD.REGISTER_FRAME => Cmd.registerFrame,
            else => Cmd.station,
        };
        return h(c, &a);
    }

    /// A request and what goes with it, for `Cmd`.
    const Args = struct { r: Request, port: u32, out: *Out, opts: genl.AckOptions, ev: *Events, now: u64 };

    /// The commands, all of one type.
    const Cmd = struct {
        fn protocolFeatures(c: *Cfg, a: *const Args) Result {
            return c.protocolFeatures(a.r, a.port, a.out);
        }
        fn wiphy(c: *Cfg, a: *const Args) Result {
            return if (a.r.dump) c.dumpWiphy(a.r, a.port, a.out, a.opts) else c.getWiphy(a.r, a.port, a.out);
        }
        fn iface(c: *Cfg, a: *const Args) Result {
            return if (a.r.dump) c.dumpIfaces(a.r, a.port, a.out, a.opts) else c.getIface(a.r, a.port, a.out);
        }
        fn newIface(c: *Cfg, a: *const Args) Result {
            return c.newIface(a.r, a.port, a.out, a.ev);
        }
        fn delIface(c: *Cfg, a: *const Args) Result {
            return c.delIface(a.r, a.ev);
        }
        fn setIface(c: *Cfg, a: *const Args) Result {
            return c.setIface(a.r, a.ev);
        }
        fn triggerScan(c: *Cfg, a: *const Args) Result {
            return c.triggerScan(a.r, a.ev);
        }
        fn abortScan(c: *Cfg, a: *const Args) Result {
            return c.abortScan(a.r);
        }
        fn dumpScan(c: *Cfg, a: *const Args) Result {
            return c.dumpScan(a.r, a.port, a.out, a.opts, a.now);
        }
        fn reg(c: *Cfg, a: *const Args) Result {
            return if (a.r.dump) c.dumpReg(a.r, a.port, a.out, a.opts) else c.getReg(a.r, a.port, a.out);
        }
        fn reqSetReg(c: *Cfg, a: *const Args) Result {
            return c.reqSetReg(a.r, a.ev);
        }
        fn registerFrame(c: *Cfg, a: *const Args) Result {
            return c.registerFrame(a.r, a.port);
        }
        fn station(c: *Cfg, a: *const Args) Result {
            return c.stationCommand(a.r, a.port, a.out, a.opts, a.ev);
        }
    };

    fn protocolFeatures(c: *Cfg, r: Request, port: u32, out: *Out) Result {
        _ = c;
        const Ctx = struct { seq: u32, port: u32 };
        if (!out.putAlone(genl.REPLYSIZE, Ctx{ .seq = r.seq(), .port = port }, struct {
            fn f(x: Ctx, w: *Writer) bool {
                w.begin(FAMILY_ID, 0, x.seq, x.port, CMD.GET_PROTOCOL_FEATURES, VERSION);
                w.int32(ATTR.PROTOCOL_FEATURES, PROTOCOL_FEATURE_SPLIT_WIPHY_DUMP);
                return w.end();
            }
        }.f)) return .fail(E.NOBUFS);
        return .{};
    }

    /// The wiphy a request names (`__cfg80211_rdev_from_attrs`): by its
    /// number, an interface's identifier or an interface's number, which
    /// must agree (`EINVAL`); `EINVAL` for none of them, `ENODEV` for one
    /// that is not there.
    fn wiphyOf(c: *Cfg, r: Request) union(enum) { ok: *Wiphy, err: u16 } {
        const a_wiphy = r.get(ATTR.WIPHY);
        const a_wdev = r.get(ATTR.WDEV);
        const a_ifindex = r.get(ATTR.IFINDEX);
        if (a_wiphy == null and a_wdev == null and a_ifindex == null) return .{ .err = E.INVAL };
        var found: ?*Wiphy = null;
        if (a_wiphy) |d| found = c.wiphy(genl.u32Of(d));
        if (a_wdev) |d| {
            const id = genl.u64Of(d);
            if (c.wiphy(@truncate(id >> 32))) |w| {
                if (c.ifaceById(w.idx, @truncate(id)) != null) {
                    if (found != null and found != w) return .{ .err = E.INVAL };
                    found = w;
                }
            }
        }
        if (a_ifindex) |d| {
            if (c.iface(genl.u32Of(d))) |i| {
                const w = c.wiphy(i.wiphy).?;
                if (found != null and found != w) return .{ .err = E.INVAL };
                found = w;
            }
        }
        return if (found) |w| .{ .ok = w } else .{ .err = E.NODEV };
    }

    /// The interface a request names (`__cfg80211_wdev_from_attrs`): by
    /// number or identifier; `EINVAL` for neither, `ENODEV` for one not
    /// there. With `up`, `ENETDOWN` for one that is down.
    fn ifaceOf(c: *Cfg, r: Request, up: bool) union(enum) { ok: *Iface, err: u16 } {
        const a_ifindex = r.get(ATTR.IFINDEX);
        const a_wdev = r.get(ATTR.WDEV);
        if (a_ifindex == null and a_wdev == null) return .{ .err = E.INVAL };
        const ifindex: ?u32 = if (a_ifindex) |d| genl.u32Of(d) else null;
        const id: ?u64 = if (a_wdev) |d| genl.u64Of(d) else null;
        for (&c.wiphys) |*ws| {
            const w = if (ws.*) |*x| x else continue;
            if (id) |v| if (w.idx != @as(u32, @truncate(v >> 32))) continue;
            for (&c.ifaces) |*s| {
                const i = if (s.*) |*x| x else continue;
                if (i.wiphy != w.idx) continue;
                const match = (ifindex != null and i.ifindex == ifindex.?) or (id != null and i.identifier == @as(u32, @truncate(id.?)));
                if (!match) continue;
                if (up and !i.up) return .{ .err = E.NETDOWN };
                return .{ .ok = i };
            }
        }
        return .{ .err = E.NODEV };
    }

    fn getWiphy(c: *Cfg, r: Request, port: u32, out: *Out) Result {
        const w = switch (c.wiphyOf(r)) {
            .ok => |x| x,
            .err => |e| return .fail(e),
        };
        var state: DumpState = .{};
        const Ctx = struct { c: *Cfg, w: *const Wiphy, seq: u32, port: u32, state: *DumpState };
        if (!out.putAlone(genl.REPLYSIZE, Ctx{ .c = c, .w = w, .seq = r.seq(), .port = port, .state = &state }, struct {
            fn f(x: Ctx, wr: *Writer) bool {
                return writeWiphy(wr, x.c, x.w, CMD.NEW_WIPHY, 0, x.seq, x.port, x.state);
            }
        }.f)) return .fail(E.NOBUFS);
        return .{};
    }

    fn dumpWiphy(c: *Cfg, r: Request, port: u32, out: *Out, opts: genl.AckOptions) Result {
        var state: DumpState = .{};
        var filter: ?u32 = null;
        // (Attributes that fail the policy are passed over here, as Linux
        // does for old programs: `nl80211_dump_wiphy_parse`.)
        var ext: genl.ExtAck = .{};
        if (genl.validate(r, r.attrs, &policy, &ext) == 0) {
            state.split = r.get(ATTR.SPLIT_WIPHY_DUMP) != null;
            if (r.get(ATTR.WIPHY)) |d| filter = genl.u32Of(d);
            if (r.get(ATTR.WDEV)) |d| filter = @truncate(genl.u64Of(d) >> 32);
            if (r.get(ATTR.IFINDEX)) |d| {
                const i = c.iface(genl.u32Of(d)) orelse {
                    out.done(r.message, E.NODEV, port, opts, .{});
                    return .{ .dumped = true };
                };
                filter = i.wiphy;
            }
        }
        const Ctx = struct { c: *Cfg, w: *const Wiphy, seq: u32, port: u32, state: *DumpState };
        const write = struct {
            fn f(x: Ctx, wr: *Writer) bool {
                var tried = x.state.*;
                if (!writeWiphy(wr, x.c, x.w, CMD.NEW_WIPHY, genl.NLM_F_MULTI, x.seq, x.port, &tried)) return false;
                x.state.* = tried;
                return true;
            }
        }.f;
        for (&c.wiphys) |*ws| {
            const w = if (ws.*) |*x| x else continue;
            if (filter) |f| if (f != w.idx) continue;
            state.split_start = 0;
            state.band_start = 0;
            state.chan_start = 0;
            while (true) {
                if (!out.put(Ctx{ .c = c, .w = w, .seq = r.seq(), .port = port, .state = &state }, write)) {
                    out.done(r.message, E.MSGSIZE, port, opts, .{});
                    return .{ .dumped = true };
                }
                if (state.split_start == 0) break;
            }
        }
        out.done(r.message, 0, port, opts, .{});
        return .{ .dumped = true };
    }

    fn getIface(c: *Cfg, r: Request, port: u32, out: *Out) Result {
        const i = switch (c.ifaceOf(r, false)) {
            .ok => |x| x,
            .err => |e| return .fail(e),
        };
        const w = c.wiphy(i.wiphy).?;
        if (!putIface(out, c.rdev_generation, w, i, CMD.NEW_INTERFACE, 0, r.seq(), port, true)) return .fail(E.NOBUFS);
        return .{};
    }

    fn dumpIfaces(c: *Cfg, r: Request, port: u32, out: *Out, opts: genl.AckOptions) Result {
        var filter: ?u32 = null;
        var ext: genl.ExtAck = .{};
        if (genl.validate(r, r.attrs, &policy, &ext) == 0) {
            if (r.get(ATTR.WIPHY)) |d| filter = genl.u32Of(d);
            if (r.get(ATTR.WDEV)) |d| filter = @truncate(genl.u64Of(d) >> 32);
            if (r.get(ATTR.IFINDEX)) |d| {
                const i = c.iface(genl.u32Of(d)) orelse {
                    out.done(r.message, E.NODEV, port, opts, .{});
                    return .{ .dumped = true };
                };
                filter = i.wiphy;
            }
        }
        for (&c.wiphys) |*ws| {
            const w = if (ws.*) |*x| x else continue;
            if (filter) |f| if (f != w.idx) continue;
            for (&c.ifaces) |*s| {
                const i = if (s.*) |*x| x else continue;
                if (i.wiphy != w.idx) continue;
                if (!putIface(out, c.rdev_generation, w, i, CMD.NEW_INTERFACE, genl.NLM_F_MULTI, r.seq(), port, false)) break;
            }
        }
        out.done(r.message, 0, port, opts, .{});
        return .{ .dumped = true };
    }

    fn newIface(c: *Cfg, r: Request, port: u32, out: *Out, ev: *Events) Result {
        const w = switch (c.wiphyOf(r)) {
            .ok => |x| x,
            .err => |e| return .fail(e),
        };
        const name_attr = r.get(ATTR.IFNAME) orelse return .fail(E.INVAL);
        const iftype: u32 = if (r.get(ATTR.IFTYPE)) |d| genl.u32Of(d) else IFTYPE.UNSPECIFIED;
        if (r.get(ATTR.@"4ADDR")) |d| if (genl.u8Of(d) != 0) return .fail(E.OPNOTSUPP);
        // (`cfg80211_iftype_allowed`: one of the radio's types.)
        if (iftype >= IFTYPE.COUNT or w.radio.desc.interface_modes & (@as(u16, 1) << @intCast(iftype)) == 0) return .fail(E.OPNOTSUPP);
        const name = std.mem.sliceTo(name_attr, 0);
        if (name.len == 0) return .fail(E.INVAL);
        const owner = if (r.get(ATTR.SOCKET_OWNER) != null) port else 0;
        const i = c.makeIface(w, name, iftype, owner, ev) catch |e| return .fail(switch (e) {
            error.Exists => E.EXIST,
            error.Full => E.NFILE,
        });
        if (!putIface(out, c.rdev_generation, w, i, CMD.NEW_INTERFACE, 0, r.seq(), port, true)) return .fail(E.NOBUFS);
        return .{};
    }

    fn delIface(c: *Cfg, r: Request, ev: *Events) Result {
        const i = switch (c.ifaceOf(r, false)) {
            .ok => |x| x,
            .err => |e| return .fail(e),
        };
        c.dropIface(c.wiphy(i.wiphy).?, i, ev);
        return .{};
    }

    fn setIface(c: *Cfg, r: Request, ev: *Events) Result {
        const i = switch (c.ifaceOf(r, false)) {
            .ok => |x| x,
            .err => |e| return .fail(e),
        };
        const w = c.wiphy(i.wiphy).?;
        var change = false;
        var ntype = i.iftype;
        if (r.get(ATTR.IFTYPE)) |d| {
            ntype = genl.u32Of(d);
            if (ntype != i.iftype) change = true;
        }
        if (r.get(ATTR.@"4ADDR")) |d| {
            if (genl.u8Of(d) != 0) return .fail(E.OPNOTSUPP);
            change = true;
        }
        if (!change) return .{};
        if (ntype >= IFTYPE.COUNT or w.radio.desc.interface_modes & (@as(u16, 1) << @intCast(ntype)) == 0) return .fail(E.OPNOTSUPP);
        // (mac80211 changes the type of an interface that is up only
        // between the client types, and none of those but a station is
        // offered here.)
        if (ntype != i.iftype and i.up) return .fail(E.BUSY);
        i.iftype = ntype;
        notifyIface(c, w, i, CMD.SET_INTERFACE, ev);
        return .{};
    }

    fn triggerScan(c: *Cfg, r: Request, ev: *Events) Result {
        const i = switch (c.ifaceOf(r, true)) {
            .ok => |x| x,
            .err => |e| return .fail(e),
        };
        const w = c.wiphy(i.wiphy).?;
        if (i.iftype == IFTYPE.NAN) return .fail(E.OPNOTSUPP);
        if (w.scan != null) return .fail(E.BUSY);
        const s = c.allocator.create(ScanState) catch return .fail(E.NOMEM);
        s.wdev = i.identifier;
        s.n_freqs = 0;
        s.n_ssids = 0;
        s.ie_len = 0;
        s.flags = 0;
        const errno = startScan(w, &c.reg, r, s);
        if (errno != 0) {
            c.allocator.destroy(s);
            return .fail(errno);
        }
        if (s.flags & SCAN_FLAG.FLUSH != 0) {
            for (&c.bss) |*b| if (b.*) |x| if (x.wiphy == w.idx) {
                c.allocator.free(x.ies);
                b.* = null;
            };
            w.bss_generation +%= 1;
        }
        const Ctx = struct { w: *const Wiphy, i: *const Iface };
        ev.emit(GROUP_SCAN, 0, Ctx{ .w = w, .i = i }, struct {
            fn f(x: Ctx, wr: *Writer) bool {
                return writeScanEvent(wr, x.w, x.i, x.w.scan.?, CMD.TRIGGER_SCAN);
            }
        }.f);
        return .{};
    }

    /// The channels a scan asks for (`validate_scan_freqs`: each a u32,
    /// none twice, each the radio's), its disabled ones passed over; all
    /// of the radio's if none are named. 0, or the error.
    fn scanFreqs(desc: *const radio.Description, reg: *const regdom.Domain, r: *const Request, s: *ScanState) u16 {
        if (r.get(ATTR.SCAN_FREQUENCIES)) |nest| {
            var it: genl.Attrs = .{ .bytes = nest };
            var count: usize = 0;
            while (it.next()) |a| : (count += 1) {
                if (a.data.len != 4) return E.INVAL;
                var again: genl.Attrs = .{ .bytes = nest };
                var k: usize = 0;
                while (again.next()) |b| : (k += 1) {
                    if (k != count and b.data.len == 4 and genl.u32Of(b.data) == genl.u32Of(a.data)) return E.INVAL;
                }
            }
            if (count == 0) return E.INVAL;
            it = .{ .bytes = nest };
            while (it.next()) |a| {
                const ch = regdom.channel(reg, desc.channel(genl.u32Of(a.data)) orelse return E.INVAL);
                if (ch.flags & radio.Channel.DISABLED != 0) continue;
                if (s.n_freqs == MAX_SCAN_FREQS) return E.INVAL;
                s.freqs[s.n_freqs] = ch.freq;
                s.n_freqs += 1;
            }
        } else {
            for (desc.bands) |b| {
                const band = b orelse continue;
                for (band.channels) |radio_ch| {
                    const ch = regdom.channel(reg, radio_ch);
                    if (ch.flags & radio.Channel.DISABLED != 0) continue;
                    if (s.n_freqs == MAX_SCAN_FREQS) break;
                    s.freqs[s.n_freqs] = ch.freq;
                    s.n_freqs += 1;
                }
            }
        }
        return 0;
    }

    /// What a scan asks for checked as Linux checks it and put in `s`,
    /// then the radio told to scan (`s` is the wiphy's then): 0, or the
    /// error.
    fn startScan(w: *Wiphy, reg: *const regdom.Domain, r: Request, s: *ScanState) u16 {
        const desc = w.radio.desc;
        const bad = scanFreqs(desc, reg, &r, s);
        if (bad != 0) return bad;
        var n_ssids: usize = 0;
        if (r.get(ATTR.SCAN_SSIDS)) |nest| {
            var it: genl.Attrs = .{ .bytes = nest };
            while (it.next()) |_| n_ssids += 1;
        }
        if (n_ssids > desc.max_scan_ssids or n_ssids > MAX_SCAN_SSIDS) return E.INVAL;
        const ie = r.get(ATTR.IE) orelse &.{};
        if (ie.len > desc.max_scan_ie_len or ie.len > MAX_SCAN_IE) return E.INVAL;
        if (s.n_freqs == 0) return E.INVAL;
        if (r.get(ATTR.SCAN_SSIDS)) |nest| {
            var it: genl.Attrs = .{ .bytes = nest };
            while (it.next()) |a| {
                if (a.data.len > 32) return E.INVAL;
                @memcpy(s.ssids[s.n_ssids][0..a.data.len], a.data);
                s.ssid_lens[s.n_ssids] = @intCast(a.data.len);
                s.n_ssids += 1;
            }
        }
        @memcpy(s.ie[0..ie.len], ie);
        s.ie_len = ie.len;
        if (r.get(ATTR.SCAN_FLAGS)) |d| {
            s.flags = genl.u32Of(d);
            if (s.flags & SCAN_FLAG.LOW_PRIORITY != 0 and desc.features & FEATURE.LOW_PRIORITY_SCAN == 0) return E.OPNOTSUPP;
            // (The other flags each need a feature no radio here offers;
            // a random address the one below.)
            const known = SCAN_FLAG.LOW_PRIORITY | SCAN_FLAG.FLUSH | SCAN_FLAG.RANDOM_ADDR;
            if (s.flags & ~known & 0x3FFF != 0) return E.OPNOTSUPP;
            if (s.flags & SCAN_FLAG.RANDOM_ADDR != 0 and desc.features & FEATURE.SCAN_RANDOM_MAC_ADDR == 0) return E.OPNOTSUPP;
        }
        var bssid: radio.Addr = @splat(0xff);
        if (r.get(ATTR.BSSID)) |d| {
            @memcpy(&bssid, d[0..6]);
        } else if (s.flags & SCAN_FLAG.RANDOM_ADDR == 0) {
            if (r.get(ATTR.MAC)) |d| @memcpy(&bssid, d[0..6]);
        }
        var ssid_slices: [MAX_SCAN_SSIDS][]const u8 = undefined;
        for (0..s.n_ssids) |k| ssid_slices[k] = s.ssids[k][0..s.ssid_lens[k]];
        const req: radio.ScanRequest = .{
            .freqs = s.freqs[0..s.n_freqs],
            .ssids = ssid_slices[0..s.n_ssids],
            .ie = s.ie[0..s.ie_len],
            .flags = s.flags,
            .bssid = bssid,
        };
        w.scan = s;
        w.radio.ops.scan(w.radio.ctx, &req) catch |e| {
            w.scan = null;
            return errnoOf(e);
        };
        return 0;
    }

    fn abortScan(c: *Cfg, r: Request) Result {
        const i = switch (c.ifaceOf(r, true)) {
            .ok => |x| x,
            .err => |e| return .fail(e),
        };
        const w = c.wiphy(i.wiphy).?;
        const abort = w.radio.ops.abort_scan orelse return .fail(E.OPNOTSUPP);
        const s = w.scan orelse return .fail(E.NOENT);
        if (s.wdev != i.identifier) return .fail(E.NOENT);
        abort(w.radio.ctx);
        return .{};
    }

    fn dumpScan(c: *Cfg, r: Request, port: u32, out: *Out, opts: genl.AckOptions, now: u64) Result {
        var ext: genl.ExtAck = .{};
        const e = genl.validate(r, r.attrs, &policy, &ext);
        if (e != 0) {
            out.done(r.message, e, port, opts, ext);
            return .{ .dumped = true };
        }
        const i = switch (c.ifaceOf(r, false)) {
            .ok => |x| x,
            .err => |x| {
                out.done(r.message, x, port, opts, .{});
                return .{ .dumped = true };
            },
        };
        const w = c.wiphy(i.wiphy).?;
        c.expire(w.idx, now);
        const Ctx = struct { w: *const Wiphy, i: *const Iface, b: *const Bss, seq: u32, port: u32, now: u64 };
        const write = struct {
            fn f(x: Ctx, wr: *Writer) bool {
                return writeBss(wr, x.w, x.i, x.b, x.seq, x.port, x.now);
            }
        }.f;
        for (&c.bss) |*s| {
            const b = if (s.*) |*x| x else continue;
            if (b.wiphy != w.idx) continue;
            if (!out.put(Ctx{ .w = w, .i = i, .b = b, .seq = r.seq(), .port = port, .now = now }, write)) break;
        }
        out.done(r.message, 0, port, opts, .{});
        return .{ .dumped = true };
    }

    fn getReg(c: *Cfg, r: Request, port: u32, out: *Out) Result {
        // (With a wiphy named, its own rules if it manages them; none here
        // does, and Linux then answers with the common domain all the same.)
        if (r.get(ATTR.WIPHY)) |d| if (c.wiphy(genl.u32Of(d)) == null) return .fail(E.NODEV);
        if (!out.putAlone(genl.REPLYSIZE, RegCtx{ .d = &c.reg, .seq = r.seq(), .port = port, .flags = 0 }, writeRegCtx)) return .fail(E.NOBUFS);
        return .{};
    }

    fn dumpReg(c: *Cfg, r: Request, port: u32, out: *Out, opts: genl.AckOptions) Result {
        _ = out.put(RegCtx{ .d = &c.reg, .seq = r.seq(), .port = port, .flags = genl.NLM_F_MULTI }, writeRegCtx);
        out.done(r.message, 0, port, opts, .{});
        return .{ .dumped = true };
    }

    /// A country asked for (`nl80211_req_set_reg`, `regulatory_hint_user`,
    /// as `iw reg set` asks): two letters, or "00" for the world's. The
    /// database's rules for it hold from then on, told with
    /// `REG_CHANGE`; a country the database does not hold changes
    /// nothing, as on Linux, where the answer comes before the database
    /// is read.
    fn reqSetReg(c: *Cfg, r: Request, ev: *Events) Result {
        if (r.get(ATTR_USER_REG_HINT_TYPE)) |t| {
            if (t.len != 4) return .fail(E.INVAL);
            switch (genl.u32Of(t)) {
                USER_REG_HINT_USER => {},
                // (Cellular base stations and indoor operation: not here.)
                1, USER_REG_HINT_INDOOR => return .fail(E.OPNOTSUPP),
                else => return .fail(E.INVAL),
            }
        }
        var a = r.get(ATTR.REG_ALPHA2) orelse return .fail(E.INVAL);
        if (a.len != 0 and a[a.len - 1] == 0) a = a[0 .. a.len - 1];
        if (a.len > 2) return .fail(E.RANGE);
        if (a.len != 2 or !regdom.validAlpha2(a)) return .fail(E.INVAL);
        const d = regdom.find(a) orelse return .{};
        c.user_reg = d;
        c.setReg(d, regdom.INITIATOR_USER, ev);
        return .{};
    }

    fn registerFrame(c: *Cfg, r: Request, port: u32) Result {
        const i = switch (c.ifaceOf(r, false)) {
            .ok => |x| x,
            .err => |e| return .fail(e),
        };
        const w = c.wiphy(i.wiphy).?;
        const match = r.get(ATTR.FRAME_MATCH) orelse return .fail(E.INVAL);
        const frame_type: u16 = if (r.get(ATTR.FRAME_TYPE)) |d| genl.u16Of(d) else FTYPE_MGMT | STYPE_ACTION;
        switch (i.iftype) {
            IFTYPE.STATION, IFTYPE.ADHOC, IFTYPE.P2P_CLIENT, IFTYPE.AP, 4, 7, 9, IFTYPE.P2P_DEVICE => {},
            else => return .fail(E.OPNOTSUPP),
        }
        // (No point registering without a way to answer: the station
        // layer's `FRAME`.)
        const mlme = w.radio.ops.mlme orelse return .fail(E.OPNOTSUPP);
        if (mlme.mgmt_tx == null) return .fail(E.OPNOTSUPP);
        const desc = w.radio.desc;
        if (std.mem.allEqual(u16, &desc.mgmt_rx, 0)) return .fail(E.OPNOTSUPP);
        if (frame_type & FCTL_FTYPE != FTYPE_MGMT) return .failMsg(E.INVAL, "frame type not management");
        if (frame_type & ~(FCTL_FTYPE | FCTL_STYPE) != 0) return .failMsg(E.INVAL, "Invalid frame type");
        const stype = (frame_type & FCTL_STYPE) >> 4;
        if (desc.mgmt_rx[i.iftype] & (@as(u16, 1) << @intCast(stype)) == 0) return .failMsg(E.INVAL, "Registration to specific type not supported");
        if (i.iftype == IFTYPE.STATION and frame_type & FCTL_STYPE == STYPE_AUTH and match.len < 2) return .failMsg(E.INVAL, "Authentication algorithm number required");
        if (match.len > 64) return .fail(E.NOMEM);
        for (&c.regs) |*g| if (g.*) |x| {
            if (x.wiphy != w.idx or x.wdev != i.identifier or x.frame_type != frame_type) continue;
            const n = @min(match.len, x.match_len);
            if (std.mem.eql(u8, x.match[0..n], match[0..n])) return .failMsg(E.ALREADY, "Match already configured");
        };
        const slot = for (&c.regs) |*g| {
            if (g.* == null) break g;
        } else return .fail(E.NOMEM);
        slot.* = .{ .port = port, .wiphy = w.idx, .wdev = i.identifier, .frame_type = frame_type, .match_len = match.len };
        @memcpy(slot.*.?.match[0..match.len], match);
        return .{};
    }

    /// The station layer heard a management frame on interface `ifindex`
    /// (`cfg80211_rx_mgmt`): to the first program registered for its type
    /// whose match it starts with, as `NL80211_CMD_FRAME`. Whether one was.
    pub fn rxMgmt(c: *Cfg, ifindex: u32, freq: u32, signal_dbm: i32, frame: []const u8, ev: *Events) bool {
        const i = c.iface(ifindex) orelse return false;
        if (frame.len < 24) return false;
        const fc = std.mem.readInt(u16, frame[0..2], .little);
        const ftype = fc & (FCTL_FTYPE | FCTL_STYPE);
        const body = frame[24..];
        for (&c.regs) |*g| if (g.*) |x| {
            if (x.wiphy != i.wiphy or x.wdev != i.identifier or x.frame_type != ftype) continue;
            if (body.len < x.match_len or !std.mem.eql(u8, body[0..x.match_len], x.match[0..x.match_len])) continue;
            const Ctx = struct { i: *const Iface, freq: u32, signal: i32, frame: []const u8 };
            ev.emit(0, x.port, Ctx{ .i = i, .freq = freq, .signal = signal_dbm, .frame = frame }, struct {
                fn f(y: Ctx, w: *Writer) bool {
                    w.begin(FAMILY_ID, 0, 0, 0, CMD.FRAME, VERSION);
                    w.int32(ATTR.WIPHY, y.i.wiphy);
                    w.int32(ATTR.IFINDEX, y.i.ifindex);
                    w.int64(ATTR.WDEV, y.i.id());
                    w.int32(ATTR.WIPHY_FREQ, y.freq);
                    w.int32(ATTR_RX_SIGNAL_DBM, @bitCast(y.signal));
                    w.attr(ATTR.FRAME, y.frame);
                    return w.end();
                }
            }.f);
            return true;
        };
        return false;
    }

    /// The joining commands and the rest the station layer does: the
    /// interface named (up where Linux asks for it), the attributes Linux
    /// requires, then the station layer's (`radio.Mlme`; a command it
    /// does not do is `EOPNOTSUPP`). Each command in a function of its
    /// own, so that this one's frame stays small on the way down.
    noinline fn stationCommand(c: *Cfg, r: Request, port: u32, out: *Out, opts: genl.AckOptions, ev: *Events) Result {
        if (r.dump) return switch (r.cmd) {
            CMD.GET_STATION => c.dumpStation(r, port, out, opts),
            CMD.GET_SURVEY => c.dumpSurvey(r, port, out, opts),
            else => .fail(E.OPNOTSUPP),
        };
        if (r.cmd == CMD.GET_WOWLAN) {
            // (No radio here wakes on wireless.)
            return switch (c.wiphyOf(r)) {
                .ok => .fail(E.OPNOTSUPP),
                .err => |e| .fail(e),
            };
        }
        const needs_up = switch (r.cmd) {
            CMD.GET_STATION, CMD.SET_STATION, CMD.GET_KEY => false,
            else => true,
        };
        const i = switch (c.ifaceOf(r, needs_up)) {
            .ok => |x| x,
            .err => |e| return .fail(e),
        };
        const w = c.wiphy(i.wiphy).?;
        const s: Sta = .{
            .r = r,
            .w = w,
            .i = i,
            .m = if (w.radio.ops.mlme) |x| x else &no_mlme,
            .station_like = i.iftype == IFTYPE.STATION or i.iftype == IFTYPE.P2P_CLIENT,
            .port = port,
        };
        // (One call through a pointer: a Debug build keeps a slot for
        // each call's result, and a result is not small.)
        const h: *const fn (*Cfg, *const Sta, *Out, *Events) Result = switch (r.cmd) {
            CMD.AUTHENTICATE => H.authenticate,
            CMD.ASSOCIATE => H.associate,
            CMD.DEAUTHENTICATE, CMD.DISASSOCIATE => H.leave,
            CMD.DISCONNECT => H.disconnect,
            CMD.NEW_KEY => H.newKey,
            CMD.SET_KEY => H.setKey,
            CMD.DEL_KEY => H.delKey,
            CMD.SET_STATION => H.setStation,
            CMD.GET_STATION => H.getStation,
            CMD.FRAME => H.mgmtTx,
            CMD.CONTROL_PORT_FRAME => H.controlPortTx,
            CMD.SET_PMKSA, CMD.DEL_PMKSA, CMD.FLUSH_PMKSA, CMD.SET_REKEY_OFFLOAD => H.other,
            else => return .fail(E.OPNOTSUPP),
        };
        return h(c, &s, out, ev);
    }

    /// The station commands, all of one type.
    const H = struct {
        fn authenticate(c: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return c.authenticate(s);
        }
        fn associate(c: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return c.associate(s);
        }
        fn leave(_: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return leaveCmd(s);
        }
        fn disconnect(_: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return disconnectCmd(s);
        }
        fn newKey(_: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return Cfg.newKey(s);
        }
        fn setKey(_: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return Cfg.setKey(s);
        }
        fn delKey(_: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return Cfg.delKey(s);
        }
        fn setStation(_: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return Cfg.setStation(s);
        }
        fn getStation(_: *Cfg, s: *const Sta, out: *Out, _: *Events) Result {
            return Cfg.getStation(s, out);
        }
        fn mgmtTx(c: *Cfg, s: *const Sta, out: *Out, ev: *Events) Result {
            return c.mgmtTx(s, out, ev);
        }
        fn controlPortTx(_: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return Cfg.controlPortTx(s);
        }
        fn other(_: *Cfg, s: *const Sta, _: *Out, _: *Events) Result {
            return otherCmd(s);
        }
    };

    /// A station command's request, its interface and wiphy, and what
    /// the radio's station layer does.
    const Sta = struct {
        r: Request,
        w: *Wiphy,
        i: *Iface,
        m: *const radio.Mlme,
        station_like: bool,
        port: u32,
    };
    const no_mlme: radio.Mlme = .{};

    /// `DEAUTHENTICATE`, `DISASSOCIATE`.
    fn leaveCmd(s: *const Sta) Result {
        const r = s.r;
        const i = s.i;
        const mac = r.get(ATTR.MAC) orelse return .fail(E.INVAL);
        const reason_attr = r.get(ATTR.REASON_CODE) orelse return .fail(E.INVAL);
        const reason = genl.u16Of(reason_attr);
        if (reason == 0) return .bad(r, E.INVAL, reason_attr, "Invalid reason code");
        const f = s.m.deauth orelse return .fail(E.OPNOTSUPP);
        if (!s.station_like) return .fail(E.OPNOTSUPP);
        const local = r.get(ATTR.LOCAL_STATE_CHANGE) != null;
        const disassoc = r.cmd == CMD.DISASSOCIATE;
        // (cfg80211: disassociating needs the connection; a local
        // deauthentication of another BSS is nothing.)
        const ours = i.connected and std.mem.eql(u8, &i.bssid, mac[0..6]);
        if (disassoc and !ours) return .fail(E.NOTCONN);
        if (local and !disassoc and !ours) return .{};
        f(s.w.radio.ctx, i.ifindex, mac[0..6].*, reason, local, disassoc) catch |e| return .fail(errnoOf(e));
        return .{};
    }

    /// `DISCONNECT`.
    fn disconnectCmd(s: *const Sta) Result {
        const i = s.i;
        var reason: u16 = 3; // WLAN_REASON_DEAUTH_LEAVING
        if (s.r.get(ATTR.REASON_CODE)) |d| {
            reason = genl.u16Of(d);
            if (reason == 0) return .fail(E.INVAL);
        }
        if (!s.station_like) return .fail(E.OPNOTSUPP);
        if (i.conn_owner != 0 and i.conn_owner != s.port) return .fail(E.PERM);
        const f = s.m.deauth orelse return .fail(E.OPNOTSUPP);
        if (!i.connected) return .fail(E.NOTCONN);
        f(s.w.radio.ctx, i.ifindex, i.bssid, reason, false, false) catch |e| return .fail(errnoOf(e));
        return .{};
    }

    /// `SET_KEY`: the default key named. (Which key sends is the station
    /// layer's own choice: the pairwise key, as there is one peer.)
    fn setKey(s: *const Sta) Result {
        const k = parseKey(s.r) catch return .fail(E.INVAL);
        if (!k.default and !k.default_mgmt) return .fail(E.INVAL);
        const idx = k.idx orelse return .fail(E.INVAL);
        if (k.default and idx > 3) return .fail(E.INVAL);
        if (k.default_mgmt and (idx < 4 or idx > 5)) return .fail(E.INVAL);
        if (s.m.add_key == null) return .fail(E.OPNOTSUPP);
        if (!s.i.connected) return .fail(E.NOLINK);
        return .{};
    }

    /// `DEL_KEY`.
    fn delKey(s: *const Sta) Result {
        const k = parseKey(s.r) catch return .fail(E.INVAL);
        const idx = k.idx orelse 0;
        if (idx > 7) return .fail(E.INVAL);
        const mac: ?radio.Addr = if (s.r.get(ATTR.MAC)) |d| d[0..6].* else null;
        const f = s.m.del_key orelse return .fail(E.OPNOTSUPP);
        if (!s.i.connected) return .fail(E.NOLINK);
        f(s.w.radio.ctx, s.i.ifindex, idx, mac) catch |e| return .fail(errnoOf(e));
        return .{};
    }

    /// `GET_STATION` of one station: `NEW_STATION` back.
    fn getStation(s: *const Sta, out: *Out) Result {
        const mac = s.r.get(ATTR.MAC) orelse return .fail(E.INVAL);
        const f = s.m.station orelse return .fail(E.OPNOTSUPP);
        const info = f(s.w.radio.ctx, s.i.ifindex, mac[0..6].*) orelse return .fail(E.NOENT);
        const Ctx = struct { i: *const Iface, mac: radio.Addr, info: radio.StationInfo, seq: u32, port: u32 };
        if (!out.putAlone(genl.REPLYSIZE, Ctx{ .i = s.i, .mac = mac[0..6].*, .info = info, .seq = s.r.seq(), .port = s.port }, struct {
            fn g(x: Ctx, wr: *Writer) bool {
                return writeStation(wr, x.i, x.mac, &x.info, 0, x.seq, x.port);
            }
        }.g)) return .fail(E.NOBUFS);
        return .{};
    }

    /// `CONTROL_PORT_FRAME`: a frame of the control port sent.
    fn controlPortTx(s: *const Sta) Result {
        const r = s.r;
        if (!s.w.radio.desc.extFeature(EXT_FEATURE_CONTROL_PORT_OVER_NL80211)) return .fail(E.OPNOTSUPP);
        const f = s.m.control_port_tx orelse return .fail(E.OPNOTSUPP);
        const payload = r.get(ATTR.FRAME) orelse return .fail(E.INVAL);
        const dest = r.get(ATTR.MAC) orelse return .fail(E.INVAL);
        const proto = r.get(ATTR.CONTROL_PORT_ETHERTYPE) orelse return .fail(E.INVAL);
        if (!s.station_like) return .fail(E.OPNOTSUPP);
        if (!s.i.connected) return .fail(E.NOTCONN);
        const req: radio.ControlPortTx = .{
            .ifindex = s.i.ifindex,
            .dest = dest[0..6].*,
            .ethertype = genl.u16Of(proto),
            .unencrypted = r.get(ATTR.CONTROL_PORT_NO_ENCRYPT) != null,
            .payload = payload,
        };
        f(s.w.radio.ctx, &req) catch |e| return .fail(errnoOf(e));
        return .{};
    }

    /// `SET_PMKSA`, `DEL_PMKSA`, `FLUSH_PMKSA`, `SET_REKEY_OFFLOAD`: no
    /// radio here keeps PMKSAs or rekeys of its own (the supplicant does,
    /// as with mac80211), so after the checks Linux makes, `EOPNOTSUPP`.
    fn otherCmd(s: *const Sta) Result {
        const r = s.r;
        switch (r.cmd) {
            CMD.SET_PMKSA => {
                if (r.get(ATTR.PMKID) == null) return .fail(E.INVAL);
                if (r.get(ATTR.MAC) == null and r.get(ATTR.SSID) == null) return .fail(E.INVAL);
            },
            CMD.SET_REKEY_OFFLOAD => {
                if (r.get(ATTR.REKEY_DATA) == null) return .fail(E.INVAL);
                if (!s.i.connected) return .fail(E.NOTCONN);
            },
            else => {},
        }
        return .fail(E.OPNOTSUPP);
    }

    /// The BSS a request names, as cfg80211 finds it in the scan results
    /// (`cfg80211_get_bss`): by its address and channel, and its SSID.
    fn findBss(c: *Cfg, wiphy_idx: u32, bssid: []const u8, freq: u32, ssid: []const u8) ?*Bss {
        for (&c.bss) |*s| {
            const b = if (s.*) |*x| x else continue;
            if (b.wiphy != wiphy_idx or b.freq != freq or !std.mem.eql(u8, &b.bssid, bssid[0..6])) continue;
            if (ssidOf(b.ies)) |have| if (!std.mem.eql(u8, have, ssid)) continue;
            return b;
        }
        return null;
    }

    /// `AUTHENTICATE` (`nl80211_authenticate`).
    fn authenticate(c: *Cfg, s: *const Sta) Result {
        return .fail(c.authenticateErrno(s));
    }

    /// (Its checks and its call, as an errno, which keeps the frame of the
    /// request's way down small.)
    fn authenticateErrno(c: *Cfg, s: *const Sta) u16 {
        const r = s.r;
        const w = s.w;
        const i = s.i;
        const m = s.m;
        const station_like = s.station_like;
        inline for (.{ ATTR.MAC, ATTR.AUTH_TYPE, ATTR.SSID, ATTR.WIPHY_FREQ }) |k| if (r.get(k) == null) return (E.INVAL);
        const f = m.auth orelse return (E.OPNOTSUPP);
        if (!station_like) return (E.OPNOTSUPP);
        const freq = genl.u32Of(r.get(ATTR.WIPHY_FREQ).?);
        const ch = w.radio.desc.channel(freq) orelse return (E.INVAL);
        if (ch.flags & radio.Channel.DISABLED != 0) return (E.INVAL);
        const auth_type = genl.u32Of(r.get(ATTR.AUTH_TYPE).?);
        if (auth_type > AUTHTYPE_MAX) return (E.INVAL);
        // (`nl80211_valid_auth_type`: SAE only with a radio that does it.)
        if (auth_type == AUTHTYPE_SAE and w.radio.desc.features & FEATURE.SAE == 0) return (E.INVAL);
        const data = r.get(ATTR.AUTH_DATA);
        if (auth_type == AUTHTYPE_SAE and data == null) return (E.INVAL);
        if (data) |d| {
            if (auth_type != AUTHTYPE_SAE) return (E.INVAL);
            if (d.len < 4) return (E.INVAL);
        }
        const bssid = r.get(ATTR.MAC).?;
        const ssid = r.get(ATTR.SSID).?;
        if (i.connected and std.mem.eql(u8, &i.bssid, bssid[0..6])) return (E.ALREADY);
        _ = c.findBss(w.idx, bssid, freq, ssid) orelse return (E.NOENT);
        const req: radio.AuthRequest = .{
            .ifindex = i.ifindex,
            .bssid = bssid[0..6].*,
            .freq = freq,
            .ssid = ssid,
            .auth_type = auth_type,
            .ie = r.get(ATTR.IE) orelse &.{},
            .auth_data = data orelse &.{},
        };
        f(w.radio.ctx, &req) catch |e| return (errnoOf(e));
        return 0;
    }

    /// `ASSOCIATE` (`nl80211_associate`, `nl80211_crypto_settings`).
    fn associate(c: *Cfg, s: *const Sta) Result {
        return .fail(c.associateErrno(s));
    }

    fn associateErrno(c: *Cfg, s: *const Sta) u16 {
        var req: radio.AssocRequest = undefined;
        const e = c.associateChecked(s, &req);
        if (e != 0) return e;
        s.m.assoc.?(s.w.radio.ctx, &req) catch |x| return errnoOf(x);
        if (req.owner_port != 0) s.i.conn_owner = s.port;
        return 0;
    }

    /// `associateErrno`'s checks and its request, in a frame that is
    /// gone before the station layer is called.
    noinline fn associateChecked(c: *Cfg, s: *const Sta, out: *radio.AssocRequest) u16 {
        const r = s.r;
        const w = s.w;
        const i = s.i;
        const m = s.m;
        const port = s.port;
        const station_like = s.station_like;
        if (i.conn_owner != 0 and i.conn_owner != port) return (E.PERM);
        inline for (.{ ATTR.MAC, ATTR.SSID, ATTR.WIPHY_FREQ }) |k| if (r.get(k) == null) return (E.INVAL);
        if (m.assoc == null or !station_like) return (E.OPNOTSUPP);
        const d = w.radio.desc;
        const freq = genl.u32Of(r.get(ATTR.WIPHY_FREQ).?);
        const ch = d.channel(freq) orelse return (E.INVAL);
        if (ch.flags & radio.Channel.DISABLED != 0) return (E.INVAL);
        var use_mfp = false;
        if (r.get(ATTR.USE_MFP)) |x| switch (genl.u32Of(x)) {
            MFP_REQUIRED => use_mfp = true,
            MFP_OPTIONAL => if (!d.extFeature(EXT_FEATURE_MFP_OPTIONAL)) return (E.OPNOTSUPP),
            else => {},
        };
        var ethertype: u16 = 0x888E;
        if (r.get(ATTR.CONTROL_PORT_ETHERTYPE)) |x| {
            ethertype = genl.u16Of(x);
            if (ethertype != 0x888E and !d.control_port_protocol) return (E.INVAL);
        }
        const over_nl80211 = r.get(ATTR.CONTROL_PORT_OVER_NL80211) != null;
        if (over_nl80211 and (m.control_port_tx == null or !d.extFeature(EXT_FEATURE_CONTROL_PORT_OVER_NL80211))) return (E.OPNOTSUPP);
        var pairwise: u32 = 0;
        if (r.get(ATTR.CIPHER_SUITES_PAIRWISE)) |x| {
            if (x.len % 4 != 0 or x.len / 4 > MAX_NR_CIPHER_SUITES) return (E.INVAL);
            var k: usize = 0;
            while (k < x.len) : (k += 4) {
                const suite = std.mem.readInt(u32, x[k..][0..4], .little);
                if (std.mem.indexOfScalar(u32, d.ciphers, suite) == null) return (E.INVAL);
                if (k == 0) pairwise = suite;
            }
        }
        var group: u32 = 0;
        if (r.get(ATTR.CIPHER_SUITE_GROUP)) |x| {
            group = genl.u32Of(x);
            if (std.mem.indexOfScalar(u32, d.ciphers, group) == null) return (E.INVAL);
        }
        if (r.get(ATTR.WPA_VERSIONS)) |x| if (genl.u32Of(x) & ~@as(u32, 7) != 0) return (E.INVAL);
        if (r.get(ATTR.AKM_SUITES)) |x| if (x.len % 4 != 0 or x.len / 4 > MAX_NR_AKM_SUITES) return (E.INVAL);
        const bssid = r.get(ATTR.MAC).?;
        const ssid = r.get(ATTR.SSID).?;
        const bss = c.findBss(w.idx, bssid, freq, ssid) orelse return (E.NOENT);
        const owner = r.get(ATTR.SOCKET_OWNER) != null;
        out.* = .{
            .ifindex = i.ifindex,
            .bssid = bssid[0..6].*,
            .freq = freq,
            .ssid = ssid,
            .ie = r.get(ATTR.IE) orelse &.{},
            .use_mfp = use_mfp,
            .control_port = r.get(ATTR.CONTROL_PORT) != null,
            .control_port_ethertype = ethertype,
            .control_port_over_nl80211 = over_nl80211,
            .owner_port = if (owner) port else 0,
            .pairwise = pairwise,
            .group = group,
            .privacy = bss.capability & 0x0010 != 0,
            .bss_ies = bss.ies,
            .beacon_interval = bss.beacon_interval,
        };
        return 0;
    }

    /// `NEW_KEY` (`nl80211_new_key`, `cfg80211_validate_key_settings`).
    fn newKey(s: *const Sta) Result {
        if (parseKey(s.r)) |k| {
            if (k.data == null) return .failMsg(E.INVAL, "no key");
        } else |_| {}
        return .fail(newKeyErrno(s));
    }

    fn newKeyErrno(s: *const Sta) u16 {
        const r = s.r;
        const w = s.w;
        const i = s.i;
        const m = s.m;
        const k = parseKey(r) catch return (E.INVAL);
        const data = k.data orelse return E.INVAL;
        const mac: ?radio.Addr = if (r.get(ATTR.MAC)) |d| d[0..6].* else null;
        const kind: u32 = k.kind orelse (if (mac != null) @as(u32, KEYTYPE_PAIRWISE) else KEYTYPE_GROUP);
        if (kind != KEYTYPE_PAIRWISE and kind != KEYTYPE_GROUP) return (E.INVAL);
        const f = m.add_key orelse return (E.OPNOTSUPP);
        const pairwise = kind == KEYTYPE_PAIRWISE;
        const idx = k.idx orelse return (E.INVAL);
        const suite = k.cipher orelse return (E.INVAL);
        if (pairwise and mac == null) return (E.INVAL);
        if (!pairwise and mac != null) return (E.INVAL);
        if (std.mem.indexOfScalar(u32, w.radio.desc.ciphers, suite) == null) return (E.INVAL);
        const want: usize = switch (suite) {
            radio.CIPHER_CCMP, radio.CIPHER_GCMP, radio.CIPHER_BIP_CMAC_128, radio.CIPHER_BIP_GMAC_128 => 16,
            radio.CIPHER_CCMP_256, radio.CIPHER_GCMP_256, radio.CIPHER_BIP_GMAC_256, radio.CIPHER_BIP_CMAC_256 => 32,
            else => return (E.INVAL),
        };
        if (data.len != want) return (E.INVAL);
        if (k.seq) |q| if (q.len > 6) return (E.INVAL);
        const integrity = switch (suite) {
            radio.CIPHER_BIP_CMAC_128, radio.CIPHER_BIP_GMAC_128, radio.CIPHER_BIP_GMAC_256, radio.CIPHER_BIP_CMAC_256 => true,
            else => false,
        };
        if (integrity) {
            if (pairwise or idx < 4 or idx > 5) return (E.INVAL);
        } else if (pairwise) {
            if (idx != 0) return (E.INVAL);
        } else if (idx > 3) return (E.INVAL);
        if (!i.connected) return (E.NOLINK);
        const req: radio.KeyRequest = .{ .ifindex = i.ifindex, .idx = idx, .cipher = suite, .data = data, .seq = k.seq orelse &.{}, .mac = mac, .pairwise = pairwise };
        f(w.radio.ctx, &req) catch |e| return (errnoOf(e));
        return 0;
    }

    /// `SET_STATION` on a station's interface: only the AP's authorized
    /// flag may change (`cfg80211_check_station_change` for
    /// `CFG80211_STA_AP_STA`).
    fn setStation(s: *const Sta) Result {
        const r = s.r;
        const w = s.w;
        const i = s.i;
        const m = s.m;
        const mac = r.get(ATTR.MAC) orelse return .fail(E.INVAL);
        var mask: u32 = 0;
        var set: u32 = 0;
        if (r.get(ATTR.STA_FLAGS2)) |d| {
            mask = std.mem.readInt(u32, d[0..4], .little);
            set = std.mem.readInt(u32, d[4..8], .little) & mask;
        } else if (r.get(ATTR.STA_FLAGS)) |nest| {
            var it: genl.Attrs = .{ .bytes = nest };
            while (it.next()) |a| {
                if (a.type == 0 or a.type > 8) return .fail(E.INVAL);
                mask |= @as(u32, 1) << @intCast(a.type);
                set |= @as(u32, 1) << @intCast(a.type);
            }
        }
        if (mask & 1 != 0) return .fail(E.INVAL);
        const f = m.authorize orelse return .fail(E.OPNOTSUPP);
        if (i.iftype != IFTYPE.STATION and i.iftype != IFTYPE.P2P_CLIENT) return .fail(E.OPNOTSUPP);
        if (mask & ~(@as(u32, 1) << STA_FLAG_AUTHORIZED) != 0) return .fail(E.INVAL);
        if (mask == 0) return .{};
        f(w.radio.ctx, i.ifindex, mac[0..6].*, set & (@as(u32, 1) << STA_FLAG_AUTHORIZED) != 0) catch |e| return .fail(errnoOf(e));
        return .{};
    }

    /// `FRAME`: a management frame sent as it is (`nl80211_tx_mgmt`),
    /// answered with its cookie unless no answer is wanted, and its
    /// status told on `mlme` (`FRAME_TX_STATUS`; a frame sent is taken
    /// as acknowledged).
    fn mgmtTx(c: *Cfg, s: *const Sta, out: *Out, ev: *Events) Result {
        const r = s.r;
        const w = s.w;
        const i = s.i;
        const m = s.m;
        const port = s.port;
        const f = r.get(ATTR.FRAME) orelse return .fail(E.INVAL);
        switch (i.iftype) {
            IFTYPE.STATION, IFTYPE.ADHOC, IFTYPE.P2P_CLIENT, IFTYPE.AP, 4, 7, 9, IFTYPE.P2P_DEVICE => {},
            else => return .fail(E.OPNOTSUPP),
        }
        const send = m.mgmt_tx orelse return .fail(E.OPNOTSUPP);
        var freq: u32 = 0;
        if (r.get(ATTR.WIPHY_FREQ)) |d| {
            freq = genl.u32Of(d);
            const ch = w.radio.desc.channel(freq) orelse return .fail(E.INVAL);
            if (ch.flags & radio.Channel.DISABLED != 0) return .fail(E.INVAL);
        }
        if (f.len < 24 + 1) return .fail(E.INVAL);
        const fc = std.mem.readInt(u16, f[0..2], .little);
        if (fc & FCTL_FTYPE != FTYPE_MGMT) return .fail(E.INVAL);
        const stype = (fc & FCTL_STYPE) >> 4;
        if (w.radio.desc.mgmt_tx[i.iftype] & (@as(u16, 1) << @intCast(stype)) == 0) return .fail(E.INVAL);
        send(w.radio.ctx, i.ifindex, freq, f) catch |e| return .fail(errnoOf(e));
        c.next_cookie +%= 1;
        const cookie = c.next_cookie;
        if (r.get(ATTR.DONT_WAIT_FOR_ACK) == null) {
            const Ctx = struct { cookie: u64, seq: u32, port: u32 };
            if (!out.putAlone(genl.REPLYSIZE, Ctx{ .cookie = cookie, .seq = r.seq(), .port = port }, struct {
                fn g(x: Ctx, wr: *Writer) bool {
                    wr.begin(FAMILY_ID, 0, x.seq, x.port, CMD.FRAME, VERSION);
                    wr.int64(ATTR.COOKIE, x.cookie);
                    return wr.end();
                }
            }.g)) return .fail(E.NOBUFS);
            const Status = struct { w: *const Wiphy, i: *const Iface, frame: []const u8, cookie: u64 };
            ev.emit(GROUP_MLME, 0, Status{ .w = w, .i = i, .frame = f, .cookie = cookie }, struct {
                fn g(x: Status, wr: *Writer) bool {
                    wr.begin(FAMILY_ID, 0, 0, 0, CMD.FRAME_TX_STATUS, VERSION);
                    wr.int32(ATTR.WIPHY, x.w.idx);
                    wr.int32(ATTR.IFINDEX, x.i.ifindex);
                    wr.int64(ATTR.WDEV, x.i.id());
                    wr.attr(ATTR.FRAME, x.frame);
                    wr.int64(ATTR.COOKIE, x.cookie);
                    wr.flag(ATTR.ACK);
                    return wr.end();
                }
            }.g);
        }
        return .{};
    }

    /// `GET_STATION`'s dump: the AP of an interface that is associated.
    fn dumpStation(c: *Cfg, r: Request, port: u32, out: *Out, opts: genl.AckOptions) Result {
        const i = switch (c.ifaceOf(r, false)) {
            .ok => |x| x,
            .err => |e| {
                out.done(r.message, e, port, opts, .{});
                return .{ .dumped = true };
            },
        };
        const w = c.wiphy(i.wiphy).?;
        const m: radio.Mlme = if (w.radio.ops.mlme) |x| x.* else .{};
        const f = m.station orelse {
            out.done(r.message, E.OPNOTSUPP, port, opts, .{});
            return .{ .dumped = true };
        };
        if (i.connected) if (f(w.radio.ctx, i.ifindex, i.bssid)) |info| {
            const Ctx = struct { i: *const Iface, info: radio.StationInfo, seq: u32, port: u32 };
            _ = out.put(Ctx{ .i = i, .info = info, .seq = r.seq(), .port = port }, struct {
                fn g(x: Ctx, wr: *Writer) bool {
                    return writeStation(wr, x.i, x.i.bssid, &x.info, genl.NLM_F_MULTI, x.seq, x.port);
                }
            }.g);
        };
        out.done(r.message, 0, port, opts, .{});
        return .{ .dumped = true };
    }

    /// `GET_SURVEY`'s dump: no radio here measures its channels.
    fn dumpSurvey(c: *Cfg, r: Request, port: u32, out: *Out, opts: genl.AckOptions) Result {
        const e: u16 = switch (c.ifaceOf(r, false)) {
            .ok => E.OPNOTSUPP,
            .err => |x| x,
        };
        out.done(r.message, e, port, opts, .{});
        return .{ .dumped = true };
    }

    // What the station layer tells (from its own thread).

    /// A management frame of a join (`AUTHENTICATE`, `ASSOCIATE`,
    /// `DEAUTHENTICATE`, `DISASSOCIATE`), received or sent, to `mlme`
    /// (`nl80211_send_mlme_event`); with the request's elements for an
    /// association.
    pub fn mlmeFrame(c: *Cfg, ifindex: u32, cmd: u8, f: []const u8, req_ie: []const u8, ev: *Events) void {
        const i = c.iface(ifindex) orelse return;
        const Ctx = struct { i: *const Iface, cmd: u8, frame: []const u8, req_ie: []const u8 };
        ev.emit(GROUP_MLME, 0, Ctx{ .i = i, .cmd = cmd, .frame = f, .req_ie = req_ie }, struct {
            fn g(x: Ctx, wr: *Writer) bool {
                wr.begin(FAMILY_ID, 0, 0, 0, x.cmd, VERSION);
                wr.int32(ATTR.WIPHY, x.i.wiphy);
                wr.int32(ATTR.IFINDEX, x.i.ifindex);
                wr.attr(ATTR.FRAME, x.frame);
                if (x.req_ie.len != 0) wr.attr(ATTR.REQ_IE, x.req_ie);
                return wr.end();
            }
        }.g);
    }

    /// No answer from `bssid` to an authentication or association
    /// (`nl80211_send_mlme_timeout`).
    pub fn mlmeTimeout(c: *Cfg, ifindex: u32, cmd: u8, bssid: radio.Addr, ev: *Events) void {
        const i = c.iface(ifindex) orelse return;
        const Ctx = struct { i: *const Iface, cmd: u8, bssid: radio.Addr };
        ev.emit(GROUP_MLME, 0, Ctx{ .i = i, .cmd = cmd, .bssid = bssid }, struct {
            fn g(x: Ctx, wr: *Writer) bool {
                wr.begin(FAMILY_ID, 0, 0, 0, x.cmd, VERSION);
                wr.int32(ATTR.WIPHY, x.i.wiphy);
                wr.int32(ATTR.IFINDEX, x.i.ifindex);
                wr.flag(ATTR.TIMED_OUT);
                wr.attr(ATTR.MAC, &x.bssid);
                return wr.end();
            }
        }.g);
        if (cmd == CMD.ASSOCIATE) i.conn_owner = 0;
    }

    /// An association's outcome (`nl80211_send_connect_result`): with
    /// status 0 the interface is connected to `bssid`.
    pub fn connectResult(c: *Cfg, ifindex: u32, bssid: radio.Addr, status: u16, req_ie: []const u8, resp_ie: []const u8, ev: *Events) void {
        const i = c.iface(ifindex) orelse return;
        if (status == 0) {
            i.connected = true;
            i.bssid = bssid;
        } else i.conn_owner = 0;
        defer if (status == 0) c.countryHint(i, bssid, ev);
        const Ctx = struct { i: *const Iface, bssid: radio.Addr, status: u16, req_ie: []const u8, resp_ie: []const u8 };
        ev.emit(GROUP_MLME, 0, Ctx{ .i = i, .bssid = bssid, .status = status, .req_ie = req_ie, .resp_ie = resp_ie }, struct {
            fn g(x: Ctx, wr: *Writer) bool {
                wr.begin(FAMILY_ID, 0, 0, 0, CMD.CONNECT, VERSION);
                wr.int32(ATTR.WIPHY, x.i.wiphy);
                wr.int32(ATTR.IFINDEX, x.i.ifindex);
                wr.attr(ATTR.MAC, &x.bssid);
                wr.int16(ATTR.STATUS_CODE, x.status);
                if (x.req_ie.len != 0) wr.attr(ATTR.REQ_IE, x.req_ie);
                if (x.resp_ie.len != 0) wr.attr(ATTR.RESP_IE, x.resp_ie);
                return wr.end();
            }
        }.g);
    }

    /// The Country element of the access point `i` joined, as its BSS
    /// was heard (`regulatory_hint_country_ie`): the domain narrowed to
    /// what it and the database's rules for its country allow, never
    /// widened.
    fn countryHint(c: *Cfg, i: *const Iface, bssid: radio.Addr, ev: *Events) void {
        const b = for (&c.bss) |*s| {
            if (s.*) |*x| if (x.wiphy == i.wiphy and std.mem.eql(u8, &x.bssid, &bssid)) break x;
        } else return;
        var at: usize = 0;
        while (at + 2 <= b.ies.len) {
            const len = b.ies[at + 1];
            if (at + 2 + len > b.ies.len) return;
            if (b.ies[at] == ELEMENT_COUNTRY) {
                var d: regdom.Domain = undefined;
                if (!regdom.narrow(&d, &c.reg, b.ies[at + 2 ..][0..len])) return;
                c.setReg(d, regdom.INITIATOR_COUNTRY_IE, ev);
                return;
            }
            at += 2 + len;
        }
    }

    /// The connection is over (`nl80211_send_disconnected`).
    pub fn disconnected(c: *Cfg, ifindex: u32, reason: u16, by_ap: bool, ev: *Events) void {
        const i = c.iface(ifindex) orelse return;
        i.connected = false;
        i.conn_owner = 0;
        // What an access point's Country element narrowed is the
        // program's (or the world's) again once no station is connected
        // (`restore_regulatory_settings`).
        defer {
            const still = for (c.ifaces) |x| {
                if (x != null and x.?.connected) break true;
            } else false;
            if (!still) c.setReg(c.user_reg, regdom.INITIATOR_CORE, ev);
        }
        const Ctx = struct { i: *const Iface, reason: u16, by_ap: bool };
        ev.emit(GROUP_MLME, 0, Ctx{ .i = i, .reason = reason, .by_ap = by_ap }, struct {
            fn g(x: Ctx, wr: *Writer) bool {
                wr.begin(FAMILY_ID, 0, 0, 0, CMD.DISCONNECT, VERSION);
                wr.int32(ATTR.WIPHY, x.i.wiphy);
                wr.int32(ATTR.IFINDEX, x.i.ifindex);
                if (x.reason != 0) wr.int16(ATTR.REASON_CODE, x.reason);
                if (x.by_ap) wr.flag(ATTR.DISCONNECTED_BY_AP);
                return wr.end();
            }
        }.g);
    }

    /// A frame of the control port to the socket that owns the
    /// connection (`__nl80211_rx_control_port`); false if none does.
    pub fn controlPortRx(c: *Cfg, ifindex: u32, src: radio.Addr, ethertype: u16, unencrypted: bool, payload: []const u8, ev: *Events) bool {
        const i = c.iface(ifindex) orelse return false;
        if (i.conn_owner == 0) return false;
        const Ctx = struct { i: *const Iface, src: radio.Addr, ethertype: u16, unencrypted: bool, payload: []const u8 };
        ev.emit(0, i.conn_owner, Ctx{ .i = i, .src = src, .ethertype = ethertype, .unencrypted = unencrypted, .payload = payload }, struct {
            fn g(x: Ctx, wr: *Writer) bool {
                wr.begin(FAMILY_ID, 0, 0, 0, CMD.CONTROL_PORT_FRAME, VERSION);
                wr.int32(ATTR.IFINDEX, x.i.ifindex);
                wr.int64(ATTR.WDEV, x.i.id());
                wr.attr(ATTR.MAC, &x.src);
                wr.int16(ATTR.CONTROL_PORT_ETHERTYPE, x.ethertype);
                if (x.unencrypted) wr.flag(ATTR.CONTROL_PORT_NO_ENCRYPT);
                wr.attr(ATTR.FRAME, x.payload);
                return wr.end();
            }
        }.g);
        return true;
    }
};

pub const ATTR_RX_SIGNAL_DBM = 151;
pub const EXT_FEATURE_MFP_OPTIONAL = 21;
pub const EXT_FEATURE_CONTROL_PORT_NO_PREAUTH = 42;

/// Linux's errno for what a radio or the station layer answered.
pub fn errnoOf(e: radio.Error) u16 {
    return switch (e) {
        error.Busy => E.BUSY,
        error.NotSupported => E.OPNOTSUPP,
        error.NoMemory => E.NOMEM,
        error.Invalid => E.INVAL,
        error.NotConnected => E.NOTCONN,
        error.Already => E.ALREADY,
        error.NotFound => E.NOENT,
        error.NoLink => E.NOLINK,
    };
}

/// A key as a request gives it (`nl80211_parse_key`): nested in
/// `NL80211_ATTR_KEY`, or in the old way, at the top.
pub const KeyArgs = struct {
    data: ?[]const u8 = null,
    idx: ?u8 = null,
    cipher: ?u32 = null,
    seq: ?[]const u8 = null,
    kind: ?u32 = null,
    default: bool = false,
    default_mgmt: bool = false,
};

pub fn parseKey(r: Request) error{Invalid}!KeyArgs {
    var k: KeyArgs = .{};
    if (r.get(ATTR.KEY)) |nest| {
        var ext: genl.ExtAck = .{};
        if (genl.validate(r, nest, &key_policy, &ext) != 0) return error.Invalid;
        if (genl.find(nest, KEY.DATA)) |d| k.data = d;
        if (genl.find(nest, KEY.IDX)) |d| k.idx = genl.u8Of(d);
        if (genl.find(nest, KEY.CIPHER)) |d| k.cipher = genl.u32Of(d);
        if (genl.find(nest, KEY.SEQ)) |d| k.seq = d;
        if (genl.find(nest, KEY.TYPE)) |d| k.kind = genl.u32Of(d);
        k.default = genl.find(nest, KEY.DEFAULT) != null;
        k.default_mgmt = genl.find(nest, KEY.DEFAULT_MGMT) != null;
    } else {
        if (r.get(ATTR.KEY_DATA)) |d| k.data = d;
        if (r.get(ATTR.KEY_IDX)) |d| k.idx = genl.u8Of(d);
        if (r.get(ATTR.KEY_CIPHER)) |d| k.cipher = genl.u32Of(d);
        if (r.get(ATTR.KEY_SEQ)) |d| k.seq = d;
        if (r.get(ATTR.KEY_TYPE)) |d| k.kind = genl.u32Of(d);
        k.default = r.get(ATTR.KEY_DEFAULT) != null;
        k.default_mgmt = r.get(ATTR.KEY_DEFAULT_MGMT) != null;
    }
    if (k.default and k.default_mgmt) return error.Invalid;
    return k;
}

/// The SSID element's body among a BSS's elements, if it has one.
fn ssidOf(ies: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (at + 2 <= ies.len) {
        const len = ies[at + 1];
        if (at + 2 + len > ies.len) return null;
        if (ies[at] == 0) return ies[at + 2 ..][0..len];
        at += 2 + len;
    }
    return null;
}

/// A station as `GET_STATION` answers (`nl80211_send_station`, the
/// parts a station's AP has).
pub fn writeStation(w: *Writer, i: *const Iface, mac: radio.Addr, info: *const radio.StationInfo, flags: u16, seq: u32, port: u32) bool {
    w.begin(FAMILY_ID, flags, seq, port, CMD.NEW_STATION, VERSION);
    w.int32(ATTR.IFINDEX, i.ifindex);
    w.attr(ATTR.MAC, &mac);
    w.int32(ATTR.GENERATION, 0);
    const nest = w.open(ATTR.STA_INFO);
    w.int32(STA_INFO.CONNECTED_TIME, info.connected_s);
    w.int32(STA_INFO.INACTIVE_TIME, info.inactive_ms);
    w.int32(STA_INFO.RX_BYTES, @truncate(info.rx_bytes));
    w.int32(STA_INFO.TX_BYTES, @truncate(info.tx_bytes));
    w.int64(STA_INFO.RX_BYTES64, info.rx_bytes);
    w.int64(STA_INFO.TX_BYTES64, info.tx_bytes);
    w.int8(STA_INFO.SIGNAL, @bitCast(info.signal_dbm));
    w.int8(STA_INFO.SIGNAL_AVG, @bitCast(info.signal_avg_dbm));
    const rate = w.open(STA_INFO.TX_BITRATE);
    w.int32(RATE_INFO_BITRATE32, info.tx_rate);
    w.int16(RATE_INFO_BITRATE, info.tx_rate);
    w.close(rate);
    w.int32(STA_INFO.RX_PACKETS, info.rx_packets);
    w.int32(STA_INFO.TX_PACKETS, info.tx_packets);
    w.int32(STA_INFO.TX_FAILED, info.tx_failed);
    var mask: u32 = 0;
    var set: u32 = 0;
    const Flag = struct { bit: u5, on: bool };
    for ([_]Flag{
        .{ .bit = STA_FLAG_AUTHORIZED, .on = info.authorized },
        .{ .bit = STA_FLAG_MFP, .on = info.mfp },
        .{ .bit = STA_FLAG_AUTHENTICATED, .on = info.authenticated },
        .{ .bit = STA_FLAG_ASSOCIATED, .on = info.associated },
    }) |x| {
        mask |= @as(u32, 1) << x.bit;
        if (x.on) set |= @as(u32, 1) << x.bit;
    }
    var sf: [8]u8 = undefined;
    std.mem.writeInt(u32, sf[0..4], mask, .little);
    std.mem.writeInt(u32, sf[4..8], set, .little);
    w.attr(STA_INFO.STA_FLAGS, &sf);
    w.close(nest);
    return w.end();
}
pub const EXT_FEATURE_CONTROL_PORT_OVER_NL80211 = 26;

// Writing.

/// Where a split wiphy dump is (`struct nl80211_dump_wiphy_state`).
pub const DumpState = struct {
    split: bool = false,
    split_start: u32 = 0,
    band_start: u32 = 0,
    chan_start: u32 = 0,
};

fn notifyWiphy(c: *Cfg, w: *const Wiphy, cmd: u8, ev: *Events) void {
    const Ctx = struct { c: *Cfg, w: *const Wiphy, cmd: u8 };
    ev.emit(GROUP_CONFIG, 0, Ctx{ .c = c, .w = w, .cmd = cmd }, struct {
        fn f(x: Ctx, wr: *Writer) bool {
            var state: DumpState = .{};
            return writeWiphy(wr, x.c, x.w, x.cmd, 0, 0, 0, &state);
        }
    }.f);
}

fn notifyIface(c: *Cfg, w: *const Wiphy, i: *const Iface, cmd: u8, ev: *Events) void {
    const Ctx = struct { gen: u32, w: *const Wiphy, i: *const Iface, cmd: u8 };
    ev.emit(GROUP_CONFIG, 0, Ctx{ .gen = c.rdev_generation, .w = w, .i = i, .cmd = cmd }, struct {
        fn f(x: Ctx, wr: *Writer) bool {
            return writeIface(wr, x.gen, x.w, x.i, x.cmd, 0, 0, 0);
        }
    }.f);
}

fn putIface(out: *Out, gen: u32, w: *const Wiphy, i: *const Iface, cmd: u8, flags: u16, seq: u32, port: u32, alone: bool) bool {
    const Ctx = struct { gen: u32, w: *const Wiphy, i: *const Iface, cmd: u8, flags: u16, seq: u32, port: u32 };
    const ctx: Ctx = .{ .gen = gen, .w = w, .i = i, .cmd = cmd, .flags = flags, .seq = seq, .port = port };
    const write = struct {
        fn f(x: Ctx, wr: *Writer) bool {
            return writeIface(wr, x.gen, x.w, x.i, x.cmd, x.flags, x.seq, x.port);
        }
    }.f;
    return if (alone) out.putAlone(genl.REPLYSIZE, ctx, write) else out.put(ctx, write);
}

/// The commands a wiphy is told to have (`nl80211_add_commands_unsplit`,
/// in its order): those its radio and the station layer do.
fn writeCommands(w: *Writer, wy: *const Wiphy) void {
    var n: u16 = 0;
    const put = struct {
        fn f(wr: *Writer, k: *u16, cmd: u32) void {
            k.* += 1;
            wr.int32(k.*, cmd);
        }
    }.f;
    put(w, &n, CMD.NEW_INTERFACE);
    put(w, &n, CMD.SET_INTERFACE);
    if (wy.radio.ops.mlme) |m| {
        if (m.add_key != null) put(w, &n, CMD.NEW_KEY);
        if (m.auth != null) put(w, &n, CMD.AUTHENTICATE);
        if (m.assoc != null) put(w, &n, CMD.ASSOCIATE);
        if (m.deauth != null) put(w, &n, CMD.DEAUTHENTICATE);
        if (m.deauth != null) put(w, &n, CMD.DISASSOCIATE);
        if (m.mgmt_tx != null) put(w, &n, CMD.FRAME);
        // (cfg80211 joins over `AUTHENTICATE` and `ASSOCIATE` itself for
        // `CONNECT`; that is not done here, so it is not offered.)
        if (m.deauth != null) put(w, &n, CMD.DISCONNECT);
    }
}

/// A wiphy as `nl80211_send_wiphy` tells it: its number, name and the
/// generation, then for `NEW_WIPHY` the part `state` is at: unsplit, the
/// parts up to the feature flags in one message; split, one part a
/// message, the bands' rates and each channel a part of their own.
/// `state` is moved on; false if it did not fit (then `state` is the
/// caller's to restore).
pub fn writeWiphy(w: *Writer, c: *const Cfg, wy: *const Wiphy, cmd: u8, flags: u16, seq: u32, port: u32, state: *DumpState) bool {
    const d = wy.radio.desc;
    w.begin(FAMILY_ID, flags, seq, port, cmd, VERSION);
    w.int32(ATTR.WIPHY, wy.idx);
    var name_buf: [16]u8 = undefined;
    w.string(ATTR.WIPHY_NAME, std.fmt.bufPrint(&name_buf, "phy{d}", .{wy.idx}) catch unreachable);
    w.int32(ATTR.GENERATION, c.rdev_generation);
    if (cmd != CMD.NEW_WIPHY) return w.end();
    const split = state.split;
    var step = state.split_start;
    while (true) : (step += 1) {
        switch (step) {
            0 => {
                w.int8(ATTR.WIPHY_RETRY_SHORT, d.retry_short);
                w.int8(ATTR.WIPHY_RETRY_LONG, d.retry_long);
                w.int32(ATTR.WIPHY_FRAG_THRESHOLD, d.frag_threshold);
                w.int32(ATTR.WIPHY_RTS_THRESHOLD, d.rts_threshold);
                w.int8(ATTR.WIPHY_COVERAGE_CLASS, 0);
                w.int8(ATTR.MAX_NUM_SCAN_SSIDS, d.max_scan_ssids);
                w.int8(ATTR.MAX_NUM_SCHED_SCAN_SSIDS, 0);
                w.int16(ATTR.MAX_SCAN_IE_LEN, d.max_scan_ie_len);
                w.int16(ATTR.MAX_SCHED_SCAN_IE_LEN, 0);
                w.int8(ATTR.MAX_MATCH_SETS, 0);
            },
            1 => {
                var ciphers: [16 * 4]u8 = undefined;
                const n: usize = @min(d.ciphers.len, 16);
                for (d.ciphers[0..n], 0..) |x, k| std.mem.writeInt(u32, ciphers[k * 4 ..][0..4], x, .little);
                w.attr(ATTR.CIPHER_SUITES, ciphers[0 .. n * 4]);
                w.int8(ATTR.MAX_NUM_PMKIDS, d.max_num_pmkids);
                if (d.control_port_protocol) w.flag(ATTR.CONTROL_PORT_ETHERTYPE);
                w.int32(ATTR.WIPHY_ANTENNA_AVAIL_TX, d.available_antennas_tx);
                w.int32(ATTR.WIPHY_ANTENNA_AVAIL_RX, d.available_antennas_rx);
            },
            2 => putIftypes(w, ATTR.SUPPORTED_IFTYPES, d.interface_modes),
            3 => {
                putBands(w, c, d, state);
                if (state.band_start != 0 or state.chan_start != 0) {
                    // (More of the bands is left: this part again next.)
                    if (split) {
                        state.split_start = 3;
                        return w.end();
                    }
                }
            },
            4 => {
                const cmds = w.open(ATTR.SUPPORTED_COMMANDS);
                writeCommands(w, wy);
                w.close(cmds);
            },
            // (Remain-on-channel and off-channel sending; WoWLAN: none.)
            5, 6 => {},
            7 => {
                putIftypes(w, ATTR.SOFTWARE_IFTYPES, 0);
                w.close(w.open(ATTR.INTERFACE_COMBINATIONS));
            },
            8 => {
                var features = d.features;
                if (split) features |= FEATURE.ADVERTISE_CHAN_LIMITS;
                w.int32(ATTR.FEATURE_FLAGS, features);
                // (What follows only a program that asks for it split
                // gets.)
                state.split_start = if (split) 9 else 0;
                return w.end();
            },
            9 => {
                if (!std.mem.allEqual(u16, &d.mgmt_tx, 0) or !std.mem.allEqual(u16, &d.mgmt_rx, 0)) {
                    putFrameTypes(w, ATTR.TX_FRAME_TYPES, &d.mgmt_tx);
                    putFrameTypes(w, ATTR.RX_FRAME_TYPES, &d.mgmt_rx);
                }
                w.int32(ATTR.MAX_NUM_SCHED_SCAN_PLANS, 0);
                w.int32(ATTR.MAX_SCAN_PLAN_INTERVAL, 0);
                w.int32(ATTR.MAX_SCAN_PLAN_ITERATIONS, 0);
                w.attr(ATTR.MAC, &d.perm_addr);
            },
            // (Coalescing, vendor commands, measurements, AKMs and TID
            // configuration: none.)
            10, 11, 14, 15 => {},
            12 => w.attr(ATTR.EXT_FEATURES, &d.ext_features),
            13 => w.int32(ATTR.BANDS, 0),
            // (`NL80211_MAX_NR_AKM_SUITES`, what cfg80211 gives a wiphy
            // that says none.)
            16 => w.int16(ATTR.MAX_NUM_AKM_SUITES, 2),
            17 => {
                state.split_start = 0;
                return w.end();
            },
            else => unreachable,
        }
        if (split) {
            state.split_start = step + 1;
            return w.end();
        }
    }
}

/// `NL80211_ATTR_WIPHY_BANDS` from where `state` is (`nl80211_send_wiphy`'s
/// third part): split, a band's rates in one message and each channel in
/// one of its own; unsplit, the 2.4 and 5 GHz bands whole.
fn putBands(w: *Writer, c: *const Cfg, d: *const radio.Description, state: *DumpState) void {
    const split = state.split;
    const bands = w.open(ATTR.WIPHY_BANDS);
    var band: u32 = state.band_start;
    const limit: u32 = if (split) radio.NUM_BANDS else 3;
    while (band < limit) : (band +%= 1) {
        // (Bands past 5 GHz only for programs that ask for the split dump.)
        if (band > radio.BAND_5GHZ and !split) break;
        const sb = d.bands[band] orelse continue;
        const nest = w.open(@intCast(band));
        var freqs_now = true;
        if (state.chan_start == 0) {
            putRates(w, sb);
            state.chan_start += 1;
            if (split) freqs_now = false;
        }
        if (freqs_now) {
            const freqs = w.open(BAND_ATTR.FREQS);
            var k: u32 = state.chan_start - 1;
            while (k < sb.channels.len) : (k += 1) {
                const one = w.open(@intCast(k));
                putChannel(w, c.regulated(sb.channels[k]), split);
                w.close(one);
                if (split) break;
            }
            state.chan_start = if (k < sb.channels.len) k + 2 else 0;
            w.close(freqs);
        }
        w.close(nest);
        if (split) {
            // (Start again at this band.)
            if (state.chan_start != 0) band -%= 1;
            break;
        }
    }
    w.close(bands);
    state.band_start = if (band < radio.NUM_BANDS) band +% 1 else 0;
}

fn putIftypes(w: *Writer, kind: u16, modes: u16) void {
    const nest = w.open(kind);
    var m = modes;
    var k: u16 = 0;
    while (m != 0) : ({
        m >>= 1;
        k += 1;
    }) {
        if (m & 1 != 0) w.flag(k);
    }
    w.close(nest);
}

/// A band's rates (`nl80211_send_band_rateinfo`; no HT or VHT here).
fn putRates(w: *Writer, b: radio.Band) void {
    const rates = w.open(BAND_ATTR.RATES);
    for (b.rates, 0..) |r, k| {
        const one = w.open(@intCast(k));
        w.int32(BITRATE_ATTR.RATE, r.rate);
        if (r.short_preamble) w.flag(BITRATE_ATTR.SHORT_PREAMBLE_2GHZ);
        w.close(one);
    }
    w.close(rates);
}

/// The time a radar channel must be listened to before use, cfg80211's
/// least (`IEEE80211_DFS_MIN_CAC_TIME_MS`).
const DFS_CAC_MS = 60000;

/// A channel (`nl80211_msg_put_channel`); `large` (a split dump) with its
/// DFS state.
fn putChannel(w: *Writer, ch: radio.Channel, large: bool) void {
    w.int32(FREQUENCY_ATTR.FREQ, ch.freq);
    w.int32(FREQUENCY_ATTR.OFFSET, 0);
    if (ch.flags & radio.Channel.DISABLED != 0) w.flag(FREQUENCY_ATTR.DISABLED);
    if (ch.flags & radio.Channel.NO_IR != 0) {
        w.flag(FREQUENCY_ATTR.NO_IR);
        w.flag(FREQUENCY_ATTR.NO_IBSS);
    }
    if (ch.flags & radio.Channel.RADAR != 0) {
        w.flag(FREQUENCY_ATTR.RADAR);
        if (large) {
            w.int32(FREQUENCY_ATTR.DFS_STATE, 0); // NL80211_DFS_USABLE
            w.int32(FREQUENCY_ATTR.DFS_TIME, 0);
            w.int32(FREQUENCY_ATTR.DFS_CAC_TIME, DFS_CAC_MS);
        }
    }
    w.int32(FREQUENCY_ATTR.MAX_TX_POWER, @as(u32, ch.max_power) * 100);
}

/// The management frames sent or taken, per interface type
/// (`nl80211_send_mgmt_stypes`).
fn putFrameTypes(w: *Writer, kind: u16, types: *const [IFTYPE.COUNT]u16) void {
    const all = w.open(kind);
    for (types, 0..) |t, ift| {
        const one = w.open(@intCast(ift));
        var m = t;
        var k: u16 = 0;
        while (m != 0) : ({
            m >>= 1;
            k += 1;
        }) {
            if (m & 1 != 0) w.int16(ATTR.FRAME_TYPE, (k << 4) | FTYPE_MGMT);
        }
        w.close(one);
    }
    w.close(all);
}

/// An interface (`nl80211_send_iface`): its number and name, wiphy, type,
/// identifier, address, the generation and whether it has four addresses.
pub fn writeIface(w: *Writer, rdev_generation: u32, wy: *const Wiphy, i: *const Iface, cmd: u8, flags: u16, seq: u32, port: u32) bool {
    w.begin(FAMILY_ID, flags, seq, port, cmd, VERSION);
    w.int32(ATTR.IFINDEX, i.ifindex);
    w.string(ATTR.IFNAME, i.nameOf());
    w.int32(ATTR.WIPHY, wy.idx);
    w.int32(ATTR.IFTYPE, i.iftype);
    w.int64(ATTR.WDEV, i.id());
    w.attr(ATTR.MAC, &i.addr);
    w.int32(ATTR.GENERATION, wy.devlist_generation ^ (rdev_generation << 2));
    w.int8(ATTR.@"4ADDR", 0);
    return w.end();
}

/// A scan's event (`nl80211_prep_scan_msg`): the wiphy, interface and
/// identifier, then what was asked: the SSIDs and frequencies nested by
/// their index from 0, the elements, the flags.
pub fn writeScanEvent(w: *Writer, wy: *const Wiphy, i: *const Iface, s: *const ScanState, cmd: u8) bool {
    w.begin(FAMILY_ID, 0, 0, 0, cmd, VERSION);
    w.int32(ATTR.WIPHY, wy.idx);
    w.int32(ATTR.IFINDEX, i.ifindex);
    w.int64(ATTR.WDEV, i.id());
    const ssids = w.open(ATTR.SCAN_SSIDS);
    for (0..s.n_ssids) |k| w.attr(@intCast(k), s.ssids[k][0..s.ssid_lens[k]]);
    w.close(ssids);
    const freqs = w.open(ATTR.SCAN_FREQUENCIES);
    for (s.freqs[0..s.n_freqs], 0..) |f, k| w.int32(@intCast(k), f);
    w.close(freqs);
    if (s.ie_len != 0) w.attr(ATTR.IE, s.ie[0..s.ie_len]);
    if (s.flags != 0) w.int32(ATTR.SCAN_FLAGS, s.flags);
    return w.end();
}

/// A BSS of a scan dump (`nl80211_send_bss`).
pub fn writeBss(w: *Writer, wy: *const Wiphy, i: *const Iface, b: *const Bss, seq: u32, port: u32, now: u64) bool {
    w.begin(FAMILY_ID, genl.NLM_F_MULTI, seq, port, CMD.NEW_SCAN_RESULTS, VERSION);
    w.int32(ATTR.GENERATION, wy.bss_generation);
    w.int32(ATTR.IFINDEX, i.ifindex);
    w.int64(ATTR.WDEV, i.id());
    const nest = w.open(ATTR.BSS);
    if (!std.mem.allEqual(u8, &b.bssid, 0)) w.attr(BSS.BSSID, &b.bssid);
    if (b.probe_response) w.flag(BSS.PRESP_DATA);
    w.int64(BSS.TSF, b.tsf);
    if (b.ies.len != 0) w.attr(BSS.INFORMATION_ELEMENTS, b.ies);
    if (!b.probe_response) {
        // (Heard in a beacon: the same elements, as beacon data.)
        w.int64(BSS.BEACON_TSF, b.tsf);
        if (b.ies.len != 0) w.attr(BSS.BEACON_IES, b.ies);
    }
    if (b.beacon_interval != 0) w.int16(BSS.BEACON_INTERVAL, b.beacon_interval);
    w.int16(BSS.CAPABILITY, b.capability);
    w.int32(BSS.FREQUENCY, b.freq);
    w.int32(BSS.FREQUENCY_OFFSET, 0);
    w.int32(BSS.SEEN_MS_AGO, @intCast(@min((now -| b.ts) / std.time.ns_per_ms, std.math.maxInt(u32))));
    if (b.ts != 0) w.int64(BSS.LAST_SEEN_BOOTTIME, b.ts);
    w.int32(BSS.SIGNAL_MBM, @bitCast(b.signal_mbm));
    w.int32(BSS.USE_FOR, BSS.USE_FOR_NORMAL);
    w.close(nest);
    return w.end();
}

/// The element of a Country (802.11d) in a beacon.
const ELEMENT_COUNTRY = 7;

const RegCtx = struct { d: *const regdom.Domain, seq: u32, port: u32, flags: u16 };

fn writeRegCtx(x: RegCtx, w: *Writer) bool {
    return writeReg(w, x.d, x.flags, x.seq, x.port);
}

/// The regulatory domain `d` (`nl80211_get_reg_do`, `nl80211_put_regdom`):
/// its country, its DFS region when it has one, its rules nested from 0.
pub fn writeReg(w: *Writer, d: *const regdom.Domain, flags: u16, seq: u32, port: u32) bool {
    w.begin(FAMILY_ID, flags, seq, port, CMD.GET_REG, VERSION);
    w.string(ATTR.REG_ALPHA2, &d.alpha2);
    if (d.dfs_region != 0) w.int8(ATTR_DFS_REGION, d.dfs_region);
    const rules = w.open(ATTR.REG_RULES);
    for (d.rules(), 0..) |r, k| {
        const one = w.open(@intCast(k));
        w.int32(REG_RULE.FLAGS, r.flags);
        w.int32(REG_RULE.FREQ_RANGE_START, r.start);
        w.int32(REG_RULE.FREQ_RANGE_END, r.end);
        w.int32(REG_RULE.FREQ_RANGE_MAX_BW, r.max_bw);
        w.int32(REG_RULE.POWER_RULE_MAX_ANT_GAIN, r.ant_gain);
        w.int32(REG_RULE.POWER_RULE_MAX_EIRP, r.eirp);
        w.int32(REG_RULE.DFS_CAC_TIME, r.cac_ms);
        w.close(one);
    }
    w.close(rules);
    return w.end();
}

/// The domain changed (`nl80211_reg_change_event_fill`): who asked, its
/// kind, and its country when it is one.
pub fn writeRegChange(w: *Writer, d: *const regdom.Domain, initiator: u8) bool {
    w.begin(FAMILY_ID, 0, 0, 0, CMD.REG_CHANGE, VERSION);
    w.int8(ATTR.REG_INITIATOR, initiator);
    const kind = regdom.typeOf(d);
    w.int8(ATTR.REG_TYPE, kind);
    if (kind == regdom.TYPE_COUNTRY) w.string(ATTR.REG_ALPHA2, &d.alpha2);
    return w.end();
}

/// The families generic netlink has: the controller and `nl80211`.
pub const families = [_]*const genl.Family{ &genl.control, &family };

/// A datagram `port` sent on a generic netlink socket, each message
/// answered in turn into `out` (`netlink_rcv_skb`, `genl_rcv_msg`): to
/// the controller or to `nl80211`, then acknowledged as Linux does; what
/// the requests cause into `ev`. `now` is the boot time in ns.
pub fn batch(c: *Cfg, bytes: []const u8, who: genl.Who, port: u32, opts: genl.AckOptions, out: *Out, ev: *Events, now: u64) void {
    var it: genl.Messages = .{ .bytes = bytes };
    while (it.next()) |m| {
        const res: Result = switch (genl.route(m, &families, who)) {
            .skip => .{},
            .fail => |e| .fail(e),
            .request => |r| if (r.family == &genl.control)
                genl.controlRequest(r, &families, port, out, opts)
            else
                c.request(r, port, out, opts, ev, now),
        };
        genl.finish(out, m, res, port, opts);
    }
    out.flush();
}
