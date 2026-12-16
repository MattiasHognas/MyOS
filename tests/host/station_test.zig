//! Host tests for the 802.11 station layer (`src/kernel/net/station.zig`):
//! joining (open and SAE authentication, association, the tries and
//! their end), the control port, keys and the data path both ways with
//! CCMP, replays, group frames, protected management frames, leaving,
//! scan results and probe requests. The AP's side is built here with the
//! Wi-Fi library.

const std = @import("std");
const station = @import("station");
const wifi = @import("wifi");
const frame = wifi.frame;
const cipher = wifi.cipher;
const ie = wifi.ie;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

const OWN: station.Addr = .{ 0x02, 0, 0, 0, 0, 0 };
const AP: station.Addr = .{ 0x02, 0, 0, 0, 1, 0 };
const MS = std.time.ns_per_ms;
const TK: [16]u8 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
const GTK: [16]u8 = @splat(0x5a);

var out: station.Out = .{};
var buf: [2400]u8 = undefined;
var enc: [2400]u8 = undefined;

fn kinds() []const std.meta.Tag(station.Event) {
    const S = struct {
        var k: [2]std.meta.Tag(station.Event) = undefined;
    };
    for (out.eventList(), 0..) |e, i| S.k[i] = e;
    return S.k[0..out.n_events];
}

/// A station authenticated (open) and associated with `AP`, the control
/// port over nl80211.
fn joined(s: *station.Station, mfp: bool) !void {
    s.* = .{ .own = OWN };
    out.reset();
    try s.authenticate(AP, 2412, "myos", station.AUTHTYPE_OPEN, &.{}, &.{}, 0, &out);
    out.reset();
    s.receive(try frame.buildAuthReply(&buf, OWN, AP, 1, frame.AuthAlg.open, 2, 0, &.{}), -30, 1, &out);
    out.reset();
    try s.associate(AP, .{ .mfp = mfp, .control_port = true, .control_port_over_nl80211 = true, .privacy = true }, &.{}, 2, &out);
    out.reset();
    s.receive(try frame.buildAssocResp(&buf, OWN, AP, 2, 0x0411, 0, 1, &.{}), -30, 3, &out);
    try expectEqual(station.State.associated, s.state);
    out.reset();
}

test "open authentication and association: the frames sent, the AP's answers told, the elements kept" {
    var s: station.Station = .{ .own = OWN };
    try s.authenticate(AP, 2412, "myos", station.AUTHTYPE_OPEN, &.{}, &.{}, 0, &out);
    const a = try frame.parseHeader(out.tx.?);
    try expectEqual(frame.Mgmt.auth, a.fc.subtype());
    const body = try frame.parseAuth(out.tx.?[a.len..]);
    try expect(body.algorithm == frame.AuthAlg.open and body.transaction == 1);
    try expectEqual(@as(?u64, 200 * MS), s.deadline);
    out.reset();
    // Another BSS's frame is not ours.
    s.receive(try frame.buildAuthReply(&buf, OWN, .{ 2, 9, 9, 9, 9, 9 }, 1, frame.AuthAlg.open, 2, 0, &.{}), -30, 1, &out);
    try expectEqual(@as(usize, 0), out.n_events);
    s.receive(try frame.buildAuthReply(&buf, OWN, AP, 1, frame.AuthAlg.open, 2, 0, &.{}), -30, 1, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{.auth}, kinds());
    try expectEqual(station.State.authenticated, s.state);
    try expectEqual(@as(?u64, null), s.deadline);
    out.reset();

    const rsn = [_]u8{ 48, 2, 1, 0 };
    try s.associate(AP, .{ .privacy = true }, &rsn, 2, &out);
    const h = try frame.parseHeader(out.tx.?);
    try expectEqual(frame.Mgmt.assoc_req, h.fc.subtype());
    const req = try frame.parseAssocReq(out.tx.?[h.len..], false);
    try expect(req.capability & frame.CAP_PRIVACY != 0);
    try expectEqualSlices(u8, "myos", ie.find(req.ies, ie.Id.ssid).?.data);
    try expect(ie.find(req.ies, ie.Id.rsn) != null);
    out.reset();
    s.receive(try frame.buildAssocResp(&buf, OWN, AP, 2, 0x0411, 0, 5, &.{ 1, 1, 0x82 }), -30, 3, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{ .assoc, .connect }, kinds());
    const c = out.eventList()[1].connect;
    try expectEqual(@as(u16, 0), c.status);
    try expectEqualSlices(u8, &.{ 1, 1, 0x82 }, c.resp_ie);
    try expectEqualSlices(u8, &rsn, c.req_ie[c.req_ie.len - rsn.len ..]);
    try expectEqual(@as(u14, 5), s.aid);
    // No control port asked for: the port is open.
    try expect(s.portOpen());
}

