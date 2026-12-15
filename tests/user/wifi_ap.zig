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
//! also with a broadcast frame under the group key. A second message of
//! the handshake whose MIC fails (another passphrase) is answered with a
//! deauthentication (reason 15), at once rather than after the retries
//! `hostapd` makes. What it saw is counted for the test's checks.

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

pub const Counters = struct {
    probes: u32 = 0,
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
/// and `passphrase` until `stop` (a pipe) is readable and the station,
/// if one is there, has left: its counters then.
/// Null if it could not start.
pub fn run(sock: u64, stop: u64, ready: u64, mode: Mode, ssid: []const u8, passphrase: []const u8, freq: u32) ?Counters {
    ap = .{ .mode = mode, .freq = freq };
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
    _ = lib.syscall(Sys.write, ready, @intFromPtr("r"), 1);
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
        if (now >= next_beacon) {
            beacon_seq +%= 1;
            const f = frame.buildBeacon(&buf, frame.Mgmt.beacon, frame.broadcast, BSSID, beacon_seq, now, 100, CAPABILITY, ap.ies[0..ap.ies_len]) catch unreachable;
            send(f);
            next_beacon = now + 102_400;
        }
        var p = [2]abi.PollFd{
            .{ .fd = @intCast(sock), .events = abi.POLL.IN, .revents = 0 },
            .{ .fd = @intCast(stop), .events = abi.POLL.IN, .revents = 0 },
        };
        const wait_ms: u64 = (next_beacon -| nowUs()) / 1000 + 1;
        const n = lib.syscall(Sys.poll, @intFromPtr(&p), if (leave_by == null) 2 else 1, wait_ms);
        if (lib.isError(n)) return null;
        if (leave_by == null and p[1].revents != 0) leave_by = nowUs() + LEAVE_WAIT_US;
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
}

const CAPABILITY = frame.CAP_ESS | frame.CAP_PRIVACY | frame.CAP_SHORT_SLOT;

fn send(f: []const u8) void {
    _ = lib.syscall6(Sys.sendto, fd, @intFromPtr(f.ptr), f.len, 0, 0, 0);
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
        const r = frame.buildBeacon(&ap.buf, frame.Mgmt.probe_resp, h.addr2, BSSID, ap.nextSeq(), nowUs(), 100, CAPABILITY, ap.ies[0..ap.ies_len]) catch return;
        return send(r);
    }
    if (!std.mem.eql(u8, &h.addr1, &BSSID) or !std.mem.eql(u8, &h.addr3, &BSSID)) return;
    switch (sub) {
        frame.Mgmt.auth => authFrame(h.addr2, frame.parseAuth(body) catch return),
        frame.Mgmt.assoc_req => assocFrame(h.addr2, frame.parseAssocReq(body, false) catch return),
        frame.Mgmt.deauth, frame.Mgmt.disassoc => {
            if (!std.mem.eql(u8, &h.addr2, &ap.sta)) return;
            if (h.fc.has(frame.FC_PROTECTED)) {
                const tk = ap.ptk orelse return dropped();
                const d = cipher.decrypt(.ccmp128, tk[0..ap.ptk_len], f, &ap.buf2) catch return dropped();
                if (!ap.replay.accept(16, d.pn)) return dropped();
                ap.counters.protected_deauths_rx += 1;
            } else if (ap.mode == .wpa3 and ap.ptk != null) return dropped();
            ap.counters.deauths_rx += 1;
            forget();
        },
        else => {},
    }
}

fn dropped() void {
    ap.counters.rx_dropped += 1;
}

fn forget() void {
    ap.stage = .none;
    ap.ptk = null;
    ap.replay = .{};
    ap.pn = 1;
}

fn authFrame(sta: Addr, a: frame.Auth) void {
    switch (ap.mode) {
        .wpa2 => {
            if (a.algorithm != frame.AuthAlg.open or a.transaction != 1) return;
            forget();
            ap.sta = sta;
            ap.pmk = ap.psk;
            ap.stage = .authenticated;
            ap.counters.auths += 1;
            const r = frame.buildAuthReply(&ap.buf, sta, BSSID, ap.nextSeq(), frame.AuthAlg.open, 2, 0, &.{}) catch return;
            send(r);
        },
        .wpa3 => {
            if (a.algorithm != frame.AuthAlg.sae) return;
            if (a.transaction == 1) saeCommit(sta, a.rest) else if (a.transaction == 2) saeConfirm(sta, a.rest);
        },
    }
}

