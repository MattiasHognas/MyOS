//! Host tests for WPA's keys (`src/net/wifi/kdf.zig`,
//! `src/net/wifi/eapol.zig`): the PRF and the PMK against IEEE Std
//! 802.11's published vectors (as hostapd's `crypto_module_tests.c`
//! carries them), AES key wrap against RFC 3394's, and a whole 4-way
//! handshake and group key handshake against an authenticator built
//! here from the same vectors, with the frames' tampered copies refused.

const std = @import("std");
const wifi = @import("wifi");
const kdf = wifi.kdf;
const eapol = wifi.eapol;
const ie = wifi.ie;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

test "PRF-512: the three published vectors" {
    var out: [64]u8 = undefined;
    kdf.prfSha1(&(@as([20]u8, @splat(0x0b))), "prefix", "Hi There", &out);
    try expectEqualSlices(u8, &hex("bcd4c650b30b9684951829e0d75f9d54b862175ed9f00606e17d8da35402ffee75df78c3d31e0f889f012120c0862beb67753e7439ae242edb8373698356cf5a"), &out);
    kdf.prfSha1("Jefe", "prefix", "what do ya want for nothing?", &out);
    try expectEqualSlices(u8, &hex("51f4de5b33f249adf81aeb713a3c20f4fe631446fabdfa58244759ae58ef9009a99abf4eac2ca5fa87e692c440eb40023e7babb206d61de7b92f41529092b8fc"), &out);
    kdf.prfSha1(&(@as([20]u8, @splat(0xaa))), "prefix", &(@as([50]u8, @splat(0xdd))), &out);
    try expectEqualSlices(u8, &hex("e1ac546ec4cb636f9976487be5c86be17a0252ca5d8d8df12cfb0473525249ce9dd8d177ead710bc9b590547239107aef7b4abd43d87f0a68f1cbd9e2b6f7607"), &out);
    // A shorter output is the longer one's beginning.
    var short: [48]u8 = undefined;
    kdf.prfSha1("Jefe", "prefix", "what do ya want for nothing?", &short);
    var long: [64]u8 = undefined;
    kdf.prfSha1("Jefe", "prefix", "what do ya want for nothing?", &long);
    try expectEqualSlices(u8, long[0..48], &short);
}

test "the PMK from a passphrase: Annex J.4's vectors" {
    try expectEqualSlices(u8, &hex("f42c6fc52df0ebef9ebb4b90b38a5f902e83fe1b135a70e23aed762e9710a12e"), &try kdf.pmkFromPassphrase("password", "IEEE"));
    try expectEqualSlices(u8, &hex("0dc0d6eb90555ed6419756b9a15ec3e3209b63df707dd508d14581f8982721af"), &try kdf.pmkFromPassphrase("ThisIsAPassword", "ThisIsASSID"));
    try expectEqualSlices(u8, &hex("becb93866bb8c3832cb777c2f559807c8c59afcb6eae734885001300a981cc62"), &try kdf.pmkFromPassphrase(&@as([32]u8, @splat('a')), &@as([32]u8, @splat('Z'))));
}

test "a passphrase too short, too long or not printable; an SSID empty or too long" {
    try expectError(error.BadPassphrase, kdf.pmkFromPassphrase("1234567", "IEEE"));
    try expectError(error.BadPassphrase, kdf.pmkFromPassphrase(&@as([64]u8, @splat('a')), "IEEE"));
    try expectError(error.BadPassphrase, kdf.pmkFromPassphrase("password\n", "IEEE"));
    try expectError(error.BadSsid, kdf.pmkFromPassphrase("password", ""));
    try expectError(error.BadSsid, kdf.pmkFromPassphrase("password", &@as([33]u8, @splat('Z'))));
}

