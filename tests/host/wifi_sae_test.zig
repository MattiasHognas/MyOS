//! Host tests for SAE (`src/net/wifi/sae.zig`) against IEEE Std
//! 802.11-2020 Annex J.10's vectors for group 19, as hostapd's
//! `common_module_tests.c` carries them: hunting and pecking to the
//! commit message, the peer's commit to the KCK, PMK and PMKID, and
//! hash-to-element's password token to the PWE. Then a whole exchange
//! between two sides here, with confirms checked both ways, a wrong
//! password, a reflected commit and malformed commits refused.

const std = @import("std");
const wifi = @import("wifi");
const sae = wifi.sae;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectError = std.testing.expectError;

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

const addr1 = hex("4d3f2fffe387");
const addr2 = hex("a5d8aa958e3c");
const password = "mekmitasdigoat";

const local_rand = hex("992465fd3daa3c60aa6565b7f62a2a7f2e12dd12f198faf4fbed89d7ff1ace94");
const local_mask = hex("9507a90f777a044d6a0830b91ea3d5dd70bece44e1acffb86983b5e1bf9fb322");
const local_commit = hex("13002e2c0f0db52440ad146d967114ce005ce1eab0aa2c2e5c2871b774f6c2575c65d5ad9e00829707aa36ba8b859738fc961d08243505f47c035376d7ac4bc8d7b95083bf43827d0fc31ed778dd3671fd21a46d1091d64b6f9a1e1272621325dbe1");
const peer_commit = hex("1300591b96f3397fb945100848e7b550543b6720d88337ee93fc49fd6df7e08b5223e71b9bb048d3873f20556953a96c91536fd8ee6ca9b4a68a148b056a909be03e83ae208f60f8ef5537858074db06687032399862999b511e0a1552a5fea317c2");

test "hunting and pecking: Annex J.10's commit, KCK, PMK and PMKID" {
    const pwe = try sae.pweHuntingPecking(addr1, addr2, password);
    const own = try sae.Commit.init(pwe, local_rand, local_mask);
    var enc: [sae.COMMIT_LEN]u8 = undefined;
    own.encode(&enc);
    try expectEqualSlices(u8, &local_commit, &enc);

    const peer = try sae.parseCommit(&peer_commit);
    const keys = try sae.deriveKeys(&own, &peer);
    try expectEqualSlices(u8, &hex("1e733f6d9bd53256287304338831b09a39406d121017073a5c30db36f36cb81a"), &keys.kck);
    try expectEqualSlices(u8, &hex("4e4dfab1a2dd8ac1a91790f953faaa452ae5c6873ab75b63605ba663f8a7fe59"), &keys.pmk);
    try expectEqualSlices(u8, &hex("8747a600eea3f9f22475df58ca1e5498"), &keys.pmkid);
}

test "the password element does not depend on the addresses' order" {
    const a = try sae.pweHuntingPecking(addr1, addr2, password);
    const b = try sae.pweHuntingPecking(addr2, addr1, password);
    try expectEqualSlices(u8, &sae.encodeElement(a), &sae.encodeElement(b));
    const c = try sae.pweHuntingPecking(addr1, addr2, "mekmitasdigoaT");
    try expect(!std.mem.eql(u8, &sae.encodeElement(a), &sae.encodeElement(c)));
}

test "hash-to-element: Annex J.10's password token to the PWE" {
    const pt = sae.passwordToken("byteme", password, "psk4internet");
    const pwe = try sae.pweFromToken(pt, hex("00095b66ec1e"), hex("000b6bd90246"));
    const xy = sae.encodeElement(pwe);
    try expectEqualSlices(u8, &hex("c93049b9e64000f848201649e999f2b5c22dea69b5632c9df4d633b8aa1f6c1e"), xy[0..32]);
    try expectEqualSlices(u8, &hex("73634e94b53d82e7383a8d258199d9dc1a5ee8269d060382ccbf33e614ff59a0"), xy[32..64]);
}

/// Two sides of an exchange, each with its own password.
fn exchange(pwe_a: anytype, pwe_b: anytype) !struct { a: sae.Keys, b: sae.Keys, ok: bool } {
    const rand_a = hex("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20");
    const mask_a = hex("2122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f40");
    const rand_b = hex("4142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f60");
    const mask_b = hex("6162636465666768696a6b6c6d6e6f707172737475767778797a7b7c7d7e7f80");
    const a = try sae.Commit.init(pwe_a, rand_a, mask_a);
    const b = try sae.Commit.init(pwe_b, rand_b, mask_b);
    var ea: [sae.COMMIT_LEN]u8 = undefined;
    var eb: [sae.COMMIT_LEN]u8 = undefined;
    a.encode(&ea);
    b.encode(&eb);
    const peer_of_a = try sae.parseCommit(&eb);
    const peer_of_b = try sae.parseCommit(&ea);
    const ka = try sae.deriveKeys(&a, &peer_of_a);
    const kb = try sae.deriveKeys(&b, &peer_of_b);
    var ca: [34]u8 = undefined;
    var cb: [34]u8 = undefined;
    sae.encodeConfirm(&ka, &a, &peer_of_a, 1, &ca);
    sae.encodeConfirm(&kb, &b, &peer_of_b, 1, &cb);
    const ok_a = if (sae.checkConfirm(&ka, &a, &peer_of_a, &cb)) |_| true else |_| false;
    const ok_b = if (sae.checkConfirm(&kb, &b, &peer_of_b, &ca)) |_| true else |_| false;
    try expectEqual(ok_a, ok_b);
    return .{ .a = ka, .b = kb, .ok = ok_a };
}

