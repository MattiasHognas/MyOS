//! Host tests for generic netlink and `nl80211`
//! (`src/kernel/net/genetlink.zig`, `nl80211.zig`): the numbers against
//! Linux 6.12's `linux/nl80211.h` and `linux/genetlink.h`, the controller's
//! answers, acknowledgements with and without extended ack, the policy's
//! errors, the wiphy dump split as Linux splits it, interfaces, a scan and
//! its results, and requests cut short or mangled that never read past
//! their bytes.

const std = @import("std");
const nl = @import("nl80211");
const genl = nl.genl;
const radio = nl.radio;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualSlices = testing.expectEqualSlices;
const expectEqualStrings = testing.expectEqualStrings;

// The numbers, as Linux 6.12's headers have them.

const Pair = struct { []const u8, u64, u64 };

test "the numbers are Linux's" {
    const table = [_]Pair{
        .{ "NETLINK_GENERIC", genl.NETLINK_GENERIC, 16 },
        .{ "GENL_ID_CTRL", genl.GENL_ID_CTRL, 16 },
        .{ "GENL_START_ALLOC", genl.GENL_START_ALLOC, 19 },
        .{ "GENL_HDRLEN", genl.GENL_HDRLEN, 4 },
        .{ "GENL_NAMSIZ", genl.GENL_NAMSIZ, 16 },
        .{ "CTRL_CMD_NEWFAMILY", genl.CTRL_CMD_NEWFAMILY, 1 },
        .{ "CTRL_CMD_GETFAMILY", genl.CTRL_CMD_GETFAMILY, 3 },
        .{ "CTRL_ATTR_FAMILY_ID", genl.CTRL_ATTR_FAMILY_ID, 1 },
        .{ "CTRL_ATTR_FAMILY_NAME", genl.CTRL_ATTR_FAMILY_NAME, 2 },
        .{ "CTRL_ATTR_VERSION", genl.CTRL_ATTR_VERSION, 3 },
        .{ "CTRL_ATTR_HDRSIZE", genl.CTRL_ATTR_HDRSIZE, 4 },
        .{ "CTRL_ATTR_MAXATTR", genl.CTRL_ATTR_MAXATTR, 5 },
        .{ "CTRL_ATTR_OPS", genl.CTRL_ATTR_OPS, 6 },
        .{ "CTRL_ATTR_MCAST_GROUPS", genl.CTRL_ATTR_MCAST_GROUPS, 7 },
        .{ "CTRL_ATTR_OP_ID", genl.CTRL_ATTR_OP_ID, 1 },
        .{ "CTRL_ATTR_OP_FLAGS", genl.CTRL_ATTR_OP_FLAGS, 2 },
        .{ "CTRL_ATTR_MCAST_GRP_NAME", genl.CTRL_ATTR_MCAST_GRP_NAME, 1 },
        .{ "CTRL_ATTR_MCAST_GRP_ID", genl.CTRL_ATTR_MCAST_GRP_ID, 2 },
        .{ "GENL_ADMIN_PERM", genl.GENL_ADMIN_PERM, 1 },
        .{ "GENL_CMD_CAP_DO", genl.GENL_CMD_CAP_DO, 2 },
        .{ "GENL_CMD_CAP_DUMP", genl.GENL_CMD_CAP_DUMP, 4 },
        .{ "GENL_CMD_CAP_HASPOL", genl.GENL_CMD_CAP_HASPOL, 8 },
        .{ "GENL_UNS_ADMIN_PERM", genl.GENL_UNS_ADMIN_PERM, 16 },
        .{ "NLM_F_CAPPED", genl.NLM_F_CAPPED, 0x100 },
        .{ "NLM_F_ACK_TLVS", genl.NLM_F_ACK_TLVS, 0x200 },
        .{ "NLMSGERR_ATTR_MSG", genl.NLMSGERR_ATTR_MSG, 1 },
        .{ "NLMSGERR_ATTR_OFFS", genl.NLMSGERR_ATTR_OFFS, 2 },
        .{ "NLMSGERR_ATTR_MISS_TYPE", genl.NLMSGERR_ATTR_MISS_TYPE, 5 },
        .{ "NLMSGERR_ATTR_MISS_NEST", genl.NLMSGERR_ATTR_MISS_NEST, 6 },
        .{ "NL80211_CMD_GET_WIPHY", nl.CMD.GET_WIPHY, 1 },
        .{ "NL80211_CMD_NEW_WIPHY", nl.CMD.NEW_WIPHY, 3 },
        .{ "NL80211_CMD_DEL_WIPHY", nl.CMD.DEL_WIPHY, 4 },
        .{ "NL80211_CMD_GET_INTERFACE", nl.CMD.GET_INTERFACE, 5 },
        .{ "NL80211_CMD_SET_INTERFACE", nl.CMD.SET_INTERFACE, 6 },
        .{ "NL80211_CMD_NEW_INTERFACE", nl.CMD.NEW_INTERFACE, 7 },
        .{ "NL80211_CMD_DEL_INTERFACE", nl.CMD.DEL_INTERFACE, 8 },
        .{ "NL80211_CMD_GET_KEY", nl.CMD.GET_KEY, 9 },
        .{ "NL80211_CMD_SET_KEY", nl.CMD.SET_KEY, 10 },
        .{ "NL80211_CMD_NEW_KEY", nl.CMD.NEW_KEY, 11 },
        .{ "NL80211_CMD_DEL_KEY", nl.CMD.DEL_KEY, 12 },
        .{ "NL80211_CMD_GET_STATION", nl.CMD.GET_STATION, 17 },
        .{ "NL80211_CMD_SET_STATION", nl.CMD.SET_STATION, 18 },
        .{ "NL80211_CMD_REQ_SET_REG", nl.CMD.REQ_SET_REG, 27 },
        .{ "NL80211_CMD_GET_REG", nl.CMD.GET_REG, 31 },
        .{ "NL80211_CMD_REG_CHANGE", nl.CMD.REG_CHANGE, 36 },
        .{ "NL80211_CMD_GET_SCAN", nl.CMD.GET_SCAN, 32 },
        .{ "NL80211_CMD_TRIGGER_SCAN", nl.CMD.TRIGGER_SCAN, 33 },
        .{ "NL80211_CMD_NEW_SCAN_RESULTS", nl.CMD.NEW_SCAN_RESULTS, 34 },
        .{ "NL80211_CMD_SCAN_ABORTED", nl.CMD.SCAN_ABORTED, 35 },
        .{ "NL80211_CMD_AUTHENTICATE", nl.CMD.AUTHENTICATE, 37 },
        .{ "NL80211_CMD_ASSOCIATE", nl.CMD.ASSOCIATE, 38 },
        .{ "NL80211_CMD_DEAUTHENTICATE", nl.CMD.DEAUTHENTICATE, 39 },
        .{ "NL80211_CMD_DISASSOCIATE", nl.CMD.DISASSOCIATE, 40 },
        .{ "NL80211_CMD_CONNECT", nl.CMD.CONNECT, 46 },
        .{ "NL80211_CMD_DISCONNECT", nl.CMD.DISCONNECT, 48 },
        .{ "NL80211_CMD_REGISTER_FRAME", nl.CMD.REGISTER_FRAME, 58 },
        .{ "NL80211_CMD_FRAME", nl.CMD.FRAME, 59 },
        .{ "NL80211_CMD_GET_PROTOCOL_FEATURES", nl.CMD.GET_PROTOCOL_FEATURES, 95 },
        .{ "NL80211_CMD_ABORT_SCAN", nl.CMD.ABORT_SCAN, 114 },
        .{ "NL80211_CMD_CONTROL_PORT_FRAME", nl.CMD.CONTROL_PORT_FRAME, 129 },
        .{ "NL80211_ATTR_WIPHY", nl.ATTR.WIPHY, 1 },
        .{ "NL80211_ATTR_WIPHY_NAME", nl.ATTR.WIPHY_NAME, 2 },
        .{ "NL80211_ATTR_IFINDEX", nl.ATTR.IFINDEX, 3 },
        .{ "NL80211_ATTR_IFNAME", nl.ATTR.IFNAME, 4 },
        .{ "NL80211_ATTR_IFTYPE", nl.ATTR.IFTYPE, 5 },
        .{ "NL80211_ATTR_MAC", nl.ATTR.MAC, 6 },
        .{ "NL80211_ATTR_KEY_DATA", nl.ATTR.KEY_DATA, 7 },
        .{ "NL80211_ATTR_KEY_IDX", nl.ATTR.KEY_IDX, 8 },
        .{ "NL80211_ATTR_KEY_CIPHER", nl.ATTR.KEY_CIPHER, 9 },
        .{ "NL80211_ATTR_KEY_SEQ", nl.ATTR.KEY_SEQ, 10 },
        .{ "NL80211_ATTR_KEY_DEFAULT", nl.ATTR.KEY_DEFAULT, 11 },
        .{ "NL80211_ATTR_WIPHY_BANDS", nl.ATTR.WIPHY_BANDS, 22 },
        .{ "NL80211_ATTR_SUPPORTED_IFTYPES", nl.ATTR.SUPPORTED_IFTYPES, 32 },
        .{ "NL80211_ATTR_REG_ALPHA2", nl.ATTR.REG_ALPHA2, 33 },
        .{ "NL80211_ATTR_REG_RULES", nl.ATTR.REG_RULES, 34 },
        .{ "NL80211_ATTR_WIPHY_FREQ", nl.ATTR.WIPHY_FREQ, 38 },
        .{ "NL80211_ATTR_KEY_DEFAULT_MGMT", nl.ATTR.KEY_DEFAULT_MGMT, 40 },
        .{ "NL80211_ATTR_IE", nl.ATTR.IE, 42 },
        .{ "NL80211_ATTR_MAX_NUM_SCAN_SSIDS", nl.ATTR.MAX_NUM_SCAN_SSIDS, 43 },
        .{ "NL80211_ATTR_SCAN_FREQUENCIES", nl.ATTR.SCAN_FREQUENCIES, 44 },
        .{ "NL80211_ATTR_SCAN_SSIDS", nl.ATTR.SCAN_SSIDS, 45 },
        .{ "NL80211_ATTR_GENERATION", nl.ATTR.GENERATION, 46 },
        .{ "NL80211_ATTR_BSS", nl.ATTR.BSS, 47 },
        .{ "NL80211_ATTR_REG_INITIATOR", nl.ATTR.REG_INITIATOR, 48 },
        .{ "NL80211_ATTR_REG_TYPE", nl.ATTR.REG_TYPE, 49 },
        .{ "NL80211_ATTR_SUPPORTED_COMMANDS", nl.ATTR.SUPPORTED_COMMANDS, 50 },
        .{ "NL80211_ATTR_FRAME", nl.ATTR.FRAME, 51 },
        .{ "NL80211_ATTR_SSID", nl.ATTR.SSID, 52 },
        .{ "NL80211_ATTR_AUTH_TYPE", nl.ATTR.AUTH_TYPE, 53 },
        .{ "NL80211_ATTR_REASON_CODE", nl.ATTR.REASON_CODE, 54 },
        .{ "NL80211_ATTR_KEY_TYPE", nl.ATTR.KEY_TYPE, 55 },
        .{ "NL80211_ATTR_MAX_SCAN_IE_LEN", nl.ATTR.MAX_SCAN_IE_LEN, 56 },
        .{ "NL80211_ATTR_CIPHER_SUITES", nl.ATTR.CIPHER_SUITES, 57 },
        .{ "NL80211_ATTR_WIPHY_RETRY_SHORT", nl.ATTR.WIPHY_RETRY_SHORT, 61 },
        .{ "NL80211_ATTR_WIPHY_RETRY_LONG", nl.ATTR.WIPHY_RETRY_LONG, 62 },
        .{ "NL80211_ATTR_WIPHY_FRAG_THRESHOLD", nl.ATTR.WIPHY_FRAG_THRESHOLD, 63 },
        .{ "NL80211_ATTR_WIPHY_RTS_THRESHOLD", nl.ATTR.WIPHY_RTS_THRESHOLD, 64 },
        .{ "NL80211_ATTR_USE_MFP", nl.ATTR.USE_MFP, 66 },
        .{ "NL80211_ATTR_STA_FLAGS2", nl.ATTR.STA_FLAGS2, 67 },
        .{ "NL80211_ATTR_CONTROL_PORT", nl.ATTR.CONTROL_PORT, 68 },
        .{ "NL80211_ATTR_KEY", nl.ATTR.KEY, 80 },
        .{ "NL80211_ATTR_4ADDR", nl.ATTR.@"4ADDR", 83 },
        .{ "NL80211_ATTR_MAX_NUM_PMKIDS", nl.ATTR.MAX_NUM_PMKIDS, 86 },
        .{ "NL80211_ATTR_COOKIE", nl.ATTR.COOKIE, 88 },
        .{ "NL80211_ATTR_WIPHY_COVERAGE_CLASS", nl.ATTR.WIPHY_COVERAGE_CLASS, 89 },
        .{ "NL80211_ATTR_FRAME_MATCH", nl.ATTR.FRAME_MATCH, 91 },
        .{ "NL80211_ATTR_TX_FRAME_TYPES", nl.ATTR.TX_FRAME_TYPES, 99 },
        .{ "NL80211_ATTR_RX_FRAME_TYPES", nl.ATTR.RX_FRAME_TYPES, 100 },
        .{ "NL80211_ATTR_FRAME_TYPE", nl.ATTR.FRAME_TYPE, 101 },
        .{ "NL80211_ATTR_CONTROL_PORT_ETHERTYPE", nl.ATTR.CONTROL_PORT_ETHERTYPE, 102 },
        .{ "NL80211_ATTR_CONTROL_PORT_NO_ENCRYPT", nl.ATTR.CONTROL_PORT_NO_ENCRYPT, 103 },
        .{ "NL80211_ATTR_WIPHY_ANTENNA_AVAIL_TX", nl.ATTR.WIPHY_ANTENNA_AVAIL_TX, 113 },
        .{ "NL80211_ATTR_WIPHY_ANTENNA_AVAIL_RX", nl.ATTR.WIPHY_ANTENNA_AVAIL_RX, 114 },
        .{ "NL80211_ATTR_INTERFACE_COMBINATIONS", nl.ATTR.INTERFACE_COMBINATIONS, 120 },
        .{ "NL80211_ATTR_SOFTWARE_IFTYPES", nl.ATTR.SOFTWARE_IFTYPES, 121 },
        .{ "NL80211_ATTR_MAX_NUM_SCHED_SCAN_SSIDS", nl.ATTR.MAX_NUM_SCHED_SCAN_SSIDS, 123 },
        .{ "NL80211_ATTR_MAX_SCHED_SCAN_IE_LEN", nl.ATTR.MAX_SCHED_SCAN_IE_LEN, 124 },
        .{ "NL80211_ATTR_MAX_MATCH_SETS", nl.ATTR.MAX_MATCH_SETS, 133 },
        .{ "NL80211_ATTR_FEATURE_FLAGS", nl.ATTR.FEATURE_FLAGS, 143 },
        .{ "NL80211_ATTR_DFS_REGION", nl.ATTR_DFS_REGION, 146 },
        .{ "NL80211_ATTR_USER_REG_HINT_TYPE", nl.ATTR_USER_REG_HINT_TYPE, 154 },
        .{ "NL80211_ATTR_RX_SIGNAL_DBM", nl.ATTR_RX_SIGNAL_DBM, 151 },
        .{ "NL80211_ATTR_WDEV", nl.ATTR.WDEV, 153 },
        .{ "NL80211_ATTR_SCAN_FLAGS", nl.ATTR.SCAN_FLAGS, 158 },
        .{ "NL80211_ATTR_PROTOCOL_FEATURES", nl.ATTR.PROTOCOL_FEATURES, 173 },
        .{ "NL80211_ATTR_SPLIT_WIPHY_DUMP", nl.ATTR.SPLIT_WIPHY_DUMP, 174 },
        .{ "NL80211_ATTR_SOCKET_OWNER", nl.ATTR.SOCKET_OWNER, 204 },
        .{ "NL80211_ATTR_EXT_FEATURES", nl.ATTR.EXT_FEATURES, 217 },
        .{ "NL80211_ATTR_MAX_NUM_SCHED_SCAN_PLANS", nl.ATTR.MAX_NUM_SCHED_SCAN_PLANS, 222 },
        .{ "NL80211_ATTR_MAX_SCAN_PLAN_INTERVAL", nl.ATTR.MAX_SCAN_PLAN_INTERVAL, 223 },
        .{ "NL80211_ATTR_MAX_SCAN_PLAN_ITERATIONS", nl.ATTR.MAX_SCAN_PLAN_ITERATIONS, 224 },
        .{ "NL80211_ATTR_BANDS", nl.ATTR.BANDS, 239 },
        .{ "NL80211_ATTR_BSSID", nl.ATTR.BSSID, 245 },
        .{ "NL80211_ATTR_MAX_NUM_AKM_SUITES", nl.ATTR.MAX_NUM_AKM_SUITES, 316 },
        .{ "NL80211_ATTR_MAX", nl.ATTR.MAX, 332 },
        .{ "NL80211_BAND_ATTR_FREQS", nl.BAND_ATTR.FREQS, 1 },
        .{ "NL80211_BAND_ATTR_RATES", nl.BAND_ATTR.RATES, 2 },
        .{ "NL80211_FREQUENCY_ATTR_FREQ", nl.FREQUENCY_ATTR.FREQ, 1 },
        .{ "NL80211_FREQUENCY_ATTR_DISABLED", nl.FREQUENCY_ATTR.DISABLED, 2 },
        .{ "NL80211_FREQUENCY_ATTR_NO_IR", nl.FREQUENCY_ATTR.NO_IR, 3 },
        .{ "__NL80211_FREQUENCY_ATTR_NO_IBSS", nl.FREQUENCY_ATTR.NO_IBSS, 4 },
        .{ "NL80211_FREQUENCY_ATTR_RADAR", nl.FREQUENCY_ATTR.RADAR, 5 },
        .{ "NL80211_FREQUENCY_ATTR_MAX_TX_POWER", nl.FREQUENCY_ATTR.MAX_TX_POWER, 6 },
        .{ "NL80211_FREQUENCY_ATTR_DFS_STATE", nl.FREQUENCY_ATTR.DFS_STATE, 7 },
        .{ "NL80211_FREQUENCY_ATTR_DFS_TIME", nl.FREQUENCY_ATTR.DFS_TIME, 8 },
        .{ "NL80211_FREQUENCY_ATTR_DFS_CAC_TIME", nl.FREQUENCY_ATTR.DFS_CAC_TIME, 13 },
        .{ "NL80211_FREQUENCY_ATTR_OFFSET", nl.FREQUENCY_ATTR.OFFSET, 20 },
        .{ "NL80211_BITRATE_ATTR_RATE", nl.BITRATE_ATTR.RATE, 1 },
        .{ "NL80211_BITRATE_ATTR_2GHZ_SHORTPREAMBLE", nl.BITRATE_ATTR.SHORT_PREAMBLE_2GHZ, 2 },
        .{ "NL80211_BSS_BSSID", nl.BSS.BSSID, 1 },
        .{ "NL80211_BSS_FREQUENCY", nl.BSS.FREQUENCY, 2 },
        .{ "NL80211_BSS_TSF", nl.BSS.TSF, 3 },
        .{ "NL80211_BSS_BEACON_INTERVAL", nl.BSS.BEACON_INTERVAL, 4 },
        .{ "NL80211_BSS_CAPABILITY", nl.BSS.CAPABILITY, 5 },
        .{ "NL80211_BSS_INFORMATION_ELEMENTS", nl.BSS.INFORMATION_ELEMENTS, 6 },
        .{ "NL80211_BSS_SIGNAL_MBM", nl.BSS.SIGNAL_MBM, 7 },
        .{ "NL80211_BSS_STATUS", nl.BSS.STATUS, 9 },
        .{ "NL80211_BSS_SEEN_MS_AGO", nl.BSS.SEEN_MS_AGO, 10 },
        .{ "NL80211_BSS_BEACON_IES", nl.BSS.BEACON_IES, 11 },
        .{ "NL80211_BSS_BEACON_TSF", nl.BSS.BEACON_TSF, 13 },
        .{ "NL80211_BSS_PRESP_DATA", nl.BSS.PRESP_DATA, 14 },
        .{ "NL80211_BSS_LAST_SEEN_BOOTTIME", nl.BSS.LAST_SEEN_BOOTTIME, 15 },
        .{ "NL80211_BSS_FREQUENCY_OFFSET", nl.BSS.FREQUENCY_OFFSET, 20 },
        .{ "NL80211_BSS_USE_FOR", nl.BSS.USE_FOR, 23 },
        .{ "NL80211_BSS_USE_FOR_NORMAL", nl.BSS.USE_FOR_NORMAL, 1 },
        .{ "NL80211_IFTYPE_ADHOC", nl.IFTYPE.ADHOC, 1 },
        .{ "NL80211_IFTYPE_STATION", nl.IFTYPE.STATION, 2 },
        .{ "NL80211_IFTYPE_AP", nl.IFTYPE.AP, 3 },
        .{ "NL80211_IFTYPE_MONITOR", nl.IFTYPE.MONITOR, 6 },
        .{ "NL80211_IFTYPE_P2P_CLIENT", nl.IFTYPE.P2P_CLIENT, 8 },
        .{ "NL80211_IFTYPE_P2P_DEVICE", nl.IFTYPE.P2P_DEVICE, 10 },
        .{ "NL80211_IFTYPE_NAN", nl.IFTYPE.NAN, 12 },
        .{ "NL80211_IFTYPE_MAX", nl.IFTYPE.MAX, 12 },
        .{ "NUM_NL80211_IFTYPES", nl.IFTYPE.COUNT, 13 },
        .{ "NL80211_FEATURE_SAE", nl.FEATURE.SAE, 32 },
        .{ "NL80211_FEATURE_LOW_PRIORITY_SCAN", nl.FEATURE.LOW_PRIORITY_SCAN, 64 },
        .{ "NL80211_FEATURE_ADVERTISE_CHAN_LIMITS", nl.FEATURE.ADVERTISE_CHAN_LIMITS, 16384 },
        .{ "NL80211_FEATURE_SCAN_RANDOM_MAC_ADDR", nl.FEATURE.SCAN_RANDOM_MAC_ADDR, 536870912 },
        .{ "NL80211_PROTOCOL_FEATURE_SPLIT_WIPHY_DUMP", nl.PROTOCOL_FEATURE_SPLIT_WIPHY_DUMP, 1 },
        .{ "NL80211_SCAN_FLAG_LOW_PRIORITY", nl.SCAN_FLAG.LOW_PRIORITY, 1 },
        .{ "NL80211_SCAN_FLAG_FLUSH", nl.SCAN_FLAG.FLUSH, 2 },
        .{ "NL80211_SCAN_FLAG_RANDOM_ADDR", nl.SCAN_FLAG.RANDOM_ADDR, 8 },
        .{ "NL80211_ATTR_REG_RULE_FLAGS", nl.REG_RULE.FLAGS, 1 },
        .{ "NL80211_ATTR_FREQ_RANGE_START", nl.REG_RULE.FREQ_RANGE_START, 2 },
        .{ "NL80211_ATTR_FREQ_RANGE_END", nl.REG_RULE.FREQ_RANGE_END, 3 },
        .{ "NL80211_ATTR_FREQ_RANGE_MAX_BW", nl.REG_RULE.FREQ_RANGE_MAX_BW, 4 },
        .{ "NL80211_ATTR_POWER_RULE_MAX_ANT_GAIN", nl.REG_RULE.POWER_RULE_MAX_ANT_GAIN, 5 },
        .{ "NL80211_ATTR_POWER_RULE_MAX_EIRP", nl.REG_RULE.POWER_RULE_MAX_EIRP, 6 },
        .{ "NL80211_ATTR_DFS_CAC_TIME", nl.REG_RULE.DFS_CAC_TIME, 7 },
        .{ "NL80211_RRF_NO_OFDM", nl.RRF.NO_OFDM, 1 },
        .{ "NL80211_RRF_DFS", nl.RRF.DFS, 16 },
        .{ "NL80211_RRF_NO_IR", nl.RRF.NO_IR, 128 },
        .{ "NL80211_RRF_AUTO_BW", nl.RRF.AUTO_BW, 2048 },
        .{ "NL80211_EXT_FEATURE_CONTROL_PORT_OVER_NL80211", nl.EXT_FEATURE_CONTROL_PORT_OVER_NL80211, 26 },
    };
    for (table) |t| {
        if (t[1] != t[2]) {
            std.debug.print("{s} is {d}, Linux's {d}\n", .{ t[0], t[1], t[2] });
            return error.TestUnexpectedResult;
        }
    }
}

