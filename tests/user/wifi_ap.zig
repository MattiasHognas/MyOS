//! An access point for `/test/wifi_join`, in ring 3 as `hostapd` is, on
//! the virtual pair's second radio: its frames as they are, through a
//! packet socket on `hwsim0` (`src/kernel/net/hwsim.zig`). What
//! `hostapd` would be, as small as the test needs, made of the Wi-Fi
//! library (`src/net/wifi/`). One BSS,
//! WPA2-Personal (PSK) or WPA3-Personal (SAE, management frames
//! protected and required), one station at a time.
//!
//! It sends beacons and answers probe requests; authenticates (open, or
//! SAE's commit and confirm); associates; runs the 4-way handshake as the
//! authenticator (the group key, and the integrity group key where
//! management frames are protected), over EAPOL data frames; then answers
//! ARP requests and ICMP echo requests for its own address, each echo
//! also with a broadcast frame under the group key; DHCP, giving
//! 192.168.50.2/24 with itself as the router; and TCP on its echo port
//! (one connection: one message sent back, then the AP closes). A second message of
//! the handshake whose MIC fails (another passphrase) is answered with a
//! deauthentication (reason 15), at once rather than after the retries
//! `hostapd` makes. What it saw is counted for the test's checks.
//!
//! SAE as `hostapd` does it with one group (19) offered: a commit in
//! another group is turned down (status 77); with `clogging` every commit
//! first gets an anti-clogging token to send back (status 76), in the
//! commit's fields for hunting and pecking or in a token container
//! element for hash-to-element (status 126), whose Rejected Groups
//! element must not name the group the AP offers and is the salt of the
//! keys. Protected management frames as `hostapd` has them: its SA Query
//! requests answered, and on the test's word (`control`) the frames a
//! station must take or leave: a broadcast deauthentication under BIP,
//! forged ones, an unprotected one, and an SA Query request of its own.
//!
//! Also a program of its own (`/test/wifi_ap`, `main`), for a supplicant
//! that is not the test, such as Debian's `wpa_supplicant`.

const std = @import("std");
const lib = @import("lib");
const abi = lib.abi;
const Sys = lib.Sys;
const wifi = @import("wifi");
const frame = wifi.frame;
const ie = wifi.ie;
const sae = wifi.sae;
const kdf = wifi.kdf;
const eapol = wifi.eapol;
const cipher = wifi.cipher;

pub const Addr = [6]u8;

pub const BSSID: Addr = .{ 0x02, 0x00, 0x00, 0x00, 0x01, 0x00 };
pub const IP = [4]u8{ 192, 168, 50, 1 };
/// What the broadcast frame under the group key carries (EtherType
/// 0x88B5, IEEE's local experimental one).
pub const GROUP_TAG = "myos-group";
pub const ETH_P_LOCAL: u16 = 0x88B5;

pub const Mode = enum { wpa2, wpa3 };

/// The beacon interval (in TU) and DTIM period its beacons tell.
pub const BEACON_INTERVAL = 100;
pub const DTIM_PERIOD = 2;

pub const Options = struct {
    /// Every SAE commit first answered with an anti-clogging token.
    clogging: bool = false,
    /// The seconds of the leases its DHCP server gives.
    lease_s: u32 = LEASE_S,
    /// What it writes to `ready` once it is set up.
    ready_word: []const u8 = "r",
};

pub const Counters = struct {
    probes: u32 = 0,
    probe_responses: u32 = 0,
    beacons: u32 = 0,
    /// Frames `sendto` turned down, and the error of the last.
    send_errors: u32 = 0,
    send_errno: u32 = 0,
    /// The interface its socket is bound to (set by the caller).
    ifindex: u32 = 0,
    auths: u32 = 0,
    assocs: u32 = 0,
    handshakes: u32 = 0,
    bad_mic: u32 = 0,
    echoes: u32 = 0,
    arps: u32 = 0,
    deauths_rx: u32 = 0,
    protected_deauths_rx: u32 = 0,
    rx_dropped: u32 = 0,
    /// SAE commits that came again, answered with the same commit.
    commits_again: u32 = 0,
    dhcp_offers: u32 = 0,
    dhcp_acks: u32 = 0,
    /// DHCP answers to a station that had an address (a renewal).
    dhcp_unicast: u32 = 0,
    /// Addresses given back (DHCPRELEASE).
    dhcp_releases: u32 = 0,
    tcp_opened: u32 = 0,
    tcp_echoed: u32 = 0,
    tcp_closed: u32 = 0,
    /// SAE: commits in a group not offered (status 77), tokens asked for
    /// (76), commits that came back with the token, commits by
    /// hash-to-element, those that named rejected groups, and those that
    /// named the group offered among them (refused).
    sae_groups_refused: u32 = 0,
    sae_tokens_asked: u32 = 0,
    sae_tokens_back: u32 = 0,
    sae_h2e: u32 = 0,
    sae_rejected_groups: u32 = 0,
    sae_rejected_offered: u32 = 0,
    /// SA Query requests from the station answered, and answers to the
    /// AP's own with its transaction id.
    sa_query_requests: u32 = 0,
    sa_query_answers: u32 = 0,
    /// Frames sent on the test's word: broadcast deauthentications under
    /// BIP, forged ones, unprotected ones.
    bip_sent: u32 = 0,
    forged_sent: u32 = 0,
    /// For a failing test to tell: the stage the station is at (`Stage`
    /// as a number) and whether the pairwise key is there; data frames
    /// heard from the station, those passed over before anything was
    /// looked at (not to this BSS, from another station, or before
    /// association); EAPOL frames taken and those the authenticator
    /// turned down (and the last error's name, its first octets); times
    /// the station was forgotten, and where (a letter: c commit, m bad
    /// MIC, d deauthentication, a open authentication, b the test's "b").
    stage: u32 = 0,
    keyed: bool = false,
    data_rx: u32 = 0,
    data_ignored: u32 = 0,
    eapol_rx: u32 = 0,
    eapol_errors: u32 = 0,
    eapol_error: [12]u8 = @splat(0),
    forgets: u32 = 0,
    forgot_last: u8 = '-',
};

const Stage = enum { none, committed, authenticated, associated, keyed };

