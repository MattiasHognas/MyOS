//! BIP, the Broadcast/Multicast Integrity Protocol (IEEE Std
//! 802.11-2020 clause 12.5.4): how a group-addressed robust management
//! frame (a broadcast deauthentication or disassociation) is protected
//! once management frames are. Not encrypted: the frame carries a
//! Management MIC element (MME) as its last element, with the integrity
//! group key's id, the IPN (the key's packet number, which a receiver
//! holds to rise) and a MIC over the frame's header fields (the AAD) and
//! its body with the MIC itself zeroed. BIP-CMAC-128 (a MIC of 8 octets)
//! and -256, and BIP-GMAC-128 and -256 (16 octets, the nonce the
//! transmitter's address and the IPN).
//!
//! The MACs are `aes.zig`'s, over the AAD and the body as they lie:
//! nothing is copied, which keeps the kernel's stack short.

const std = @import("std");
const frame = @import("frame.zig");
const ie = @import("ie.zig");
const aes = @import("aes.zig");

/// The Management MIC element's id (clause 9.4.2.54).
pub const MME_ID: u8 = 76;
/// Its fixed part: the key id and the IPN.
const MME_FIXED = 2 + 6;

pub const Error = error{ Truncated, Unsupported, NoSpace, BadKeyLen, NoMme, Authentication };

pub const Kind = enum {
    cmac128,
    cmac256,
    gmac128,
    gmac256,

    pub fn fromSuite(s: ie.Suite) ?Kind {
        return switch (s) {
            ie.Cipher.bip_cmac128 => .cmac128,
            ie.Cipher.bip_cmac256 => .cmac256,
            ie.Cipher.bip_gmac128 => .gmac128,
            ie.Cipher.bip_gmac256 => .gmac256,
            else => null,
        };
    }
    pub fn keyLen(k: Kind) usize {
        return switch (k) {
            .cmac128, .gmac128 => 16,
            .cmac256, .gmac256 => 32,
        };
    }
    pub fn micLen(k: Kind) usize {
        return if (k == .cmac128) 8 else 16;
    }
    /// The whole MME: its id and length, then the fields.
    pub fn mmeLen(k: Kind) usize {
        return 2 + MME_FIXED + k.micLen();
    }
};

/// The AAD (clause 12.5.4.3): the frame control field with Retry, Power
/// Management and More Data masked, and the three addresses.
fn aad(raw: []const u8, out: *[20]u8) void {
    const fc = std.mem.readInt(u16, raw[0..2], .little) & ~(frame.FC_RETRY | frame.FC_PWR_MGT | frame.FC_MORE_DATA);
    std.mem.writeInt(u16, out[0..2], fc, .little);
    @memcpy(out[2..20], raw[4..22]);
}

/// The MIC of the frame `f` (its MME last, the MIC field itself left
/// out of `f`: `f` ends where the MIC begins) under `key`; the IPN is
/// the MME's, for GMAC's nonce.
fn mic(kind: Kind, key: []const u8, f: []const u8, ipn: u48) [16]u8 {
    var a: [20]u8 = undefined;
    aad(f, &a);
    const zeros: [16]u8 = @splat(0);
    const parts = [_][]const u8{ &a, f[24..], zeros[0..kind.micLen()] };
    return switch (kind) {
        .cmac128, .cmac256 => aes.cmac(key, &parts),
        .gmac128, .gmac256 => blk: {
            var nonce: [12]u8 = undefined;
            @memcpy(nonce[0..6], f[10..16]);
            std.mem.writeInt(u48, nonce[6..12], ipn, .big);
            break :blk aes.gmac(key, nonce, &parts);
        },
    };
}

/// The management frame `plain` (a 24-octet header and its body) with
/// an MME added under the integrity group key `key` of id `key_id` and
/// the IPN `ipn`, into `out`.
pub fn protect(kind: Kind, key: []const u8, key_id: u16, ipn: u48, plain: []const u8, out: []u8) Error![]u8 {
    if (key.len != kind.keyLen()) return error.BadKeyLen;
    if (plain.len < 24) return error.Truncated;
    const total = plain.len + kind.mmeLen();
    if (out.len < total) return error.NoSpace;
    @memcpy(out[0..plain.len], plain);
    const m = out[plain.len..total];
    m[0] = MME_ID;
    m[1] = @intCast(kind.mmeLen() - 2);
    std.mem.writeInt(u16, m[2..4], key_id, .little);
    std.mem.writeInt(u48, m[4..10], ipn, .little);
    const t = mic(kind, key, out[0 .. plain.len + 2 + MME_FIXED], ipn);
    @memcpy(m[10..], t[0..kind.micLen()]);
    return out[0..total];
}

pub const Mme = struct {
    key_id: u16,
    ipn: u48,
    /// The frame without its MME.
    plain_len: usize,
};

/// The MME a frame ends with, as `kind` has it (its length is the
/// kind's); `error.NoMme` if the last element is not one.
pub fn findMme(kind: Kind, f: []const u8) Error!Mme {
    const n = kind.mmeLen();
    if (f.len < 24 + n) return error.NoMme;
    const m = f[f.len - n ..];
    if (m[0] != MME_ID or m[1] != n - 2) return error.NoMme;
    return .{
        .key_id = std.mem.readInt(u16, m[2..4], .little),
        .ipn = std.mem.readInt(u48, m[4..10], .little),
        .plain_len = f.len - n,
    };
}

/// Whether the frame's body ends with an element that could be an MME
/// of any kind (for a receiver with no integrity group key, which still
/// tells an unprotected frame from one it cannot check).
pub fn hasMme(f: []const u8) bool {
    for ([_]Kind{ .cmac128, .gmac128 }) |k| {
        _ = findMme(k, f) catch continue;
        return true;
    }
    return false;
}

/// The MME of `f` checked under `key`: its key id, IPN and the frame's
/// length without it. The replay check is the caller's (the IPN must be
/// above the last taken with the key), after this succeeds.
pub fn verify(kind: Kind, key: []const u8, f: []const u8) Error!Mme {
    if (key.len != kind.keyLen()) return error.BadKeyLen;
    const m = try findMme(kind, f);
    const t = mic(kind, key, f[0 .. f.len - kind.micLen()], m.ipn);
    const got = f[f.len - kind.micLen() ..];
    var diff: u8 = 0;
    for (got, t[0..kind.micLen()]) |a, b| diff |= a ^ b;
    if (diff != 0) return error.Authentication;
    return m;
}