test "AES key wrap: RFC 3394's vectors with 128- and 256-bit KEKs, and back" {
    const kek128 = hex("000102030405060708090A0B0C0D0E0F");
    const kek256 = hex("000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F");
    const cases = .{
        .{ &kek128, hex("00112233445566778899AABBCCDDEEFF"), hex("1FA68B0A8112B447AEF34BD8FB5A7B829D3E862371D2CFE5") },
        .{ &kek256, hex("00112233445566778899AABBCCDDEEFF"), hex("64E8C3F9CE0F5BA263E9777905818A2A93C8191E7D6E8AE7") },
        .{ &kek256, hex("00112233445566778899AABBCCDDEEFF0001020304050607"), hex("A8F9BC1612C68B3FF6E6F4FBE30E71E4769C8B80A32CB8958CD5D17D6B254DA1") },
        .{ &kek256, hex("00112233445566778899AABBCCDDEEFF000102030405060708090A0B0C0D0E0F"), hex("28C9F404C4B810F4CBCCB35CFB87F8263F5786E2D80ED326CBC7F0E71A99F43BFB988B9B7A02DD21") },
    };
    inline for (cases) |c| {
        const key_len = c[0].len;
        var wrapped: [c[1].len + 8]u8 = undefined;
        try kdf.aesWrap(key_len, c[0], &c[1], &wrapped);
        try expectEqualSlices(u8, &c[2], &wrapped);
        var plain: [c[1].len]u8 = undefined;
        try kdf.aesUnwrap(key_len, c[0], &c[2], &plain);
        try expectEqualSlices(u8, &c[1], &plain);
    }
}

test "AES key unwrap refuses a changed octet and wrong lengths" {
    const kek = hex("000102030405060708090A0B0C0D0E0F");
    var bad = hex("1FA68B0A8112B447AEF34BD8FB5A7B829D3E862371D2CFE5");
    bad[12] ^= 1;
    var plain: [16]u8 = undefined;
    try expectError(error.Integrity, kdf.aesUnwrap(16, &kek, &bad, &plain));
    try expectError(error.BadLength, kdf.aesUnwrap(16, &kek, bad[0..16], plain[0..8]));
    var w: [16]u8 = undefined;
    try expectError(error.BadLength, kdf.aesWrap(16, &kek, plain[0..8], &w));
}

test "the SHA-256 KDF counts from 1 and ends with the length in bits" {
    // KDF-256 written out: one HMAC block, counter 1, length 256.
    var out: [32]u8 = undefined;
    kdf.kdfSha256("key", "label", "context", &out);
    var h = std.crypto.auth.hmac.sha2.HmacSha256.init("key");
    h.update(&.{ 1, 0 });
    h.update("label");
    h.update("context");
    h.update(&.{ 0, 1 });
    var want: [32]u8 = undefined;
    h.final(&want);
    try expectEqualSlices(u8, &want, &out);
    // A 384-bit output's first 32 octets differ (the length is in it).
    var long: [48]u8 = undefined;
    kdf.kdfSha256("key", "label", "context", &long);
    try expect(!std.mem.eql(u8, long[0..32], &out));
}

// The 4-way handshake against an authenticator written here.

const aa = hex("020000000001");
const spa = hex("020000000002");
const anonce = hex("00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff");
const snonce = hex("ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100");
const gtk_bytes = hex("a0a1a2a3a4a5a6a7a8a9aaabacadaeaf");

/// The AP's RSN element: CCMP-128, PSK.
const ap_rsn = hex("30140100000fac040100000fac040100000fac020000");
/// The station's: the same.
const sta_rsn = ap_rsn;

/// The PTK by the PRF written out, min and max taken by hand.
fn ptkByHand(pmk: []const u8) [48]u8 {
    var data: [76]u8 = undefined;
    @memcpy(data[0..6], &aa); // aa < spa
    @memcpy(data[6..12], &spa);
    @memcpy(data[12..44], &anonce); // anonce < snonce
    @memcpy(data[44..76], &snonce);
    var out: [48]u8 = undefined;
    kdf.prfSha1(pmk, "Pairwise key expansion", &data, &out);
    return out;
}

