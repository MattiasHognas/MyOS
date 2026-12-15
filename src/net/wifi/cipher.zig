//! The data confidentiality protocols of RSN: CCMP (AES in CCM mode,
//! clause 12.5.3) with 128- and 256-bit keys and GCMP (AES in GCM mode,
//! clause 12.5.5) with 128- and 256-bit keys, over a whole MPDU: the
//! additional authenticated data and the nonce built from the MAC
//! header, the 8-octet CCMP/GCMP header after it, and the packet number
//! a receiver checks for replays.
//!
//! AES-CCM and AES-GCM themselves are `aes.zig`'s: constant-time, and
//! small enough on the stack for the kernel's station layer.

const std = @import("std");
const frame = @import("frame.zig");
const ie = @import("ie.zig");

pub const Kind = enum {
    ccmp128,
    ccmp256,
    gcmp128,
    gcmp256,

    pub fn fromSuite(s: ie.Suite) ?Kind {
        return switch (s) {
            ie.Cipher.ccmp128 => .ccmp128,
            ie.Cipher.ccmp256 => .ccmp256,
            ie.Cipher.gcmp128 => .gcmp128,
            ie.Cipher.gcmp256 => .gcmp256,
            else => null,
        };
    }
    pub fn keyLen(k: Kind) usize {
        return switch (k) {
            .ccmp128, .gcmp128 => 16,
            .ccmp256, .gcmp256 => 32,
        };
    }
    pub fn micLen(k: Kind) usize {
        return if (k == .ccmp128) 8 else 16;
    }
};

const aes = @import("aes.zig");

pub const HDR_LEN = 8;
pub const max_aad = 30;

pub const Error = error{ Truncated, Unsupported, NoSpace, BadKeyLen, NotProtected, Authentication };

/// The additional authenticated data of an MPDU (clause 12.5.3.3.3):
/// the frame control field with the bits a retransmission or a relay
/// may change masked out and the protected bit set, the addresses, the
/// sequence control field without the sequence number, the fourth
/// address and the QoS control field's TID when there.
pub fn aad(h: *const frame.Header, raw: []const u8, out: *[max_aad]u8) []u8 {
    var fc = h.fc.raw;
    if (h.fc.frameType() == .data) fc &= ~@as(u16, 0x0070); // subtype bits 4..6
    fc &= ~(frame.FC_RETRY | frame.FC_PWR_MGT | frame.FC_MORE_DATA);
    fc |= frame.FC_PROTECTED;
    if (h.qos != null) fc &= ~frame.FC_ORDER;
    std.mem.writeInt(u16, out[0..2], fc, .little);
    @memcpy(out[2..20], raw[4..22]);
    std.mem.writeInt(u16, out[20..22], h.seq_ctrl & 0x000f, .little);
    var len: usize = 22;
    if (h.addr4) |a4| {
        @memcpy(out[len..][0..6], &a4);
        len += 6;
    }
    if (h.qos) |q| {
        std.mem.writeInt(u16, out[len..][0..2], q & 0x000f, .little);
        len += 2;
    }
    return out[0..len];
}

/// CCMP's 13-octet nonce: the priority (the TID; bit 4 for management
/// frames), the transmitter's address, the packet number most
/// significant octet first.
pub fn ccmNonce(h: *const frame.Header, pn: u48) [13]u8 {
    var n: [13]u8 = undefined;
    n[0] = h.tid();
    if (h.fc.frameType() == .management) n[0] |= 0x10;
    @memcpy(n[1..7], &h.addr2);
    std.mem.writeInt(u48, n[7..13], pn, .big);
    return n;
}

/// GCMP's 12-octet nonce: the transmitter's address and the packet
/// number.
pub fn gcmNonce(h: *const frame.Header, pn: u48) [12]u8 {
    var n: [12]u8 = undefined;
    @memcpy(n[0..6], &h.addr2);
    std.mem.writeInt(u48, n[6..12], pn, .big);
    return n;
}

/// The CCMP/GCMP header: PN0, PN1, a reserved octet, the key id with
/// the extended IV bit, PN2..PN5.
pub fn putHeader(out: *[HDR_LEN]u8, pn: u48, key_id: u2) void {
    var p: [6]u8 = undefined;
    std.mem.writeInt(u48, &p, pn, .little);
    out.* = .{ p[0], p[1], 0, 0x20 | (@as(u8, key_id) << 6), p[2], p[3], p[4], p[5] };
}

pub const Parsed = struct { pn: u48, key_id: u2 };

pub fn parseHeader(b: *const [HDR_LEN]u8) Error!Parsed {
    if (b[3] & 0x20 == 0) return error.Unsupported; // no extended IV
    const p = [6]u8{ b[0], b[1], b[4], b[5], b[6], b[7] };
    return .{ .pn = std.mem.readInt(u48, &p, .little), .key_id = @truncate(b[3] >> 6) };
}

