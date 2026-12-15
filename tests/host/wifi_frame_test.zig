//! Host tests for 802.11 frames and elements (`src/net/wifi/frame.zig`,
//! `src/net/wifi/ie.zig`): headers of every addressing form, a beacon
//! written out octet by octet summed up as a scan result, the frames a
//! station sends built and read back, data frames to and from Ethernet,
//! and the RSN element against hostapd's accept and refuse cases
//! (`rsn_ie_parse_tests`).

const std = @import("std");
const wifi = @import("wifi");
const frame = wifi.frame;
const ie = wifi.ie;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

const ap = hex("020000000001");
const sta = hex("020000000002");
const gw = hex("020000000003");

/// A beacon: "home", channel 6, rates up to 54 Mbit/s, RSN with CCMP
/// and PSK and SAE, management frame protection capable, and an RSN
/// extension element saying hash-to-element.
const beacon = hex("8000" ++ "0000" ++ "ffffffffffff" ++ "020000000001" ++ "020000000001" ++ "1000") ++
    hex("0011223344556677" ++ "6400" ++ "1104") ++
    hex("0004") ++ "home".* ++
    hex("0108" ++ "82848b960c121824") ++
    hex("030106") ++
    hex("3204" ++ "30486c60") ++
    hex("3018" ++ "0100" ++ "000fac04" ++ "0100" ++ "000fac04" ++ "0200" ++ "000fac02" ++ "000fac08" ++ "8000") ++
    hex("f40120");

test "a beacon summed up: SSID, channel, rates, RSN, hash-to-element" {
    const b = try ie.parseScanResult(&beacon);
    try expectEqualSlices(u8, &ap, &b.bssid);
    try expectEqualStrings("home", b.ssidSlice());
    try expectEqual(@as(?u8, 6), b.channel);
    try expectEqual(@as(u16, 100), b.interval);
    try expect(b.capability & frame.CAP_PRIVACY != 0);
    try expectEqual(@as(u8, 108), b.max_rate); // 54 Mbit/s
    const r = b.rsn.?;
    try expectEqual(ie.Cipher.ccmp128, r.group);
    try expect(r.hasPairwise(ie.Cipher.ccmp128));
    try expect(r.hasAkm(ie.Akm.psk) and r.hasAkm(ie.Akm.sae));
    try expect(r.capabilities & ie.RSN_CAP_MFPC != 0);
    try expectEqual(ie.Security.wpa2_wpa3, b.security());
    try expect(b.sae_h2e);
    try expectEqual(@as(usize, 26), b.rsn_elem.len);
    try expectEqual(@as(u8, 0x30), b.rsn_elem[0]);
}

test "a beacon with an element running past its end, and one that is not a beacon" {
    var bad = beacon;
    bad[bad.len - 2] = 9; // the last element's length
    try expectError(error.Malformed, ie.parseScanResult(&bad));
    try expect(!ie.valid(bad[36..]));
    try expect(ie.valid(beacon[36..]));
    var probe_req = beacon;
    probe_req[0] = 0x40;
    try expectError(error.Unsupported, ie.parseScanResult(&probe_req));
    try expectError(error.Truncated, ie.parseScanResult(beacon[0..30]));
}

test "an open network and a WEP one, by their capability and RSN" {
    var b: ie.Bss = .{ .bssid = ap, .capability = frame.CAP_ESS, .interval = 100 };
    try expectEqual(ie.Security.open, b.security());
    b.capability |= frame.CAP_PRIVACY;
    try expectEqual(ie.Security.wep, b.security());
}

test "headers: QoS data from the AP, data to it, four addresses, an HT control field" {
    // From DS, QoS data, TID 5: DA is addr1, BSSID addr2, SA addr3.
    const from_ap = hex("8802" ++ "0000" ++ "020000000002" ++ "020000000001" ++ "020000000003" ++ "2000" ++ "0500");
    const h = try frame.parseHeader(&from_ap);
    try expectEqual(@as(usize, 26), h.len);
    try expectEqual(@as(u4, 5), h.tid());
    try expectEqual(@as(u12, 2), h.seqNum());
    try expectEqualSlices(u8, &sta, &h.da());
    try expectEqualSlices(u8, &gw, &h.sa());
    try expectEqualSlices(u8, &ap, &h.bssid().?);

    // To DS, plain data: BSSID addr1, SA addr2, DA addr3.
    const to_ap = hex("0801" ++ "0000" ++ "020000000001" ++ "020000000002" ++ "020000000003" ++ "0000");
    const t = try frame.parseHeader(&to_ap);
    try expectEqual(@as(usize, 24), t.len);
    try expectEqualSlices(u8, &gw, &t.da());
    try expectEqualSlices(u8, &sta, &t.sa());
    try expectEqualSlices(u8, &ap, &t.bssid().?);

    // Both DS bits: four addresses, no BSSID.
    const wds = hex("8803" ++ "0000" ++ "020000000001" ++ "020000000002" ++ "020000000003" ++ "0000" ++ "020000000004" ++ "0000");
    const w = try frame.parseHeader(&wds);
    try expectEqual(@as(usize, 32), w.len);
    try expectEqual(@as(?frame.Addr, null), w.bssid());
    try expectEqualSlices(u8, &hex("020000000004"), &w.sa());

    // The order bit on QoS data: an HT control field.
    const htc = hex("8882" ++ "0000" ++ "020000000002" ++ "020000000001" ++ "020000000003" ++ "0000" ++ "0000" ++ "01020304");
    const x = try frame.parseHeader(&htc);
    try expectEqual(@as(usize, 30), x.len);
    try expectEqual(@as(?u32, 0x04030201), x.htc);
    try expectError(error.Truncated, frame.parseHeader(htc[0..28]));
    try expectError(error.Truncated, frame.parseHeader(from_ap[0..25]));
}