const Ap = struct {
    mode: Mode = .wpa2,
    ssid: [32]u8 = undefined,
    ssid_len: usize = 0,
    passphrase: [64]u8 = undefined,
    pass_len: usize = 0,
    freq: u32 = 2412,
    psk: [32]u8 = undefined,
    rsn: [64]u8 = undefined,
    rsn_len: usize = 0,
    ies: [160]u8 = undefined,
    ies_len: usize = 0,

    sta: Addr = @splat(0),
    stage: Stage = .none,
    own_commit: sae.Commit = undefined,
    peer_commit: sae.PeerCommit = undefined,
    peer_bytes: [sae.COMMIT_LEN]u8 = undefined,
    pmk: [32]u8 = undefined,
    sta_rsn: [64]u8 = undefined,
    sta_rsn_len: usize = 0,
    auth: eapol.Authenticator = undefined,
    ptk: ?[32]u8 = null,
    ptk_len: usize = 0,
    pn: u48 = 1,
    replay: cipher.Replay = .{},
    gtk: eapol.Gtk = undefined,
    gtk_pn: u48 = 1,
    igtk: eapol.Igtk = undefined,
    /// The last IPN used with the integrity group key.
    ipn: u48 = 0,
    opts: Options = .{},
    /// The anti-clogging token of this run, and the commit's status the
    /// station used (0, or 126 for hash-to-element).
    token: [32]u8 = undefined,
    sae_status: u16 = 0,
    /// The fields of the commit taken last, to know it if it comes again.
    last_commit: [256]u8 = undefined,
    last_commit_len: usize = 0,
    /// The Rejected Groups element's list of the commit taken (the
    /// salt of hash-to-element's keys).
    rejected: [16]u8 = undefined,
    rejected_len: usize = 0,
    /// The transaction id of the AP's own SA Query request.
    query_id: [2]u8 = .{ 0x5a, 0x51 },
    /// Sent and not answered yet.
    query_out: bool = false,
    /// When a held "b" is done though the query is still out (µs).
    end_by: ?u64 = null,
    seq: u12 = 0,
    buf: [2400]u8 = undefined,
    buf2: [2400]u8 = undefined,
    counters: Counters = .{},

    fn nextSeq(a: *Ap) u12 {
        a.seq +%= 1;
        return a.seq;
    }
};

var ap: Ap = .{};
var fd: u64 = 0;

/// Run the AP on the packet socket `sock` (bound to `hwsim0`) with `ssid`
/// and `passphrase` until `stop` (a pipe) has a byte that is not a word
/// of the test's (`control`) and the station, if one is there, has left:
/// its counters then. One byte to `ready` (a pipe) once it is set up and
/// beacons. Null if it could not start.
pub fn run(sock: u64, stop: u64, ready: u64, mode: Mode, ssid: []const u8, passphrase: []const u8, freq: u32, opts: Options) ?Counters {
    ap = .{ .mode = mode, .freq = freq, .opts = opts };
    randomBytes(&ap.token);
    fd = sock;
    @memcpy(ap.ssid[0..ssid.len], ssid);
    ap.ssid_len = ssid.len;
    @memcpy(ap.passphrase[0..passphrase.len], passphrase);
    ap.pass_len = passphrase.len;
    ap.psk = kdf.pmkFromPassphrase(passphrase, ssid) catch return null;
    buildElements();
    newGroupKeys();
    // Set up (the passphrase's key takes a while in a Debug build): the
    // station may scan now.
    _ = lib.syscall(Sys.write, ready, @intFromPtr(opts.ready_word.ptr), opts.ready_word.len);
    var next_beacon: u64 = 0;
    var beacon_seq: u12 = 0;
    var buf: [2400]u8 = undefined;
    // Told to stop: from then on it waits for the station to leave (its
    // deauthentication, sent before the stop, may still be on the air,
    // which brings frames on a thread of its own), a while at most.
    var leave_by: ?u64 = null;
    while (true) {
        const now = nowUs();
        if (leave_by) |end| if (ap.stage == .none or now >= end) return ap.counters;
        if (ap.end_by) |end| if (!ap.query_out or now >= end) endUnderBip();
        if (now >= next_beacon) {
            beacon_seq +%= 1;
            const f = frame.buildBeacon(&buf, frame.Mgmt.beacon, frame.broadcast, BSSID, beacon_seq, now, BEACON_INTERVAL, CAPABILITY, ap.ies[0..ap.ies_len]) catch unreachable;
            send(f);
            ap.counters.beacons += 1;
            next_beacon = now + 102_400;
        }
        var p = [2]abi.PollFd{
            .{ .fd = @intCast(sock), .events = abi.POLL.IN, .revents = 0 },
            .{ .fd = @intCast(stop), .events = abi.POLL.IN, .revents = 0 },
        };
        const wait_ms: u64 = (next_beacon -| nowUs()) / 1000 + 1;
        const n = lib.syscall(Sys.poll, @intFromPtr(&p), if (leave_by == null) 2 else 1, wait_ms);
        if (lib.isError(n)) return null;
        if (leave_by == null and p[1].revents != 0) {
            // A word of the test's, or the stop.
            var why: [1]u8 = .{0};
            if (lib.syscall(Sys.read, stop, @intFromPtr(&why), 1) == 1 and control(why[0])) continue;
            leave_by = nowUs() + LEAVE_WAIT_US;
            // (Where the station was when the test said stop.)
            ap.counters.stage = @backingInt(ap.stage);
            ap.counters.keyed = ap.ptk != null;
        }
        if (p[0].revents & abi.POLL.IN == 0) continue;
        const got = lib.syscall6(Sys.recvfrom, sock, @intFromPtr(&buf), buf.len, abi.MSG.DONTWAIT, 0, 0);
        if (lib.isError(got)) continue;
        heard(buf[0..got]);
    }
}

/// How long a stopped AP waits for the station to leave: only a station
/// that never does (a failing test) waits it out.
const LEAVE_WAIT_US = 10 * 1_000_000;

fn nowUs() u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0);
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

fn randomBytes(b: []u8) void {
    _ = lib.syscall(Sys.getrandom, @intFromPtr(b.ptr), b.len, 0);
}