// A radio for the tests: what it was asked, and a scan it starts.

const Stub = struct {
    scans: u32 = 0,
    last_freqs: [64]u32 = undefined,
    n_freqs: usize = 0,
    n_ssids: usize = 0,
    bssid: radio.Addr = undefined,
    busy: bool = false,
    aborted: bool = false,

    fn scan(ctx: *anyopaque, sr: *const radio.ScanRequest) radio.Error!void {
        const s: *Stub = @ptrCast(@alignCast(ctx));
        if (s.busy) return error.Busy;
        s.scans += 1;
        @memcpy(s.last_freqs[0..sr.freqs.len], sr.freqs);
        s.n_freqs = sr.freqs.len;
        s.n_ssids = sr.ssids.len;
        s.bssid = sr.bssid;
    }
    fn abort(ctx: *anyopaque) void {
        const s: *Stub = @ptrCast(@alignCast(ctx));
        s.aborted = true;
    }
    fn tx(ctx: *anyopaque, ifindex: u32, freq: u32, frame: []const u8) radio.Error!void {
        _ = ctx;
        _ = ifindex;
        _ = freq;
        _ = frame;
    }
};

const stub_ops: radio.Ops = .{ .scan = Stub.scan, .abort_scan = Stub.abort };
const mlme_tx: radio.Mlme = .{ .mgmt_tx = Stub.tx };
const stub_ops_frames: radio.Ops = .{ .scan = Stub.scan, .abort_scan = Stub.abort, .mlme = &mlme_tx };

