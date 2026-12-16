//! Host tests for BIP (`src/net/wifi/bip.zig`) and the MACs under it
//! (`aes.cmac`, `aes.gmac`): RFC 4493's CMAC vectors, IEEE P802.11ac's
//! BIP-GMAC-128 and -256 vectors (a broadcast deauthentication, as
//! hostapd's wlantest has them), the same as std.crypto on random
//! inputs given in random parts, and a frame protected, checked, and
//! refused when changed.

const std = @import("std");
const wifi = @import("wifi");
const aes = wifi.aes;
const bip = wifi.bip;
const frame = wifi.frame;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

test "AES-CMAC: RFC 4493's examples, whole and in parts" {
    const key = hex("2b7e151628aed2a6abf7158809cf4f3c");
    const msg = hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710");
    const cases = [_]struct { len: usize, mac: [16]u8 }{
        .{ .len = 0, .mac = hex("bb1d6929e95937287fa37d129b756746") },
        .{ .len = 16, .mac = hex("070a16b46b4d4144f79bdd9dd04a287c") },
        .{ .len = 40, .mac = hex("dfa66747de9ae63030ca32611497c827") },
        .{ .len = 64, .mac = hex("51f0bebf7e3b9d92fc49741779363cfe") },
    };
    for (cases) |c| {
        try expectEqualSlices(u8, &c.mac, &aes.cmac(&key, &.{msg[0..c.len]}));
        // Cut anywhere, the same.
        for (0..c.len + 1) |cut| {
            try expectEqualSlices(u8, &c.mac, &aes.cmac(&key, &.{ msg[0..cut], &.{}, msg[cut..c.len] }));
        }
    }
}

test "AES-CMAC and AES-GMAC: as std.crypto's on random keys and lengths" {
    var prng: std.Random.DefaultPrng = .init(0x424950);
    const r = prng.random();
    var msg: [200]u8 = undefined;
    for (0..200) |round| {
        r.bytes(&msg);
        const len = r.uintLessThan(usize, msg.len + 1);
        const cut = r.uintLessThan(usize, len + 1);
        var k16: [16]u8 = undefined;
        var k32: [32]u8 = undefined;
        r.bytes(&k16);
        r.bytes(&k32);
        var want: [16]u8 = undefined;
        std.crypto.auth.cmac.CmacAes128.create(&want, msg[0..len], &k16);
        try expectEqualSlices(u8, &want, &aes.cmac(&k16, &.{ msg[0..cut], msg[cut..len] }));
        var nonce: [12]u8 = undefined;
        r.bytes(&nonce);
        var tag: [16]u8 = undefined;
        if (round % 2 == 0) {
            std.crypto.aead.aes_gcm.Aes128Gcm.encrypt(&.{}, &tag, &.{}, msg[0..len], nonce, k16);
            try expectEqualSlices(u8, &tag, &aes.gmac(&k16, nonce, &.{ msg[0..cut], msg[cut..len] }));
        } else {
            std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(&.{}, &tag, &.{}, msg[0..len], nonce, k32);
            try expectEqualSlices(u8, &tag, &aes.gmac(&k32, nonce, &.{ msg[0..cut], msg[cut..len] }));
        }
    }
}

/// IEEE P802.11ac/D7.0 M.9.1's broadcast deauthentication: from
/// 02:00:00:00:00:00, reason 2, with key id 4 and IPN 4.
const deauth = hex("c0000000" ++ "ffffffffffff" ++ "020000000000" ++ "020000000000" ++ "0900" ++ "0200");
const igtk = hex("4ea9543e09cf2b1eca66ffc58bdecbcf");

test "BIP-GMAC-128 and -256: IEEE P802.11ac's vectors" {
    var out: [64]u8 = undefined;
    const p128 = try bip.protect(.gmac128, &igtk, 4, 4, &deauth, &out);
    try expectEqualSlices(u8, &(deauth ++ hex("4c1804000400000000003ed862fb0f3338dd3386c897e2ed053d")), p128);
    const m = try bip.verify(.gmac128, &igtk, p128);
    try expectEqual(@as(u16, 4), m.key_id);
    try expectEqual(@as(u48, 4), m.ipn);
    try expectEqual(deauth.len, m.plain_len);

    const igtk256 = igtk ++ hex("000102030405060708090a0b0c0d0e0f");
    var out2: [64]u8 = undefined;
    const p256 = try bip.protect(.gmac256, &igtk256, 4, 4, &deauth, &out2);
    try expectEqualSlices(u8, &(deauth ++ hex("4c18040004000000000023be59dcc7022ee383627ebb1017ddfc")), p256);
    _ = try bip.verify(.gmac256, &igtk256, p256);
}