test "the tries: sent again on each deadline, then given up and told" {
    var s: station.Station = .{ .own = OWN };
    try s.authenticate(AP, 2412, "myos", station.AUTHTYPE_OPEN, &.{}, &.{}, 0, &out);
    var now: u64 = 0;
    for (0..station.MAX_TRIES - 1) |_| {
        out.reset();
        s.tick(now + 100 * MS, &out); // not yet
        try expect(out.tx == null);
        now += station.TIMEOUT_NS;
        s.tick(now, &out);
        try expect(out.tx != null);
    }
    out.reset();
    now += station.TIMEOUT_NS;
    s.tick(now, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{.auth_timeout}, kinds());
    try expectEqual(station.State.idle, s.state);
    try expectEqual(@as(?u64, null), s.deadline);
}

test "SAE: the supplicant's commit and confirm sent as they are, the AP's told" {
    var s: station.Station = .{ .own = OWN };
    const commit = [_]u8{ 1, 0, 0, 0 } ++ [_]u8{ 19, 0, 0xAA };
    try s.authenticate(AP, 2412, "myos", station.AUTHTYPE_SAE, &.{}, &commit, 0, &out);
    var h = try frame.parseHeader(out.tx.?);
    var a = try frame.parseAuth(out.tx.?[h.len..]);
    try expect(a.algorithm == frame.AuthAlg.sae and a.transaction == 1);
    try expectEqualSlices(u8, &.{ 19, 0, 0xAA }, a.rest);
    // Tried again after SAE's longer wait, not open's.
    try expectEqual(@as(?u64, station.SAE_TIMEOUT_NS), s.deadline);
    out.reset();
    s.tick(station.TIMEOUT_NS, &out);
    try expect(out.tx == null);
    s.tick(station.SAE_TIMEOUT_NS, &out);
    try expect(out.tx != null);
    out.reset();
    s.receive(try frame.buildAuthReply(&buf, OWN, AP, 1, frame.AuthAlg.sae, 1, 0, &.{ 19, 0, 0xBB }), -30, 1, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{.auth}, kinds());
    try expectEqual(station.State.authenticating, s.state);
    out.reset();
    // A confirm to another AP than the one committed to: refused.
    try expectError(error.NoLink, s.authenticate(.{ 2, 9, 9, 9, 9, 9 }, 2412, "myos", station.AUTHTYPE_SAE, &.{}, &.{ 2, 0, 0, 0 }, 2, &out));
    try s.authenticate(AP, 2412, "myos", station.AUTHTYPE_SAE, &.{}, &.{ 2, 0, 0, 0, 1, 0 }, 2, &out);
    h = try frame.parseHeader(out.tx.?);
    a = try frame.parseAuth(out.tx.?[h.len..]);
    try expect(a.transaction == 2);
    try expectEqual(@as(?u64, 2 + station.SAE_TIMEOUT_NS), s.deadline);
    out.reset();
    // The AP's commit again (an answer to the commit sent again, come
    // after the confirm): old, not told.
    s.receive(try frame.buildAuthReply(&buf, OWN, AP, 1, frame.AuthAlg.sae, 1, 0, &.{ 19, 0, 0xBB }), -30, 3, &out);
    try expectEqual(@as(usize, 0), out.n_events);
    try expectEqual(station.State.authenticating, s.state);
    s.receive(try frame.buildAuthReply(&buf, OWN, AP, 2, frame.AuthAlg.sae, 2, 0, &.{ 1, 0 }), -30, 3, &out);
    try expectEqual(station.State.authenticated, s.state);
    // An authentication type it does not do.
    s = .{ .own = OWN };
    try expectError(error.NotSupported, s.authenticate(AP, 2412, "myos", 1, &.{}, &.{}, 0, &out));
}