/// Encrypts the MPDU `plain` (header and body) into `out`: the header
/// with the protected bit set, the CCMP/GCMP header, the encrypted body
/// and the MIC.
pub fn encrypt(kind: Kind, tk: []const u8, pn: u48, key_id: u2, plain: []const u8, out: []u8) Error![]u8 {
    var s: Sealing = undefined;
    const total = try s.prepare(kind, tk, pn, key_id, plain, out);
    switch (kind) {
        .ccmp128, .ccmp256 => aes.ccmEncrypt(tk, s.c, s.mic, s.body, s.ad, s.nonce),
        .gcmp128, .gcmp256 => aes.gcmEncrypt(tk, s.c, s.mic[0..16], s.body, s.ad, s.nonce[0..12].*),
    }
    return out[0..total];
}

/// What `encrypt` hands the cipher, made in a frame of its own that is
/// gone before the cipher runs (the kernel's stack is short).
const Sealing = struct {
    a: [max_aad]u8,
    ad: []const u8,
    body: []const u8,
    c: []u8,
    mic: []u8,
    /// CCM's 13 octets, or GCM's 12 and one unused.
    nonce: [13]u8,

    /// The header and CCMP/GCMP header written into `out`; the length
    /// of the protected frame.
    noinline fn prepare(s: *Sealing, kind: Kind, tk: []const u8, pn: u48, key_id: u2, plain: []const u8, out: []u8) Error!usize {
        if (tk.len != kind.keyLen()) return error.BadKeyLen;
        const h = try frame.parseHeader(plain);
        s.body = plain[h.len..];
        const total = h.len + HDR_LEN + s.body.len + kind.micLen();
        if (out.len < total) return error.NoSpace;
        @memcpy(out[0..h.len], plain[0..h.len]);
        std.mem.writeInt(u16, out[0..2], h.fc.raw | frame.FC_PROTECTED, .little);
        putHeader(out[h.len..][0..HDR_LEN], pn, key_id);
        s.ad = aad(&h, plain, &s.a);
        s.c = out[h.len + HDR_LEN ..][0..s.body.len];
        s.mic = out[h.len + HDR_LEN + s.body.len ..][0..kind.micLen()];
        switch (kind) {
            .ccmp128, .ccmp256 => s.nonce = ccmNonce(&h, pn),
            .gcmp128, .gcmp256 => s.nonce[0..12].* = gcmNonce(&h, pn),
        }
        return total;
    }
};

pub const Decrypted = struct {
    pn: u48,
    key_id: u2,
    /// The header with the protected bit cleared and the plain body,
    /// in the caller's buffer.
    frame: []u8,
};

/// Decrypts a protected MPDU into `out` (8 + MIC octets shorter). The
/// packet number is returned for the replay check, which is the
/// caller's (`Replay`): it must be done after this succeeds.
pub fn decrypt(kind: Kind, tk: []const u8, enc: []const u8, out: []u8) Error!Decrypted {
    if (tk.len != kind.keyLen()) return error.BadKeyLen;
    const h = try frame.parseHeader(enc);
    if (!h.fc.has(frame.FC_PROTECTED)) return error.NotProtected;
    if (enc.len < h.len + HDR_LEN + kind.micLen()) return error.Truncated;
    const ph = try parseHeader(enc[h.len..][0..HDR_LEN]);
    const body_len = enc.len - h.len - HDR_LEN - kind.micLen();
    if (out.len < h.len + body_len) return error.NoSpace;
    const c = enc[h.len + HDR_LEN ..][0..body_len];
    const mic = enc[h.len + HDR_LEN + body_len ..][0..kind.micLen()];
    var a: [max_aad]u8 = undefined;
    const ad = aad(&h, enc, &a);
    const m = out[h.len..][0..body_len];
    const r = switch (kind) {
        .ccmp128, .ccmp256 => aes.ccmDecrypt(tk, m, c, mic, ad, ccmNonce(&h, ph.pn)),
        .gcmp128, .gcmp256 => aes.gcmDecrypt(tk, m, c, mic[0..16].*, ad, gcmNonce(&h, ph.pn)),
    };
    r catch {
        @memset(m, 0);
        return error.Authentication;
    };
    @memcpy(out[0..h.len], enc[0..h.len]);
    std.mem.writeInt(u16, out[0..2], h.fc.raw & ~frame.FC_PROTECTED, .little);
    return .{ .pn = ph.pn, .key_id = ph.key_id, .frame = out[0 .. h.len + body_len] };
}

/// The receiver's replay counters: one per TID for QoS data, one more
/// for frames without a TID (non-QoS data and management frames). A
/// packet number must be larger than the last one taken on its counter.
pub const Replay = struct {
    last: [17]?u48 = @splat(null),

    pub fn slot(h: *const frame.Header) usize {
        return if (h.qos != null) h.tid() else 16;
    }

    /// Takes `pn` on `slot`, or refuses it as a replay.
    pub fn accept(r: *Replay, s: usize, pn: u48) bool {
        if (r.last[s]) |l| if (pn <= l) return false;
        r.last[s] = pn;
        return true;
    }
};
