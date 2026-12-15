//! The key derivations of 802.11's RSN: the PRF built on HMAC-SHA1
//! (clause 12.7.1.2), the KDF built on HMAC-SHA256 (12.7.1.6.2), the
//! PMK from a passphrase (Annex J.4), the pairwise transient key
//! (12.7.1.3), and AES key wrap (RFC 3394), which carries the group key
//! in the 4-way handshake's third message.
//!
//! HMAC, SHA-1, SHA-256, PBKDF2 and the AES block are std.crypto's; the
//! constructions over them are here.

const std = @import("std");
const crypto = std.crypto;
const ie = @import("ie.zig");

const HmacSha1 = crypto.auth.hmac.HmacSha1;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;

/// PRF-n: HMAC-SHA1(K, A || 0 || B || i) for i = 0, 1, ..., the outputs
/// joined and cut to `out.len` octets.
pub fn prfSha1(key: []const u8, label: []const u8, data: []const u8, out: []u8) void {
    var i: u8 = 0;
    var pos: usize = 0;
    while (pos < out.len) : (i += 1) {
        var h = HmacSha1.init(key);
        h.update(label);
        h.update(&.{0});
        h.update(data);
        h.update(&.{i});
        var block: [HmacSha1.mac_length]u8 = undefined;
        h.final(&block);
        const n = @min(block.len, out.len - pos);
        @memcpy(out[pos..][0..n], block[0..n]);
        pos += n;
    }
}

/// KDF-Hash-Length with HMAC-SHA256: HMAC(K, i || label || context ||
/// Length) for i = 1, 2, ..., i and Length (in bits) as 16-bit little
/// endian, the outputs joined and cut to `out.len` octets.
pub fn kdfSha256(key: []const u8, label: []const u8, context: []const u8, out: []u8) void {
    kdfHash(HmacSha256, key, label, context, out);
}

fn kdfHash(comptime Hmac: type, key: []const u8, label: []const u8, context: []const u8, out: []u8) void {
    var len_bits: [2]u8 = undefined;
    std.mem.writeInt(u16, &len_bits, @intCast(out.len * 8), .little);
    var i: u16 = 1;
    var pos: usize = 0;
    while (pos < out.len) : (i += 1) {
        var ctr: [2]u8 = undefined;
        std.mem.writeInt(u16, &ctr, i, .little);
        var h = Hmac.init(key);
        h.update(&ctr);
        h.update(label);
        h.update(context);
        h.update(&len_bits);
        var block: [Hmac.mac_length]u8 = undefined;
        h.final(&block);
        const n = @min(block.len, out.len - pos);
        @memcpy(out[pos..][0..n], block[0..n]);
        pos += n;
    }
}

pub const PassphraseError = error{ BadPassphrase, BadSsid };

/// The PMK for WPA2-Personal: PBKDF2-SHA1 of the passphrase (8 to 63
/// printable ASCII characters) salted with the SSID, 4096 rounds, 256
/// bits.
pub fn pmkFromPassphrase(passphrase: []const u8, ssid: []const u8) PassphraseError![32]u8 {
    if (passphrase.len < 8 or passphrase.len > 63) return error.BadPassphrase;
    for (passphrase) |c| if (c < 32 or c > 126) return error.BadPassphrase;
    if (ssid.len == 0 or ssid.len > 32) return error.BadSsid;
    var pmk: [32]u8 = undefined;
    crypto.pwhash.pbkdf2(&pmk, passphrase, ssid, 4096, HmacSha1) catch unreachable;
    return pmk;
}

/// The pairwise transient key's parts.
pub const Ptk = struct {
    /// Key confirmation key: the EAPOL-Key MIC.
    kck: [16]u8,
    /// Key encryption key: the EAPOL-Key key data.
    kek: [16]u8,
    /// Temporal key: the data frames' cipher.
    tk: [32]u8,
    tk_len: usize,

    pub fn temporal(p: *const Ptk) []const u8 {
        return p.tk[0..p.tk_len];
    }
};

/// The temporal key's length for a pairwise cipher, or null for one
/// this layer does not do.
pub fn tkLen(cipher: ie.Suite) ?usize {
    return switch (cipher) {
        ie.Cipher.ccmp128, ie.Cipher.gcmp128 => 16,
        ie.Cipher.ccmp256, ie.Cipher.gcmp256 => 32,
        else => null,
    };
}

/// Whether an AKM derives its keys with the SHA-256 KDF rather than the
/// SHA-1 PRF.
pub fn akmUsesSha256(akm: ie.Suite) bool {
    return switch (akm) {
        ie.Akm.psk_sha256, ie.Akm.sae => true,
        else => false,
    };
}

pub const PtkError = error{UnsupportedSuite};