test "the control port: EAPOL to the supplicant while closed, other data dropped; keys and the port opened" {
    var s: station.Station = undefined;
    try joined(&s, false);
    try expect(!s.portOpen());
    // Before association no key may be installed; after, a key of a
    // wrong length is refused.
    try expectError(error.Invalid, s.addKey(0, ie.Cipher.ccmp128, TK[0..5], &.{}, true));
    try expectError(error.Invalid, s.addKey(1, ie.Cipher.ccmp128, &TK, &.{}, true));

    s.receive(try frame.buildDataFromAp(&buf, OWN, AP, AP, 3, frame.ETH_P_PAE, "eapol-1"), -30, 4, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{.control_port}, kinds());
    const cp = out.eventList()[0].control_port;
    try expectEqualSlices(u8, "eapol-1", cp.payload);
    try expect(cp.unencrypted and cp.ethertype == frame.ETH_P_PAE);
    try expect(out.deliver == null);
    out.reset();
    s.receive(try frame.buildDataFromAp(&buf, OWN, AP, AP, 4, frame.ETH_P_IP, "ip"), -30, 4, &out);
    try expect(out.deliver == null and out.n_events == 0);
    try expectEqual(@as(u32, 1), s.counters.rx_dropped);
    // Data from the device is not sent while closed; the control port's is.
    var eth: [64]u8 = undefined;
    @memcpy(eth[0..6], &AP);
    @memcpy(eth[6..12], &OWN);
    std.mem.writeInt(u16, eth[12..14], frame.ETH_P_IP, .big);
    @memcpy(eth[14..18], "ping");
    try expect(!s.sendData(eth[0..18], &out));
    try s.sendControlPort(AP, frame.ETH_P_PAE, true, "eapol-2", &out);
    try expect(!(try frame.parseHeader(out.tx.?)).fc.has(frame.FC_PROTECTED));
    out.reset();
    try expectError(error.Invalid, s.sendControlPort(AP, frame.ETH_P_IP, true, "x", &out));

    try s.addKey(0, ie.Cipher.ccmp128, &TK, &.{}, true);
    try s.addKey(1, ie.Cipher.ccmp128, &GTK, &.{ 5, 0, 0, 0, 0, 0 }, false);
    try expectError(error.NotFound, s.authorize(.{ 2, 9, 9, 9, 9, 9 }, true));
    try s.authorize(AP, true);
    try expect(s.portOpen());

    // Sent: encrypted with the pairwise key; the AP reads it.
    try expect(s.sendData(eth[0..18], &out));
    const sent = out.tx.?;
    try expect((try frame.parseHeader(sent)).fc.has(frame.FC_PROTECTED));
    const d = try cipher.decrypt(.ccmp128, &TK, sent, &enc);
    const e = try frame.dataToEthernet(d.frame);
    try expectEqualSlices(u8, "ping", e.payload);
    try expectEqualSlices(u8, &AP, &e.da);
    out.reset();

    // Received: decrypted and given to the device; its replay dropped.
    const plain = try frame.buildDataFromAp(&buf, OWN, AP, AP, 5, frame.ETH_P_IP, "pong");
    const protected = try cipher.encrypt(.ccmp128, &TK, 7, 0, plain, &enc);
    s.receive(protected, -30, 5, &out);
    try expectEqualSlices(u8, "pong", out.deliver.?[14..]);
    try expectEqualSlices(u8, &OWN, out.deliver.?[0..6]);
    out.reset();
    s.receive(protected, -30, 5, &out);
    try expect(out.deliver == null);
    try expectEqual(@as(u32, 2), s.counters.rx_dropped);
    // In the clear once there is a key: dropped.
    s.receive(try frame.buildDataFromAp(&buf, OWN, AP, AP, 6, frame.ETH_P_IP, "clear"), -30, 5, &out);
    try expect(out.deliver == null);
    // A broadcast under the group key, its counter past the one given.
    const group = try frame.buildDataFromAp(&buf, frame.broadcast, AP, AP, 7, 0x88B5, "group");
    s.receive(try cipher.encrypt(.ccmp128, &GTK, 5, 1, group, &enc), -30, 6, &out);
    try expectEqualSlices(u8, "group", out.deliver.?[14..]);
    out.reset();
    s.receive(try cipher.encrypt(.ccmp128, &GTK, 4, 1, group, &enc), -30, 6, &out);
    try expect(out.deliver == null);
    // A key index with no key.
    s.receive(try cipher.encrypt(.ccmp128, &GTK, 9, 2, group, &enc), -30, 6, &out);
    try expect(out.deliver == null);
    try expectEqual(@as(u32, 2), s.counters.tx_packets); // the control port's and the data
    try expectError(error.NotFound, s.delKey(2, false));
    try s.delKey(1, false);
}