/// The RSN element and the rest of what beacons carry.
fn buildElements() void {
    var r: ie.Rsn = .{ .group = ie.Cipher.ccmp128 };
    r.pairwise[0] = ie.Cipher.ccmp128;
    r.pairwise_count = 1;
    switch (ap.mode) {
        .wpa2 => {
            r.akm[0] = ie.Akm.psk;
            r.akm_count = 1;
        },
        .wpa3 => {
            r.akm[0] = ie.Akm.sae;
            r.akm_count = 1;
            r.capabilities = ie.RSN_CAP_MFPC | ie.RSN_CAP_MFPR;
            r.group_mgmt = ie.Cipher.bip_cmac128;
        },
    }
    var w: frame.Writer = .{ .buf = &ap.rsn };
    ie.putRsn(&w, &r) catch unreachable;
    ap.rsn_len = w.written().len;
    var e: frame.Writer = .{ .buf = &ap.ies };
    ie.put(&e, ie.Id.ssid, ap.ssid[0..ap.ssid_len]) catch unreachable;
    ie.put(&e, ie.Id.supported_rates, &.{ 0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24 }) catch unreachable;
    ie.put(&e, ie.Id.ds_params, &.{channelOf(ap.freq)}) catch unreachable;
    // (The traffic map: every `DTIM_PERIOD`th beacon a DTIM, nothing
    // buffered for anyone.)
    ie.put(&e, ie.Id.tim, &.{ 0, DTIM_PERIOD, 0, 0 }) catch unreachable;
    ie.put(&e, ie.Id.ext_rates, &.{ 0x30, 0x48, 0x60, 0x6c }) catch unreachable;
    e.put(ap.rsn[0..ap.rsn_len]) catch unreachable;
    ap.ies_len = e.written().len;
}

fn channelOf(freq: u32) u8 {
    if (freq == 2484) return 14;
    if (freq < 3000) return @intCast((freq - 2407) / 5);
    return @intCast((freq - 5000) / 5);
}

fn newGroupKeys() void {
    ap.gtk = .{ .id = 1, .tx = true, .key = @splat(0), .len = 16 };
    randomBytes(ap.gtk.key[0..16]);
    ap.gtk_pn = 1;
    ap.igtk = .{ .id = 4, .ipn = @splat(0), .key = @splat(0), .len = 16 };
    randomBytes(ap.igtk.key[0..16]);
    ap.ipn = 0;
}

/// An action frame from the station: SA Query, under the pairwise key
/// (a request answered; an answer to the AP's own counted).
fn action(h: *const frame.Header, f: []const u8) void {
    if (!std.mem.eql(u8, &h.addr2, &ap.sta) or ap.stage != .keyed) return;
    if (!h.fc.has(frame.FC_PROTECTED)) return dropped();
    const tk = ap.ptk orelse return dropped();
    const d = cipher.decrypt(.ccmp128, tk[0..ap.ptk_len], f, &ap.buf2) catch return dropped();
    if (!ap.replay.accept(16, d.pn)) return dropped();
    const q = frame.parseSaQuery(d.frame[h.len..]) orelse return;
    if (q.action == frame.SaQuery.request) {
        ap.counters.sa_query_requests += 1;
        sendProtectedMgmt(frame.buildSaQuery(&ap.buf, frame.SaQuery.response, BSSID, ap.sta, BSSID, ap.nextSeq(), q.id) catch return);
    } else if (std.mem.eql(u8, &q.id, &ap.query_id)) {
        ap.counters.sa_query_answers += 1;
        ap.query_out = false;
    }
}

/// A management frame to the station under the pairwise key.
fn sendProtectedMgmt(plain: []const u8) void {
    const tk = ap.ptk orelse return;
    const enc = cipher.encrypt(.ccmp128, tk[0..ap.ptk_len], ap.pn, 0, plain, &ap.buf2) catch return;
    ap.pn += 1;
    send(enc);
}

/// A word of the test's (a letter on the `stop` pipe): whether it was
/// one, and done. "f": the frames a station with protected management
/// frames must leave: a broadcast deauthentication under another key,
/// one with the IPN the station has already seen (a replay), and an
/// unprotected one to it alone; then an SA Query request, protected.
/// "b": a broadcast deauthentication under BIP, which ends the
/// connection.
fn control(word: u8) bool {
    switch (word) {
        'f' => {
            if (ap.ptk == null) return true;
            var plain: [64]u8 = undefined;
            const all = frame.buildLeave(&plain, frame.Mgmt.deauth, BSSID, frame.broadcast, BSSID, ap.nextSeq(), frame.Reason.deauth_leaving) catch return true;
            var other = ap.igtk.key;
            other[0] ^= 0xff;
            send(wifi.bip.protect(.cmac128, other[0..16], ap.igtk.id, ap.ipn + 1, all, &ap.buf) catch return true);
            send(wifi.bip.protect(.cmac128, ap.igtk.bytes(), ap.igtk.id, ap.ipn, all, &ap.buf) catch return true);
            send(frame.buildLeave(&ap.buf, frame.Mgmt.deauth, BSSID, ap.sta, BSSID, ap.nextSeq(), frame.Reason.class3_from_nonassoc) catch return true);
            ap.counters.forged_sent += 3;
            sendProtectedMgmt(frame.buildSaQuery(&ap.buf, frame.SaQuery.request, BSSID, ap.sta, BSSID, ap.nextSeq(), ap.query_id) catch return true);
            ap.query_out = true;
            return true;
        },
        // Held while the AP's own SA Query is out: the test asks for the
        // end once it has its own answer, which may come before the
        // station's answer to the AP is heard.
        'b' => {
            if (ap.query_out) ap.end_by = nowUs() + END_WAIT_US else endUnderBip();
            return true;
        },
        else => return false,
    }
}

const CAPABILITY = frame.CAP_ESS | frame.CAP_PRIVACY | frame.CAP_SHORT_SLOT;

fn send(f: []const u8) void {
    const r = lib.syscall6(Sys.sendto, fd, @intFromPtr(f.ptr), f.len, 0, 0, 0);
    if (!lib.isError(r)) return;
    ap.counters.send_errors += 1;
    ap.counters.send_errno = @truncate(0 -% r);
}

/// A frame the AP's radio heard.
fn heard(f: []const u8) void {
    const h = frame.parseHeader(f) catch return;
    switch (h.fc.frameType()) {
        .management => mgmt(&h, f),
        .data => data(&h, f),
        else => {},
    }
}