const PERM: radio.Addr = .{ 0x02, 0x00, 0x00, 0x00, 0x01, 0x00 };
const ciphers = [_]u32{ radio.CIPHER_CCMP, radio.CIPHER_GCMP, radio.CIPHER_GCMP_256, radio.CIPHER_CCMP_256, radio.CIPHER_BIP_CMAC_128, radio.CIPHER_BIP_GMAC_128, radio.CIPHER_BIP_GMAC_256, radio.CIPHER_BIP_CMAC_256 };

fn description(frames: bool) radio.Description {
    var d: radio.Description = .{
        .perm_addr = PERM,
        .ciphers = &ciphers,
        .interface_modes = 1 << nl.IFTYPE.STATION | 1 << nl.IFTYPE.MONITOR,
        .features = nl.FEATURE.SAE,
        .max_scan_ie_len = 256,
    };
    d.bands[radio.BAND_2GHZ] = .{ .channels = &radio.channels_2ghz, .rates = &radio.rates_2ghz };
    d.bands[radio.BAND_5GHZ] = .{ .channels = &radio.channels_5ghz, .rates = &radio.rates_5ghz };
    if (frames) {
        d.mgmt_tx[nl.IFTYPE.STATION] = 0xffff;
        d.mgmt_rx[nl.IFTYPE.STATION] = 1 << 0xd | 1 << 0xb;
    }
    return d;
}

const T = struct {
    stub: Stub = .{},
    desc: radio.Description,
    cfg: nl.Cfg,
    ev: nl.Events,
    out: nl.Out,

    fn init(t: *T, frames: bool) void {
        t.* = .{
            .desc = description(frames),
            .cfg = .{ .allocator = testing.allocator },
            .ev = .{ .allocator = testing.allocator },
            .out = .{ .allocator = testing.allocator },
        };
        const r: radio.Radio = .{ .ctx = &t.stub, .ops = if (frames) &stub_ops_frames else &stub_ops, .desc = &t.desc };
        _ = t.cfg.addRadio(r, "wlan0", &t.ev).?;
    }

    fn deinit(t: *T) void {
        t.cfg.deinit();
        t.ev.deinit();
        t.out.deinit();
    }

    /// Start afresh: what was answered and sent forgotten.
    fn clear(t: *T) void {
        t.ev.deinit();
        t.out.deinit();
        t.ev = .{ .allocator = testing.allocator };
        t.out = .{ .allocator = testing.allocator };
    }

    fn send(t: *T, bytes: []const u8, admin: bool, opts: genl.AckOptions, now: u64) void {
        t.clear();
        nl.batch(&t.cfg, bytes, .{ .admin = admin }, 77, opts, &t.out, &t.ev, now);
    }

    /// The answers as one run of messages.
    fn messages(t: *T, buf: []u8) []u8 {
        var n: usize = 0;
        for (t.out.parts.items) |p| {
            @memcpy(buf[n..][0..p.len], p);
            n += p.len;
        }
        return buf[0..n];
    }
};

/// A request: header, generic header and `attrs`.
fn req(buf: []u8, kind: u16, flags: u16, seq: u32, cmd: u8, attrs: []const u8) []u8 {
    const len = 20 + attrs.len;
    std.mem.writeInt(u32, buf[0..4], @intCast(len), .little);
    std.mem.writeInt(u16, buf[4..6], kind, .little);
    std.mem.writeInt(u16, buf[6..8], flags, .little);
    std.mem.writeInt(u32, buf[8..12], seq, .little);
    std.mem.writeInt(u32, buf[12..16], 0, .little);
    buf[16] = cmd;
    buf[17] = 0;
    buf[18] = 0;
    buf[19] = 0;
    @memcpy(buf[20..][0..attrs.len], attrs);
    return buf[0..len];
}

/// Attributes built for a request.
const A = struct {
    buf: [512]u8 = undefined,
    w: genl.Writer = undefined,

    fn init(a: *A) void {
        a.w = .{ .buf = &a.buf };
    }
    fn bytes(a: *A) []const u8 {
        return a.buf[0..a.w.len];
    }
};

const REQ = genl.NLM_F_REQUEST;
const ACK = genl.NLM_F_ACK;
const DUMP = genl.NLM_F_DUMP;

fn errnoOf(m: genl.Message) i32 {
    return std.mem.readInt(i32, m.body[0..4], .little);
}

fn attrsOf(m: genl.Message) []const u8 {
    return m.body[4..];
}

fn getAttr(attrs: []const u8, kind: u16) ?[]const u8 {
    return genl.find(attrs, kind);
}

fn count(bytes: []const u8) usize {
    var it: genl.Messages = .{ .bytes = bytes };
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

fn first(bytes: []const u8) genl.Message {
    var it: genl.Messages = .{ .bytes = bytes };
    return it.next().?;
}

// The controller.

test "the controller tells nl80211 by name as Linux does" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var a: A = .{};
    a.init();
    a.w.string(genl.CTRL_ATTR_FAMILY_NAME, "nl80211");
    var rb: [256]u8 = undefined;
    t.send(req(&rb, genl.GENL_ID_CTRL, REQ | ACK, 5, genl.CTRL_CMD_GETFAMILY, a.bytes()), false, .{}, 0);
    var mb: [16384]u8 = undefined;
    const all = t.messages(&mb);
    try expectEqual(@as(usize, 2), count(all));
    const m = first(all);
    try expectEqual(genl.GENL_ID_CTRL, m.header.type);
    try expectEqual(@as(u16, 0), m.header.flags);
    try expectEqual(@as(u32, 5), m.header.seq);
    try expectEqual(@as(u32, 77), m.header.pid);
    try expectEqual(@as(u8, genl.CTRL_CMD_NEWFAMILY), m.body[0]);
    try expectEqual(@as(u8, 2), m.body[1]);
    const at = attrsOf(m);
    try expectEqualSlices(u8, "nl80211\x00", getAttr(at, genl.CTRL_ATTR_FAMILY_NAME).?);
    try expectEqual(@as(u16, 19), genl.u16Of(getAttr(at, genl.CTRL_ATTR_FAMILY_ID).?));
    try expectEqual(@as(u32, 1), genl.u32Of(getAttr(at, genl.CTRL_ATTR_VERSION).?));
    try expectEqual(@as(u32, 0), genl.u32Of(getAttr(at, genl.CTRL_ATTR_HDRSIZE).?));
    try expectEqual(@as(u32, 332), genl.u32Of(getAttr(at, genl.CTRL_ATTR_MAXATTR).?));
    // The attributes' order is Linux's.
    var it: genl.Attrs = .{ .bytes = at };
    const order = [_]u16{ 2, 1, 3, 4, 5, 6, 7 };
    for (order) |k| try expectEqual(k, it.next().?.type);
    try expect(it.next() == null);
    // The groups, nested from 1, their numbers before their names.
    var groups: genl.Attrs = .{ .bytes = getAttr(at, genl.CTRL_ATTR_MCAST_GROUPS).? };
    const names = [_][]const u8{ "config", "scan", "regulatory", "mlme", "vendor", "nan" };
    for (names, 0..) |name, i| {
        const g = groups.next().?;
        try expectEqual(@as(u16, @intCast(i + 1)), g.type);
        var inner: genl.Attrs = .{ .bytes = g.data };
        const id = inner.next().?;
        try expectEqual(@as(u16, genl.CTRL_ATTR_MCAST_GRP_ID), id.type);
        try expectEqual(@as(u32, @intCast(2 + i)), genl.u32Of(id.data));
        const n = inner.next().?;
        try expectEqual(@as(u16, genl.CTRL_ATTR_MCAST_GRP_NAME), n.type);
        try expectEqualStrings(name, std.mem.sliceTo(n.data, 0));
    }
    // Each command with its flags: GET_SCAN a dump only, TRIGGER_SCAN for
    // those with CAP_NET_ADMIN.
    var ops: genl.Attrs = .{ .bytes = getAttr(at, genl.CTRL_ATTR_OPS).? };
    var seen_scan = false;
    var seen_trigger = false;
    while (ops.next()) |o| {
        const id = genl.u32Of(getAttr(o.data, genl.CTRL_ATTR_OP_ID).?);
        const fl = genl.u32Of(getAttr(o.data, genl.CTRL_ATTR_OP_FLAGS).?);
        if (id == nl.CMD.GET_SCAN) {
            seen_scan = true;
            try expectEqual(genl.GENL_CMD_CAP_DUMP | genl.GENL_CMD_CAP_HASPOL, fl);
        }
        if (id == nl.CMD.TRIGGER_SCAN) {
            seen_trigger = true;
            try expectEqual(genl.GENL_UNS_ADMIN_PERM | genl.GENL_CMD_CAP_DO | genl.GENL_CMD_CAP_HASPOL, fl);
        }
    }
    try expect(seen_scan and seen_trigger);
    // The acknowledgement asked for: capped (its header only), error 0.
    var rest: genl.Messages = .{ .bytes = all };
    _ = rest.next();
    const ack = rest.next().?;
    try expectEqual(genl.NLMSG_ERROR, ack.header.type);
    try expectEqual(genl.NLM_F_CAPPED, ack.header.flags);
    try expectEqual(@as(i32, 0), errnoOf(ack));
    try expectEqual(@as(usize, 36), ack.whole.len);
}