test "protected management frames: our deauthentication protected; the AP's unprotected one not believed" {
    var s: station.Station = undefined;
    try joined(&s, true);
    try s.addKey(0, ie.Cipher.ccmp128, &TK, &.{}, true);
    try s.authorize(AP, true);
    // An unprotected deauthentication: dropped, still connected, told as
    // unprotected (for the supplicant's SA Query).
    s.receive(try frame.buildLeave(&buf, frame.Mgmt.deauth, AP, OWN, AP, 9, 7), -30, 7, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{.unprot_leave}, kinds());
    try expect(!out.eventList()[0].unprot_leave.disassoc);
    try expectEqual(station.State.associated, s.state);
    try expectEqual(@as(u32, 1), s.counters.rx_unprot_mgmt);
    out.reset();
    // A protected one: taken, told as from the AP.
    const plain = try frame.buildLeave(&buf, frame.Mgmt.deauth, AP, OWN, AP, 10, 7);
    s.receive(try cipher.encrypt(.ccmp128, &TK, 3, 0, plain, &enc), -30, 8, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{ .leave, .disconnect }, kinds());
    try expect(out.eventList()[1].disconnect.by_ap and out.eventList()[1].disconnect.reason == 7);
    try expectEqual(station.State.idle, s.state);
    try expectEqual(@as(?station.Key, null), s.ptk);
    try expectEqual(@as(u32, 1), s.counters.rx_protected_mgmt);
    out.reset();

    // Ours, protected; and leaving what is not joined is NotConnected.
    try joined(&s, true);
    try s.addKey(0, ie.Cipher.ccmp128, &TK, &.{}, true);
    try s.leave(AP, 3, false, false, &out);
    const d = try cipher.decrypt(.ccmp128, &TK, out.tx.?, &enc);
    const h = try frame.parseHeader(d.frame);
    try expectEqual(frame.Mgmt.deauth, h.fc.subtype());
    try expectEqual(@as(u16, 3), try frame.parseReason(d.frame[h.len..]));
    try expectEqualSlices(std.meta.Tag(station.Event), &.{ .leave, .disconnect }, kinds());
    try expect(!out.eventList()[1].disconnect.by_ap);
    out.reset();
    try expectError(error.NotConnected, s.leave(AP, 3, false, false, &out));
    // A local leave sends nothing.
    try joined(&s, false);
    try s.leave(AP, 3, true, false, &out);
    try expect(out.tx == null);
}

test "a refused association is told and forgotten; requests out of order refused" {
    var s: station.Station = .{ .own = OWN };
    try expectError(error.NoLink, s.associate(AP, .{}, &.{}, 0, &out));
    try expectError(error.NoLink, s.addKey(0, ie.Cipher.ccmp128, &TK, &.{}, true));
    try s.authenticate(AP, 2412, "myos", station.AUTHTYPE_OPEN, &.{}, &.{}, 0, &out);
    s.receive(try frame.buildAuthReply(&buf, OWN, AP, 1, frame.AuthAlg.open, 2, 0, &.{}), -30, 1, &out);
    out.reset();
    try s.associate(AP, .{}, &.{}, 2, &out);
    out.reset();
    s.receive(try frame.buildAssocResp(&buf, OWN, AP, 2, 0x0411, 31, 0, &.{}), -30, 3, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{ .assoc, .connect }, kinds());
    try expectEqual(@as(u16, 31), out.eventList()[1].connect.status);
    try expectEqual(station.State.idle, s.state);
}