fn mgmt(h: *const frame.Header, f: []const u8) void {
    const body = f[h.len..];
    const sub = h.fc.subtype();
    if (sub == frame.Mgmt.probe_req) {
        const ssid = ie.find(body, ie.Id.ssid) orelse return;
        if (ssid.data.len != 0 and !std.mem.eql(u8, ssid.data, ap.ssid[0..ap.ssid_len])) return;
        ap.counters.probes += 1;
        const r = frame.buildBeacon(&ap.buf, frame.Mgmt.probe_resp, h.addr2, BSSID, ap.nextSeq(), nowUs(), BEACON_INTERVAL, CAPABILITY, ap.ies[0..ap.ies_len]) catch return;
        ap.counters.probe_responses += 1;
        return send(r);
    }
    if (!std.mem.eql(u8, &h.addr1, &BSSID) or !std.mem.eql(u8, &h.addr3, &BSSID)) return;
    switch (sub) {
        frame.Mgmt.auth => authFrame(h.addr2, frame.parseAuth(body) catch return),
        frame.Mgmt.assoc_req => assocFrame(h.addr2, frame.parseAssocReq(body, false) catch return),
        frame.Mgmt.action => action(h, f),
        frame.Mgmt.deauth, frame.Mgmt.disassoc => {
            if (!std.mem.eql(u8, &h.addr2, &ap.sta)) return;
            if (h.fc.has(frame.FC_PROTECTED)) {
                const tk = ap.ptk orelse return dropped();
                const d = cipher.decrypt(.ccmp128, tk[0..ap.ptk_len], f, &ap.buf2) catch return dropped();
                if (!ap.replay.accept(16, d.pn)) return dropped();
                ap.counters.protected_deauths_rx += 1;
            } else if (ap.mode == .wpa3 and ap.ptk != null) return dropped();
            ap.counters.deauths_rx += 1;
            forget('d');
        },
        else => {},
    }
}

fn dropped() void {
    ap.counters.rx_dropped += 1;
}

/// The broadcast deauthentication under BIP that ends the connection.
fn endUnderBip() void {
    ap.end_by = null;
    var plain: [64]u8 = undefined;
    const all = frame.buildLeave(&plain, frame.Mgmt.deauth, BSSID, frame.broadcast, BSSID, ap.nextSeq(), frame.Reason.deauth_leaving) catch return;
    ap.ipn += 1;
    send(wifi.bip.protect(.cmac128, ap.igtk.bytes(), ap.igtk.id, ap.ipn, all, &ap.buf) catch return);
    ap.counters.bip_sent += 1;
    forget('b');
}

/// How long a held "b" waits for the answer to the AP's SA Query.
const END_WAIT_US = 5 * 1_000_000;

fn forget(why: u8) void {
    ap.counters.forgets += 1;
    ap.counters.forgot_last = why;
    ap.stage = .none;
    ap.ptk = null;
    ap.replay = .{};
    ap.pn = 1;
}

fn authFrame(sta: Addr, a: frame.Auth) void {
    switch (ap.mode) {
        .wpa2 => {
            if (a.algorithm != frame.AuthAlg.open or a.transaction != 1) return;
            forget('a');
            ap.sta = sta;
            ap.pmk = ap.psk;
            ap.stage = .authenticated;
            ap.counters.auths += 1;
            const r = frame.buildAuthReply(&ap.buf, sta, BSSID, ap.nextSeq(), frame.AuthAlg.open, 2, 0, &.{}) catch return;
            send(r);
        },
        .wpa3 => {
            if (a.algorithm != frame.AuthAlg.sae) return;
            if (a.transaction == 1) saeCommit(sta, a.status, a.rest) else if (a.transaction == 2) saeConfirm(sta, a.rest);
        },
    }
}

/// SAE's commit from the station (`status` 0, or 126 for
/// hash-to-element): turned down if in another group than 19; with
/// `clogging`, answered with a token until it comes back with it; a
/// Rejected Groups list that names 19 refused; otherwise the AP's own
/// commit back.
fn saeCommit(sta: Addr, status: u16, fields: []const u8) void {
    // The same commit again (the station tried again before this AP's
    // answer came): answered with the same commit, as `hostapd` does,
    // not with a new one, which would not be the one the station's
    // confirm is made with. Past the commit, it is old: dropped.
    if (ap.stage != .none and std.mem.eql(u8, &sta, &ap.sta) and status == ap.sae_status and std.mem.eql(u8, fields, ap.last_commit[0..ap.last_commit_len])) {
        if (ap.stage != .committed) return;
        ap.counters.commits_again += 1;
        var again: [sae.COMMIT_LEN]u8 = undefined;
        ap.own_commit.encode(&again);
        return authReply(sta, 1, ap.sae_status, &again);
    }
    forget('c');
    ap.sta = sta;
    if (fields.len < 2) return;
    const group = std.mem.readInt(u16, fields[0..2], .little);
    if (group != sae.GROUP) {
        ap.counters.sae_groups_refused += 1;
        return authReply(sta, 1, frame.Status.finite_cyclic_group_not_supported, fields[0..2]);
    }
    const h2e = status == frame.Status.sae_hash_to_element;
    if (!h2e and status != frame.Status.success) return;
    var commit = fields;
    var token_back = false;
    // Hunting and pecking: the token right after the group.
    if (!h2e and commit.len >= 2 + ap.token.len + sae.COMMIT_LEN - 2 and std.mem.eql(u8, commit[2..][0..ap.token.len], &ap.token)) {
        @memcpy(ap.peer_bytes[0..2], commit[0..2]);
        @memcpy(ap.peer_bytes[2..], commit[2 + ap.token.len ..][0 .. sae.COMMIT_LEN - 2]);
        commit = &ap.peer_bytes;
        token_back = true;
    }
    if (commit.len < sae.COMMIT_LEN) return;
    if (!token_back or h2e) @memcpy(&ap.peer_bytes, commit[0..sae.COMMIT_LEN]);
    var extras: sae.Extras = .{};
    if (h2e) {
        extras = sae.parseExtras(fields[sae.COMMIT_LEN..]) catch return;
        if (extras.token) |t| token_back = std.mem.eql(u8, t, &ap.token);
    }
    if (token_back) ap.counters.sae_tokens_back += 1;
    if (ap.opts.clogging and !token_back) {
        // The token, as `hostapd` sends it under load.
        ap.counters.sae_tokens_asked += 1;
        var b: [2 + 3 + 32]u8 = undefined;
        b[0..2].* = fields[0..2].*;
        var n: usize = 2;
        if (h2e) {
            n += sae.putExtension(b[2..], sae.EXT_ANTI_CLOGGING_TOKEN, &ap.token) catch return;
        } else {
            @memcpy(b[2..][0..32], &ap.token);
            n += 32;
        }
        return authReply(sta, 1, frame.Status.anti_clogging_token_required, b[0..n]);
    }
    if (h2e) {
        ap.counters.sae_h2e += 1;
        if (extras.rejected.len != 0) ap.counters.sae_rejected_groups += 1;
        // A group this AP offers named as rejected: a downgrade.
        if (sae.rejects(extras.rejected, sae.GROUP) or extras.rejected.len > ap.rejected.len) {
            ap.counters.sae_rejected_offered += 1;
            return authReply(sta, 1, frame.Status.unspecified, &.{});
        }
        @memcpy(ap.rejected[0..extras.rejected.len], extras.rejected);
        ap.rejected_len = extras.rejected.len;
    } else ap.rejected_len = 0;
    ap.sae_status = status;
    ap.peer_commit = sae.parseCommit(&ap.peer_bytes) catch return authReply(sta, 1, frame.Status.unspecified, &.{});
    const pwe = if (h2e)
        sae.pweFromToken(sae.passwordToken(ap.ssid[0..ap.ssid_len], ap.passphrase[0..ap.pass_len], null), BSSID, sta) catch return
    else
        sae.pweHuntingPecking(BSSID, sta, ap.passphrase[0..ap.pass_len]) catch return;
    while (true) {
        var rand: [32]u8 = undefined;
        var mask: [32]u8 = undefined;
        randomBytes(&rand);
        randomBytes(&mask);
        rand[0] &= 0x7F; // below the order
        mask[0] &= 0x7F;
        ap.own_commit = sae.Commit.init(pwe, rand, mask) catch continue;
        break;
    }
    var fields_out: [sae.COMMIT_LEN]u8 = undefined;
    ap.own_commit.encode(&fields_out);
    ap.stage = .committed;
    // (What a commit sent again is known by.)
    const kept = @min(fields.len, ap.last_commit.len);
    @memcpy(ap.last_commit[0..kept], fields[0..kept]);
    ap.last_commit_len = kept;
    authReply(sta, 1, status, &fields_out);
}