test "the controller: by number, unknown names and numbers, neither, a dump" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    {
        var a: A = .{};
        a.init();
        a.w.int16(genl.CTRL_ATTR_FAMILY_ID, genl.GENL_ID_CTRL);
        t.send(req(&rb, genl.GENL_ID_CTRL, REQ, 1, genl.CTRL_CMD_GETFAMILY, a.bytes()), false, .{}, 0);
        const m = first(t.messages(&mb));
        try expectEqualSlices(u8, "nlctrl\x00", getAttr(attrsOf(m), genl.CTRL_ATTR_FAMILY_NAME).?);
        try expectEqual(@as(u32, 0), genl.u32Of(getAttr(attrsOf(m), genl.CTRL_ATTR_MAXATTR).?));
    }
    {
        var a: A = .{};
        a.init();
        a.w.string(genl.CTRL_ATTR_FAMILY_NAME, "nl802154");
        t.send(req(&rb, genl.GENL_ID_CTRL, REQ, 2, genl.CTRL_CMD_GETFAMILY, a.bytes()), false, .{}, 0);
        const m = first(t.messages(&mb));
        try expectEqual(genl.NLMSG_ERROR, m.header.type);
        try expectEqual(@as(i32, -2), errnoOf(m));
        // (Not capped: the request follows whole.)
        try expectEqual(@as(u16, 0), m.header.flags);
        try expectEqual(@as(usize, 16 + 4 + 36), m.whole.len);
    }
    {
        t.send(req(&rb, genl.GENL_ID_CTRL, REQ, 3, genl.CTRL_CMD_GETFAMILY, &.{}), false, .{}, 0);
        try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));
    }
    {
        t.send(req(&rb, genl.GENL_ID_CTRL, REQ | DUMP, 4, genl.CTRL_CMD_GETFAMILY, &.{}), false, .{}, 0);
        const all = t.messages(&mb);
        try expectEqual(@as(usize, 3), count(all));
        var it: genl.Messages = .{ .bytes = all };
        try expectEqual(genl.NLM_F_MULTI, it.next().?.header.flags);
        try expectEqualSlices(u8, "nl80211\x00", getAttr(attrsOf(it.next().?), genl.CTRL_ATTR_FAMILY_NAME).?);
        const done = it.next().?;
        try expectEqual(genl.NLMSG_DONE, done.header.type);
        try expectEqual(@as(i32, 0), std.mem.readInt(i32, done.body[0..4], .little));
    }
}

test "what every family's requests are checked for first" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    // No such family.
    t.send(req(&rb, 0x40, REQ, 1, 1, &.{}), false, .{}, 0);
    try expectEqual(@as(i32, -2), errnoOf(first(t.messages(&mb))));
    // No generic header.
    var short = req(&rb, nl.FAMILY_ID, REQ, 1, 1, &.{});
    std.mem.writeInt(u32, short[0..4], 18, .little);
    t.send(short[0..18], false, .{}, 0);
    try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));
    // No such command; a dump of a command without one.
    t.send(req(&rb, nl.FAMILY_ID, REQ, 1, 200, &.{}), false, .{}, 0);
    try expectEqual(@as(i32, -95), errnoOf(first(t.messages(&mb))));
    t.send(req(&rb, nl.FAMILY_ID, REQ | DUMP, 1, nl.CMD.TRIGGER_SCAN, &.{}), true, .{}, 0);
    try expectEqual(@as(i32, -95), errnoOf(first(t.messages(&mb))));
    // A single answer of a command that only dumps.
    t.send(req(&rb, nl.FAMILY_ID, REQ, 1, nl.CMD.GET_SCAN, &.{}), true, .{}, 0);
    try expectEqual(@as(i32, -95), errnoOf(first(t.messages(&mb))));
    // Without CAP_NET_ADMIN.
    t.send(req(&rb, nl.FAMILY_ID, REQ, 1, nl.CMD.TRIGGER_SCAN, &.{}), false, .{}, 0);
    try expectEqual(@as(i32, -1), errnoOf(first(t.messages(&mb))));
    // Not a request: nothing, unless an acknowledgement is asked for.
    t.send(req(&rb, nl.FAMILY_ID, 0, 1, nl.CMD.GET_WIPHY, &.{}), false, .{}, 0);
    try expectEqual(@as(usize, 0), t.messages(&mb).len);
    t.send(req(&rb, nl.FAMILY_ID, ACK, 1, nl.CMD.GET_WIPHY, &.{}), false, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
}

test "an attribute against the policy: ERANGE, its offset and Linux's message" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var a: A = .{};
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.int32(nl.ATTR.IFTYPE, 13);
    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 9, nl.CMD.SET_INTERFACE, a.bytes()), true, .{ .cap = true, .ext = true }, 0);
    const m = first(t.messages(&mb));
    try expectEqual(@as(i32, -34), errnoOf(m));
    try expectEqual(genl.NLM_F_CAPPED | genl.NLM_F_ACK_TLVS, m.header.flags);
    const tlvs = m.body[4 + 16 ..];
    try expectEqualSlices(u8, "integer out of range\x00", getAttr(tlvs, genl.NLMSGERR_ATTR_MSG).?);
    // (The offset of IFTYPE's header: after the request's header (16), the
    // generic one (4) and IFINDEX (8).)
    try expectEqual(@as(u32, 28), genl.u32Of(getAttr(tlvs, genl.NLMSGERR_ATTR_OFFS).?));

    // A MAC address one byte short: EINVAL; a flag with data: ERANGE.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.MAC, &.{ 1, 2, 3, 4, 5 });
    t.send(req(&rb, nl.FAMILY_ID, REQ, 9, nl.CMD.SET_INTERFACE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.CONTROL_PORT, &.{1});
    t.send(req(&rb, nl.FAMILY_ID, REQ, 9, nl.CMD.SET_INTERFACE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -34), errnoOf(first(t.messages(&mb))));
    // Elements that run past their attribute: EINVAL.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.IE, &.{ 0, 5, 1 });
    t.send(req(&rb, nl.FAMILY_ID, REQ, 9, nl.CMD.TRIGGER_SCAN, a.bytes()), true, .{ .ext = true }, 0);
    const e = first(t.messages(&mb));
    try expectEqual(@as(i32, -22), errnoOf(e));
    try expectEqual(genl.NLM_F_ACK_TLVS, e.header.flags);
}

test "the protocol's features" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    t.send(req(&rb, nl.FAMILY_ID, REQ, 3, nl.CMD.GET_PROTOCOL_FEATURES, &.{}), false, .{}, 0);
    const m = first(t.messages(&mb));
    try expectEqual(@as(usize, 28), m.whole.len);
    try expectEqual(@as(u8, nl.CMD.GET_PROTOCOL_FEATURES), m.body[0]);
    try expectEqual(@as(u8, 1), m.body[1]);
    try expectEqual(@as(u32, 1), genl.u32Of(getAttr(attrsOf(m), nl.ATTR.PROTOCOL_FEATURES).?));
}

// The wiphy.

test "the wiphy dump split as Linux splits it" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var a: A = .{};
    a.init();
    a.w.flag(nl.ATTR.SPLIT_WIPHY_DUMP);
    var rb: [256]u8 = undefined;
    var mb: [65536]u8 = undefined;
    t.send(req(&rb, nl.FAMILY_ID, REQ | DUMP, 8, nl.CMD.GET_WIPHY, a.bytes()), false, .{}, 0);
    const all = t.messages(&mb);
    // Parts 0 to 2; the bands: each band's rates and each of its channels
    // (13 and 25) on their own and an empty list of channels after its
    // last, then an empty nest; parts 4 to 17; DONE.
    try expectEqual(@as(usize, 3 + (1 + 13 + 1) + (1 + 25 + 1) + 1 + 14 + 1), count(all));
    var it: genl.Messages = .{ .bytes = all };
    var channels: usize = 0;
    var radar: usize = 0;
    var seen_cmds = false;
    var seen_ext = false;
    var k: usize = 0;
    while (it.next()) |m| : (k += 1) {
        if (m.header.type == genl.NLMSG_DONE) break;
        try expectEqual(nl.FAMILY_ID, m.header.type);
        try expectEqual(genl.NLM_F_MULTI, m.header.flags);
        try expectEqual(@as(u8, nl.CMD.NEW_WIPHY), m.body[0]);
        const at = attrsOf(m);
        // Every part begins with the wiphy's number, name and generation.
        var head: genl.Attrs = .{ .bytes = at };
        try expectEqual(@as(u16, nl.ATTR.WIPHY), head.next().?.type);
        const name = head.next().?;
        try expectEqual(@as(u16, nl.ATTR.WIPHY_NAME), name.type);
        try expectEqualSlices(u8, "phy0\x00", name.data);
        try expectEqual(@as(u16, nl.ATTR.GENERATION), head.next().?.type);
        if (k == 0) {
            try expectEqual(@as(u8, 7), getAttr(at, nl.ATTR.WIPHY_RETRY_SHORT).?[0]);
            try expectEqual(@as(u8, 4), getAttr(at, nl.ATTR.MAX_NUM_SCAN_SSIDS).?[0]);
            try expectEqual(@as(u16, 256), genl.u16Of(getAttr(at, nl.ATTR.MAX_SCAN_IE_LEN).?));
        }
        if (k == 1) {
            const c = getAttr(at, nl.ATTR.CIPHER_SUITES).?;
            try expectEqual(@as(usize, 32), c.len);
            try expectEqual(radio.CIPHER_CCMP, genl.u32Of(c[0..4]));
        }
        if (k == 2) {
            var types: genl.Attrs = .{ .bytes = getAttr(at, nl.ATTR.SUPPORTED_IFTYPES).? };
            try expectEqual(@as(u16, nl.IFTYPE.STATION), types.next().?.type);
            try expectEqual(@as(u16, nl.IFTYPE.MONITOR), types.next().?.type);
            try expect(types.next() == null);
        }
        if (getAttr(at, nl.ATTR.WIPHY_BANDS)) |bands| {
            var bi: genl.Attrs = .{ .bytes = bands };
            if (bi.next()) |band| {
                try expect(bi.next() == null);
                if (getAttr(band.data, nl.BAND_ATTR.FREQS)) |freqs| {
                    var fi: genl.Attrs = .{ .bytes = freqs };
                    const ch = fi.next() orelse continue;
                    try expect(fi.next() == null);
                    const f = genl.u32Of(getAttr(ch.data, nl.FREQUENCY_ATTR.FREQ).?);
                    if (band.type == 0) try expectEqual(@as(u32, 2412 + 5 * @as(u32, ch.type)), f);
                    try expectEqual(@as(u32, 2000), genl.u32Of(getAttr(ch.data, nl.FREQUENCY_ATTR.MAX_TX_POWER).?));
                    if (getAttr(ch.data, nl.FREQUENCY_ATTR.RADAR) != null) {
                        radar += 1;
                        try expect(getAttr(ch.data, nl.FREQUENCY_ATTR.NO_IR) != null);
                        try expectEqual(@as(u32, 60000), genl.u32Of(getAttr(ch.data, nl.FREQUENCY_ATTR.DFS_CAC_TIME).?));
                    }
                    channels += 1;
                } else {
                    var ri: genl.Attrs = .{ .bytes = getAttr(band.data, nl.BAND_ATTR.RATES).? };
                    const r0 = ri.next().?;
                    try expectEqual(@as(u16, 0), r0.type);
                    try expectEqual(@as(u32, if (band.type == 0) 10 else 60), genl.u32Of(getAttr(r0.data, nl.BITRATE_ATTR.RATE).?));
                }
            } else {
                try expectEqual(@as(usize, 0), bands.len);
            }
        }
        if (getAttr(at, nl.ATTR.SUPPORTED_COMMANDS)) |cmds| {
            seen_cmds = true;
            var ci: genl.Attrs = .{ .bytes = cmds };
            try expectEqual(@as(u32, nl.CMD.NEW_INTERFACE), genl.u32Of(ci.next().?.data));
            try expectEqual(@as(u32, nl.CMD.SET_INTERFACE), genl.u32Of(ci.next().?.data));
            // (No station layer: neither AUTHENTICATE nor CONNECT.)
            try expect(ci.next() == null);
        }
        if (getAttr(at, nl.ATTR.FEATURE_FLAGS)) |f| try expectEqual(nl.FEATURE.SAE | nl.FEATURE.ADVERTISE_CHAN_LIMITS, genl.u32Of(f));
        if (getAttr(at, nl.ATTR.EXT_FEATURES)) |f| {
            seen_ext = true;
            try expectEqual(@as(usize, 9), f.len);
        }
        if (getAttr(at, nl.ATTR.MAC)) |mac| try expectEqualSlices(u8, &PERM, mac);
    }
    try expectEqual(@as(usize, 38), channels);
    try expectEqual(@as(usize, 16), radar);
    try expect(seen_cmds and seen_ext);
}