test "scan results: beacons and probe responses heard; a probe request built" {
    const ies = [_]u8{ 0, 4 } ++ "myos".*;
    const b = try frame.buildBeacon(&buf, frame.Mgmt.beacon, frame.broadcast, AP, 1, 1234, 100, 0x0411, &ies);
    const h = station.scanResult(b).?;
    try expectEqualSlices(u8, &AP, &h.bssid);
    try expect(!h.probe_response and h.beacon.timestamp == 1234 and h.beacon.capability == 0x0411);
    try expectEqualSlices(u8, &ies, h.beacon.ies);
    try expect(station.scanResult(try frame.buildBeacon(&buf, frame.Mgmt.probe_resp, OWN, AP, 1, 1, 100, 1, &ies)).?.probe_response);
    try expect(station.scanResult(try frame.buildAuthReply(&buf, OWN, AP, 1, 0, 2, 0, &.{})) == null);
    // Elements that run past the frame: not a result.
    try expect(station.scanResult(try frame.buildBeacon(&buf, frame.Mgmt.beacon, frame.broadcast, AP, 1, 1, 100, 1, &.{ 0, 9, 1 })) == null);

    const p = station.probeRequest(&buf, OWN, 3, "myos", &.{ 0x82, 0x84 }, &.{ 221, 1, 7 }).?;
    const ph = try frame.parseHeader(p);
    try expectEqual(frame.Mgmt.probe_req, ph.fc.subtype());
    try expectEqualSlices(u8, &frame.broadcast, &ph.addr1);
    try expectEqualSlices(u8, "myos", ie.find(p[ph.len..], ie.Id.ssid).?.data);
    try expectEqualSlices(u8, &.{7}, ie.find(p[ph.len..], 221).?.data);
}

const IGTK: [16]u8 = @splat(0x3c);

test "BIP: a broadcast deauthentication under the integrity group key taken; forged, replayed or unprotected ones not" {
    var s: station.Station = undefined;
    try joined(&s, true);
    try s.addKey(0, ie.Cipher.ccmp128, &TK, &.{}, true);
    // The IGTK, its IPN the last the AP used (5); a wrong length refused.
    try expectError(error.Invalid, s.addKey(4, ie.Cipher.bip_cmac128, IGTK[0..8], &.{}, false));
    try expectError(error.NotSupported, s.addKey(4, ie.Cipher.ccmp128, &IGTK, &.{}, false));
    try s.addKey(4, ie.Cipher.bip_cmac128, &IGTK, &.{ 5, 0, 0, 0, 0, 0 }, false);
    try s.authorize(AP, true);
    const plain = try frame.buildLeave(&buf, frame.Mgmt.deauth, AP, frame.broadcast, AP, 11, 3);
    // Without an MME: told as unprotected, still connected.
    s.receive(plain, -30, 9, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{.unprot_leave}, kinds());
    try expectEqual(station.State.associated, s.state);
    out.reset();
    // Under another key (forged): dropped, nothing told.
    var other = IGTK;
    other[0] ^= 1;
    s.receive(try wifi.bip.protect(.cmac128, &other, 4, 6, plain, &enc), -30, 9, &out);
    try expectEqual(@as(usize, 0), out.n_events);
    // The IPN the AP had already used: a replay.
    s.receive(try wifi.bip.protect(.cmac128, &IGTK, 4, 5, plain, &enc), -30, 9, &out);
    try expectEqual(@as(usize, 0), out.n_events);
    // Naming the other key id: dropped.
    s.receive(try wifi.bip.protect(.cmac128, &IGTK, 5, 6, plain, &enc), -30, 9, &out);
    try expectEqual(@as(usize, 0), out.n_events);
    try expectEqual(station.State.associated, s.state);
    try expectEqual(@as(u32, 4), s.counters.rx_dropped);
    // The AP's own: taken, the connection over.
    s.receive(try wifi.bip.protect(.cmac128, &IGTK, 4, 6, plain, &enc), -30, 9, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{ .leave, .disconnect }, kinds());
    try expect(out.eventList()[1].disconnect.by_ap and out.eventList()[1].disconnect.reason == 3);
    try expectEqual(station.State.idle, s.state);
    try expectEqual(@as(u32, 1), s.counters.rx_protected_mgmt);
    out.reset();
    // Without protected management frames a broadcast one is believed.
    try joined(&s, false);
    s.receive(try frame.buildLeave(&buf, frame.Mgmt.deauth, AP, frame.broadcast, AP, 11, 3), -30, 9, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{ .leave, .disconnect }, kinds());
    out.reset();
    // GMAC-256 where the AP chose it.
    try joined(&s, true);
    try s.addKey(0, ie.Cipher.ccmp128, &TK, &.{}, true);
    const k32 = IGTK ++ IGTK;
    try s.addKey(5, ie.Cipher.bip_gmac256, &k32, &.{}, false);
    s.receive(try wifi.bip.protect(.gmac256, &k32, 5, 1, try frame.buildLeave(&buf, frame.Mgmt.deauth, AP, frame.broadcast, AP, 12, 3), &enc), -30, 9, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{ .leave, .disconnect }, kinds());
    out.reset();
}