fn authReply(sta: Addr, transaction: u16, status: u16, rest: []const u8) void {
    const r = frame.buildAuthReply(&ap.buf, sta, BSSID, ap.nextSeq(), frame.AuthAlg.sae, transaction, status, rest) catch return;
    send(r);
}

/// SAE's confirm from the station: checked (another password fails it,
/// and is not answered), and the AP's own back.
fn saeConfirm(sta: Addr, fields: []const u8) void {
    if (ap.stage != .committed or !std.mem.eql(u8, &sta, &ap.sta)) return;
    const keys = sae.deriveKeysSalted(&ap.own_commit, &ap.peer_commit, ap.rejected[0..ap.rejected_len]) catch return;
    sae.checkConfirm(&keys, &ap.own_commit, &ap.peer_commit, fields) catch {
        ap.counters.bad_mic += 1;
        return;
    };
    var c: [34]u8 = undefined;
    sae.encodeConfirm(&keys, &ap.own_commit, &ap.peer_commit, 1, &c);
    ap.pmk = keys.pmk;
    ap.stage = .authenticated;
    ap.counters.auths += 1;
    authReply(sta, 2, 0, &c);
}

fn assocFrame(sta: Addr, req: frame.AssocReq) void {
    if (ap.stage != .authenticated or !std.mem.eql(u8, &sta, &ap.sta)) return;
    const rsn = ie.find(req.ies, ie.Id.rsn) orelse return assocRefused(sta, 43); // invalid AKMP
    const elem_len = rsn.data.len + 2;
    if (elem_len > ap.sta_rsn.len) return assocRefused(sta, 72);
    const whole = req.ies[@intFromPtr(rsn.data.ptr) - @intFromPtr(req.ies.ptr) - 2 ..][0..elem_len];
    const parsed = ie.parseRsn(rsn.data) catch return assocRefused(sta, 72);
    const akm: ie.Suite = if (ap.mode == .wpa3) ie.Akm.sae else ie.Akm.psk;
    if (!parsed.hasAkm(akm)) return assocRefused(sta, 43);
    if (!parsed.hasPairwise(ie.Cipher.ccmp128)) return assocRefused(sta, 42);
    // Required protection that the station does not offer (status 31,
    // "robust management frame policy violation").
    if (ap.mode == .wpa3 and parsed.capabilities & ie.RSN_CAP_MFPC == 0) return assocRefused(sta, 31);
    @memcpy(ap.sta_rsn[0..elem_len], whole);
    ap.sta_rsn_len = elem_len;
    ap.counters.assocs += 1;
    var rates: [32]u8 = undefined;
    var w: frame.Writer = .{ .buf = &rates };
    ie.put(&w, ie.Id.supported_rates, &.{ 0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24 }) catch unreachable;
    ie.put(&w, ie.Id.ext_rates, &.{ 0x30, 0x48, 0x60, 0x6c }) catch unreachable;
    const r = frame.buildAssocResp(&ap.buf, sta, BSSID, ap.nextSeq(), CAPABILITY, 0, 1, w.written()) catch return;
    send(r);
    ap.stage = .associated;
    // The 4-way handshake's first message.
    var anonce: [32]u8 = undefined;
    randomBytes(&anonce);
    ap.auth = .{
        .akm = akm,
        .pairwise = ie.Cipher.ccmp128,
        .pmk = ap.pmk,
        .aa = BSSID,
        .spa = sta,
        .anonce = anonce,
        .own_rsn = ap.rsn[0..ap.rsn_len],
        .sta_rsn = ap.sta_rsn[0..ap.sta_rsn_len],
        .gtk = ap.gtk,
        .igtk = if (ap.mode == .wpa3) ap.igtk else null,
    };
    const m1 = ap.auth.start() catch return;
    sendData(sta, BSSID, frame.ETH_P_PAE, m1, false);
}

fn assocRefused(sta: Addr, status: u16) void {
    const r = frame.buildAssocResp(&ap.buf, sta, BSSID, ap.nextSeq(), CAPABILITY, status, 0, &.{}) catch return;
    send(r);
}

