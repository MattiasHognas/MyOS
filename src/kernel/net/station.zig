//! The 802.11 station layer: what Linux's mac80211 does for a station
//! on a radio that sends and takes frames as they are (a "SoftMAC" one,
//! as the virtual pair CI tests with). Joining a BSS as `nl80211` asks
//! for it (authentication, open or SAE with the supplicant's fields;
//! association; leaving), the keys the supplicant installs, and the data
//! path: an Ethernet frame to a data frame through LLC/SNAP and back,
//! CCMP and GCMP in software with a replay check for each key, the port
//! closed to all but the control port's frames (EAPOL) until the
//! supplicant authorizes the AP, and management frames protected once
//! protected management frames are on: the pairwise key over
//! deauthentications, disassociations and robust action frames, BIP over
//! group-addressed ones, an unprotected deauthentication or
//! disassociation told as such (for the supplicant's SA Query) rather than
//! believed, and the AP's SA Query requests answered.
//!
//! No kernel dependencies: a step (a frame received, a request, a frame
//! to send, a deadline) changes the station and says in an `Out` what is
//! to be sent, told to `nl80211`, or given to the network device; the
//! kernel's half (`wlan.zig`) does that. Tested on the host
//! (`tests/host/station_test.zig`).
//!
//! The supplicant is a program (`wpa_supplicant`, or a test speaking
//! `nl80211` itself): the station layer does no 4-way handshake and no
//! SAE of its own, as mac80211 does none. Not here yet: QoS (WMM) data,
//! power save, roaming, aggregation, fragments; see `docs/todo.md`.

const std = @import("std");
const wifi = @import("wifi");
const frame = wifi.frame;
const ie = wifi.ie;
const cipher = wifi.cipher;
const bip = wifi.bip;

pub const Addr = [6]u8;

/// The longest frame handled: an MSDU of 2304 octets, its header, LLC/SNAP,
/// the CCMP or GCMP header and a 16-octet MIC.
pub const MAX_FRAME = 2400;
/// The longest Ethernet frame given to the network device or taken from
/// it: 1500 octets and its header.
pub const MAX_ETH = 1514;

/// How long an authentication or an association waits for the AP's
/// answer before it is tried again, and how often (mac80211's
/// `IEEE80211_AUTH_TIMEOUT` and `IEEE80211_AUTH_MAX_TRIES`).
pub const TIMEOUT_NS: u64 = 200 * std.time.ns_per_ms;
pub const MAX_TRIES = 3;
/// The same for an SAE frame (mac80211's `IEEE80211_AUTH_TIMEOUT_SAE`,
/// on a radio that reports no transmit status, as the virtual pair):
/// the AP answers a commit only once it has worked out its own, which
/// takes long, and a commit sent again before is answered again.
pub const SAE_TIMEOUT_NS: u64 = 2 * std.time.ns_per_s;

/// `NL80211_AUTHTYPE_*` the station layer does.
pub const AUTHTYPE_OPEN = 0;
pub const AUTHTYPE_SAE = 4;

pub const State = enum { idle, authenticating, authenticated, associating, associated };

pub const Error = error{ Busy, NotSupported, Invalid, NotConnected, Already, NotFound, NoLink };

/// A key installed (`NEW_KEY`).
pub const Key = struct {
    suite: u32,
    data: [32]u8 = @splat(0),
    len: usize,
    /// The next packet number to send with it.
    pn: u48 = 1,
    replay: cipher.Replay = .{},
};

/// What `nl80211` is to be told.
pub const Event = union(enum) {
    /// An authentication frame from the AP (`NL80211_CMD_AUTHENTICATE`).
    auth: []const u8,
    /// No answer to an authentication, or an association, after the
    /// tries (`TIMED_OUT`).
    auth_timeout: Addr,
    assoc_timeout: Addr,
    /// The association response (`NL80211_CMD_ASSOCIATE`), with the
    /// elements the request carried.
    assoc: struct { frame: []const u8, req_ie: []const u8 },
    /// The outcome of the association (`NL80211_CMD_CONNECT`).
    connect: struct { bssid: Addr, status: u16, req_ie: []const u8, resp_ie: []const u8 },
    /// A deauthentication or disassociation sent or received
    /// (`NL80211_CMD_DEAUTHENTICATE`, `DISASSOCIATE`).
    leave: struct { frame: []const u8, disassoc: bool },
    /// An unprotected deauthentication or disassociation where
    /// management frames are protected: not believed, told for the
    /// supplicant to ask the AP by SA Query (`NL80211_CMD_UNPROT_DEAUTHENTICATE`,
    /// `UNPROT_DISASSOCIATE`).
    unprot_leave: struct { frame: []const u8, disassoc: bool },
    /// An action frame for the programs that registered for it
    /// (`NL80211_CMD_FRAME`), decrypted if it came protected.
    rx_mgmt: []const u8,
    /// The connection is over (`NL80211_CMD_DISCONNECT`).
    disconnect: struct { reason: u16, by_ap: bool },
    /// A frame of the control port to the supplicant
    /// (`NL80211_CMD_CONTROL_PORT_FRAME`).
    control_port: struct { src: Addr, ethertype: u16, unencrypted: bool, payload: []const u8 },
};