/// PTK = PRF(PMK, "Pairwise key expansion", Min(AA, SPA) || Max(AA, SPA)
/// || Min(ANonce, SNonce) || Max(ANonce, SNonce)), the PRF the AKM's.
pub fn derivePtk(akm: ie.Suite, cipher: ie.Suite, pmk: []const u8, aa: [6]u8, spa: [6]u8, anonce: [32]u8, snonce: [32]u8) PtkError!Ptk {
    const tk_len = tkLen(cipher) orelse return error.UnsupportedSuite;
    if (akm != ie.Akm.psk and !akmUsesSha256(akm)) return error.UnsupportedSuite;
    var data: [6 + 6 + 32 + 32]u8 = undefined;
    const a_first = std.mem.order(u8, &aa, &spa) == .lt;
    @memcpy(data[0..6], if (a_first) &aa else &spa);
    @memcpy(data[6..12], if (a_first) &spa else &aa);
    const an_first = std.mem.order(u8, &anonce, &snonce) == .lt;
    @memcpy(data[12..44], if (an_first) &anonce else &snonce);
    @memcpy(data[44..76], if (an_first) &snonce else &anonce);
    var out: [16 + 16 + 32]u8 = undefined;
    const len = 32 + tk_len;
    const label = "Pairwise key expansion";
    if (akmUsesSha256(akm)) kdfSha256(pmk, label, &data, out[0..len]) else prfSha1(pmk, label, &data, out[0..len]);
    var p: Ptk = .{ .kck = out[0..16].*, .kek = out[16..32].*, .tk = undefined, .tk_len = tk_len };
    @memset(&p.tk, 0);
    @memcpy(p.tk[0..tk_len], out[32..len]);
    crypto.secureZero(u8, &out);
    return p;
}

// AES key wrap (RFC 3394).

pub const WrapError = error{ BadLength, Integrity };

const default_iv = @as([8]u8, @splat(0xA6));

fn Aes(comptime key_len: usize) type {
    return switch (key_len) {
        16 => crypto.core.aes.Aes128,
        32 => crypto.core.aes.Aes256,
        else => @compileError("AES-128 and AES-256 only"),
    };
}

/// Wraps `plain` (a multiple of 8 octets, at least 16) under `kek`
/// (16 or 32 octets) into `out`, 8 octets longer.
pub fn aesWrap(comptime key_len: usize, kek: *const [key_len]u8, plain: []const u8, out: []u8) WrapError!void {
    if (plain.len % 8 != 0 or plain.len < 16 or out.len != plain.len + 8) return error.BadLength;
    const ctx = Aes(key_len).initEnc(kek.*);
    const n = plain.len / 8;
    var a = default_iv;
    @memcpy(out[8..], plain);
    var t: u64 = 1;
    for (0..6) |_| {
        for (1..n + 1) |i| {
            var b: [16]u8 = undefined;
            @memcpy(b[0..8], &a);
            @memcpy(b[8..16], out[i * 8 ..][0..8]);
            ctx.encrypt(&b, &b);
            const msb = std.mem.readInt(u64, b[0..8], .big) ^ t;
            std.mem.writeInt(u64, &a, msb, .big);
            @memcpy(out[i * 8 ..][0..8], b[8..16]);
            t += 1;
        }
    }
    @memcpy(out[0..8], &a);
}

/// Unwraps `wrapped` under `kek` into `out`, 8 octets shorter; fails
/// when the integrity check value is not the default one.
pub fn aesUnwrap(comptime key_len: usize, kek: *const [key_len]u8, wrapped: []const u8, out: []u8) WrapError!void {
    if (wrapped.len % 8 != 0 or wrapped.len < 24 or out.len != wrapped.len - 8) return error.BadLength;
    const ctx = Aes(key_len).initDec(kek.*);
    const n = out.len / 8;
    var a: [8]u8 = wrapped[0..8].*;
    @memcpy(out, wrapped[8..]);
    var t: u64 = 6 * n;
    var j: usize = 6;
    while (j > 0) : (j -= 1) {
        var i = n;
        while (i > 0) : (i -= 1) {
            var b: [16]u8 = undefined;
            std.mem.writeInt(u64, b[0..8], std.mem.readInt(u64, &a, .big) ^ t, .big);
            @memcpy(b[8..16], out[(i - 1) * 8 ..][0..8]);
            ctx.decrypt(&b, &b);
            @memcpy(&a, b[0..8]);
            @memcpy(out[(i - 1) * 8 ..][0..8], b[8..16]);
            t -= 1;
        }
    }
    if (!crypto.timing_safe.eql([8]u8, a, default_iv)) {
        crypto.secureZero(u8, out);
        return error.Integrity;
    }
}