/// SAE's commit from the station: the AP's own commit back.
fn saeCommit(sta: Addr, fields: []const u8) void {
    if (fields.len < sae.COMMIT_LEN) return;
    // The same commit again (the station tried again before this AP's
    // answer came): answered with the same commit, as `hostapd` does,
    // not with a new one, which would not be the one the station's
    // confirm is made with. Past the commit, it is old: dropped.
    if (ap.stage != .none and std.mem.eql(u8, &sta, &ap.sta) and std.mem.eql(u8, fields[0..sae.COMMIT_LEN], &ap.peer_bytes)) {
        if (ap.stage != .committed) return;
        ap.counters.commits_again += 1;
        var again: [sae.COMMIT_LEN]u8 = undefined;
        ap.own_commit.encode(&again);
        const r = frame.buildAuthReply(&ap.buf, sta, BSSID, ap.nextSeq(), frame.AuthAlg.sae, 1, 0, &again) catch return;
        return send(r);
    }
    forget();
    ap.sta = sta;
    @memcpy(&ap.peer_bytes, fields[0..sae.COMMIT_LEN]);
    ap.peer_commit = sae.parseCommit(&ap.peer_bytes) catch {
        const r = frame.buildAuthReply(&ap.buf, sta, BSSID, ap.nextSeq(), frame.AuthAlg.sae, 1, frame.Status.finite_cyclic_group_not_supported, &.{ 19, 0 }) catch return;
        return send(r);
    };
    const pwe = sae.pweHuntingPecking(BSSID, sta, ap.passphrase[0..ap.pass_len]) catch return;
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
    const r = frame.buildAuthReply(&ap.buf, sta, BSSID, ap.nextSeq(), frame.AuthAlg.sae, 1, 0, &fields_out) catch return;
    send(r);
}

/// SAE's confirm from the station: checked (another password fails it,
/// and is not answered), and the AP's own back.
fn saeConfirm(sta: Addr, fields: []const u8) void {
    if (ap.stage != .committed or !std.mem.eql(u8, &sta, &ap.sta)) return;
    const keys = sae.deriveKeys(&ap.own_commit, &ap.peer_commit) catch return;
    sae.checkConfirm(&keys, &ap.own_commit, &ap.peer_commit, fields) catch {
        ap.counters.bad_mic += 1;
        return;
    };
    var c: [34]u8 = undefined;
    sae.encodeConfirm(&keys, &ap.own_commit, &ap.peer_commit, 1, &c);
    ap.pmk = keys.pmk;
    ap.stage = .authenticated;
    ap.counters.auths += 1;
    const r = frame.buildAuthReply(&ap.buf, sta, BSSID, ap.nextSeq(), frame.AuthAlg.sae, 2, 0, &c) catch return;
    send(r);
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
    if (!h.fc.has(frame.FC_TO_DS) or h.fc.has(frame.FC_FROM_DS)) return;
    if (!std.mem.eql(u8, &h.addr1, &BSSID) or !std.mem.eql(u8, &h.addr2, &ap.sta)) return;
    if (ap.stage != .associated and ap.stage != .keyed) return;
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
    const step = ap.auth.receive(copy[0..payload.len]) catch |e| {
        if (e == error.BadMic) {
            ap.counters.bad_mic += 1;
            const r = frame.buildLeave(&ap.buf, frame.Mgmt.deauth, BSSID, ap.sta, BSSID, ap.nextSeq(), frame.Reason.fourway_handshake_timeout) catch return;
            send(r);
            forget();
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

/// An ICMP echo request to the AP's address: the reply, then a broadcast
/// frame under the group key.
fn ip(sa: Addr, p: []const u8) void {
    if (p.len < 20 + 8 or p[0] >> 4 != 4) return;
    const ihl = @as(usize, p[0] & 0xF) * 4;
    if (ihl < 20 or p.len < ihl + 8 or p[9] != 1) return;
    if (!std.mem.eql(u8, p[16..20], &IP)) return;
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

fn checksum(b: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < b.len) : (i += 2) sum += std.mem.readInt(u16, b[i..][0..2], .big);
    if (i < b.len) sum += @as(u32, b[i]) << 8;
    while (sum >> 16 != 0) sum = (sum & 0xFFFF) + (sum >> 16);
    return ~@as(u16, @truncate(sum));
}