test "an exchange: both sides reach the same PMK and accept each other's confirm" {
    const pwe = try sae.pweHuntingPecking(addr1, addr2, password);
    const r = try exchange(pwe, pwe);
    try expect(r.ok);
    try expectEqualSlices(u8, &r.a.pmk, &r.b.pmk);
    try expectEqualSlices(u8, &r.a.pmkid, &r.b.pmkid);
}

test "the same with hash-to-element's PWE" {
    const pt = sae.passwordToken("byteme", password, null);
    const pwe = try sae.pweFromToken(pt, addr1, addr2);
    const r = try exchange(pwe, pwe);
    try expect(r.ok);
    try expectEqualSlices(u8, &r.a.pmk, &r.b.pmk);
}

test "a wrong password: the keys differ and the confirms are refused" {
    const good = try sae.pweHuntingPecking(addr1, addr2, password);
    const bad = try sae.pweHuntingPecking(addr1, addr2, "mekmitasdigoaT");
    const r = try exchange(good, bad);
    try expect(!r.ok);
    try expect(!std.mem.eql(u8, &r.a.pmk, &r.b.pmk));
}

test "a reflected commit, a scalar out of range, a point off the curve, another group" {
    const pwe = try sae.pweHuntingPecking(addr1, addr2, password);
    const own = try sae.Commit.init(pwe, local_rand, local_mask);
    const reflected = try sae.parseCommit(&local_commit);
    try expectError(error.Reflection, sae.deriveKeys(&own, &reflected));

    var c = peer_commit;
    @memset(c[2..34], 0);
    c[33] = 1;
    try expectError(error.BadScalar, sae.parseCommit(&c));
    @memset(c[2..34], 0xff); // above the order
    try expectError(error.BadScalar, sae.parseCommit(&c));
    c = peer_commit;
    c[97] ^= 1; // y no longer on the curve
    try expectError(error.BadElement, sae.parseCommit(&c));
    c = peer_commit;
    c[0] = 20;
    try expectError(error.BadGroup, sae.parseCommit(&c));
    try expectError(error.Truncated, sae.parseCommit(peer_commit[0..97]));
    // A rand of zero gives no secret: refused.
    try expectError(error.BadScalar, sae.Commit.init(pwe, @splat(0), @splat(0)));
}

test "a changed confirm is refused" {
    const pwe = try sae.pweHuntingPecking(addr1, addr2, password);
    const own = try sae.Commit.init(pwe, local_rand, local_mask);
    const peer = try sae.parseCommit(&peer_commit);
    const keys = try sae.deriveKeys(&own, &peer);
    var msg: [34]u8 = undefined;
    // What the peer would send: its values first.
    std.mem.writeInt(u16, msg[0..2], 1, .little);
    msg[2..34].* = sae.confirm(&keys.kck, 1, peer.scalar, peer.element_bytes, own.scalar, sae.encodeElement(own.element));
    try sae.checkConfirm(&keys, &own, &peer, &msg);
    msg[0] = 2; // another send-confirm
    try expectError(error.BadConfirm, sae.checkConfirm(&keys, &own, &peer, &msg));
}

test "hash-to-element's extras: rejected groups and the token container, and keys salted with the list" {
    var buf: [64]u8 = undefined;
    var n = try sae.putExtension(&buf, sae.EXT_REJECTED_GROUPS, &.{ 20, 0, 21, 0 });
    n += try sae.putExtension(buf[n..], sae.EXT_ANTI_CLOGGING_TOKEN, "token");
    const x = try sae.parseExtras(buf[0..n]);
    try std.testing.expectEqualSlices(u8, &.{ 20, 0, 21, 0 }, x.rejected);
    try std.testing.expectEqualSlices(u8, "token", x.token.?);
    try std.testing.expect(sae.rejects(x.rejected, 20) and sae.rejects(x.rejected, 21) and !sae.rejects(x.rejected, 19));
    try expectError(error.Truncated, sae.parseExtras(buf[0 .. n - 1]));
    try expectError(error.Truncated, sae.parseExtras(&.{ 255, 2, 92, 20 }));
    // Not an extension element: passed over.
    try std.testing.expectEqual(@as(?[]const u8, null), (try sae.parseExtras(&.{ 221, 1, 0 })).token);
    // Both sides salt with the list: the same keys, other than unsalted.
    const pwe = try sae.pweFromToken(sae.passwordToken("byteme", "mekmitasdigoat", null), .{ 2, 0, 0, 0, 0, 1 }, .{ 2, 0, 0, 0, 0, 2 });
    const a = try sae.Commit.init(pwe, @as([32]u8, @splat(3)), @as([32]u8, @splat(4)));
    const b = try sae.Commit.init(pwe, @as([32]u8, @splat(5)), @as([32]u8, @splat(6)));
    var ab: [sae.COMMIT_LEN]u8 = undefined;
    var bb: [sae.COMMIT_LEN]u8 = undefined;
    a.encode(&ab);
    b.encode(&bb);
    const ka = try sae.deriveKeysSalted(&a, &(try sae.parseCommit(&bb)), x.rejected);
    const kb = try sae.deriveKeysSalted(&b, &(try sae.parseCommit(&ab)), x.rejected);
    try std.testing.expectEqualSlices(u8, &ka.pmk, &kb.pmk);
    const plain = try sae.deriveKeys(&a, &(try sae.parseCommit(&bb)));
    try std.testing.expect(!std.mem.eql(u8, &ka.pmk, &plain.pmk));
}