/// A data frame to `da`: encrypted with the pairwise key once there is
/// one (`protect`), or the group key for a broadcast.
fn sendData(da: Addr, sa: Addr, ethertype: u16, payload: []const u8, protect: bool) void {
    const plain = frame.buildDataFromAp(&ap.buf, da, BSSID, sa, ap.nextSeq(), ethertype, payload) catch return;
    if (!protect) return send(plain);
    if (da[0] & 1 != 0) {
        const enc = cipher.encrypt(.ccmp128, ap.gtk.bytes(), ap.gtk_pn, ap.gtk.id, plain, &ap.buf2) catch return;
        ap.gtk_pn += 1;
        return send(enc);
    }
    const tk = ap.ptk orelse return;
    const enc = cipher.encrypt(.ccmp128, tk[0..ap.ptk_len], ap.pn, 0, plain, &ap.buf2) catch return;
    ap.pn += 1;
    send(enc);
}

fn data(h: *const frame.Header, f: []const u8) void {
    ap.counters.data_rx += 1;
    const passed_over = !h.fc.has(frame.FC_TO_DS) or h.fc.has(frame.FC_FROM_DS) or
        !std.mem.eql(u8, &h.addr1, &BSSID) or !std.mem.eql(u8, &h.addr2, &ap.sta) or
        (ap.stage != .associated and ap.stage != .keyed);
    if (passed_over) {
        ap.counters.data_ignored += 1;
        return;
    }
    var g = f;
    if (h.fc.has(frame.FC_PROTECTED)) {
        const tk = ap.ptk orelse return dropped();
        const d = cipher.decrypt(.ccmp128, tk[0..ap.ptk_len], f, &ap.buf2) catch return dropped();
        if (!ap.replay.accept(cipher.Replay.slot(h), d.pn)) return dropped();
        g = d.frame;
    }
    const e = frame.dataToEthernet(g) catch return dropped();
    if (e.ethertype == frame.ETH_P_PAE) return keyFrame(e.payload);
    // Past the handshake only what is encrypted.
    if (ap.stage != .keyed or g.ptr == f.ptr) return dropped();
    var copy: [1514]u8 = undefined;
    if (e.payload.len > copy.len) return;
    @memcpy(copy[0..e.payload.len], e.payload);
    const p = copy[0..e.payload.len];
    switch (e.ethertype) {
        frame.ETH_P_ARP => arp(e.sa, p),
        frame.ETH_P_IP => ip(e.sa, p),
        else => {},
    }
}

fn keyFrame(payload: []const u8) void {
    var copy: [eapol.max_frame]u8 = undefined;
    if (payload.len > copy.len) return;
    @memcpy(copy[0..payload.len], payload);
    ap.counters.eapol_rx += 1;
    const step = ap.auth.receive(copy[0..payload.len]) catch |e| {
        ap.counters.eapol_errors += 1;
        const name = @errorName(e);
        const n = @min(name.len, ap.counters.eapol_error.len);
        @memcpy(ap.counters.eapol_error[0..n], name[0..n]);
        if (e == error.BadMic) {
            ap.counters.bad_mic += 1;
            const r = frame.buildLeave(&ap.buf, frame.Mgmt.deauth, BSSID, ap.sta, BSSID, ap.nextSeq(), frame.Reason.fourway_handshake_timeout) catch return;
            send(r);
            forget('m');
        }
        return;
    };
    if (step.reply) |r| {
        var m3: [eapol.max_frame]u8 = undefined;
        @memcpy(m3[0..r.len], r);
        sendData(ap.sta, BSSID, frame.ETH_P_PAE, m3[0..r.len], false);
    }
    if (step.ptk) |p| {
        const tk = p.temporal();
        var k: [32]u8 = @splat(0);
        @memcpy(k[0..tk.len], tk);
        ap.ptk = k;
        ap.ptk_len = tk.len;
        ap.stage = .keyed;
        ap.counters.handshakes += 1;
    }
}

/// An ARP request for the AP's address: the reply.
fn arp(sa: Addr, p: []const u8) void {
    if (p.len < 28) return;
    if (std.mem.readInt(u16, p[6..8], .big) != 1) return;
    if (!std.mem.eql(u8, p[24..28], &IP)) return;
    var r: [28]u8 = undefined;
    @memcpy(r[0..6], p[0..6]);
    std.mem.writeInt(u16, r[6..8], 2, .big);
    @memcpy(r[8..14], &BSSID);
    @memcpy(r[14..18], &IP);
    @memcpy(r[18..28], p[8..18]);
    ap.counters.arps += 1;
    sendData(sa, BSSID, frame.ETH_P_ARP, &r, true);
}

/// An IPv4 datagram from the station: DHCP (to everyone or to the AP),
/// TCP to the echo port, or an ICMP echo request.
fn ip(sa: Addr, p: []const u8) void {
    if (p.len < 20 + 8 or p[0] >> 4 != 4) return;
    const ihl = @as(usize, p[0] & 0xF) * 4;
    if (ihl < 20 or p.len < ihl + 8) return;
    const total = @min(p.len, std.mem.readInt(u16, p[2..4], .big));
    if (total < ihl + 8) return;
    const to_us = std.mem.eql(u8, p[16..20], &IP);
    if (p[9] == 17 and std.mem.readInt(u16, p[ihl + 2 ..][0..2], .big) == 67) return dhcp(sa, p[12..16].*, p[ihl + 8 .. total]);
    if (!to_us) return;
    if (p[9] == 6) return tcp(sa, p[12..16].*, p[ihl..total]);
    if (p[9] != 1) return;
    if (p[ihl] != 8) return;
    var r: [1500]u8 = undefined;
    const n = @min(p.len, r.len);
    @memcpy(r[0..n], p[0..n]);
    @memcpy(r[12..16], p[16..20]);
    @memcpy(r[16..20], p[12..16]);
    r[8] = 64;
    std.mem.writeInt(u16, r[10..12], 0, .big);
    std.mem.writeInt(u16, r[10..12], checksum(r[0..ihl]), .big);
    r[ihl] = 0; // echo reply
    std.mem.writeInt(u16, r[ihl + 2 ..][0..2], 0, .big);
    std.mem.writeInt(u16, r[ihl + 2 ..][0..2], checksum(r[ihl..n]), .big);
    ap.counters.echoes += 1;
    sendData(sa, BSSID, frame.ETH_P_IP, r[0..n], true);
    sendData(frame.broadcast, BSSID, ETH_P_LOCAL, GROUP_TAG, true);
}

/// The address the AP's DHCP server gives, and with it.
pub const GIVEN = [4]u8{ 192, 168, 50, 2 };
pub const NETMASK = [4]u8{ 255, 255, 255, 0 };
pub const LEASE_S: u32 = 3600;
/// The port the AP echoes TCP on.
pub const ECHO_PORT: u16 = 7;