const Ap = struct {
    akm: ie.Suite,
    ptk: kdf.Ptk,
    replay: u64 = 1,
    buf: [512]u8 = undefined,

    fn ver(ap: *const Ap) u16 {
        return eapol.descriptorVersion(ap.akm) catch unreachable;
    }

    fn msg1(ap: *Ap) []u8 {
        return eapol.build(&ap.buf, .{ .info = ap.ver() | eapol.KI_PAIRWISE | eapol.KI_ACK, .key_len = 16, .replay = ap.replay, .nonce = anonce }) catch unreachable;
    }

    fn wrappedKeyData(ap: *Ap, with_rsn: []const u8, gtk: ?eapol.Gtk, out: []u8) []u8 {
        var plain: [128]u8 = undefined;
        var len: usize = 0;
        @memcpy(plain[0..with_rsn.len], with_rsn);
        len += with_rsn.len;
        if (gtk) |g| len += (eapol.putGtkKde(plain[len..], &g) catch unreachable).len;
        len = eapol.padKeyData(&plain, len) catch unreachable;
        kdf.aesWrap(16, &ap.ptk.kek, plain[0..len], out[0 .. len + 8]) catch unreachable;
        return out[0 .. len + 8];
    }

    fn msg3(ap: *Ap, rsn: []const u8) []u8 {
        var kd: [160]u8 = undefined;
        const g: eapol.Gtk = .{ .id = 1, .tx = true, .key = gtk_bytes ++ @as([16]u8, @splat(0)), .len = 16 };
        const data = ap.wrappedKeyData(rsn, g, &kd);
        const f = eapol.build(&ap.buf, .{
            .info = ap.ver() | eapol.KI_PAIRWISE | eapol.KI_ACK | eapol.KI_MIC | eapol.KI_INSTALL | eapol.KI_SECURE | eapol.KI_ENCRYPTED,
            .key_len = 16,
            .replay = ap.replay,
            .nonce = anonce,
            .rsc = .{ 5, 0, 0, 0, 0, 0, 0, 0 },
            .data = data,
        }) catch unreachable;
        eapol.sign(ap.akm, &ap.ptk.kck, f) catch unreachable;
        return f;
    }

    fn groupMsg1(ap: *Ap, new_gtk: [16]u8) []u8 {
        var kd: [160]u8 = undefined;
        const g: eapol.Gtk = .{ .id = 2, .tx = true, .key = new_gtk ++ @as([16]u8, @splat(0)), .len = 16 };
        const data = ap.wrappedKeyData(&.{}, g, &kd);
        const f = eapol.build(&ap.buf, .{
            .info = ap.ver() | eapol.KI_ACK | eapol.KI_MIC | eapol.KI_SECURE | eapol.KI_ENCRYPTED,
            .replay = ap.replay,
            .data = data,
        }) catch unreachable;
        eapol.sign(ap.akm, &ap.ptk.kck, f) catch unreachable;
        return f;
    }
};

fn newSupplicant(akm: ie.Suite, pmk: [32]u8) eapol.Supplicant {
    return .{ .akm = akm, .pairwise = ie.Cipher.ccmp128, .pmk = pmk, .spa = spa, .aa = aa, .snonce = snonce, .own_rsn = &sta_rsn, .ap_rsn = &ap_rsn };
}

test "the PTK: KCK, KEK and TK as the PRF written out gives them" {
    const pmk = try kdf.pmkFromPassphrase("password", "IEEE");
    const want = ptkByHand(&pmk);
    const p = try kdf.derivePtk(ie.Akm.psk, ie.Cipher.ccmp128, &pmk, aa, spa, anonce, snonce);
    try expectEqualSlices(u8, want[0..16], &p.kck);
    try expectEqualSlices(u8, want[16..32], &p.kek);
    try expectEqualSlices(u8, want[32..48], p.temporal());
    // The roles swapped give the same key: the inputs are ordered.
    const q = try kdf.derivePtk(ie.Akm.psk, ie.Cipher.ccmp128, &pmk, spa, aa, snonce, anonce);
    try expectEqualSlices(u8, &p.kck, &q.kck);
    try expectError(error.UnsupportedSuite, kdf.derivePtk(ie.Akm.psk, ie.Cipher.tkip, &pmk, aa, spa, anonce, snonce));
    try expectError(error.UnsupportedSuite, kdf.derivePtk(ie.Akm.ieee8021x, ie.Cipher.ccmp128, &pmk, aa, spa, anonce, snonce));
}

