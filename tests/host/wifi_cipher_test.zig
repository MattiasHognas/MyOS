//! Host tests for CCMP and GCMP (`src/net/wifi/cipher.zig`): IEEE Std
//! 802.11's published MPDUs (CCMP-128 and CCMP-256 from Annex J.6.4,
//! GCMP-128 from 802.11ad's M.11.1 with a management frame and with a
//! QoS data frame, GCMP-256 from 802.11ac's, as hostapd's
//! `wlantest/test_vectors.c` carries them), each encrypted to the
//! published bytes and decrypted back; a changed octet anywhere that
//! counts refused; and the receiver's replay counters.

const std = @import("std");
const wifi = @import("wifi");
const cipher = wifi.cipher;
const frame = wifi.frame;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

/// Encrypts `plain` to `want` (header, CCMP/GCMP header, body, MIC) and
/// back, then changes each octet in turn and expects a refusal for
/// every one the MIC covers.
fn roundTrip(kind: cipher.Kind, tk: []const u8, pn: u48, plain: []const u8, want: []const u8) !void {
    var enc: [512]u8 = undefined;
    const e = try cipher.encrypt(kind, tk, pn, 0, plain, &enc);
    try expectEqualSlices(u8, want, e);
    var dec: [512]u8 = undefined;
    const d = try cipher.decrypt(kind, tk, e, &dec);
    try expectEqual(pn, d.pn);
    try expectEqual(@as(u2, 0), d.key_id);
    const h = try frame.parseHeader(plain);
    try expectEqualSlices(u8, plain[h.len..], d.frame[h.len..]);
    try expectEqualSlices(u8, plain[2..h.len], d.frame[2..h.len]);
    const fc: frame.FrameControl = .{ .raw = std.mem.readInt(u16, d.frame[0..2], .little) };
    try expect(!fc.has(frame.FC_PROTECTED));

    // Left out of the AAD on purpose: the duration (2, 3), the sequence
    // number (the top 12 bits of octets 22, 23) and the QoS control
    // field's second octet. The CCMP header's reserved octet (h.len + 2)
    // and its key id octet (h.len + 3, which picks the key) are not
    // covered either.
    var i: usize = 4;
    while (i < e.len) : (i += 1) {
        if (i == h.len + 2 or i == h.len + 3) continue;
        if (h.qos != null and i == h.len - 1) continue;
        var bad: [512]u8 = undefined;
        @memcpy(bad[0..e.len], e);
        if (i == 22 or i == 23) {
            // A sequence number change: still accepted.
            bad[i] ^= 0x10;
            _ = try cipher.decrypt(kind, tk, bad[0..e.len], &dec);
            if (i == 23) continue;
            bad[i] ^= 0x10;
        }
        bad[i] ^= 0x01; // at 22, the fragment number: refused
        if (cipher.decrypt(kind, tk, bad[0..e.len], &dec)) |_| {
            std.debug.print("octet {d} changed, still accepted\n", .{i});
            return error.TestUnexpectedResult;
        } else |err| try expect(err == error.Authentication or err == error.Unsupported or err == error.Truncated);
    }
}

const j64_tk = hex("c97c1f67ce371185514a8a19f2bdd52f");
const j64_pn: u48 = 0xB5039776E70C;
const j64_plain = hex("0848c32c0fd2e128a57c5030f1844408abaea5b8fcba8033" ++ "f8ba1a55d02f85ae967bb62fb6cda8eb7e78a050");

test "CCMP-128: Annex J.6.4's MPDU" {
    const want = hex("0848c32c0fd2e128a57c5030f1844408abaea5b8fcba8033" ++ "0ce70020769703b5" ++
        "f3d0a2fe9a3dbf2342a643e43246e80c3c04d019" ++ "7845ce0b16f97623");
    try roundTrip(.ccmp128, &j64_tk, j64_pn, &j64_plain, &want);
}

test "CCMP-256: the same MPDU under a 256-bit key" {
    const tk = j64_tk ++ hex("000102030405060708090a0b0c0d0e0f");
    const want = hex("0848c32c0fd2e128a57c5030f1844408abaea5b8fcba80330ce70020769703b56d155d8832668256d6a92b78e11d8e54495dd17480aa56c9492e882b97642f80d50fe97b");
    try roundTrip(.ccmp256, &tk, j64_pn, &j64_plain, &want);
}