/// A DHCP request (RFC 2131) from `src` (0.0.0.0 while it has no
/// address): a DISCOVER is answered with an OFFER of `GIVEN`, a REQUEST
/// (selecting, or renewing from its address) with an ACK, for a lease of
/// `Options.lease_s`; to everyone while it has no address, else to it. A
/// RELEASE is counted.
fn dhcp(sa: Addr, src: [4]u8, m: []const u8) void {
    if (m.len < 240 or m[0] != 1 or !std.mem.eql(u8, m[236..240], &.{ 99, 130, 83, 99 })) return;
    var kind: u8 = 0;
    var i: usize = 240;
    while (i + 2 <= m.len and m[i] != 255) {
        if (m[i] == 0) {
            i += 1;
            continue;
        }
        if (i + 2 + m[i + 1] > m.len) return;
        if (m[i] == 53 and m[i + 1] == 1) kind = m[i + 2];
        i += 2 + m[i + 1];
    }
    const answer: u8 = switch (kind) {
        1 => 2, // DISCOVER: OFFER
        3 => 5, // REQUEST: ACK
        7 => {
            // RELEASE: counted, not answered.
            ap.counters.dhcp_releases += 1;
            return;
        },
        else => return,
    };
    var r: [300]u8 = @splat(0);
    r[0] = 2;
    r[1] = 1;
    r[2] = 6;
    @memcpy(r[4..8], m[4..8]); // xid
    @memcpy(r[10..12], m[10..12]); // flags
    @memcpy(r[12..16], m[12..16]); // ciaddr
    @memcpy(r[16..20], &GIVEN); // yiaddr
    @memcpy(r[28..44], m[28..44]); // chaddr
    @memcpy(r[236..240], &[_]u8{ 99, 130, 83, 99 });
    var o: usize = 240;
    for ([_][]const u8{ &[_]u8{ 53, 1, answer }, &[_]u8{ 54, 4 } ++ IP, &[_]u8{ 1, 4 } ++ NETMASK, &[_]u8{ 3, 4 } ++ IP, &leaseOption(ap.opts.lease_s), &[_]u8{255} }) |opt| {
        @memcpy(r[o..][0..opt.len], opt);
        o += opt.len;
    }
    const unicast = !std.mem.eql(u8, &src, &.{ 0, 0, 0, 0 });
    const dst: [4]u8 = if (unicast) src else .{ 255, 255, 255, 255 };
    if (answer == 2) ap.counters.dhcp_offers += 1 else ap.counters.dhcp_acks += 1;
    if (unicast) ap.counters.dhcp_unicast += 1;
    var d: [20 + 8 + 300]u8 = undefined;
    const n = udp(&d, dst, 67, 68, &r);
    sendData(if (unicast) sa else frame.broadcast, BSSID, frame.ETH_P_IP, d[0..n], true);
}

/// The lease time option (51) for `seconds`.
fn leaseOption(seconds: u32) [6]u8 {
    var o: [6]u8 = .{ 51, 4, 0, 0, 0, 0 };
    std.mem.writeInt(u32, o[2..6], seconds, .big);
    return o;
}

/// An IPv4 datagram from the AP to `dst` in `d` carrying UDP from
/// `sport` to `dport` with `body` (no UDP checksum: allowed over IPv4).
fn udp(d: []u8, dst: [4]u8, sport: u16, dport: u16, body: []const u8) usize {
    const len = 28 + body.len;
    ipHeader(d[0..20], dst, 17, len);
    std.mem.writeInt(u16, d[20..22], sport, .big);
    std.mem.writeInt(u16, d[22..24], dport, .big);
    std.mem.writeInt(u16, d[24..26], @intCast(8 + body.len), .big);
    std.mem.writeInt(u16, d[26..28], 0, .big);
    @memcpy(d[28..][0..body.len], body);
    return len;
}

fn ipHeader(h: *[20]u8, dst: [4]u8, proto: u8, total: usize) void {
    h.* = .{ 0x45, 0, 0, 0, 0, 0, 0x40, 0, 64, proto, 0, 0 } ++ IP ++ dst;
    std.mem.writeInt(u16, h[2..4], @intCast(total), .big);
    std.mem.writeInt(u16, h[10..12], checksum(h), .big);
}

/// The one TCP connection the AP's echo port has (RFC 793, as little of
/// it as the test needs): its peer, the next sequence numbers, and
/// whether the AP has sent its FIN.
var echo: struct { peer_port: u16 = 0, snd_nxt: u32 = 0, rcv_nxt: u32 = 0, open: bool = false, fin_sent: bool = false } = .{};

/// A TCP segment from `src` (at the station `sa`) to the AP: a SYN to
/// the echo port is answered; data in order is acknowledged and sent
/// back, and then the AP closes (its FIN), so that the station's end is
/// the passive one and leaves no TIME_WAIT behind; the station's FIN is
/// acknowledged (and answered with the AP's, if it came first); anything
/// out of order with an ACK of what was taken.
fn tcp(sa: Addr, src: [4]u8, s: []const u8) void {
    if (s.len < 20) return;
    const sport = std.mem.readInt(u16, s[0..2], .big);
    const dport = std.mem.readInt(u16, s[2..4], .big);
    if (dport != ECHO_PORT) return;
    const seq = std.mem.readInt(u32, s[4..8], .big);
    const off = @as(usize, s[12] >> 4) * 4;
    if (off < 20 or off > s.len) return;
    const flags = s[13];
    const body = s[off..];
    const SYN = 0x02;
    const ACK = 0x10;
    const FIN = 0x01;
    const PSH = 0x08;
    if (flags & 0x04 != 0) { // RST
        echo.open = false;
        return;
    }
    if (flags & SYN != 0) {
        echo = .{ .peer_port = sport, .snd_nxt = 0x4d794f53, .rcv_nxt = seq +% 1, .open = true };
        tcpSend(sa, src, SYN | ACK, &.{});
        echo.snd_nxt +%= 1;
        ap.counters.tcp_opened += 1;
        return;
    }
    if (!echo.open or sport != echo.peer_port) return;
    if (seq != echo.rcv_nxt) return tcpSend(sa, src, ACK, &.{});
    if (body.len != 0 and !echo.fin_sent) {
        echo.rcv_nxt +%= @intCast(body.len);
        ap.counters.tcp_echoed += @intCast(body.len);
        var copy: [1460]u8 = undefined;
        const n = @min(body.len, copy.len);
        @memcpy(copy[0..n], body[0..n]);
        tcpSend(sa, src, ACK | PSH, copy[0..n]);
        echo.snd_nxt +%= @intCast(n);
        // One message, then the AP closes.
        tcpSend(sa, src, FIN | ACK, &.{});
        echo.snd_nxt +%= 1;
        echo.fin_sent = true;
    }
    if (flags & FIN != 0) {
        echo.rcv_nxt +%= 1;
        if (!echo.fin_sent) {
            tcpSend(sa, src, FIN | ACK, &.{});
            echo.snd_nxt +%= 1;
        } else tcpSend(sa, src, ACK, &.{});
        echo.open = false;
        ap.counters.tcp_closed += 1;
    }
}