test "control frames and protocol versions other than 0 are not taken" {
    try expectError(error.Unsupported, frame.parseHeader(&(hex("d400") ++ @as([22]u8, @splat(0)))));
    try expectError(error.Unsupported, frame.parseHeader(&(hex("8100") ++ @as([22]u8, @splat(0)))));
}

test "a probe request, authentication, association and deauthentication built and read back" {
    var buf: [256]u8 = undefined;
    var ies_buf: [64]u8 = undefined;
    var w: frame.Writer = .{ .buf = &ies_buf };
    try ie.put(&w, ie.Id.ssid, "");
    try ie.put(&w, ie.Id.supported_rates, &hex("82848b96"));
    const pr = try frame.buildProbeReq(&buf, sta, frame.broadcast, frame.broadcast, 7, w.written());
    var h = try frame.parseHeader(pr);
    try expectEqual(frame.Mgmt.probe_req, h.fc.subtype());
    try expectEqual(@as(u12, 7), h.seqNum());
    try expectEqual(@as(usize, 0), ie.find(pr[h.len..], ie.Id.ssid).?.data.len);

    const au = try frame.buildAuth(&buf, sta, ap, 8, frame.AuthAlg.open, 1, 0, &.{});
    h = try frame.parseHeader(au);
    const a = try frame.parseAuth(au[h.len..]);
    try expectEqual(frame.AuthAlg.open, a.algorithm);
    try expectEqual(@as(u16, 1), a.transaction);
    try expectEqualSlices(u8, &ap, &h.addr1);
    try expectEqualSlices(u8, &sta, &h.addr2);

    var rsn: ie.Rsn = .{};
    rsn.pairwise[0] = ie.Cipher.ccmp128;
    rsn.pairwise_count = 1;
    rsn.akm[0] = ie.Akm.sae;
    rsn.akm_count = 1;
    rsn.capabilities = ie.RSN_CAP_MFPC;
    rsn.group_mgmt = ie.Cipher.bip_cmac128;
    w = .{ .buf = &ies_buf };
    try ie.put(&w, ie.Id.ssid, "home");
    try ie.putRsn(&w, &rsn);
    const ar = try frame.buildAssocReq(&buf, sta, ap, 9, frame.CAP_ESS | frame.CAP_PRIVACY, 10, w.written());
    h = try frame.parseHeader(ar);
    const req = try frame.parseAssocReq(ar[h.len..], false);
    try expectEqual(@as(u16, 10), req.listen_interval);
    const back = try ie.parseRsn(ie.find(req.ies, ie.Id.rsn).?.data);
    try expect(back.hasAkm(ie.Akm.sae) and !back.hasAkm(ie.Akm.psk));
    try expectEqual(@as(?ie.Suite, ie.Cipher.bip_cmac128), back.group_mgmt);
    try expectEqual(@as(usize, 0), back.pmkid_count);

    const de = try frame.buildLeave(&buf, frame.Mgmt.deauth, sta, ap, ap, 10, frame.Reason.deauth_leaving);
    h = try frame.parseHeader(de);
    try expectEqual(frame.Mgmt.deauth, h.fc.subtype());
    try expectEqual(frame.Reason.deauth_leaving, try frame.parseReason(de[h.len..]));

    try expectError(error.NoSpace, frame.buildAssocReq(buf[0..30], sta, ap, 9, 0, 10, w.written()));
}