/// What a step asks to be done, in this order: frames sent, the events
/// told, a frame given to the network device. Its buffers are its own;
/// the slices in it are valid until the next step that uses it.
pub const Out = struct {
    tx_buf: [MAX_FRAME]u8 = undefined,
    tx: ?[]const u8 = null,
    mgmt_buf: [MAX_FRAME]u8 = undefined,
    eth_buf: [MAX_FRAME]u8 = undefined,
    events: [2]Event = undefined,
    n_events: usize = 0,
    /// An Ethernet frame for the network device (in `eth_buf`).
    deliver: ?[]const u8 = null,

    pub fn reset(o: *Out) void {
        o.tx = null;
        o.n_events = 0;
        o.deliver = null;
    }

    fn event(o: *Out, e: Event) void {
        if (o.n_events < o.events.len) {
            o.events[o.n_events] = e;
            o.n_events += 1;
        }
    }

    pub fn eventList(o: *const Out) []const Event {
        return o.events[0..o.n_events];
    }

    /// A copy of the received management frame `f`, to tell.
    fn keep(o: *Out, f: []const u8) []const u8 {
        const n = @min(f.len, o.mgmt_buf.len);
        @memcpy(o.mgmt_buf[0..n], f[0..n]);
        return o.mgmt_buf[0..n];
    }
};

pub const Counters = struct {
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
    rx_packets: u32 = 0,
    tx_packets: u32 = 0,
    /// Frames dropped: not decrypted, replays, unprotected where
    /// protection is on, the port closed.
    rx_dropped: u32 = 0,
    /// Protected management frames taken (deauthentications,
    /// disassociations and action frames decrypted, or group-addressed
    /// ones whose BIP MIC held).
    rx_protected_mgmt: u32 = 0,
    /// Unprotected deauthentications and disassociations told as such.
    rx_unprot_mgmt: u32 = 0,
    /// SA Query requests from the AP answered.
    sa_query_answered: u32 = 0,
    /// Data frames to this station taken in hand, those passed over
    /// before decryption (not associated, not from the BSS, its own
    /// broadcasts back), and the source line of the last drop (for a
    /// failing test to tell).
    rx_data: u32 = 0,
    rx_data_ignored: u32 = 0,
    last_drop_line: u32 = 0,
};