test "BIP-CMAC-128: the MIC is AES-128-CMAC of the masked AAD and the body, cut to 8 octets" {
    // With the frame control's Retry, Power Management and More Data
    // bits set: the AAD has them masked.
    var f = deauth;
    f[1] = 0x38;
    var out: [64]u8 = undefined;
    const p = try bip.protect(.cmac128, &igtk, 4, 0x0102030405, &f, &out);
    try expectEqual(f.len + 18, p.len);
    try expectEqualSlices(u8, &hex("4c100400050403020100"), p[f.len..][0..10]);
    // AAD: FC with those bits masked, A1, A2, A3; then the body with the
    // MME's MIC zeroed.
    var whole: [20 + 2 + 18]u8 = undefined;
    whole[0..2].* = .{ 0xc0, 0x00 };
    @memcpy(whole[2..20], f[4..22]);
    @memcpy(whole[20..22], f[24..26]);
    @memcpy(whole[22..32], p[f.len..][0..10]);
    @memset(whole[32..40], 0);
    var want: [16]u8 = undefined;
    std.crypto.auth.cmac.CmacAes128.create(&want, &whole, &igtk);
    try expectEqualSlices(u8, want[0..8], p[p.len - 8 ..]);
    const m = try bip.verify(.cmac128, &igtk, p);
    try expectEqual(@as(u48, 0x0102030405), m.ipn);
    // The same with the bits as they were: the MIC does not change.
    var plain: [64]u8 = undefined;
    @memcpy(plain[0..p.len], p);
    plain[1] = 0;
    _ = try bip.verify(.cmac128, &igtk, plain[0..p.len]);
}

test "BIP: a changed octet, another key, a missing or short MME are refused" {
    var out: [64]u8 = undefined;
    for ([_]bip.Kind{ .cmac128, .cmac256, .gmac128, .gmac256 }) |kind| {
        const key = (igtk ++ igtk)[0..kind.keyLen()];
        const p = try bip.protect(kind, key, 5, 77, &deauth, &out);
        try std.testing.expect(bip.hasMme(p));
        _ = try bip.verify(kind, key, p);
        for (0..p.len) |i| {
            // (The duration is not covered, nor the sequence control.)
            if (i == 2 or i == 3 or i == 22 or i == 23) continue;
            var c: [64]u8 = undefined;
            @memcpy(c[0..p.len], p);
            c[i] ^= if (i == 1) 0x08 else 0x01;
            const r = bip.verify(kind, key, c[0..p.len]);
            if (i == 1) {
                // Retry: masked.
                _ = try r;
                continue;
            }
            try std.testing.expect(std.meta.isError(r));
        }
        var other = igtk ++ igtk;
        other[0] ^= 1;
        try expectError(error.Authentication, bip.verify(kind, other[0..kind.keyLen()], p));
        try expectError(error.NoMme, bip.verify(kind, key, &deauth));
        try expectError(error.BadKeyLen, bip.verify(kind, key[0..8], p));
    }
    try std.testing.expect(!bip.hasMme(&deauth));
    try expectError(error.NoSpace, bip.protect(.cmac128, &igtk, 4, 1, &deauth, out[0..30]));
}

test "SA Query frames and which action frames are robust" {
    var buf: [64]u8 = undefined;
    const a: frame.Addr = .{ 2, 0, 0, 0, 0, 0 };
    const b: frame.Addr = .{ 2, 0, 0, 0, 1, 0 };
    const f = try frame.buildSaQuery(&buf, frame.SaQuery.request, a, b, b, 7, .{ 0x12, 0x34 });
    try expectEqualSlices(u8, &.{ 0xd0, 0x00 }, f[0..2]);
    try expectEqualSlices(u8, &b, f[4..10]);
    try expectEqualSlices(u8, &a, f[10..16]);
    const q = frame.parseSaQuery(f[24..]) orelse return error.TestUnexpectedResult;
    try expectEqual(frame.SaQuery.request, q.action);
    try expectEqualSlices(u8, &.{ 0x12, 0x34 }, &q.id);
    try std.testing.expect(frame.parseSaQuery(&.{ 8, 2, 0, 0 }) == null);
    try std.testing.expect(frame.parseSaQuery(&.{ 4, 1, 0, 0 }) == null);
    try std.testing.expect(frame.isRobustAction(frame.Category.sa_query));
    try std.testing.expect(frame.isRobustAction(3)); // block ack
    try std.testing.expect(!frame.isRobustAction(frame.Category.public));
    try std.testing.expect(!frame.isRobustAction(frame.Category.self_protected));
    try std.testing.expect(!frame.isRobustAction(frame.Category.vendor_specific));
    try std.testing.expect(!frame.isRobustAction(frame.Category.vendor_specific | 0x80));
}