fn tcpSend(sa: Addr, dst: [4]u8, flags: u8, body: []const u8) void {
    var d: [20 + 20 + 1460]u8 = undefined;
    const len = 40 + body.len;
    ipHeader(d[0..20], dst, 6, len);
    const t = d[20..][0 .. 20 + body.len];
    std.mem.writeInt(u16, t[0..2], ECHO_PORT, .big);
    std.mem.writeInt(u16, t[2..4], echo.peer_port, .big);
    std.mem.writeInt(u32, t[4..8], echo.snd_nxt, .big);
    std.mem.writeInt(u32, t[8..12], echo.rcv_nxt, .big);
    t[12] = 5 << 4;
    t[13] = flags;
    std.mem.writeInt(u16, t[14..16], 8192, .big);
    std.mem.writeInt(u16, t[16..18], 0, .big);
    std.mem.writeInt(u16, t[18..20], 0, .big);
    @memcpy(t[20..], body);
    // The checksum over the pseudo-header (RFC 793 3.1) and the segment.
    var pseudo: [12]u8 = undefined;
    pseudo = IP ++ dst ++ [_]u8{ 0, 6, 0, 0 };
    std.mem.writeInt(u16, pseudo[10..12], @intCast(t.len), .big);
    var sum: u32 = 0;
    for ([_][]const u8{ &pseudo, t }) |part| {
        var i: usize = 0;
        while (i + 1 < part.len) : (i += 2) sum += std.mem.readInt(u16, part[i..][0..2], .big);
        if (i < part.len) sum += @as(u32, part[i]) << 8;
    }
    while (sum >> 16 != 0) sum = (sum & 0xFFFF) + (sum >> 16);
    std.mem.writeInt(u16, t[16..18], ~@as(u16, @truncate(sum)), .big);
    sendData(sa, BSSID, frame.ETH_P_IP, d[0..len], true);
}

fn checksum(b: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < b.len) : (i += 2) sum += std.mem.readInt(u16, b[i..][0..2], .big);
    if (i < b.len) sum += @as(u32, b[i]) << 8;
    while (sum >> 16 != 0) sum = (sum & 0xFFFF) + (sum >> 16);
    return ~@as(u16, @truncate(sum));
}

// The program of its own: `/test/wifi_ap <wpa2|wpa3> [clogging]`.

pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main` when this is the program
}

/// The AP on `hwsim0` with the test's network (`SSID`, `PASSPHRASE`, on
/// 2412 MHz), until its input ends or brings a byte other than the
/// test's words ("f", "b"; as the test's `stop` pipe) and the station,
/// if one is there, has left. "wifi-ap ready" once it is set up;
/// at the end its counters, one line of names and numbers.
pub fn main() noreturn {
    const args = lib.argv();
    if (args.len < 2) lib.exit(2);
    const mode: Mode = if (std.mem.eql(u8, std.mem.span(args[1]), "wpa3")) .wpa3 else .wpa2;
    var opts: Options = .{ .clogging = args.len > 2 and std.mem.eql(u8, std.mem.span(args[2]), "clogging") };
    const pk = lib.syscall(Sys.socket, abi.AF.PACKET, abi.SOCK.RAW | abi.SOCK.CLOEXEC, std.mem.nativeToBig(u16, abi.ETH_P_ALL));
    if (lib.isError(pk)) lib.exit(3);
    const sock = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM | abi.SOCK.CLOEXEC, 0);
    var r: [40]u8 = @splat(0);
    @memcpy(r[0..6], "hwsim0");
    if (lib.syscall(Sys.ioctl, sock, 0x8933, @intFromPtr(&r)) != 0) lib.exit(4); // SIOCGIFINDEX
    const ll: abi.SockaddrLl = .{ .protocol = std.mem.nativeToBig(u16, abi.ETH_P_ALL), .ifindex = std.mem.readInt(i32, r[16..20], .little) };
    if (lib.syscall(Sys.bind, pk, @intFromPtr(&ll), @sizeOf(abi.SockaddrLl)) != 0) lib.exit(5);
    // Its word that it is up, on its output once it beacons.
    opts.ready_word = if (mode == .wpa3) (if (opts.clogging) "wifi-ap ready wpa3 clogging\n" else "wifi-ap ready wpa3\n") else "wifi-ap ready wpa2\n";
    const c = run(pk, 0, 1, mode, SSID, PASSPHRASE, 2412, opts) orelse lib.exit(7);
    lib.print("wifi-ap auths={d} assocs={d} handshakes={d} bad_mic={d} arps={d} echoes={d} dhcp_offers={d} dhcp_acks={d} dhcp_releases={d}\n", .{ c.auths, c.assocs, c.handshakes, c.bad_mic, c.arps, c.echoes, c.dhcp_offers, c.dhcp_acks, c.dhcp_releases });
    lib.print("wifi-ap tcp_opened={d} tcp_echoed={d} tcp_closed={d} deauths_rx={d} protected_deauths_rx={d} rx_dropped={d}\n", .{ c.tcp_opened, c.tcp_echoed, c.tcp_closed, c.deauths_rx, c.protected_deauths_rx, c.rx_dropped });
    lib.print("wifi-ap sae_groups_refused={d} sae_tokens_asked={d} sae_tokens_back={d} sae_h2e={d} sa_query_requests={d} sa_query_answers={d} forged_sent={d} bip_sent={d}\n", .{ c.sae_groups_refused, c.sae_tokens_asked, c.sae_tokens_back, c.sae_h2e, c.sa_query_requests, c.sa_query_answers, c.forged_sent, c.bip_sent });
    lib.exit(0);
}

/// The network the test and the program have.
pub const SSID = "myos-ci";
pub const PASSPHRASE = "correct horse battery";