test "the wiphy unsplit: one message, as a single answer or a dump" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var a: A = .{};
    a.init();
    a.w.int32(nl.ATTR.WIPHY, 0);
    var rb: [256]u8 = undefined;
    var mb: [65536]u8 = undefined;
    t.send(req(&rb, nl.FAMILY_ID, REQ, 8, nl.CMD.GET_WIPHY, a.bytes()), false, .{}, 0);
    const m = first(t.messages(&mb));
    try expectEqual(@as(u16, 0), m.header.flags);
    const at = attrsOf(m);
    try expect(getAttr(at, nl.ATTR.FEATURE_FLAGS) != null);
    try expectEqual(nl.FEATURE.SAE, genl.u32Of(getAttr(at, nl.ATTR.FEATURE_FLAGS).?));
    try expect(getAttr(at, nl.ATTR.EXT_FEATURES) == null);
    var bands: genl.Attrs = .{ .bytes = getAttr(at, nl.ATTR.WIPHY_BANDS).? };
    var n: usize = 0;
    while (bands.next()) |b| {
        var fi: genl.Attrs = .{ .bytes = getAttr(b.data, nl.BAND_ATTR.FREQS).? };
        while (fi.next()) |ch| {
            // (Unsplit: no DFS state.)
            try expect(getAttr(ch.data, nl.FREQUENCY_ATTR.DFS_STATE) == null);
            n += 1;
        }
    }
    try expectEqual(@as(usize, 38), n);

    a.init();
    a.w.int32(nl.ATTR.WIPHY, 5);
    t.send(req(&rb, nl.FAMILY_ID, REQ, 8, nl.CMD.GET_WIPHY, a.bytes()), false, .{}, 0);
    try expectEqual(@as(i32, -19), errnoOf(first(t.messages(&mb))));
    t.send(req(&rb, nl.FAMILY_ID, REQ, 8, nl.CMD.GET_WIPHY, &.{}), false, .{}, 0);
    try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));

    t.send(req(&rb, nl.FAMILY_ID, REQ | DUMP, 8, nl.CMD.GET_WIPHY, &.{}), false, .{}, 0);
    try expectEqual(@as(usize, 2), count(t.messages(&mb)));
}

// Interfaces.

test "interfaces: listed, made, changed, taken away, each told to config" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    // The radio's coming was told: NEW_WIPHY, then its wlan0.
    try expectEqual(@as(usize, 2), t.ev.list.items.len);
    try expectEqual(nl.GROUP_CONFIG, t.ev.list.items[0].group);
    try expectEqual(@as(u8, nl.CMD.NEW_WIPHY), t.ev.list.items[0].bytes[16]);
    try expectEqual(@as(u8, nl.CMD.NEW_INTERFACE), t.ev.list.items[1].bytes[16]);

    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    t.send(req(&rb, nl.FAMILY_ID, REQ | DUMP, 2, nl.CMD.GET_INTERFACE, &.{}), false, .{}, 0);
    const all = t.messages(&mb);
    try expectEqual(@as(usize, 2), count(all));
    const m = first(all);
    const at = attrsOf(m);
    var order: genl.Attrs = .{ .bytes = at };
    for ([_]u16{ nl.ATTR.IFINDEX, nl.ATTR.IFNAME, nl.ATTR.WIPHY, nl.ATTR.IFTYPE, nl.ATTR.WDEV, nl.ATTR.MAC, nl.ATTR.GENERATION, nl.ATTR.@"4ADDR" }) |k|
        try expectEqual(k, order.next().?.type);
    try expectEqual(@as(u32, 3), genl.u32Of(getAttr(at, nl.ATTR.IFINDEX).?));
    try expectEqualSlices(u8, "wlan0\x00", getAttr(at, nl.ATTR.IFNAME).?);
    try expectEqual(@as(u32, nl.IFTYPE.STATION), genl.u32Of(getAttr(at, nl.ATTR.IFTYPE).?));
    try expectEqual(@as(u64, 1), genl.u64Of(getAttr(at, nl.ATTR.WDEV).?));
    try expectEqualSlices(u8, &PERM, getAttr(at, nl.ATTR.MAC).?);

    // A monitor interface, made and told.
    var a: A = .{};
    a.init();
    a.w.int32(nl.ATTR.WIPHY, 0);
    a.w.string(nl.ATTR.IFNAME, "mon0");
    a.w.int32(nl.ATTR.IFTYPE, nl.IFTYPE.MONITOR);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 3, nl.CMD.NEW_INTERFACE, a.bytes()), true, .{}, 0);
    var it: genl.Messages = .{ .bytes = t.messages(&mb) };
    const made = it.next().?;
    try expectEqual(@as(u32, 4), genl.u32Of(getAttr(attrsOf(made), nl.ATTR.IFINDEX).?));
    try expectEqual(@as(u64, 2), genl.u64Of(getAttr(attrsOf(made), nl.ATTR.WDEV).?));
    try expectEqual(@as(u8, 0x02 | PERM[0]), getAttr(attrsOf(made), nl.ATTR.MAC).?[0]);
    try expectEqual(@as(i32, 0), errnoOf(it.next().?));
    try expectEqual(@as(usize, 1), t.ev.list.items.len);
    // The same name again: EEXIST; a type the radio cannot be: EOPNOTSUPP.
    t.send(req(&rb, nl.FAMILY_ID, REQ, 3, nl.CMD.NEW_INTERFACE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -17), errnoOf(first(t.messages(&mb))));
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.int32(nl.ATTR.IFTYPE, nl.IFTYPE.AP);
    t.send(req(&rb, nl.FAMILY_ID, REQ, 3, nl.CMD.SET_INTERFACE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -95), errnoOf(first(t.messages(&mb))));
    // The same type: nothing changes, nothing is told.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.int32(nl.ATTR.IFTYPE, nl.IFTYPE.STATION);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 3, nl.CMD.SET_INTERFACE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    try expectEqual(@as(usize, 0), t.ev.list.items.len);
    // No such interface: ENODEV.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 99);
    t.send(req(&rb, nl.FAMILY_ID, REQ, 3, nl.CMD.DEL_INTERFACE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -19), errnoOf(first(t.messages(&mb))));
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 4);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 3, nl.CMD.DEL_INTERFACE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    try expectEqual(@as(u8, nl.CMD.DEL_INTERFACE), t.ev.list.items[0].bytes[16]);
}

test "an interface's number comes from the kernel's shared source" {
    const shared = struct {
        var next: u32 = 40;
        fn give() u32 {
            const n = next;
            // (41 went to another device meanwhile.)
            next += if (n == 40) 2 else 1;
            return n;
        }
    };
    var ev: nl.Events = .{ .allocator = testing.allocator };
    defer ev.deinit();
    var cfg: nl.Cfg = .{ .allocator = testing.allocator, .new_ifindex = shared.give };
    defer cfg.deinit();
    var stub: Stub = .{};
    const desc = description(false);
    const r: radio.Radio = .{ .ctx = &stub, .ops = &stub_ops, .desc = &desc };
    const a = cfg.addRadio(r, "wlan0", &ev).?;
    const b = cfg.addRadio(r, "wlan1", &ev).?;
    try expect(cfg.iface(40) != null and cfg.iface(40).?.wiphy == a);
    try expect(cfg.iface(41) == null);
    try expect(cfg.iface(42) != null and cfg.iface(42).?.wiphy == b);
}

test "an interface a socket owns goes with it" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var a: A = .{};
    a.init();
    a.w.int32(nl.ATTR.WIPHY, 0);
    a.w.string(nl.ATTR.IFNAME, "mon1");
    a.w.int32(nl.ATTR.IFTYPE, nl.IFTYPE.MONITOR);
    a.w.flag(nl.ATTR.SOCKET_OWNER);
    var rb: [256]u8 = undefined;
    t.send(req(&rb, nl.FAMILY_ID, REQ, 3, nl.CMD.NEW_INTERFACE, a.bytes()), true, .{}, 0);
    try expect(t.cfg.iface(4) != null);
    t.clear();
    t.cfg.portClosed(78, &t.ev);
    try expect(t.cfg.iface(4) != null);
    t.cfg.portClosed(77, &t.ev);
    try expect(t.cfg.iface(4) == null);
    try expectEqual(@as(usize, 1), t.ev.list.items.len);
}

// Scanning.

fn ssidElement(buf: []u8, ssid: []const u8) []u8 {
    buf[0] = 0;
    buf[1] = @intCast(ssid.len);
    @memcpy(buf[2..][0..ssid.len], ssid);
    return buf[0 .. 2 + ssid.len];
}

test "a scan: asked, told to scan, its results dumped, then forgotten" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var a: A = .{};
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    const ssids = a.w.open(nl.ATTR.SCAN_SSIDS);
    a.w.attr(1, "");
    a.w.close(ssids);
    const freqs = a.w.open(nl.ATTR.SCAN_FREQUENCIES);
    a.w.int32(1, 2412);
    a.w.int32(2, 2437);
    a.w.int32(3, 5180);
    a.w.close(freqs);
    a.w.attr(nl.ATTR.IE, &.{ 1, 2, 0x82, 0x84 });
    const scan_req = a.bytes();
    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    // Down: ENETDOWN.
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.TRIGGER_SCAN, scan_req), true, .{}, 0);
    try expectEqual(@as(i32, -100), errnoOf(first(t.messages(&mb))));
    try expect(t.cfg.setUp(3, true, &t.ev));
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.TRIGGER_SCAN, scan_req), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    try expectEqual(@as(u32, 1), t.stub.scans);
    try expectEqual(@as(usize, 3), t.stub.n_freqs);
    try expectEqual(@as(usize, 1), t.stub.n_ssids);
    try expectEqualSlices(u8, &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }, &t.stub.bssid);
    // TRIGGER_SCAN told to `scan`, as Linux lays it out.
    try expectEqual(@as(usize, 1), t.ev.list.items.len);
    const e = first(t.ev.list.items[0].bytes);
    try expectEqual(nl.GROUP_SCAN, t.ev.list.items[0].group);
    try expectEqual(@as(u32, 0), e.header.seq);
    try expectEqual(@as(u8, nl.CMD.TRIGGER_SCAN), e.body[0]);
    var order: genl.Attrs = .{ .bytes = attrsOf(e) };
    for ([_]u16{ nl.ATTR.WIPHY, nl.ATTR.IFINDEX, nl.ATTR.WDEV, nl.ATTR.SCAN_SSIDS, nl.ATTR.SCAN_FREQUENCIES, nl.ATTR.IE }) |k|
        try expectEqual(k, order.next().?.type);
    var fi: genl.Attrs = .{ .bytes = getAttr(attrsOf(e), nl.ATTR.SCAN_FREQUENCIES).? };
    const f0 = fi.next().?;
    try expectEqual(@as(u16, 0), f0.type);
    try expectEqual(@as(u32, 2412), genl.u32Of(f0.data));
    // Another while it runs: EBUSY.
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.TRIGGER_SCAN, scan_req), true, .{}, 0);
    try expectEqual(@as(i32, -16), errnoOf(first(t.messages(&mb))));

    // What the radio heard, then the scan's end.
    var ie: [64]u8 = undefined;
    const ies = ssidElement(&ie, "office");
    const now: u64 = 5 * std.time.ns_per_s;
    try expect(t.cfg.scanResult(0, .{ .bssid = .{ 2, 0, 0, 0, 0, 0xaa }, .freq = 2437, .tsf = 1234, .capability = 0x0411, .signal_mbm = -4200, .ies = ies, .probe_response = true }, now));
    try expect(t.cfg.scanResult(0, .{ .bssid = .{ 2, 0, 0, 0, 0, 0xbb }, .freq = 5180, .ies = ies }, now));
    try expect(!t.cfg.scanResult(0, .{ .bssid = .{ 2, 0, 0, 0, 0, 0xcc }, .freq = 4000, .ies = ies }, now));
    t.clear();
    t.cfg.scanDone(0, false, &t.ev);
    try expectEqual(@as(u8, nl.CMD.NEW_SCAN_RESULTS), t.ev.list.items[0].bytes[16]);

    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    t.send(req(&rb, nl.FAMILY_ID, REQ | DUMP, 6, nl.CMD.GET_SCAN, a.bytes()), false, .{}, now + 250 * std.time.ns_per_ms);
    const all = t.messages(&mb);
    try expectEqual(@as(usize, 3), count(all));
    const b = first(all);
    try expectEqual(@as(u8, nl.CMD.NEW_SCAN_RESULTS), b.body[0]);
    try expectEqual(genl.NLM_F_MULTI, b.header.flags);
    const bss = getAttr(attrsOf(b), nl.ATTR.BSS).?;
    var bo: genl.Attrs = .{ .bytes = bss };
    for ([_]u16{ nl.BSS.BSSID, nl.BSS.PRESP_DATA, nl.BSS.TSF, nl.BSS.INFORMATION_ELEMENTS, nl.BSS.BEACON_INTERVAL, nl.BSS.CAPABILITY, nl.BSS.FREQUENCY, nl.BSS.FREQUENCY_OFFSET, nl.BSS.SEEN_MS_AGO, nl.BSS.LAST_SEEN_BOOTTIME, nl.BSS.SIGNAL_MBM, nl.BSS.USE_FOR }) |k|
        try expectEqual(k, bo.next().?.type);
    try expectEqualSlices(u8, ies, getAttr(bss, nl.BSS.INFORMATION_ELEMENTS).?);
    try expectEqual(@as(u32, 2437), genl.u32Of(getAttr(bss, nl.BSS.FREQUENCY).?));
    try expectEqual(@as(u32, 250), genl.u32Of(getAttr(bss, nl.BSS.SEEN_MS_AGO).?));
    try expectEqual(@as(u32, @bitCast(@as(i32, -4200))), genl.u32Of(getAttr(bss, nl.BSS.SIGNAL_MBM).?));
    // The one from a beacon has its beacon data too.
    var it: genl.Messages = .{ .bytes = all };
    _ = it.next();
    const b2 = getAttr(attrsOf(it.next().?), nl.ATTR.BSS).?;
    try expect(getAttr(b2, nl.BSS.BEACON_IES) != null);
    try expect(getAttr(b2, nl.BSS.PRESP_DATA) == null);

    // 31 s later, gone.
    t.send(req(&rb, nl.FAMILY_ID, REQ | DUMP, 7, nl.CMD.GET_SCAN, a.bytes()), false, .{}, now + 31 * std.time.ns_per_s);
    try expectEqual(@as(usize, 1), count(t.messages(&mb)));

    // No interface named: the dump ends with EINVAL in its DONE.
    t.send(req(&rb, nl.FAMILY_ID, REQ | DUMP, 7, nl.CMD.GET_SCAN, &.{}), false, .{}, now);
    const d = first(t.messages(&mb));
    try expectEqual(genl.NLMSG_DONE, d.header.type);
    try expectEqual(@as(i32, -22), std.mem.readInt(i32, d.body[0..4], .little));
}