test "an association response: status and AID" {
    const body = hex("1104" ++ "0000" ++ "01c0" ++ "010482848b96");
    const r = try frame.parseAssocResp(&body);
    try expectEqual(frame.Status.success, r.status);
    try expectEqual(@as(u14, 1), r.aid);
    try expect(ie.find(r.ies, ie.Id.supported_rates) != null);
    try expectError(error.Truncated, frame.parseAssocResp(body[0..5]));
    const re = try frame.parseAssocReq(&(hex("1104" ++ "0a00") ++ ap ++ hex("0000")), true);
    try expectEqualSlices(u8, &ap, &re.current_ap.?);
}

test "EAPOL in a QoS data frame to the AP, and a data frame as Ethernet" {
    var buf: [128]u8 = undefined;
    const eapol = [_]u8{ 2, 3, 0, 0 };
    const f = try frame.buildDataToAp(&buf, ap, sta, ap, 11, 7, frame.ETH_P_PAE, &eapol);
    const h = try frame.parseHeader(f);
    try expectEqual(@as(u4, 7), h.tid());
    try expect(h.fc.has(frame.FC_TO_DS));
    const llc = frame.parseLlcSnap(f[h.len..]).?;
    try expectEqual(frame.ETH_P_PAE, llc.ethertype);
    try expectEqualSlices(u8, &eapol, llc.payload);

    const e = try frame.dataToEthernet(f);
    try expectEqualSlices(u8, &sta, &e.sa);
    try expectEqualSlices(u8, &ap, &e.da);

    // An A-MSDU is not taken as one frame, nor a protected frame.
    var amsdu: [128]u8 = undefined;
    @memcpy(amsdu[0..f.len], f);
    amsdu[24] |= 0x80;
    try expectError(error.Unsupported, frame.dataToEthernet(amsdu[0..f.len]));
    amsdu[24] &= 0x7f;
    amsdu[1] |= 0x40;
    try expectError(error.Unsupported, frame.dataToEthernet(amsdu[0..f.len]));
    try expectEqual(@as(?frame.Llc, null), frame.parseLlcSnap(&.{ 0xAA, 0xAA, 0x03, 0, 0, 1, 8, 0 }));
}

/// hostapd's RSN element cases: the element and whether it is taken.
const rsn_cases = [_]struct { []const u8, bool }{
    .{ "", false },
    .{ "\x30\x00", false },
    .{ "\x30\x02\x01\x00", true },
    .{ "\x30\x02\x00\x00", false },
    .{ "\x30\x02\x02\x00", false },
    .{ "\x30\x02\x00\x01", false },
    .{ "\x30\x02\x00\x00\x00", false },
    .{ "\x30\x03\x01\x00\x00", false },
    .{ "\x30\x06\x01\x00\x00\x00\x00\x00", false },
    .{ "\x30\x06\x01\x00\x00\x0f\xac\x04", true },
    .{ "\x30\x07\x01\x00\x00\x0f\xac\x04\x00", false },
    .{ "\x30\x08\x01\x00\x00\x0f\xac\x04\x00\x00", false },
    .{ "\x30\x08\x01\x00\x00\x0f\xac\x04\x00\x01", false },
    .{ "\x30\x0c\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04", true },
    .{ "\x30\x0c\x01\x00\x00\x0f\xac\x04\x00\x01\x00\x0f\xac\x04", false },
    .{ "\x30\x0c\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x06", false },
    .{ "\x30\x10\x01\x00\x00\x0f\xac\x04\x02\x00\x00\x0f\xac\x04\x00\x0f\xac\x08", true },
    .{ "\x30\x0d\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x00", false },
    .{ "\x30\x0e\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x00\x00", true },
    .{ "\x30\x0e\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x00\x01", false },
    .{ "\x30\x12\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x01", true },
    .{ "\x30\x16\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x02\x00\x00\x0f\xac\x01\x00\x0f\xac\x02", true },
    .{ "\x30\x13\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x01\x00", true },
    .{ "\x30\x14\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x01\x00\x00", true },
    .{ "\x30\x16\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x01\x00\x00\x00\x00", true },
    .{ "\x30\x16\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x01\x00\x00\x00\x01", false },
    .{ "\x30\x1a\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x01\x00\x00\x00\x00\x00\x00\x00\x00", false },
    .{ "\x30\x1a\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x01\x00\x00\x00\x00\x00\x0f\xac\x06", true },
    .{ "\x30\x1c\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x01\x00\x00\x00\x00\x00\x0f\xac\x06\x01\x02", true },
};

test "the RSN element: hostapd's accept and refuse cases" {
    for (rsn_cases, 0..) |c, i| {
        const taken = if (ie.parseRsnElement(c[0])) |_| true else |_| false;
        if (taken != c[1]) {
            std.debug.print("RSN case {d}: taken {}, want {}\n", .{ i, taken, c[1] });
            return error.TestUnexpectedResult;
        }
    }
}

