//! Host tests for the constant-time AES, CCM and GCM of
//! `src/net/wifi/aes.zig`: FIPS 197's, RFC 3610's and the GCM
//! specification's vectors, then the same results as std.crypto on
//! random keys, nonces and lengths.

const std = @import("std");
const wifi = @import("wifi");
const aes = wifi.aes;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

test "AES-128 and AES-256: FIPS 197's examples (C.1, C.3)" {
    const pt = hex("00112233445566778899aabbccddeeff");
    const k128 = aes.Key.init(&hex("000102030405060708090a0b0c0d0e0f"));
    try expectEqualSlices(u8, &hex("69c4e0d86a7b0430d8cdb78070b4c55a"), &k128.encrypt(pt));
    const k256 = aes.Key.init(&hex("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"));
    try expectEqualSlices(u8, &hex("8ea2b7ca516745bfeafc49904b496089"), &k256.encrypt(pt));
}

test "the computed S-box is AES's: every octet, as std.crypto's block gives it" {
    // A block whose 16 octets run through all 256 values over 16 blocks,
    // under a key of zeros, against std.crypto.
    const key: [16]u8 = @splat(0);
    const mine = aes.Key.init(&key);
    const theirs = std.crypto.core.aes.Aes128.initEnc(key);
    for (0..16) |n| {
        var in: [16]u8 = undefined;
        for (&in, 0..) |*b, i| b.* = @intCast(n * 16 + i);
        var want: [16]u8 = undefined;
        theirs.encrypt(&want, &in);
        try expectEqualSlices(u8, &want, &mine.encrypt(in));
    }
    try std.testing.expectEqual(@as(u8, 0x63), aes.sub(0));
    try std.testing.expectEqual(@as(u8, 0x16), aes.sub(0xff));
    try std.testing.expectEqual(@as(u8, 0xed), aes.sub(0x53));
}

test "CCM: RFC 3610's first packet (8-octet MIC); a changed octet refused and the output wiped" {
    const key = hex("c0c1c2c3c4c5c6c7c8c9cacbcccdcecf");
    const nonce = hex("00000003020100a0a1a2a3a4a5");
    const ad = hex("0001020304050607");
    const pt = hex("08090a0b0c0d0e0f101112131415161718191a1b1c1d1e");
    var c: [pt.len]u8 = undefined;
    var mic: [8]u8 = undefined;
    aes.ccmEncrypt(&key, &c, &mic, &pt, &ad, nonce);
    try expectEqualSlices(u8, &hex("588c979a61c663d2f066d0c2c0f989806d5f6b61dac384"), &c);
    try expectEqualSlices(u8, &hex("17e8d12cfdf926e0"), &mic);
    var m: [pt.len]u8 = undefined;
    try aes.ccmDecrypt(&key, &m, &c, &mic, &ad, nonce);
    try expectEqualSlices(u8, &pt, &m);
    c[3] ^= 1;
    try expectError(error.AuthenticationFailed, aes.ccmDecrypt(&key, &m, &c, &mic, &ad, nonce));
    try expectEqualSlices(u8, &@as([pt.len]u8, @splat(0)), &m);
}

test "GCM: the specification's test cases 1 and 2" {
    const key: [16]u8 = @splat(0);
    const nonce: [12]u8 = @splat(0);
    var tag: [16]u8 = undefined;
    var none: [0]u8 = .{};
    aes.gcmEncrypt(&key, &none, &tag, &.{}, &.{}, nonce);
    try expectEqualSlices(u8, &hex("58e2fccefa7e3061367f1d57a4e7455a"), &tag);
    const pt: [16]u8 = @splat(0);
    var c: [16]u8 = undefined;
    aes.gcmEncrypt(&key, &c, &tag, &pt, &.{}, nonce);
    try expectEqualSlices(u8, &hex("0388dace60b6a392f328c2b971b2fe78"), &c);
    try expectEqualSlices(u8, &hex("ab6e47d42cec13bdf53a67b21257bddf"), &tag);
    var m: [16]u8 = undefined;
    try aes.gcmDecrypt(&key, &m, &c, tag, &.{}, nonce);
    try expectEqualSlices(u8, &pt, &m);
    tag[0] ^= 0x80;
    try expectError(error.AuthenticationFailed, aes.gcmDecrypt(&key, &m, &c, tag, &.{}, nonce));
}

test "the same as std.crypto on random keys, nonces, data and lengths: AES, CCM-8, CCM-16, GCM" {
    var prng = std.Random.DefaultPrng.init(0x5eed_a35);
    const r = prng.random();
    for (0..200) |_| {
        var k: [32]u8 = undefined;
        r.bytes(&k);
        var block: [16]u8 = undefined;
        r.bytes(&block);
        var want: [16]u8 = undefined;
        std.crypto.core.aes.Aes128.initEnc(k[0..16].*).encrypt(&want, &block);
        try expectEqualSlices(u8, &want, &aes.Key.init(k[0..16]).encrypt(block));
        std.crypto.core.aes.Aes256.initEnc(k).encrypt(&want, &block);
        try expectEqualSlices(u8, &want, &aes.Key.init(&k).encrypt(block));

        var data: [300]u8 = undefined;
        r.bytes(&data);
        var ad: [30]u8 = undefined;
        r.bytes(&ad);
        const n = r.uintLessThan(usize, data.len + 1);
        const an = r.uintLessThan(usize, ad.len + 1);
        var nonce13: [13]u8 = undefined;
        r.bytes(&nonce13);
        var nonce12: [12]u8 = undefined;
        r.bytes(&nonce12);
        var c1: [300]u8 = undefined;
        var c2: [300]u8 = undefined;
        var t1: [16]u8 = undefined;
        var t2: [16]u8 = undefined;

        std.crypto.aead.aes_ccm.Aes128Ccm8.encrypt(c1[0..n], t1[0..8], data[0..n], ad[0..an], nonce13, k[0..16].*);
        aes.ccmEncrypt(k[0..16], c2[0..n], t2[0..8], data[0..n], ad[0..an], nonce13);
        try expectEqualSlices(u8, c1[0..n], c2[0..n]);
        try expectEqualSlices(u8, t1[0..8], t2[0..8]);

        std.crypto.aead.aes_ccm.Aes256Ccm16.encrypt(c1[0..n], &t1, data[0..n], ad[0..an], nonce13, k);
        aes.ccmEncrypt(&k, c2[0..n], &t2, data[0..n], ad[0..an], nonce13);
        try expectEqualSlices(u8, c1[0..n], c2[0..n]);
        try expectEqualSlices(u8, &t1, &t2);

        std.crypto.aead.aes_gcm.Aes128Gcm.encrypt(c1[0..n], &t1, data[0..n], ad[0..an], nonce12, k[0..16].*);
        aes.gcmEncrypt(k[0..16], c2[0..n], &t2, data[0..n], ad[0..an], nonce12);
        try expectEqualSlices(u8, c1[0..n], c2[0..n]);
        try expectEqualSlices(u8, &t1, &t2);

        std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(c1[0..n], &t1, data[0..n], ad[0..an], nonce12, k);
        aes.gcmEncrypt(&k, c2[0..n], &t2, data[0..n], ad[0..an], nonce12);
        try expectEqualSlices(u8, c1[0..n], c2[0..n]);
        try expectEqualSlices(u8, &t1, &t2);

        var m: [300]u8 = undefined;
        try aes.gcmDecrypt(&k, m[0..n], c2[0..n], t2, ad[0..an], nonce12);
        try expectEqualSlices(u8, data[0..n], m[0..n]);
    }
}