test "a scan's requests Linux refuses" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    _ = t.cfg.setUp(3, true, &t.ev);
    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    const cases = [_]struct { freqs: []const u32, ssids: usize, flags: u32, errno: i32 }{
        // A frequency twice; one the radio has not; too many SSIDs; a
        // random address the radio cannot do.
        .{ .freqs = &.{ 2412, 2412 }, .ssids = 0, .flags = 0, .errno = -22 },
        .{ .freqs = &.{2400}, .ssids = 0, .flags = 0, .errno = -22 },
        .{ .freqs = &.{}, .ssids = 5, .flags = 0, .errno = -22 },
        .{ .freqs = &.{}, .ssids = 0, .flags = nl.SCAN_FLAG.RANDOM_ADDR, .errno = -95 },
    };
    for (cases) |c| {
        var a: A = .{};
        a.init();
        a.w.int32(nl.ATTR.IFINDEX, 3);
        if (c.freqs.len != 0) {
            const n = a.w.open(nl.ATTR.SCAN_FREQUENCIES);
            for (c.freqs, 0..) |f, i| a.w.int32(@intCast(i), f);
            a.w.close(n);
        }
        if (c.ssids != 0) {
            const n = a.w.open(nl.ATTR.SCAN_SSIDS);
            for (0..c.ssids) |i| a.w.attr(@intCast(i), "x");
            a.w.close(n);
        }
        if (c.flags != 0) a.w.int32(nl.ATTR.SCAN_FLAGS, c.flags);
        t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.TRIGGER_SCAN, a.bytes()), true, .{}, 0);
        try expectEqual(c.errno, errnoOf(first(t.messages(&mb))));
    }
    try expectEqual(@as(u32, 0), t.stub.scans);
    // With every channel: the 13 and the 25, none disabled.
    var a: A = .{};
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.TRIGGER_SCAN, a.bytes()), true, .{}, 0);
    try expectEqual(@as(usize, 38), t.stub.n_freqs);
    // Aborted: the radio is told, SCAN_ABORTED follows its end.
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.ABORT_SCAN, a.bytes()), true, .{}, 0);
    try expect(t.stub.aborted);
    t.clear();
    t.cfg.scanDone(0, true, &t.ev);
    try expectEqual(@as(u8, nl.CMD.SCAN_ABORTED), t.ev.list.items[0].bytes[16]);
    // Going down ends a scan.
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.TRIGGER_SCAN, a.bytes()), true, .{}, 0);
    t.clear();
    _ = t.cfg.setUp(3, false, &t.ev);
    try expectEqual(@as(u8, nl.CMD.SCAN_ABORTED), t.ev.list.items[0].bytes[16]);
}

test "the regulatory domain: the world's" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.GET_REG, &.{}), false, .{}, 0);
    const m = first(t.messages(&mb));
    try expectEqualSlices(u8, "00\x00", getAttr(attrsOf(m), nl.ATTR.REG_ALPHA2).?);
    var rules: genl.Attrs = .{ .bytes = getAttr(attrsOf(m), nl.ATTR.REG_RULES).? };
    const r0 = rules.next().?;
    try expectEqual(@as(u32, 2402000), genl.u32Of(getAttr(r0.data, nl.REG_RULE.FREQ_RANGE_START).?));
    try expectEqual(@as(u32, 600), genl.u32Of(getAttr(r0.data, nl.REG_RULE.POWER_RULE_MAX_ANT_GAIN).?));
    var n: usize = 1;
    while (rules.next()) |_| n += 1;
    try expectEqual(@as(usize, 8), n);
}

/// The channel at `freq` as a wiphy dump tells it: its flags as
/// attributes and its power.
const Told = struct { disabled: bool, no_ir: bool, radar: bool, power: u32 };

fn toldChannel(t: *T, freq: u32) ?Told {
    var rb: [256]u8 = undefined;
    var mb: [65536]u8 = undefined;
    var a: A = .{};
    a.init();
    a.w.int32(nl.ATTR.WIPHY, 0);
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.GET_WIPHY, a.bytes()), false, .{}, 0);
    var bands: genl.Attrs = .{ .bytes = getAttr(attrsOf(first(t.messages(&mb))), nl.ATTR.WIPHY_BANDS) orelse return null };
    while (bands.next()) |band| {
        var fi: genl.Attrs = .{ .bytes = getAttr(band.data, nl.BAND_ATTR.FREQS) orelse continue };
        while (fi.next()) |c| {
            if (genl.u32Of(getAttr(c.data, nl.FREQUENCY_ATTR.FREQ).?) != freq) continue;
            return .{
                .disabled = getAttr(c.data, nl.FREQUENCY_ATTR.DISABLED) != null,
                .no_ir = getAttr(c.data, nl.FREQUENCY_ATTR.NO_IR) != null,
                .radar = getAttr(c.data, nl.FREQUENCY_ATTR.RADAR) != null,
                .power = genl.u32Of(getAttr(c.data, nl.FREQUENCY_ATTR.MAX_TX_POWER).?),
            };
        }
    }
    return null;
}

fn setReg(t: *T, alpha2: []const u8, admin: bool) i32 {
    var rb: [256]u8 = undefined;
    var mb: [4096]u8 = undefined;
    var a: A = .{};
    a.init();
    a.w.string(nl.ATTR.REG_ALPHA2, alpha2);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.REQ_SET_REG, a.bytes()), admin, .{}, 0);
    return errnoOf(first(t.messages(&mb)));
}

test "the regulatory domain: a country set (REQ_SET_REG), told, and the channels held to it" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    // The world's: channel 13 and 36 passive, 100 radar, all 20 dBm.
    try expectEqual(Told{ .disabled = false, .no_ir = true, .radar = false, .power = 2000 }, toldChannel(&t, 2472).?);
    try expectEqual(Told{ .disabled = false, .no_ir = true, .radar = false, .power = 2000 }, toldChannel(&t, 5180).?);
    try expectEqual(Told{ .disabled = false, .no_ir = true, .radar = true, .power = 2000 }, toldChannel(&t, 5500).?);
    try expectEqual(Told{ .disabled = false, .no_ir = false, .radar = false, .power = 2000 }, toldChannel(&t, 2412).?);

    // Only with CAP_NET_ADMIN; two letters, or "00"; a hint type other
    // than the user's is not here.
    try expectEqual(@as(i32, -1), setReg(&t, "SE", false));
    try expectEqual(@as(i32, -22), setReg(&t, "S", true));
    try expectEqual(@as(i32, -22), setReg(&t, "1E", true));
    try expectEqual(@as(i32, -34), setReg(&t, "SWE", true));
    {
        var rb: [256]u8 = undefined;
        var mb: [4096]u8 = undefined;
        var a: A = .{};
        a.init();
        t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.REQ_SET_REG, a.bytes()), true, .{}, 0);
        try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));
        a.init();
        a.w.string(nl.ATTR.REG_ALPHA2, "SE");
        a.w.int32(nl.ATTR_USER_REG_HINT_TYPE, nl.USER_REG_HINT_INDOOR);
        t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.REQ_SET_REG, a.bytes()), true, .{}, 0);
        try expectEqual(@as(i32, -95), errnoOf(first(t.messages(&mb))));
    }
    // A country the database does not hold: answered, nothing changes.
    try expectEqual(@as(i32, 0), setReg(&t, "XX", true));
    try expectEqual(@as(usize, 0), t.ev.list.items.len);

    // Sweden: REG_CHANGE on `regulatory`, by the user, a country.
    try expectEqual(@as(i32, 0), setReg(&t, "SE", true));
    try expectEqual(@as(usize, 1), t.ev.list.items.len);
    try expectEqual(nl.GROUP_REGULATORY, t.ev.list.items[0].group);
    const e = first(t.ev.list.items[0].bytes);
    try expectEqual(@as(u8, nl.CMD.REG_CHANGE), e.body[0]);
    try expectEqual(@as(u8, 1), getAttr(attrsOf(e), nl.ATTR.REG_INITIATOR).?[0]);
    try expectEqual(@as(u8, 0), getAttr(attrsOf(e), nl.ATTR.REG_TYPE).?[0]);
    try expectEqualSlices(u8, "SE\x00", getAttr(attrsOf(e), nl.ATTR.REG_ALPHA2).?);
    // The same again: nothing told.
    try expectEqual(@as(i32, 0), setReg(&t, "se", true));
    try expectEqual(@as(usize, 0), t.ev.list.items.len);
    // GET_REG tells Sweden's rules and its DFS region (ETSI).
    {
        var rb: [256]u8 = undefined;
        var mb: [16384]u8 = undefined;
        t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.GET_REG, &.{}), false, .{}, 0);
        const m = first(t.messages(&mb));
        try expectEqualSlices(u8, "SE\x00", getAttr(attrsOf(m), nl.ATTR.REG_ALPHA2).?);
        try expectEqual(@as(u8, 2), getAttr(attrsOf(m), nl.ATTR_DFS_REGION).?[0]);
        var rules: genl.Attrs = .{ .bytes = getAttr(attrsOf(m), nl.ATTR.REG_RULES).? };
        var n: usize = 0;
        while (rules.next()) |_| n += 1;
        try expectEqual(@as(usize, 7), n);
    }
    // The channels: 13 and 36 open (36 allows 23 dBm, more than the
    // radio's own 20), 100 radar but not passive, 149 at 13 dBm.
    try expectEqual(Told{ .disabled = false, .no_ir = false, .radar = false, .power = 2000 }, toldChannel(&t, 2472).?);
    try expectEqual(Told{ .disabled = false, .no_ir = false, .radar = false, .power = 2000 }, toldChannel(&t, 5180).?);
    try expectEqual(Told{ .disabled = false, .no_ir = false, .radar = true, .power = 2000 }, toldChannel(&t, 5500).?);
    try expectEqual(@as(u32, 1300), toldChannel(&t, 5745).?.power);
    // The world's again.
    try expectEqual(@as(i32, 0), setReg(&t, "00", true));
    try expectEqual(@as(u8, 1), getAttr(attrsOf(first(t.ev.list.items[0].bytes)), nl.ATTR.REG_TYPE).?[0]);
    try expect(getAttr(attrsOf(first(t.ev.list.items[0].bytes)), nl.ATTR.REG_ALPHA2) == null);
    try expect(toldChannel(&t, 2472).?.no_ir);
}