pub const Station = struct {
    own: Addr,
    /// The rates of the band the BSS is on (in 500 kbit/s units, as the
    /// Supported Rates element has them).
    rates: [8]u8 = .{ 0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24 },
    ext_rates: [4]u8 = .{ 0x30, 0x48, 0x60, 0x6c },

    state: State = .idle,
    bssid: Addr = @splat(0),
    freq: u32 = 0,
    ssid: [32]u8 = undefined,
    ssid_len: usize = 0,
    auth_type: u32 = 0,
    /// The authentication transaction an answer may have: SAE's below
    /// the frame last sent are old (an answer to a commit sent again,
    /// come after the confirm) and dropped, as mac80211's
    /// `expected_transaction`.
    expected_transaction: u16 = 2,
    /// The frame tried again on a timeout, and how often it has been.
    retry_buf: [MAX_FRAME]u8 = undefined,
    retry_len: usize = 0,
    tries: u32 = 0,
    deadline: ?u64 = null,
    /// The association request's elements, told with its outcome.
    req_ie: [512]u8 = undefined,
    req_ie_len: usize = 0,

    aid: u14 = 0,
    mfp: bool = false,
    control_port: bool = false,
    control_port_ethertype: u16 = frame.ETH_P_PAE,
    control_port_over_nl80211: bool = false,
    authorized: bool = false,
    connected_at: u64 = 0,
    last_rx: u64 = 0,
    signal_dbm: i8 = 0,

    ptk: ?Key = null,
    /// Group keys by index (1 to 3) and the integrity group keys (4, 5).
    gtk: [8]?Key = @splat(null),
    seq: u12 = 0,
    counters: Counters = .{},

    fn nextSeq(s: *Station) u12 {
        s.seq +%= 1;
        return s.seq;
    }

    fn ssidOf(s: *const Station) []const u8 {
        return s.ssid[0..s.ssid_len];
    }

    /// Forget the BSS: keys, port and state.
    fn drop(s: *Station) void {
        s.state = .idle;
        s.deadline = null;
        s.retry_len = 0;
        s.tries = 0;
        s.authorized = false;
        s.mfp = false;
        s.control_port = false;
        s.control_port_over_nl80211 = false;
        s.aid = 0;
        if (s.ptk) |*k| std.crypto.secureZero(u8, &k.data);
        s.ptk = null;
        for (&s.gtk) |*g| if (g.*) |*k| {
            std.crypto.secureZero(u8, &k.data);
            g.* = null;
        };
    }

    /// Whether a frame from the AP belongs to the BSS being joined or
    /// joined.
    fn fromBss(s: *const Station, h: *const frame.Header) bool {
        return s.state != .idle and std.mem.eql(u8, &h.addr2, &s.bssid) and std.mem.eql(u8, &h.addr3, &s.bssid);
    }

    fn sendAgain(s: *Station, out: *Out, now: u64) void {
        s.tries += 1;
        const sae = s.state == .authenticating and s.auth_type == AUTHTYPE_SAE;
        s.deadline = now + if (sae) SAE_TIMEOUT_NS else TIMEOUT_NS;
        out.tx = s.retry_buf[0..s.retry_len];
    }

    // Requests.

    /// `AUTHENTICATE`: an authentication frame to `bssid` on `freq`
    /// (open: the first of two; SAE: the commit or the confirm the
    /// supplicant made, `auth_data`).
    pub fn authenticate(s: *Station, bssid: Addr, freq: u32, ssid: []const u8, auth_type: u32, ies: []const u8, auth_data: []const u8, now: u64, out: *Out) Error!void {
        if (s.state == .associated or s.state == .associating) {
            return if (std.mem.eql(u8, &bssid, &s.bssid)) error.Already else error.Busy;
        }
        if (ssid.len > 32 or ies.len > 1024) return error.Invalid;
        var alg: u16 = undefined;
        var transaction: u16 = 1;
        var status: u16 = 0;
        var rest: []const u8 = ies;
        switch (auth_type) {
            AUTHTYPE_OPEN => alg = frame.AuthAlg.open,
            AUTHTYPE_SAE => {
                alg = frame.AuthAlg.sae;
                if (auth_data.len < 4) return error.Invalid;
                transaction = std.mem.readInt(u16, auth_data[0..2], .little);
                status = std.mem.readInt(u16, auth_data[2..4], .little);
                rest = auth_data[4..];
                // (A confirm continues the exchange with the same AP.)
                if (transaction == 2 and !(s.state == .authenticating and std.mem.eql(u8, &bssid, &s.bssid))) return error.NoLink;
            },
            else => return error.NotSupported,
        }
        if (s.state != .authenticating or !std.mem.eql(u8, &bssid, &s.bssid)) s.drop();
        s.state = .authenticating;
        s.bssid = bssid;
        s.freq = freq;
        @memcpy(s.ssid[0..ssid.len], ssid);
        s.ssid_len = ssid.len;
        s.auth_type = auth_type;
        s.expected_transaction = if (auth_type == AUTHTYPE_SAE) transaction else 2;
        const f = frame.buildAuth(&s.retry_buf, s.own, bssid, s.nextSeq(), alg, transaction, status, rest) catch return error.Invalid;
        s.retry_len = f.len;
        s.tries = 0;
        s.sendAgain(out, now);
    }

    /// `ASSOCIATE`: the association request, with the elements the
    /// supplicant chose after the SSID and the rates.
    pub fn associate(s: *Station, bssid: Addr, opts: AssocOptions, ies: []const u8, now: u64, out: *Out) Error!void {
        if (s.state == .associated) return if (std.mem.eql(u8, &bssid, &s.bssid)) error.Already else error.Busy;
        if (s.state != .authenticated or !std.mem.eql(u8, &bssid, &s.bssid)) return error.NoLink;
        if (ies.len > s.req_ie.len - 64) return error.Invalid;
        var w: frame.Writer = .{ .buf = &s.req_ie };
        ie.put(&w, ie.Id.ssid, s.ssidOf()) catch return error.Invalid;
        ie.put(&w, ie.Id.supported_rates, &s.rates) catch return error.Invalid;
        ie.put(&w, ie.Id.ext_rates, &s.ext_rates) catch return error.Invalid;
        w.put(ies) catch return error.Invalid;
        s.req_ie_len = w.written().len;
        const cap = frame.CAP_ESS | frame.CAP_SHORT_SLOT | (if (opts.privacy) frame.CAP_PRIVACY else 0);
        const f = frame.buildAssocReq(&s.retry_buf, s.own, bssid, s.nextSeq(), cap, 10, s.req_ie[0..s.req_ie_len]) catch return error.Invalid;
        s.retry_len = f.len;
        s.tries = 0;
        s.mfp = opts.mfp;
        s.control_port = opts.control_port;
        s.control_port_ethertype = opts.control_port_ethertype;
        s.control_port_over_nl80211 = opts.control_port_over_nl80211;
        s.state = .associating;
        s.sendAgain(out, now);
    }

    pub const AssocOptions = struct {
        mfp: bool = false,
        control_port: bool = false,
        control_port_ethertype: u16 = frame.ETH_P_PAE,
        control_port_over_nl80211: bool = false,
        privacy: bool = false,
    };

    /// `DEAUTHENTICATE` or `DISASSOCIATE`: the frame to the AP (none if
    /// `local`), protected where management frames are; then forgotten,
    /// and told.
    pub fn leave(s: *Station, bssid: Addr, reason: u16, local: bool, disassoc: bool, out: *Out) Error!void {
        if (s.state == .idle or !std.mem.eql(u8, &bssid, &s.bssid)) return error.NotConnected;
        const was_connected = s.state == .associated;
        const sub = if (disassoc) frame.Mgmt.disassoc else frame.Mgmt.deauth;
        var plain: [64]u8 = undefined;
        const f = frame.buildLeave(&plain, sub, s.own, bssid, bssid, s.nextSeq(), reason) catch unreachable;
        if (!local) {
            if (s.mfp and s.ptk != null) {
                out.tx = s.protect(f, &out.tx_buf) catch null;
            } else {
                @memcpy(out.tx_buf[0..f.len], f);
                out.tx = out.tx_buf[0..f.len];
            }
        }
        out.event(.{ .leave = .{ .frame = out.keep(f), .disassoc = disassoc } });
        if (was_connected) out.event(.{ .disconnect = .{ .reason = reason, .by_ap = false } });
        s.drop();
    }

    /// `NEW_KEY`. (Written in place: a key with its replay counters is
    /// some hundreds of octets, kept off the stack.)
    pub fn addKey(s: *Station, idx: u8, suite: u32, data: []const u8, seq: []const u8, pairwise: bool) Error!void {
        if (s.state != .associated) return error.NoLink;
        if (data.len > 32 or seq.len > 6) return error.Invalid;
        if (pairwise and idx != 0) return error.Invalid;
        if (!pairwise and (idx == 0 or idx >= s.gtk.len)) return error.Invalid;
        if (pairwise or idx <= 3) {
            const kind = cipher.Kind.fromSuite(suite) orelse return error.NotSupported;
            if (data.len != kind.keyLen()) return error.Invalid;
        } else {
            // The integrity group keys (4, 5): BIP's.
            const kind = bip.Kind.fromSuite(suite) orelse return error.NotSupported;
            if (data.len != kind.keyLen()) return error.Invalid;
        }
        const slot: *?Key = if (pairwise) &s.ptk else &s.gtk[idx];
        slot.* = .{ .suite = suite, .len = data.len };
        const k = &slot.*.?;
        @memcpy(k.data[0..data.len], data);
        // A group key's receive counter starts at the one the AP said.
        if (!pairwise and idx <= 3 and seq.len > 0) {
            var b: [6]u8 = @splat(0);
            @memcpy(b[0..seq.len], seq);
            const start = std.mem.readInt(u48, &b, .little);
            if (start > 0) for (&k.replay.last) |*l| {
                l.* = start - 1;
            };
        }
        // An integrity group key's IPN is the last the AP used (the
        // IGTK KDE's): only a larger one is taken, as mac80211 takes it.
        if (!pairwise and idx > 3 and seq.len > 0) {
            var b: [6]u8 = @splat(0);
            @memcpy(b[0..seq.len], seq);
            k.replay.last[IPN_SLOT] = std.mem.readInt(u48, &b, .little);
        }
    }

    /// Where an integrity group key keeps its IPN (the slot of frames
    /// without a TID).
    const IPN_SLOT = 16;

    pub fn delKey(s: *Station, idx: u8, pairwise: bool) Error!void {
        if (pairwise) {
            if (s.ptk == null) return error.NotFound;
            s.ptk = null;
            return;
        }
        if (idx >= s.gtk.len or s.gtk[idx] == null) return error.NotFound;
        s.gtk[idx] = null;
    }

    /// `SET_STATION` with the authorized flag.
    pub fn authorize(s: *Station, mac: Addr, authorized: bool) Error!void {
        if (s.state != .associated or !std.mem.eql(u8, &mac, &s.bssid)) return error.NotFound;
        s.authorized = authorized;
    }

    /// Whether data other than the control port's passes.
    pub fn portOpen(s: *const Station) bool {
        return s.state == .associated and (!s.control_port or s.authorized);
    }

    /// A deadline passed (`now`): the frame tried again, or given up.
    pub fn tick(s: *Station, now: u64, out: *Out) void {
        const d = s.deadline orelse return;
        if (now < d) return;
        if (s.tries < MAX_TRIES) return s.sendAgain(out, now);
        const bssid = s.bssid;
        const was = s.state;
        s.drop();
        switch (was) {
            .authenticating => out.event(.{ .auth_timeout = bssid }),
            .associating => out.event(.{ .assoc_timeout = bssid }),
            else => {},
        }
    }

    // Frames to send.

    /// Protect the MPDU `plain` with the pairwise key into `buf`.
    fn protect(s: *Station, plain: []const u8, buf: []u8) cipher.Error![]const u8 {
        const k = &(s.ptk orelse return error.NotProtected);
        const kind = cipher.Kind.fromSuite(k.suite) orelse return error.Unsupported;
        const enc = try cipher.encrypt(kind, k.data[0..k.len], k.pn, 0, plain, buf);
        k.pn +%= 1;
        return enc;
    }

    /// An Ethernet frame from the network device, as a data frame to the
    /// AP: encrypted once there is a pairwise key. Dropped (false) while
    /// the port is closed to it, or not associated.
    pub fn sendData(s: *Station, eth: []const u8, out: *Out) bool {
        if (eth.len < 14 or eth.len > MAX_ETH) return false;
        const ethertype = std.mem.readInt(u16, eth[12..14], .big);
        return s.sendPayload(eth[0..6].*, eth[6..12].*, ethertype, eth[14..], false, out);
    }

    /// `CONTROL_PORT_FRAME`: a frame of the control port to `dest`.
    pub fn sendControlPort(s: *Station, dest: Addr, ethertype: u16, unencrypted: bool, payload: []const u8, out: *Out) Error!void {
        if (s.state != .associated) return error.NotConnected;
        if (ethertype != s.control_port_ethertype) return error.Invalid;
        if (payload.len > MAX_ETH - 14) return error.Invalid;
        if (!s.sendPayload(dest, s.own, ethertype, payload, unencrypted, out)) return error.Invalid;
    }

    /// `FRAME`: a management frame a program sends as it is; a robust
    /// action frame to the AP is protected with the pairwise key once
    /// management frames are (as mac80211's `ieee80211_tx` does).
    pub fn sendMgmt(s: *Station, f: []const u8, out: *Out) Error!void {
        const h = frame.parseHeader(f) catch return error.Invalid;
        if (h.fc.frameType() != .management or f.len > MAX_FRAME - cipher.HDR_LEN - 16) return error.Invalid;
        if (h.fc.has(frame.FC_PROTECTED)) return error.Invalid;
        const robust = h.fc.subtype() == frame.Mgmt.action and f.len > h.len and frame.isRobustAction(f[h.len]);
        if (robust and s.mfp and s.ptk != null and s.state == .associated and std.mem.eql(u8, &h.addr1, &s.bssid)) {
            out.tx = s.protect(f, &out.tx_buf) catch return error.Invalid;
            return;
        }
        @memcpy(out.tx_buf[0..f.len], f);
        out.tx = out.tx_buf[0..f.len];
    }

    fn sendPayload(s: *Station, da: Addr, sa: Addr, ethertype: u16, payload: []const u8, unencrypted: bool, out: *Out) bool {
        if (s.state != .associated) return false;
        const control = ethertype == s.control_port_ethertype;
        if (!control and !s.portOpen()) return false;
        const f = frame.buildDataToAp(&out.mgmt_buf, s.bssid, sa, da, s.nextSeq(), null, ethertype, payload) catch return false;
        if (s.ptk != null and !(control and unencrypted)) {
            out.tx = s.protect(f, &out.tx_buf) catch return false;
        } else {
            @memcpy(out.tx_buf[0..f.len], f);
            out.tx = out.tx_buf[0..f.len];
        }
        s.counters.tx_packets +%= 1;
        s.counters.tx_bytes +%= payload.len + 14;
        return true;
    }

    // Frames received.

    /// A frame the radio took, on channel `freq` with signal
    /// `signal_dbm`, at `now`. Beacons and probe responses are the
    /// scan's (`isScanResult`), not this.
    pub fn receive(s: *Station, f: []const u8, signal_dbm: i8, now: u64, out: *Out) void {
        const h = frame.parseHeader(f) catch return;
        if (!std.mem.eql(u8, &h.addr1, &s.own) and h.addr1[0] & 1 == 0) return;
        switch (h.fc.frameType()) {
            .management => if (h.fc.subtype() == frame.Mgmt.action) s.receiveAction(&h, f, out) else s.receiveMgmt(&h, f, out),
            .data => s.receiveData(&h, f, out),
            else => return,
        }
        if (s.fromBss(&h)) {
            s.last_rx = now;
            s.signal_dbm = signal_dbm;
        }
    }

    fn receiveMgmt(s: *Station, h: *const frame.Header, f: []const u8, out: *Out) void {
        if (!s.fromBss(h)) return;
        const body = f[h.len..];
        switch (h.fc.subtype()) {
            frame.Mgmt.auth => {
                if (s.state != .authenticating) return;
                const a = frame.parseAuth(body) catch return;
                const want: u16 = if (s.auth_type == AUTHTYPE_SAE) frame.AuthAlg.sae else frame.AuthAlg.open;
                if (a.algorithm != want) return;
                if (s.auth_type == AUTHTYPE_OPEN and a.transaction != 2) return;
                if (s.auth_type == AUTHTYPE_SAE and (a.transaction < s.expected_transaction or a.transaction > 2)) return;
                out.event(.{ .auth = out.keep(f) });
                // The AP answered: no more tries of this frame.
                s.deadline = null;
                if (a.status != frame.Status.success) {
                    // (SAE's answers that ask the supplicant for more:
                    // an anti-clogging token, hash-to-element.)
                    const more = s.auth_type == AUTHTYPE_SAE and (a.status == frame.Status.anti_clogging_token_required or a.status == frame.Status.sae_hash_to_element);
                    if (!more) s.drop();
                    return;
                }
                if (a.transaction == 2) s.state = .authenticated;
            },
            frame.Mgmt.assoc_resp, frame.Mgmt.reassoc_resp => {
                if (s.state != .associating) return;
                const r = frame.parseAssocResp(body) catch return;
                const kept = out.keep(f);
                const req = s.req_ie[0..s.req_ie_len];
                out.event(.{ .assoc = .{ .frame = kept, .req_ie = req } });
                out.event(.{ .connect = .{ .bssid = s.bssid, .status = r.status, .req_ie = req, .resp_ie = kept[kept.len - r.ies.len ..] } });
                s.deadline = null;
                if (r.status != frame.Status.success) {
                    s.drop();
                    return;
                }
                s.state = .associated;
                s.aid = r.aid;
                s.authorized = false;
            },
            frame.Mgmt.deauth, frame.Mgmt.disassoc => {
                var plain: [64]u8 = undefined;
                var g = f;
                const disassoc = h.fc.subtype() == frame.Mgmt.disassoc;
                if (h.addr1[0] & 1 != 0) {
                    // Group-addressed: with protected management frames,
                    // believed only under BIP.
                    if (s.mfp) {
                        if (!bip.hasMme(f)) return s.unprotected(f, disassoc, out);
                        g = f[0 .. s.checkBip(f) orelse return s.dropped(@src())];
                    }
                } else if (h.fc.has(frame.FC_PROTECTED)) {
                    const k = &(s.ptk orelse return s.dropped(@src()));
                    const kind = cipher.Kind.fromSuite(k.suite) orelse return s.dropped(@src());
                    const d = cipher.decrypt(kind, k.data[0..k.len], f, &plain) catch return s.dropped(@src());
                    if (!k.replay.accept(16, d.pn)) return s.dropped(@src());
                    g = d.frame;
                    s.counters.rx_protected_mgmt +%= 1;
                } else if (s.mfp and s.ptk != null) {
                    // Unprotected, where it must be protected: not
                    // believed (anyone could have sent it).
                    return s.unprotected(f, disassoc, out);
                }
                const reason = frame.parseReason(g[h.len..]) catch return;
                const was_connected = s.state == .associated;
                out.event(.{ .leave = .{ .frame = out.keep(g), .disassoc = disassoc } });
                if (was_connected) out.event(.{ .disconnect = .{ .reason = reason, .by_ap = true } });
                s.drop();
            },
            else => {},
        }
    }

    /// A frame dropped, and where (`at`: the line, for a failing test to
    /// tell).
    fn dropped(s: *Station, comptime at: std.builtin.SourceLocation) void {
        s.counters.rx_dropped +%= 1;
        s.counters.last_drop_line = at.line;
    }

    /// An unprotected deauthentication or disassociation where it must
    /// be protected: dropped, and told as such (as mac80211's
    /// `cfg80211_rx_unprot_mlme_mgmt`), so that the supplicant can ask
    /// the AP by SA Query whether the association still holds.
    fn unprotected(s: *Station, f: []const u8, disassoc: bool, out: *Out) void {
        s.dropped(@src());
        s.counters.rx_unprot_mgmt +%= 1;
        out.event(.{ .unprot_leave = .{ .frame = out.keep(f), .disassoc = disassoc } });
    }

    /// A group-addressed management frame's MME checked under the
    /// integrity group key it names, and its IPN against the key's last:
    /// the length of the frame without the MME, or null.
    fn checkBip(s: *Station, f: []const u8) ?usize {
        for ([_]u8{ 4, 5 }) |idx| {
            const k = &(s.gtk[idx] orelse continue);
            const kind = bip.Kind.fromSuite(k.suite) orelse continue;
            const m = bip.findMme(kind, f) catch continue;
            if (m.key_id != idx) continue;
            _ = bip.verify(kind, k.data[0..k.len], f) catch return null;
            if (!k.replay.accept(IPN_SLOT, m.ipn)) return null;
            s.counters.rx_protected_mgmt +%= 1;
            return m.plain_len;
        }
        return null;
    }

    /// An action frame to this station: decrypted if protected (only
    /// from the AP, with the pairwise key); a robust one that came
    /// unprotected where management frames are protected is dropped. The
    /// AP's SA Query request is answered here, as mac80211 answers it;
    /// the rest go to the programs registered for them. Group-addressed
    /// action frames are not taken.
    fn receiveAction(s: *Station, h: *const frame.Header, f: []const u8, out: *Out) void {
        if (h.addr1[0] & 1 != 0 or f.len <= h.len) return;
        var g = f;
        if (h.fc.has(frame.FC_PROTECTED)) {
            if (!s.fromBss(h) or !s.mfp) return s.dropped(@src());
            const k = &(s.ptk orelse return s.dropped(@src()));
            const kind = cipher.Kind.fromSuite(k.suite) orelse return s.dropped(@src());
            const d = cipher.decrypt(kind, k.data[0..k.len], f, &out.mgmt_buf) catch return s.dropped(@src());
            if (!k.replay.accept(16, d.pn)) return s.dropped(@src());
            if (d.frame.len <= h.len or !frame.isRobustAction(d.frame[h.len])) return s.dropped(@src());
            g = d.frame;
            s.counters.rx_protected_mgmt +%= 1;
        } else if (frame.isRobustAction(f[h.len]) and s.mfp and s.ptk != null) {
            return s.dropped(@src());
        } else {
            g = out.keep(f);
        }
        if (frame.parseSaQuery(g[h.len..])) |q| if (q.action == frame.SaQuery.request) {
            if (s.state != .associated or !s.fromBss(h)) return;
            const r = frame.buildSaQuery(&out.eth_buf, frame.SaQuery.response, s.own, s.bssid, s.bssid, s.nextSeq(), q.id) catch return;
            if (s.mfp and s.ptk != null) {
                out.tx = s.protect(r, &out.tx_buf) catch return;
            } else {
                @memcpy(out.tx_buf[0..r.len], r);
                out.tx = out.tx_buf[0..r.len];
            }
            s.counters.sa_query_answered +%= 1;
            return;
        };
        out.event(.{ .rx_mgmt = g });
    }

    fn receiveData(s: *Station, h: *const frame.Header, f: []const u8, out: *Out) void {
        s.counters.rx_data +%= 1;
        const passed_over = s.state != .associated or
            !h.fc.has(frame.FC_FROM_DS) or h.fc.has(frame.FC_TO_DS) or
            !std.mem.eql(u8, &h.addr2, &s.bssid) or
            // (Our own broadcasts, sent back by the AP.)
            std.mem.eql(u8, &h.addr3, &s.own);
        if (passed_over) {
            s.counters.rx_data_ignored +%= 1;
            return;
        }
        var g = f;
        var protected = false;
        if (h.fc.has(frame.FC_PROTECTED)) {
            if (f.len < h.len + cipher.HDR_LEN) return s.dropped(@src());
            const ph = cipher.parseHeader(f[h.len..][0..cipher.HDR_LEN]) catch return s.dropped(@src());
            const group = h.addr1[0] & 1 != 0;
            const k: *Key = if (group)
                &(s.gtk[ph.key_id] orelse return s.dropped(@src()))
            else
                &(s.ptk orelse return s.dropped(@src()));
            const kind = cipher.Kind.fromSuite(k.suite) orelse return s.dropped(@src());
            const d = cipher.decrypt(kind, k.data[0..k.len], f, &out.mgmt_buf) catch return s.dropped(@src());
            if (!k.replay.accept(cipher.Replay.slot(h), d.pn)) return s.dropped(@src());
            g = d.frame;
            protected = true;
        }
        const e = frame.dataToEthernet(g) catch return s.dropped(@src());
        const control = e.ethertype == s.control_port_ethertype;
        // With a pairwise key, only the control port's frames may come
        // in the clear (the AP may send its EAPOL so).
        if (!protected and s.ptk != null and !control) return s.dropped(@src());
        if (control and s.control_port_over_nl80211) {
            const n = @min(e.payload.len, out.eth_buf.len);
            @memcpy(out.eth_buf[0..n], e.payload[0..n]);
            out.event(.{ .control_port = .{ .src = e.sa, .ethertype = e.ethertype, .unencrypted = !protected, .payload = out.eth_buf[0..n] } });
            s.countRx(e.payload.len);
            return;
        }
        if (!control and !s.portOpen()) return s.dropped(@src());
        if (e.payload.len > MAX_ETH - 14) return s.dropped(@src());
        @memcpy(out.eth_buf[0..6], &e.da);
        @memcpy(out.eth_buf[6..12], &e.sa);
        std.mem.writeInt(u16, out.eth_buf[12..14], e.ethertype, .big);
        @memcpy(out.eth_buf[14..][0..e.payload.len], e.payload);
        out.deliver = out.eth_buf[0 .. 14 + e.payload.len];
        s.countRx(e.payload.len);
    }

    fn countRx(s: *Station, n: usize) void {
        s.counters.rx_packets +%= 1;
        s.counters.rx_bytes +%= n + 14;
    }
};