test "SA Query: the AP's request answered under the pairwise key; robust action frames protected both ways" {
    var s: station.Station = undefined;
    try joined(&s, true);
    try s.addKey(0, ie.Cipher.ccmp128, &TK, &.{}, true);
    // The AP's request, protected: answered, protected, nothing told.
    const req = try frame.buildSaQuery(&buf, frame.SaQuery.request, AP, OWN, AP, 12, .{ 0xab, 0xcd });
    s.receive(try cipher.encrypt(.ccmp128, &TK, 4, 0, req, &enc), -30, 10, &out);
    try expectEqual(@as(usize, 0), out.n_events);
    {
        const d = try cipher.decrypt(.ccmp128, &TK, out.tx.?, &enc);
        const h = try frame.parseHeader(d.frame);
        try expectEqualSlices(u8, &AP, &h.addr1);
        const q = frame.parseSaQuery(d.frame[h.len..]).?;
        try expectEqual(frame.SaQuery.response, q.action);
        try expectEqualSlices(u8, &.{ 0xab, 0xcd }, &q.id);
    }
    try expectEqual(@as(u32, 1), s.counters.sa_query_answered);
    out.reset();
    // The same request in the clear: dropped, not answered.
    s.receive(req, -30, 10, &out);
    try expect(out.tx == null and out.n_events == 0);
    // A response the supplicant waits for, protected: told, decrypted.
    const resp = try frame.buildSaQuery(&buf, frame.SaQuery.response, AP, OWN, AP, 13, .{ 1, 2 });
    s.receive(try cipher.encrypt(.ccmp128, &TK, 5, 0, resp, &enc), -30, 11, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{.rx_mgmt}, kinds());
    try expectEqualSlices(u8, resp, out.eventList()[0].rx_mgmt);
    out.reset();
    // A public action frame in the clear is not robust: told.
    var public = [_]u8{ 0xd0, 0 } ++ @as([22]u8, @splat(0)) ++ [_]u8{ frame.Category.public, 9 };
    @memcpy(public[4..10], &OWN);
    @memcpy(public[10..16], &AP);
    @memcpy(public[16..22], &AP);
    s.receive(&public, -30, 11, &out);
    try expectEqualSlices(std.meta.Tag(station.Event), &.{.rx_mgmt}, kinds());
    out.reset();
    // The supplicant's request (`FRAME`): protected; a public action
    // frame sent as it is.
    try s.sendMgmt(try frame.buildSaQuery(&buf, frame.SaQuery.request, OWN, AP, AP, 1, .{ 3, 4 }), &out);
    {
        const h = try frame.parseHeader(out.tx.?);
        try expect(h.fc.has(frame.FC_PROTECTED));
        const d = try cipher.decrypt(.ccmp128, &TK, out.tx.?, &enc);
        try expectEqual(frame.SaQuery.request, frame.parseSaQuery(d.frame[h.len..]).?.action);
    }
    out.reset();
    @memcpy(public[4..10], &AP);
    @memcpy(public[10..16], &OWN);
    try s.sendMgmt(&public, &out);
    try expectEqualSlices(u8, &public, out.tx.?);
    out.reset();
    try expectError(error.Invalid, s.sendMgmt(&.{ 0x08, 0 }, &out));
}