test "the regulatory domain: an access point's Country element narrows it while connected" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    const BSS = [6]u8{ 2, 0, 0, 0, 0, 0x42 };
    // An access point that claims the US's rules at full power: 30 dBm
    // on channels 1 to 11, 5 GHz at 30.
    const ies = [_]u8{ 0, 2, 'a', 'p', 7, 12, 'U', 'S', ' ', 1, 11, 30, 36, 4, 30, 149, 5, 30 };
    try expect(t.cfg.scanResult(0, .{ .bssid = BSS, .freq = 2412, .ies = &ies }, 0));
    t.clear();
    t.cfg.connectResult(3, BSS, 0, &.{}, &.{}, &t.ev);
    // CONNECT, then REG_CHANGE by the Country element, an intersection.
    try expectEqual(@as(usize, 2), t.ev.list.items.len);
    const e = first(t.ev.list.items[1].bytes);
    try expectEqual(@as(u8, nl.CMD.REG_CHANGE), e.body[0]);
    try expectEqual(@as(u8, 3), getAttr(attrsOf(e), nl.ATTR.REG_INITIATOR).?[0]);
    try expectEqual(@as(u8, 3), getAttr(attrsOf(e), nl.ATTR.REG_TYPE).?[0]);
    // Never wider than the world's: 20 dBm, 5 GHz still passive, channels
    // 12 and 13 (which it did not name) gone, those 52 to 144 gone.
    try expectEqual(Told{ .disabled = false, .no_ir = false, .radar = false, .power = 2000 }, toldChannel(&t, 2437).?);
    try expect(toldChannel(&t, 5180).?.no_ir);
    try expectEqual(@as(u32, 2000), toldChannel(&t, 5180).?.power);
    try expect(toldChannel(&t, 2472).?.disabled);
    try expect(toldChannel(&t, 5500).?.disabled);
    // Disconnected: the world's again, told.
    t.clear();
    t.cfg.disconnected(3, 3, false, &t.ev);
    try expectEqual(@as(usize, 2), t.ev.list.items.len);
    try expectEqual(@as(u8, nl.CMD.REG_CHANGE), first(t.ev.list.items[1].bytes).body[0]);
    try expect(!toldChannel(&t, 2472).?.disabled);
    try expect(toldChannel(&t, 2472).?.no_ir);
}

// Frames and the station layer.

test "registering for frames, with Linux's errors" {
    var t: T = undefined;
    t.init(true);
    defer t.deinit();
    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    const Case = struct { kind: ?u16, match: []const u8, errno: i32, msg: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .kind = null, .match = &.{ 0x04, 0x0a }, .errno = 0 },
        .{ .kind = null, .match = &.{0x04}, .errno = -114, .msg = "Match already configured" },
        .{ .kind = 0x0008, .match = &.{}, .errno = -22, .msg = "frame type not management" },
        .{ .kind = 0x00d1, .match = &.{}, .errno = -22, .msg = "Invalid frame type" },
        .{ .kind = 0x0040, .match = &.{}, .errno = -22, .msg = "Registration to specific type not supported" },
        .{ .kind = 0x00b0, .match = &.{0x03}, .errno = -22, .msg = "Authentication algorithm number required" },
        .{ .kind = 0x00b0, .match = &.{ 0x03, 0x00 }, .errno = 0 },
    };
    for (cases) |c| {
        var a: A = .{};
        a.init();
        a.w.int32(nl.ATTR.IFINDEX, 3);
        if (c.kind) |k| a.w.int16(nl.ATTR.FRAME_TYPE, k);
        a.w.attr(nl.ATTR.FRAME_MATCH, c.match);
        t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.REGISTER_FRAME, a.bytes()), true, .{ .cap = true, .ext = true }, 0);
        const m = first(t.messages(&mb));
        try expectEqual(c.errno, errnoOf(m));
        if (c.msg) |s| {
            const tlvs = m.body[4 + 16 ..];
            try expectEqualStrings(s, std.mem.sliceTo(getAttr(tlvs, genl.NLMSGERR_ATTR_MSG).?, 0));
        }
    }
    // Without a match: EINVAL.
    var a: A = .{};
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.REGISTER_FRAME, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));

    // An action frame of the matching category to the port that asked.
    var frame: [26]u8 = @splat(0);
    frame[0] = 0xd0;
    frame[24] = 0x04;
    frame[25] = 0x0a;
    t.clear();
    try expect(t.cfg.rxMgmt(3, 2437, -40, &frame, &t.ev));
    try expectEqual(@as(u32, 77), t.ev.list.items[0].port);
    try expectEqualSlices(u8, &frame, getAttr(attrsOf(first(t.ev.list.items[0].bytes)), nl.ATTR.FRAME).?);
    frame[24] = 0x05;
    try expect(!t.cfg.rxMgmt(3, 2437, -40, &frame, &t.ev));
    // Gone with the socket.
    frame[24] = 0x04;
    t.cfg.portClosed(77, &t.ev);
    try expect(!t.cfg.rxMgmt(3, 2437, -40, &frame, &t.ev));
}

test "the joining commands: checked as Linux, then EOPNOTSUPP without a station layer" {
    var t: T = undefined;
    t.init(false);
    defer t.deinit();
    _ = t.cfg.setUp(3, true, &t.ev);
    var rb: [256]u8 = undefined;
    var mb: [16384]u8 = undefined;
    var a: A = .{};
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.MAC, &.{ 2, 0, 0, 0, 0, 0xaa });
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.AUTHENTICATE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));
    a.w.int32(nl.ATTR.AUTH_TYPE, 0);
    a.w.attr(nl.ATTR.SSID, "office");
    a.w.int32(nl.ATTR.WIPHY_FREQ, 2437);
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.AUTHENTICATE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -95), errnoOf(first(t.messages(&mb))));
    // Without a frame registration either.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.FRAME_MATCH, &.{0x04});
    t.send(req(&rb, nl.FAMILY_ID, REQ, 4, nl.CMD.REGISTER_FRAME, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -95), errnoOf(first(t.messages(&mb))));
}

/// A station layer that writes down what it was asked.
const Sl = struct {
    auths: u32 = 0,
    auth_type: u32 = 0,
    auth_data_len: usize = 0,
    assoc: ?radio.AssocRequest = null,
    keys: u32 = 0,
    last_key_pairwise: bool = false,
    authorized: ?bool = null,
    leaves: u32 = 0,
    last_reason: u16 = 0,
    last_local: bool = true,
    cp_payload: [64]u8 = undefined,
    cp_len: usize = 0,

    fn of(ctx: *anyopaque) *Sl {
        const t: *Stub = @ptrCast(@alignCast(ctx));
        return &@as(*TS, @fieldParentPtr("stub", t)).sl;
    }
    fn auth(ctx: *anyopaque, a: *const radio.AuthRequest) radio.Error!void {
        const s = of(ctx);
        s.auths += 1;
        s.auth_type = a.auth_type;
        s.auth_data_len = a.auth_data.len;
    }
    fn assocFn(ctx: *anyopaque, a: *const radio.AssocRequest) radio.Error!void {
        of(ctx).assoc = a.*;
    }
    fn deauth(ctx: *anyopaque, ifindex: u32, bssid: radio.Addr, reason: u16, local: bool, disassoc: bool) radio.Error!void {
        _ = .{ ifindex, bssid, disassoc };
        const s = of(ctx);
        s.leaves += 1;
        s.last_reason = reason;
        s.last_local = local;
    }
    fn addKey(ctx: *anyopaque, k: *const radio.KeyRequest) radio.Error!void {
        const s = of(ctx);
        s.keys += 1;
        s.last_key_pairwise = k.pairwise;
    }
    fn authorize(ctx: *anyopaque, ifindex: u32, mac: radio.Addr, yes: bool) radio.Error!void {
        _ = .{ ifindex, mac };
        of(ctx).authorized = yes;
    }
    fn station(ctx: *anyopaque, ifindex: u32, mac: radio.Addr) ?radio.StationInfo {
        _ = .{ ctx, ifindex, mac };
        return .{ .rx_packets = 7, .tx_packets = 5, .signal_dbm = -30, .tx_rate = 540, .authorized = true, .authenticated = true, .associated = true, .mfp = true };
    }
    fn cpTx(ctx: *anyopaque, r: *const radio.ControlPortTx) radio.Error!void {
        const s = of(ctx);
        @memcpy(s.cp_payload[0..r.payload.len], r.payload);
        s.cp_len = r.payload.len;
    }
};

const sl_mlme: radio.Mlme = .{
    .auth = Sl.auth,
    .assoc = Sl.assocFn,
    .deauth = Sl.deauth,
    .add_key = Sl.addKey,
    .authorize = Sl.authorize,
    .station = Sl.station,
    .mgmt_tx = Stub.tx,
    .control_port_tx = Sl.cpTx,
};
const sl_ops: radio.Ops = .{ .scan = Stub.scan, .abort_scan = Stub.abort, .mlme = &sl_mlme };

/// `T` with a station layer below.
const TS = struct {
    stub: Stub = .{},
    sl: Sl = .{},
    desc: radio.Description,
    t: T,
};

const BSSID: radio.Addr = .{ 2, 0, 0, 0, 0, 0xaa };

fn joinAttrs(a: *A) void {
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.MAC, &BSSID);
    a.w.attr(nl.ATTR.SSID, "office");
    a.w.int32(nl.ATTR.WIPHY_FREQ, 2437);
}