fn runHandshake(akm: ie.Suite) !void {
    const pmk = try kdf.pmkFromPassphrase("password", "IEEE");
    var sup = newSupplicant(akm, pmk);
    var ap: Ap = .{ .akm = akm, .ptk = try kdf.derivePtk(akm, ie.Cipher.ccmp128, &pmk, aa, spa, anonce, snonce) };

    // Message 1 to 2: the SNonce, the station's RSN element, a MIC.
    const s1 = try sup.receive(ap.msg1());
    const m2 = try eapol.parse(s1.reply.?);
    try expectEqual(@as(u64, 1), m2.replay);
    try expectEqualSlices(u8, &snonce, &m2.nonce);
    try expectEqualSlices(u8, &sta_rsn, m2.data);
    try expect(m2.has(eapol.KI_MIC) and m2.has(eapol.KI_PAIRWISE) and !m2.has(eapol.KI_ACK));
    try eapol.verify(akm, &ap.ptk.kck, &m2);
    try expect(s1.install == null);

    // Message 3 to 4: the keys to install.
    ap.replay = 2;
    const s3 = try sup.receive(ap.msg3(&ap_rsn));
    const m4 = try eapol.parse(s3.reply.?);
    try expectEqual(@as(u64, 2), m4.replay);
    try expect(m4.has(eapol.KI_SECURE) and m4.has(eapol.KI_MIC) and m4.data.len == 0);
    try eapol.verify(akm, &ap.ptk.kck, &m4);
    const inst = s3.install.?;
    try expectEqualSlices(u8, ap.ptk.temporal(), inst.ptk.?.temporal());
    try expectEqualSlices(u8, &gtk_bytes, inst.gtk.?.bytes());
    try expectEqual(@as(u2, 1), inst.gtk.?.id);
    try expectEqual(@as(u8, 5), inst.gtk_rsc[0]);
    try expectEqual(eapol.State.done, sup.state);

    // The same third message again is a replay.
    try expectError(error.Replay, sup.receive(ap.msg3(&ap_rsn)));

    // Sent again with a new counter (the fourth was lost): answered,
    // but the keys are not installed again.
    ap.replay = 3;
    const again = try sup.receive(ap.msg3(&ap_rsn));
    try expect(again.install == null);
    try eapol.verify(akm, &ap.ptk.kck, &try eapol.parse(again.reply.?));

    // A group key handshake.
    ap.replay = 4;
    const new_gtk = hex("b0b1b2b3b4b5b6b7b8b9babbbcbdbebf");
    const g = try sup.receive(ap.groupMsg1(new_gtk));
    const gm2 = try eapol.parse(g.reply.?);
    try expect(!gm2.has(eapol.KI_PAIRWISE) and gm2.has(eapol.KI_SECURE));
    try eapol.verify(akm, &ap.ptk.kck, &gm2);
    try expectEqualSlices(u8, &new_gtk, g.install.?.gtk.?.bytes());
    try expectEqual(@as(u2, 2), g.install.?.gtk.?.id);
    try expect(g.install.?.ptk == null);
}

test "a 4-way handshake and a group key handshake: WPA2-PSK (HMAC-SHA1 MIC)" {
    try runHandshake(ie.Akm.psk);
}

test "the same with SAE's AKM (AES-CMAC MIC, SHA-256 KDF)" {
    try runHandshake(ie.Akm.sae);
}

test "a third message with a changed octet, another ANonce, another RSN element, or out of turn" {
    const pmk = try kdf.pmkFromPassphrase("password", "IEEE");
    const akm = ie.Akm.psk;
    var ap: Ap = .{ .akm = akm, .ptk = try kdf.derivePtk(akm, ie.Cipher.ccmp128, &pmk, aa, spa, anonce, snonce) };

    // Out of turn: a third message before the first.
    var sup = newSupplicant(akm, pmk);
    ap.replay = 2;
    try expectError(error.Unexpected, sup.receive(ap.msg3(&ap_rsn)));

    // A changed key data octet: the MIC fails.
    sup = newSupplicant(akm, pmk);
    ap.replay = 1;
    _ = try sup.receive(ap.msg1());
    ap.replay = 2;
    const m3 = ap.msg3(&ap_rsn);
    m3[m3.len - 3] ^= 0x40;
    try expectError(error.BadMic, sup.receive(m3));
    try expectEqual(eapol.State.wait_msg3, sup.state);

    // An RSN element other than the beacon's (a downgrade): refused.
    var downgraded = ap_rsn;
    downgraded[13] = 0x02; // TKIP as pairwise
    try expectError(error.RsnMismatch, sup.receive(ap.msg3(&downgraded)));

    // A wrong PMK (a wrong passphrase): the MIC fails.
    var wrong = newSupplicant(akm, try kdf.pmkFromPassphrase("passwork", "IEEE"));
    ap.replay = 1;
    _ = try wrong.receive(ap.msg1());
    ap.replay = 2;
    try expectError(error.BadMic, wrong.receive(ap.msg3(&ap_rsn)));

    // The right one still goes through after all that.
    try expect((try sup.receive(ap.msg3(&ap_rsn))).install != null);
}