test "the RSN element's defaults, a PMKID, and a long AKM list" {
    const v = try ie.parseRsnElement("\x30\x02\x01\x00");
    try expectEqual(ie.Cipher.ccmp128, v.group);
    try expect(v.hasPairwise(ie.Cipher.ccmp128) and v.hasAkm(ie.Akm.ieee8021x));
    const pmkid = "\x30\x26\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x08\x00\x00\x01\x00" ++ @as([16]u8, @splat(0x11));
    const p = try ie.parseRsnElement(pmkid);
    try expectEqual(@as(usize, 1), p.pmkid_count);
    try expectEqualSlices(u8, &@as([16]u8, @splat(0x11)), p.pmkids);
    // Six AKMs: the first four kept.
    const many = "\x30\x26\x01\x00\x00\x0f\xac\x04\x01\x00\x00\x0f\xac\x04\x06\x00" ++
        "\x00\x0f\xac\x01\x00\x0f\xac\x02\x00\x0f\xac\x03\x00\x0f\xac\x04\x00\x0f\xac\x05\x00\x0f\xac\x08";
    const m = try ie.parseRsnElement(many);
    try expectEqual(@as(usize, ie.max_suites), m.akm_count);
    try expect(!m.hasAkm(ie.Akm.sae));
}

test "the AP's frames built and read back: beacon, probe response, authentication, association response, data" {
    var buf: [256]u8 = undefined;
    const ies = [_]u8{ 0, 4 } ++ "myos".*;
    // The beacon: to broadcast, its fields as `parseBeacon` reads them;
    // byte for byte the start of the published one above.
    const b = try frame.buildBeacon(&buf, frame.Mgmt.beacon, frame.broadcast, ap, 0, 0x0102030405060708, 100, 0x0411, &ies);
    var h = try frame.parseHeader(b);
    try expectEqual(frame.Mgmt.beacon, h.fc.subtype());
    try expectEqualSlices(u8, &frame.broadcast, &h.addr1);
    try expectEqualSlices(u8, &ap, &h.addr2);
    try expectEqualSlices(u8, &ap, &h.addr3);
    const bb = try frame.parseBeacon(b[h.len..]);
    try expect(bb.timestamp == 0x0102030405060708 and bb.interval == 100 and bb.capability == 0x0411);
    try expectEqualSlices(u8, &ies, bb.ies);
    try expectEqualSlices(u8, beacon[0..4], b[0..4]);
    const p = try frame.buildBeacon(&buf, frame.Mgmt.probe_resp, sta, ap, 5, 1, 100, 0x0011, &ies);
    h = try frame.parseHeader(p);
    try expectEqual(frame.Mgmt.probe_resp, h.fc.subtype());
    try expectEqualSlices(u8, &sta, &h.addr1);
    try expectEqual(@as(u12, 5), h.seqNum());

    const a = try frame.buildAuthReply(&buf, sta, ap, 6, frame.AuthAlg.sae, 1, 0, &.{ 19, 0 });
    h = try frame.parseHeader(a);
    try expectEqualSlices(u8, &sta, &h.addr1);
    try expectEqualSlices(u8, &ap, &h.addr2);
    const au = try frame.parseAuth(a[h.len..]);
    try expect(au.algorithm == frame.AuthAlg.sae and au.transaction == 1 and au.status == 0);
    try expectEqualSlices(u8, &.{ 19, 0 }, au.rest);

    // The association id goes with its two top bits set, read without.
    const r = try frame.buildAssocResp(&buf, sta, ap, 7, 0x0411, 0, 0x3fff, &.{ 1, 1, 0x82 });
    h = try frame.parseHeader(r);
    try expectEqual(@as(u16, 0xffff), std.mem.readInt(u16, r[h.len + 4 ..][0..2], .little));
    const ar = try frame.parseAssocResp(r[h.len..]);
    try expect(ar.status == 0 and ar.aid == 0x3fff);
    try expectEqualSlices(u8, &.{ 1, 1, 0x82 }, ar.ies);

    // Data from the AP (From DS) as the station's Ethernet frame.
    const d = try frame.buildDataFromAp(&buf, sta, ap, gw, 8, frame.ETH_P_PAE, "eapol");
    h = try frame.parseHeader(d);
    try expect(h.fc.has(frame.FC_FROM_DS) and !h.fc.has(frame.FC_TO_DS));
    const e = try frame.dataToEthernet(d);
    try expectEqualSlices(u8, &sta, &e.da);
    try expectEqualSlices(u8, &gw, &e.sa);
    try expectEqual(frame.ETH_P_PAE, e.ethertype);
    try expectEqualStrings("eapol", e.payload);
    try expectError(error.NoSpace, frame.buildDataFromAp(buf[0..30], sta, ap, gw, 8, frame.ETH_P_PAE, "eapol"));
}