test "joining through the station layer: authenticate, associate, keys, authorized, the events, leaving" {
    var ts: TS = undefined;
    ts.desc = description(true);
    for ([_]u32{ nl.EXT_FEATURE_CONTROL_PORT_OVER_NL80211, nl.EXT_FEATURE_CONTROL_PORT_NO_PREAUTH }) |f| ts.desc.ext_features[f / 8] |= @as(u8, 1) << @intCast(f % 8);
    ts.stub = .{};
    ts.sl = .{};
    ts.t = .{
        .desc = ts.desc,
        .cfg = .{ .allocator = testing.allocator },
        .ev = .{ .allocator = testing.allocator },
        .out = .{ .allocator = testing.allocator },
    };
    const t = &ts.t;
    _ = t.cfg.addRadio(.{ .ctx = &ts.stub, .ops = &sl_ops, .desc = &ts.desc }, "wlan0", &t.ev).?;
    defer t.deinit();
    _ = t.cfg.setUp(3, true, &t.ev);
    var rb: [512]u8 = undefined;
    var mb: [16384]u8 = undefined;
    var a: A = .{};

    // Not among the scan's results: ENOENT.
    joinAttrs(&a);
    a.w.int32(nl.ATTR.AUTH_TYPE, nl.AUTHTYPE_OPEN_SYSTEM);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.AUTHENTICATE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -2), errnoOf(first(t.messages(&mb))));
    var ie: [64]u8 = undefined;
    try expect(t.cfg.scanResult(0, .{ .bssid = BSSID, .freq = 2437, .capability = 0x0011, .ies = ssidElement(&ie, "office") }, 0));
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.AUTHENTICATE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    try expectEqual(@as(u32, 1), ts.sl.auths);
    // SAE needs its data, at least the transaction and status.
    joinAttrs(&a);
    a.w.int32(nl.ATTR.AUTH_TYPE, nl.AUTHTYPE_SAE);
    a.w.attr(nl.ATTR.AUTH_DATA, &.{ 1, 0 });
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.AUTHENTICATE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));
    joinAttrs(&a);
    a.w.int32(nl.ATTR.AUTH_TYPE, nl.AUTHTYPE_SAE);
    a.w.attr(nl.ATTR.AUTH_DATA, &.{ 1, 0, 0, 0, 19, 0 });
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.AUTHENTICATE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    try expect(ts.sl.auth_type == nl.AUTHTYPE_SAE and ts.sl.auth_data_len == 6);
    // What the AP answered, told on mlme.
    t.clear();
    t.cfg.mlmeFrame(3, nl.CMD.AUTHENTICATE, &.{ 0xb0, 0, 0, 0 }, &.{}, &t.ev);
    try expectEqual(nl.GROUP_MLME, t.ev.list.items[0].group);
    try expectEqualSlices(u8, &.{ 0xb0, 0, 0, 0 }, getAttr(attrsOf(first(t.ev.list.items[0].bytes)), nl.ATTR.FRAME).?);

    // Association: a cipher the radio does not have is EINVAL.
    joinAttrs(&a);
    a.w.int32(nl.ATTR.CIPHER_SUITES_PAIRWISE, 0x000FAC02);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.ASSOCIATE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));
    joinAttrs(&a);
    a.w.int32(nl.ATTR.CIPHER_SUITES_PAIRWISE, radio.CIPHER_CCMP);
    a.w.int32(nl.ATTR.USE_MFP, nl.MFP_REQUIRED);
    a.w.flag(nl.ATTR.CONTROL_PORT);
    a.w.flag(nl.ATTR.CONTROL_PORT_OVER_NL80211);
    a.w.flag(nl.ATTR.SOCKET_OWNER);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.ASSOCIATE, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    const as = ts.sl.assoc.?;
    try expect(as.use_mfp and as.control_port and as.control_port_over_nl80211 and as.privacy);
    try expectEqual(@as(u32, 77), as.owner_port);
    try expectEqual(radio.CIPHER_CCMP, as.pairwise);
    // Keys before the connection: ENOLINK.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.MAC, &BSSID);
    var k = a.w.open(nl.ATTR.KEY);
    a.w.attr(nl.KEY.DATA, &@as([16]u8, @splat(1)));
    a.w.int32(nl.KEY.CIPHER, radio.CIPHER_CCMP);
    a.w.int8(nl.KEY.IDX, 0);
    a.w.close(k);
    const pairwise_key = a.bytes();
    var keep: [512]u8 = undefined;
    @memcpy(keep[0..pairwise_key.len], pairwise_key);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.NEW_KEY, keep[0..pairwise_key.len]), true, .{}, 0);
    try expectEqual(@as(i32, -67), errnoOf(first(t.messages(&mb))));
    // Connected: CONNECT told, then the key taken.
    t.clear();
    t.cfg.connectResult(3, BSSID, 0, &.{ 48, 0 }, &.{ 1, 0 }, &t.ev);
    const c = first(t.ev.list.items[0].bytes);
    try expectEqual(@as(u8, nl.CMD.CONNECT), c.body[0]);
    try expectEqual(@as(u16, 0), genl.u16Of(getAttr(attrsOf(c), nl.ATTR.STATUS_CODE).?));
    try expectEqualSlices(u8, &.{ 48, 0 }, getAttr(attrsOf(c), nl.ATTR.REQ_IE).?);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.NEW_KEY, keep[0..pairwise_key.len]), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    try expect(ts.sl.keys == 1 and ts.sl.last_key_pairwise);
    // A key of a length its cipher does not have; a pairwise key not at
    // index 0; a group key at index 4.
    for ([_]struct { len: usize, idx: u8, mac: bool }{ .{ .len = 5, .idx = 0, .mac = true }, .{ .len = 16, .idx = 1, .mac = true }, .{ .len = 16, .idx = 4, .mac = false } }) |bad| {
        a.init();
        a.w.int32(nl.ATTR.IFINDEX, 3);
        if (bad.mac) a.w.attr(nl.ATTR.MAC, &BSSID);
        k = a.w.open(nl.ATTR.KEY);
        a.w.attr(nl.KEY.DATA, (&@as([16]u8, @splat(1)))[0..bad.len]);
        a.w.int32(nl.KEY.CIPHER, radio.CIPHER_CCMP);
        a.w.int8(nl.KEY.IDX, bad.idx);
        a.w.close(k);
        t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.NEW_KEY, a.bytes()), true, .{}, 0);
        try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));
    }
    try expectEqual(@as(u32, 1), ts.sl.keys);

    // Authorized; another flag is EINVAL.
    var flags: [8]u8 = undefined;
    std.mem.writeInt(u32, flags[0..4], 1 << nl.STA_FLAG_AUTHORIZED, .little);
    std.mem.writeInt(u32, flags[4..8], 1 << nl.STA_FLAG_AUTHORIZED, .little);
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.MAC, &BSSID);
    a.w.attr(nl.ATTR.STA_FLAGS2, &flags);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.SET_STATION, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    try expectEqual(@as(?bool, true), ts.sl.authorized);
    std.mem.writeInt(u32, flags[0..4], 1 << nl.STA_FLAG_MFP, .little);
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.MAC, &BSSID);
    a.w.attr(nl.ATTR.STA_FLAGS2, &flags);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.SET_STATION, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));

    // GET_STATION: NEW_STATION with what the station layer counted.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.MAC, &BSSID);
    t.send(req(&rb, nl.FAMILY_ID, REQ, 9, nl.CMD.GET_STATION, a.bytes()), false, .{}, 0);
    const st = first(t.messages(&mb));
    try expectEqual(@as(u8, nl.CMD.NEW_STATION), st.body[0]);
    const info = getAttr(attrsOf(st), nl.ATTR.STA_INFO).?;
    try expectEqual(@as(u32, 7), genl.u32Of(getAttr(info, nl.STA_INFO.RX_PACKETS).?));
    const sf = getAttr(info, nl.STA_INFO.STA_FLAGS).?;
    try expect(std.mem.readInt(u32, sf[4..8], .little) & (1 << nl.STA_FLAG_AUTHORIZED | 1 << nl.STA_FLAG_MFP) == 1 << nl.STA_FLAG_AUTHORIZED | 1 << nl.STA_FLAG_MFP);

    // The control port: sent, and what comes goes to the owner alone.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    a.w.attr(nl.ATTR.MAC, &BSSID);
    a.w.int16(nl.ATTR.CONTROL_PORT_ETHERTYPE, 0x888E);
    a.w.attr(nl.ATTR.FRAME, "eapol");
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.CONTROL_PORT_FRAME, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    try expectEqualSlices(u8, "eapol", ts.sl.cp_payload[0..ts.sl.cp_len]);
    t.clear();
    try expect(t.cfg.controlPortRx(3, BSSID, 0x888E, true, "eapol-in", &t.ev));
    try expectEqual(@as(u32, 77), t.ev.list.items[0].port);
    try expectEqual(@as(u32, 0), t.ev.list.items[0].group);
    const cp = attrsOf(first(t.ev.list.items[0].bytes));
    try expectEqualSlices(u8, "eapol-in", getAttr(cp, nl.ATTR.FRAME).?);
    try expect(getAttr(cp, nl.ATTR.CONTROL_PORT_NO_ENCRYPT) != null);

    // Another socket may not end the connection; the owner may.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    t.clear();
    nl.batch(&t.cfg, req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.DISCONNECT, a.bytes()), .{ .admin = true }, 78, .{}, &t.out, &t.ev, 0);
    try expectEqual(@as(i32, -1), errnoOf(first(t.messages(&mb))));
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.DISCONNECT, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, 0), errnoOf(first(t.messages(&mb))));
    try expect(ts.sl.leaves == 1 and ts.sl.last_reason == 3);
    t.clear();
    t.cfg.disconnected(3, 3, false, &t.ev);
    try expectEqual(@as(u8, nl.CMD.DISCONNECT), t.ev.list.items[0].bytes[16]);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.DISCONNECT, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -107), errnoOf(first(t.messages(&mb))));
    try expect(!t.cfg.controlPortRx(3, BSSID, 0x888E, true, "late", &t.ev));

    // Connected again, the owner's socket closes: the connection ends.
    joinAttrs(&a);
    a.w.flag(nl.ATTR.SOCKET_OWNER);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.ASSOCIATE, a.bytes()), true, .{}, 0);
    t.cfg.connectResult(3, BSSID, 0, &.{}, &.{}, &t.ev);
    t.cfg.portClosed(77, &t.ev);
    try expectEqual(@as(u32, 2), ts.sl.leaves);
    t.cfg.disconnected(3, 3, false, &t.ev);

    // Connected again, the interface brought down: the station leaves
    // with a deauthentication sent, reason 3 (DEAUTH_LEAVING), as
    // cfg80211_leave has mac80211 send one.
    joinAttrs(&a);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.ASSOCIATE, a.bytes()), true, .{}, 0);
    t.cfg.connectResult(3, BSSID, 0, &.{}, &.{}, &t.ev);
    _ = t.cfg.setUp(3, false, &t.ev);
    try expectEqual(@as(u32, 3), ts.sl.leaves);
    try expect(ts.sl.last_reason == 3 and !ts.sl.last_local);
    _ = t.cfg.setUp(3, true, &t.ev);

    // What wpa_supplicant asks and no radio here does: EOPNOTSUPP.
    a.init();
    a.w.int32(nl.ATTR.IFINDEX, 3);
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.FLUSH_PMKSA, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -95), errnoOf(first(t.messages(&mb))));
    t.send(req(&rb, nl.FAMILY_ID, REQ | ACK, 4, nl.CMD.SET_PMKSA, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -22), errnoOf(first(t.messages(&mb))));
    t.send(req(&rb, nl.FAMILY_ID, REQ | DUMP, 4, nl.CMD.GET_SURVEY, a.bytes()), true, .{}, 0);
    try expectEqual(@as(i32, -95), std.mem.readInt(i32, first(t.messages(&mb)).body[0..4], .little));
}

test "requests cut short or mangled never read past their bytes" {
    var t: T = undefined;
    t.init(true);
    defer t.deinit();
    _ = t.cfg.setUp(3, true, &t.ev);
    var prng = std.Random.DefaultPrng.init(0x80211);
    const rnd = prng.random();
    const cmds = [_]u8{ 1, 5, 6, 7, 8, 11, 12, 17, 18, 31, 32, 33, 37, 38, 39, 58, 59, 95, 114, 129, 3 };
    var rb: [512]u8 = undefined;
    for (0..4000) |i| {
        var attrs: [256]u8 = undefined;
        const n = rnd.uintLessThan(usize, attrs.len);
        rnd.bytes(attrs[0..n]);
        // Some with whole attributes of the types nl80211 reads.
        if (i % 2 == 0) {
            var w: genl.Writer = .{ .buf = &attrs };
            w.int32(nl.ATTR.IFINDEX, 3);
            const kind: u16 = rnd.uintLessThan(u16, 250);
            const len = rnd.uintLessThan(usize, 40);
            var data: [40]u8 = undefined;
            rnd.bytes(data[0..len]);
            w.attr(kind, data[0..len]);
        }
        const cmd = cmds[rnd.uintLessThan(usize, cmds.len)];
        const kind: u16 = if (cmd == 3 and i % 3 == 0) genl.GENL_ID_CTRL else nl.FAMILY_ID;
        const flags: u16 = REQ | (if (rnd.boolean()) DUMP else 0) | (if (rnd.boolean()) ACK else 0);
        var m = req(&rb, kind, flags, @intCast(i), cmd, attrs[0..n]);
        const cut = rnd.uintLessThan(usize, m.len + 1);
        if (i % 5 == 0) m = m[0..cut];
        t.send(m, true, .{ .cap = rnd.boolean(), .ext = rnd.boolean() }, @as(u64, i) * std.time.ns_per_ms);
        if (t.cfg.wiphy(0).?.scan != null) t.cfg.scanDone(0, false, &t.ev);
    }
}