/// A beacon or probe response heard (what a scan reports), with its
/// fields; null for any other frame.
pub const Heard = struct { bssid: Addr, beacon: frame.Beacon, probe_response: bool };

pub fn scanResult(f: []const u8) ?Heard {
    const h = frame.parseHeader(f) catch return null;
    if (h.fc.frameType() != .management) return null;
    const sub = h.fc.subtype();
    if (sub != frame.Mgmt.beacon and sub != frame.Mgmt.probe_resp) return null;
    const b = frame.parseBeacon(f[h.len..]) catch return null;
    if (!ie.valid(b.ies)) return null;
    return .{ .bssid = h.addr3, .beacon = b, .probe_response = sub == frame.Mgmt.probe_resp };
}

/// A probe request for a scan: from `own`, broadcast, asking for `ssid`
/// (empty: any) with the rates and the elements the scan asked to add.
pub fn probeRequest(buf: []u8, own: Addr, seq: u12, ssid: []const u8, rates: []const u8, extra: []const u8) ?[]const u8 {
    var ies: [600]u8 = undefined;
    var w: frame.Writer = .{ .buf = &ies };
    ie.put(&w, ie.Id.ssid, ssid) catch return null;
    ie.put(&w, ie.Id.supported_rates, rates) catch return null;
    w.put(extra) catch return null;
    return frame.buildProbeReq(buf, own, frame.broadcast, frame.broadcast, seq, w.written()) catch null;
}