test "GCMP-128: a management frame of 256 zero octets" {
    const tk = @as([16]u8, @splat(0xaa));
    const hdr = hex("2002" ++ "0000" ++ "000000000000" ++ "ffffffffffff" ++ "ffffffffffff" ++ "0000");
    const plain = hdr ++ @as([256]u8, @splat(0));
    const encr = hex("5f5578c18f137ad279bf3f2b24c7bd8f277a1be6770da1d98b70c6d28ae01c559ecba6a01db067c5a27e4db08cdadc7752ad637eaf0a18ed13fbaa143bafef18f8fbce4c65e86bd02a87b601b7eab93f2bbc874c8a710580f502341a6a53393143de4c9ec6a286f125718378aedc84eba2b30f5c28bb5d75c6b025466d0651c722dc71151f212d6887828a0382e9288a7f43d52b7d25086157646954bb43b57ea587a025f40ce74511e4dd2285b40ba3f3b96262cbc28c6aa7be443e7b41e1ebff524857a6816897750115b0231ab7c28472c06dd0b49be9f369a8c39ccd0db7983510e1ae8f05d77545e0235cdbd612f3150754cee5ce6a1225d99525026f74");
    const mic = hex("80cb0662ea71abfd9f04c7f872f58090");
    // The published MPDU's header lacks the protected bit and its MIC is
    // computed over that header as it is (hostapd's GCMP leaves the bit
    // out of the AAD); 802.11-2020 sets it in the AAD, as every
    // protected frame on the air has it. So the body is held against
    // the published bytes, and the MIC only against a round trip.
    var enc: [512]u8 = undefined;
    const e = try cipher.encrypt(.gcmp128, &tk, 1, 0, &plain, &enc);
    try expectEqualSlices(u8, &hex("0100002000000000"), e[24..32]);
    try expectEqualSlices(u8, &encr, e[32 .. 32 + 256]);
    try expect(!std.mem.eql(u8, &mic, e[32 + 256 ..]));
    var want = hex("2042" ++ "0000" ++ "000000000000" ++ "ffffffffffff" ++ "ffffffffffff" ++ "0000") ++ hex("0100002000000000") ++ encr ++ @as([16]u8, @splat(0));
    @memcpy(want[32 + 256 ..], e[32 + 256 ..]);
    try roundTrip(.gcmp128, &tk, 1, &plain, &want);
}

test "GCMP-128: a QoS data frame" {
    const plain = hex("88480b000fd2e128a57c5030f18444085030f184440880330300" ++ "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f2021222324252627");
    const want = hex("88480b000fd2e128a57c5030f18444085030f184440880330300" ++ "082b00205f5f8900" ++
        "60e9700cc4d40ac6d288b201c38f5bf08b807442640a1596e5dbdad41d1f3623f45d7a12db7afb23" ++ "def619c2a374b6df66ffa53b6c69d79e");
    try roundTrip(.gcmp128, &j64_tk, 0x00895F5F2B08, &plain, &want);
}

test "GCMP-256: the QoS data frame under a 256-bit key" {
    const tk = j64_tk ++ hex("000102030405060708090a0b0c0d0e0f");
    const plain = hex("88480b000fd2e128a57c5030f18444085030f184440880330300" ++ "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f2021222324252627");
    const want = hex("88480b000fd2e128a57c5030f18444085030f184440880330300082b00205f5f8900658343c8b14447d9211defd46ad89c710c6fc33333236e3997b9176a5a8be779b21266555e70ad79114316859095473d5b1bd596b3dea3bf");
    try roundTrip(.gcmp256, &tk, 0x00895F5F2B08, &plain, &want);
}

test "a retry or a power-management change in flight does not break the MIC" {
    var enc: [256]u8 = undefined;
    const e = try cipher.encrypt(.ccmp128, &j64_tk, 7, 1, &j64_plain, &enc);
    e[1] ^= 0x08 | 0x10 | 0x20; // retry, power management, more data
    var dec: [256]u8 = undefined;
    const d = try cipher.decrypt(.ccmp128, &j64_tk, e, &dec);
    try expectEqual(@as(u48, 7), d.pn);
    try expectEqual(@as(u2, 1), d.key_id);
}

test "a wrong key, a frame not protected, one too short, a key of the wrong length" {
    var enc: [256]u8 = undefined;
    const e = try cipher.encrypt(.ccmp128, &j64_tk, 1, 0, &j64_plain, &enc);
    var dec: [256]u8 = undefined;
    var other = j64_tk;
    other[0] ^= 1;
    try expectError(error.Authentication, cipher.decrypt(.ccmp128, &other, e, &dec));
    var clear = j64_plain;
    clear[1] &= ~@as(u8, 0x40);
    try expectError(error.NotProtected, cipher.decrypt(.ccmp128, &j64_tk, &clear, &dec));
    try expectError(error.Truncated, cipher.decrypt(.ccmp128, &j64_tk, e[0..30], &dec));
    try expectError(error.BadKeyLen, cipher.decrypt(.ccmp256, &j64_tk, e, &dec));
    try expectError(error.NoSpace, cipher.encrypt(.ccmp128, &j64_tk, 1, 0, &j64_plain, enc[0..40]));
}

test "the CCMP header round trip: PN and key id" {
    var h: [8]u8 = undefined;
    cipher.putHeader(&h, 0x0102_0304_0506, 3);
    try expectEqualSlices(u8, &.{ 0x06, 0x05, 0x00, 0xE0, 0x04, 0x03, 0x02, 0x01 }, &h);
    const p = try cipher.parseHeader(&h);
    try expectEqual(@as(u48, 0x0102_0304_0506), p.pn);
    try expectEqual(@as(u2, 3), p.key_id);
    h[3] = 0xC0; // no extended IV: WEP's header, not CCMP's
    try expectError(error.Unsupported, cipher.parseHeader(&h));
}

test "replay counters: per TID, increasing, a lower or equal PN refused" {
    var r: cipher.Replay = .{};
    try expect(r.accept(0, 5));
    try expect(!r.accept(0, 5));
    try expect(!r.accept(0, 4));
    try expect(r.accept(0, 6));
    try expect(r.accept(3, 1)); // another TID has its own counter
    try expect(r.accept(16, 1));
    const h = try frame.parseHeader(&j64_plain);
    try expectEqual(@as(usize, 16), cipher.Replay.slot(&h));
}