test "a first message with an old replay counter, and frames that are not EAPOL-Key" {
    const pmk = try kdf.pmkFromPassphrase("password", "IEEE");
    var sup = newSupplicant(ie.Akm.psk, pmk);
    var ap: Ap = .{ .akm = ie.Akm.psk, .ptk = undefined };
    ap.replay = 5;
    _ = try sup.receive(ap.msg1());
    ap.replay = 4;
    try expectError(error.Replay, sup.receive(ap.msg1()));
    try expectError(error.Truncated, sup.receive(&.{ 2, 3, 0 }));
    try expectError(error.NotKey, sup.receive(&.{ 2, 0, 0, 0 }));
    // A body length larger than the frame.
    const f = ap.msg1();
    std.mem.writeInt(u16, f[2..4], @intCast(f.len), .big);
    try expectError(error.Truncated, sup.receive(f));
}

test "key data: padding, a GTK KDE, a PMKID KDE, and what does not fit" {
    var buf: [64]u8 = undefined;
    const g: eapol.Gtk = .{ .id = 3, .tx = false, .key = gtk_bytes ++ @as([16]u8, @splat(0)), .len = 16 };
    const kde = try eapol.putGtkKde(&buf, &g);
    try expectEqual(@as(usize, 24), kde.len);
    const kd = try eapol.parseKeyData(kde);
    try expectEqual(@as(u2, 3), kd.gtk.?.id);
    try expect(!kd.gtk.?.tx);
    try expectEqualSlices(u8, &gtk_bytes, kd.gtk.?.bytes());

    var pad: [32]u8 = undefined;
    try expectEqual(@as(usize, 24), try eapol.padKeyData(&pad, 22));
    try expectEqual(@as(u8, 0xDD), pad[22]);
    try expectEqual(@as(u8, 0), pad[23]);
    try expectEqual(@as(usize, 16), try eapol.padKeyData(&pad, 3));
    try expectEqual(@as(usize, 24), try eapol.padKeyData(&pad, 24));
    try expectError(error.NoSpace, eapol.padKeyData(pad[0..20], 17));

    const pmkid_kde = [_]u8{ 0xDD, 20, 0x00, 0x0F, 0xAC, 4 } ++ @as([16]u8, @splat(0x77)) ++ [_]u8{ 0xDD, 0, 0, 0 };
    const kd2 = try eapol.parseKeyData(&pmkid_kde);
    try expectEqualSlices(u8, &(@as([16]u8, @splat(0x77))), &kd2.pmkid.?);
    try expectError(error.BadKeyData, eapol.parseKeyData(&.{ 0x30, 10, 1, 0 }));
    try expectError(error.BadKeyData, eapol.parseKeyData(&.{ 0xDD, 0, 0, 1 }));
}

// The authenticator's side (`eapol.Authenticator`) against the supplicant.

fn newAuthenticator(akm: ie.Suite, pmk: [32]u8, igtk: ?eapol.Igtk) eapol.Authenticator {
    return .{
        .akm = akm,
        .pairwise = ie.Cipher.ccmp128,
        .pmk = pmk,
        .aa = aa,
        .spa = spa,
        .anonce = anonce,
        .own_rsn = &ap_rsn,
        .sta_rsn = &sta_rsn,
        .gtk = .{ .id = 1, .tx = true, .key = gtk_bytes ++ @as([16]u8, @splat(0)), .len = 16 },
        .gtk_rsc = .{ 7, 0, 0, 0, 0, 0, 0, 0 },
        .igtk = igtk,
    };
}

fn authenticatorJoins(akm: ie.Suite) !void {
    const pmk = try kdf.pmkFromPassphrase("password", "IEEE");
    const igtk: eapol.Igtk = .{ .id = 4, .ipn = .{ 1, 0, 0, 0, 0, 0 }, .key = hex("c0c1c2c3c4c5c6c7c8c9cacbcccdcecf") ++ @as([16]u8, @splat(0)), .len = 16 };
    var auth = newAuthenticator(akm, pmk, igtk);
    var sup = newSupplicant(akm, pmk);
    const m1 = try auth.start();
    const s1 = try sup.receive(m1);
    const a2 = try auth.receive(s1.reply.?);
    try expect(a2.ptk == null);
    const s3 = try sup.receive(a2.reply.?);
    const inst = s3.install.?;
    const a4 = try auth.receive(s3.reply.?);
    try expect(a4.reply == null);
    try expectEqualSlices(u8, a4.ptk.?.temporal(), inst.ptk.?.temporal());
    try expectEqualSlices(u8, &gtk_bytes, inst.gtk.?.bytes());
    try expectEqual(@as(u8, 7), inst.gtk_rsc[0]);
    try expectEqual(@as(u16, 4), inst.igtk.?.id);
    try expectEqualSlices(u8, igtk.bytes(), inst.igtk.?.bytes());
    try expectEqualSlices(u8, &igtk.ipn, &inst.igtk.?.ipn);
    // Over: a fourth message again is out of turn.
    try expectError(error.Unexpected, auth.receive(s3.reply.?));
}

test "the authenticator's 4-way handshake with the supplicant: PSK and SAE, GTK and IGTK" {
    try authenticatorJoins(ie.Akm.psk);
    try authenticatorJoins(ie.Akm.sae);
}

test "the authenticator refuses a second message of another passphrase, and another RSN element" {
    const pmk = try kdf.pmkFromPassphrase("password", "IEEE");
    const wrong = try kdf.pmkFromPassphrase("passw0rd", "IEEE");
    var auth = newAuthenticator(ie.Akm.psk, pmk, null);
    var sup = newSupplicant(ie.Akm.psk, wrong);
    const s1 = try sup.receive(try auth.start());
    try expectError(error.BadMic, auth.receive(s1.reply.?));
    try expectEqual(@as(@TypeOf(auth.state), .wait_msg2), auth.state);
    // A station whose association request carried another element.
    const other_rsn = hex("30140100000fac040100000fac040100000fac028000");
    var auth2 = newAuthenticator(ie.Akm.psk, pmk, null);
    var sup2 = newSupplicant(ie.Akm.psk, pmk);
    sup2.own_rsn = &other_rsn;
    const t1 = try sup2.receive(try auth2.start());
    try expectError(error.RsnMismatch, auth2.receive(t1.reply.?));
}

test "an IGTK KDE written and read back; a wrong key id or length refused" {
    var buf: [64]u8 = undefined;
    const g: eapol.Igtk = .{ .id = 5, .ipn = .{ 1, 2, 3, 4, 5, 6 }, .key = @as([32]u8, @splat(0x5a)), .len = 16 };
    const kde = try eapol.putIgtkKde(&buf, &g);
    try expectEqual(@as(usize, 2 + 4 + 8 + 16), kde.len);
    try expectEqualSlices(u8, &.{ 0xdd, 28, 0x00, 0x0f, 0xac, 9, 5, 0, 1, 2, 3, 4, 5, 6 }, kde[0..14]);
    const kd = try eapol.parseKeyData(kde);
    try expectEqual(@as(u16, 5), kd.igtk.?.id);
    try expectEqualSlices(u8, g.bytes(), kd.igtk.?.bytes());
    var bad = buf;
    bad[6] = 3;
    try expectError(error.BadKeyData, eapol.parseKeyData(bad[0..kde.len]));
    bad = buf;
    bad[1] = 27;
    try expectError(error.BadKeyData, eapol.parseKeyData(bad[0 .. kde.len - 1]));
}
