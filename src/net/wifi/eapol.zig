//! EAPOL-Key frames and the supplicant's side of the 4-way handshake
//! and the group key handshake (IEEE Std 802.11-2020, clauses 12.7.2,
//! 12.7.6 and 12.7.7), for the personal AKMs: PSK (with SHA-1 or
//! SHA-256) and SAE.
//!
//! The frames come from the AP, unauthenticated until their MIC is
//! checked: every length is checked, the MIC before anything in a
//! frame is used, the replay counter must grow, and the key data is
//! unwrapped only after the MIC is right.

const std = @import("std");
const crypto = std.crypto;
const ie = @import("ie.zig");
const kdf = @import("kdf.zig");

const HmacSha1 = crypto.auth.hmac.HmacSha1;
const CmacAes128 = crypto.auth.cmac.CmacAes128;

/// Key information bits.
pub const KI_VERSION_MASK: u16 = 0x0007;
pub const KI_PAIRWISE: u16 = 0x0008;
pub const KI_INSTALL: u16 = 0x0040;
pub const KI_ACK: u16 = 0x0080;
pub const KI_MIC: u16 = 0x0100;
pub const KI_SECURE: u16 = 0x0200;
pub const KI_ERROR: u16 = 0x0400;
pub const KI_REQUEST: u16 = 0x0800;
pub const KI_ENCRYPTED: u16 = 0x1000;

/// Key descriptor versions: 0 when the AKM says, 2 for HMAC-SHA1-128
/// and AES key wrap, 3 for AES-128-CMAC and AES key wrap.
pub const VERSION_AKM: u16 = 0;
pub const VERSION_SHA1: u16 = 2;
pub const VERSION_CMAC: u16 = 3;

pub const DESC_RSN: u8 = 2;
pub const EAPOL_KEY: u8 = 3;
pub const MIC_LEN = 16;
/// The 802.1X header (4) and the key descriptor up to the key data.
pub const HEADER_LEN = 4 + 95;

pub const Error = error{ Truncated, NotKey, BadDescriptor, BadMic, Replay, Unexpected, BadKeyData, NoSpace, UnsupportedSuite, RsnMismatch };

pub const Key = struct {
    /// The protocol version of the 802.1X header (1 or 2).
    eapol_version: u8,
    info: u16,
    key_len: u16,
    replay: u64,
    nonce: [32]u8,
    iv: [16]u8,
    rsc: [8]u8,
    mic: [MIC_LEN]u8,
    data: []const u8,
    /// The whole frame from the 802.1X header to the end of the key data.
    raw: []const u8,

    pub fn has(k: *const Key, bit: u16) bool {
        return k.info & bit != 0;
    }
};

/// An EAPOL-Key frame with a 16-octet MIC, as the AKMs here use.
pub fn parse(f: []const u8) Error!Key {
    if (f.len < 4) return error.Truncated;
    if (f[1] != EAPOL_KEY) return error.NotKey;
    const body_len = std.mem.readInt(u16, f[2..4], .big);
    if (f.len < 4 + @as(usize, body_len)) return error.Truncated;
    if (body_len < 95) return error.Truncated;
    const b = f[4..][0..body_len];
    if (b[0] != DESC_RSN) return error.BadDescriptor;
    const data_len = std.mem.readInt(u16, b[93..95], .big);
    if (95 + @as(usize, data_len) > body_len) return error.Truncated;
    return .{
        .eapol_version = f[0],
        .info = std.mem.readInt(u16, b[1..3], .big),
        .key_len = std.mem.readInt(u16, b[3..5], .big),
        .replay = std.mem.readInt(u64, b[5..13], .big),
        .nonce = b[13..45].*,
        .iv = b[45..61].*,
        .rsc = b[61..69].*,
        .mic = b[77..93].*,
        .data = b[95..][0..data_len],
        .raw = f[0 .. 4 + 95 + @as(usize, data_len)],
    };
}

pub const Build = struct {
    eapol_version: u8 = 2,
    info: u16,
    key_len: u16 = 0,
    replay: u64,
    nonce: [32]u8 = @splat(0),
    rsc: [8]u8 = @splat(0),
    data: []const u8 = &.{},
};

/// Writes an EAPOL-Key frame with a zero MIC; `sign` fills it in.
pub fn build(buf: []u8, k: Build) Error![]u8 {
    const len = HEADER_LEN + k.data.len;
    if (buf.len < len) return error.NoSpace;
    const f = buf[0..len];
    @memset(f, 0);
    f[0] = k.eapol_version;
    f[1] = EAPOL_KEY;
    std.mem.writeInt(u16, f[2..4], @intCast(len - 4), .big);
    const b = f[4..];
    b[0] = DESC_RSN;
    std.mem.writeInt(u16, b[1..3], k.info, .big);
    std.mem.writeInt(u16, b[3..5], k.key_len, .big);
    std.mem.writeInt(u64, b[5..13], k.replay, .big);
    b[13..45].* = k.nonce;
    b[61..69].* = k.rsc;
    std.mem.writeInt(u16, b[93..95], @intCast(k.data.len), .big);
    @memcpy(b[95..][0..k.data.len], k.data);
    return f;
}

const mic_offset = 4 + 77;

/// The MIC over `f` with its MIC field taken as zero: HMAC-SHA1-128 for
/// descriptor version 2, AES-128-CMAC for version 3 and for SAE and
/// PSK-SHA256 (version 0, the AKM's).
pub fn computeMic(akm: ie.Suite, kck: *const [16]u8, f: []const u8) Error![MIC_LEN]u8 {
    if (f.len < HEADER_LEN) return error.Truncated;
    var zeroed: [MIC_LEN]u8 = @splat(0);
    var out: [MIC_LEN]u8 = undefined;
    if (akm == ie.Akm.psk) {
        var h = HmacSha1.init(kck);
        h.update(f[0..mic_offset]);
        h.update(&zeroed);
        h.update(f[mic_offset + MIC_LEN ..]);
        var full: [HmacSha1.mac_length]u8 = undefined;
        h.final(&full);
        out = full[0..MIC_LEN].*;
    } else if (kdf.akmUsesSha256(akm)) {
        var c = CmacAes128.init(kck);
        c.update(f[0..mic_offset]);
        c.update(&zeroed);
        c.update(f[mic_offset + MIC_LEN ..]);
        c.final(&out);
    } else return error.UnsupportedSuite;
    zeroed = undefined;
    return out;
}

pub fn sign(akm: ie.Suite, kck: *const [16]u8, f: []u8) Error!void {
    const mic = try computeMic(akm, kck, f);
    f[mic_offset..][0..MIC_LEN].* = mic;
}

pub fn verify(akm: ie.Suite, kck: *const [16]u8, k: *const Key) Error!void {
    const mic = try computeMic(akm, kck, k.raw);
    if (!crypto.timing_safe.eql([MIC_LEN]u8, mic, k.mic)) return error.BadMic;
}

/// The key descriptor version an AKM's frames carry.
pub fn descriptorVersion(akm: ie.Suite) Error!u16 {
    if (akm == ie.Akm.psk) return VERSION_SHA1;
    if (kdf.akmUsesSha256(akm)) return VERSION_AKM;
    return error.UnsupportedSuite;
}

// Key data: elements and key data encapsulations (KDEs).

pub const KDE_GTK: u8 = 1;
pub const KDE_MAC: u8 = 3;
pub const KDE_PMKID: u8 = 4;
pub const KDE_IGTK: u8 = 9;

pub const Gtk = struct {
    id: u2,
    tx: bool,
    key: [32]u8,
    len: usize,

    pub fn bytes(g: *const Gtk) []const u8 {
        return g.key[0..g.len];
    }
};

/// The integrity group key of protected management frames (clause
/// 12.7.2, the IGTK KDE): its key id (4 or 5), its packet number to
/// start from (IPN, as the frame carries it, least significant octet
/// first) and the key.
pub const Igtk = struct {
    id: u16,
    ipn: [6]u8,
    key: [32]u8,
    len: usize,

    pub fn bytes(g: *const Igtk) []const u8 {
        return g.key[0..g.len];
    }
};

pub const KeyData = struct {
    rsn: ?[]const u8 = null,
    gtk: ?Gtk = null,
    igtk: ?Igtk = null,
    pmkid: ?[16]u8 = null,
};

/// The RSN element (with its header) and the KDEs of key data. A 0xDD
/// octet followed by zeros is padding and ends it.
pub fn parseKeyData(data: []const u8) Error!KeyData {
    var kd: KeyData = .{};
    var pos: usize = 0;
    while (pos < data.len) {
        if (data[pos] == 0xDD and (pos + 1 == data.len or data[pos + 1] == 0)) {
            for (data[pos + 1 ..]) |b| if (b != 0) return error.BadKeyData;
            break;
        }
        if (data.len - pos < 2) return error.BadKeyData;
        const id = data[pos];
        const len = data[pos + 1];
        if (data.len - pos - 2 < len) return error.BadKeyData;
        const body = data[pos + 2 ..][0..len];
        if (id == ie.Id.rsn) {
            kd.rsn = data[pos..][0 .. len + 2];
        } else if (id == 0xDD and len >= 4 and std.mem.readInt(u24, body[0..3], .big) == ie.OUI_IEEE) {
            const kde = body[4..];
            switch (body[3]) {
                KDE_GTK => {
                    if (kde.len < 2 + 16 or kde.len > 2 + 32) return error.BadKeyData;
                    var g: Gtk = .{ .id = @truncate(kde[0]), .tx = kde[0] & 0x04 != 0, .key = @splat(0), .len = kde.len - 2 };
                    @memcpy(g.key[0..g.len], kde[2..]);
                    kd.gtk = g;
                },
                KDE_PMKID => {
                    if (kde.len != 16) return error.BadKeyData;
                    kd.pmkid = kde[0..16].*;
                },
                KDE_IGTK => {
                    if (kde.len != 8 + 16 and kde.len != 8 + 32) return error.BadKeyData;
                    const key_id = std.mem.readInt(u16, kde[0..2], .little);
                    if (key_id != 4 and key_id != 5) return error.BadKeyData;
                    var g: Igtk = .{ .id = key_id, .ipn = kde[2..8].*, .key = @splat(0), .len = kde.len - 8 };
                    @memcpy(g.key[0..g.len], kde[8..]);
                    kd.igtk = g;
                },
                else => {},
            }
        }
        pos += 2 + len;
    }
    return kd;
}

/// Writes a GTK KDE.
pub fn putGtkKde(buf: []u8, g: *const Gtk) Error![]u8 {
    const len = 2 + 4 + 2 + g.len;
    if (buf.len < len) return error.NoSpace;
    buf[0] = 0xDD;
    buf[1] = @intCast(4 + 2 + g.len);
    std.mem.writeInt(u24, buf[2..5], ie.OUI_IEEE, .big);
    buf[5] = KDE_GTK;
    buf[6] = @as(u8, g.id) | (if (g.tx) @as(u8, 0x04) else 0);
    buf[7] = 0;
    @memcpy(buf[8..][0..g.len], g.bytes());
    return buf[0..len];
}

/// Writes an IGTK KDE.
pub fn putIgtkKde(buf: []u8, g: *const Igtk) Error![]u8 {
    const len = 2 + 4 + 8 + g.len;
    if (buf.len < len) return error.NoSpace;
    buf[0] = 0xDD;
    buf[1] = @intCast(4 + 8 + g.len);
    std.mem.writeInt(u24, buf[2..5], ie.OUI_IEEE, .big);
    buf[5] = KDE_IGTK;
    std.mem.writeInt(u16, buf[6..8], g.id, .little);
    buf[8..14].* = g.ipn;
    @memcpy(buf[14..][0..g.len], g.bytes());
    return buf[0..len];
}

/// Pads key data for AES key wrap: to a multiple of 8 and at least 16,
/// with 0xDD and zeros. Returns the padded length.
pub fn padKeyData(buf: []u8, len: usize) Error!usize {
    var want = std.mem.alignForward(usize, len, 8);
    if (want < 16) want = 16;
    if (buf.len < want) return error.NoSpace;
    if (want > len) {
        buf[len] = 0xDD;
        @memset(buf[len + 1 .. want], 0);
    }
    return want;
}

// The supplicant.

pub const max_frame = HEADER_LEN + 256;

/// Keys to install once a handshake ends.
pub const Install = struct {
    /// The pairwise temporal key, after the 4-way handshake.
    ptk: ?kdf.Ptk = null,
    gtk: ?Gtk = null,
    /// The group key's receive sequence counter, from the frame.
    gtk_rsc: [8]u8 = @splat(0),
    /// The integrity group key, where management frames are protected.
    igtk: ?Igtk = null,
};

pub const Step = struct {
    /// The frame to send back, if any.
    reply: ?[]const u8 = null,
    install: ?Install = null,
};

pub const State = enum { wait_msg1, wait_msg3, done };

/// The station's side of the 4-way handshake and later group key
/// handshakes on one association. The SNonce is the caller's, from a
/// random source: this layer has none.
pub const Supplicant = struct {
    akm: ie.Suite,
    pairwise: ie.Suite,
    pmk: [32]u8,
    spa: [6]u8,
    aa: [6]u8,
    snonce: [32]u8,
    /// The RSN element the station sent in its association request.
    own_rsn: []const u8,
    /// The RSN element of the AP's beacon or probe response.
    ap_rsn: []const u8,

    state: State = .wait_msg1,
    replay: ?u64 = null,
    anonce: [32]u8 = undefined,
    ptk: kdf.Ptk = undefined,
    out: [max_frame]u8 = undefined,

    fn checkReplay(s: *Supplicant, k: *const Key) Error!void {
        if (s.replay) |r| if (k.replay <= r) return error.Replay;
    }

    /// Takes one EAPOL frame from the AP; returns the reply and the keys
    /// to install. A frame that fails a check changes nothing.
    pub fn receive(s: *Supplicant, f: []const u8) Error!Step {
        const k = try parse(f);
        const ver = try descriptorVersion(s.akm);
        if (k.info & KI_VERSION_MASK != ver) return error.BadDescriptor;
        if (!k.has(KI_ACK) or k.has(KI_REQUEST) or k.has(KI_ERROR)) return error.Unexpected;
        if (k.has(KI_PAIRWISE)) {
            if (!k.has(KI_MIC)) return s.message1(&k);
            return s.message3(&k);
        }
        return s.groupMessage1(&k);
    }

    fn message1(s: *Supplicant, k: *const Key) Error!Step {
        // A first message may come again (the AP resends it, or starts
        // over); before the third is taken it restarts the exchange.
        if (s.state == .done) return error.Unexpected;
        try s.checkReplay(k);
        if (k.has(KI_INSTALL) or k.has(KI_SECURE) or k.has(KI_ENCRYPTED)) return error.Unexpected;
        s.anonce = k.nonce;
        s.ptk = try kdf.derivePtk(s.akm, s.pairwise, &s.pmk, s.aa, s.spa, s.anonce, s.snonce);
        s.replay = k.replay;
        s.state = .wait_msg3;
        const ver = try descriptorVersion(s.akm);
        const f = try build(&s.out, .{
            .eapol_version = k.eapol_version,
            .info = ver | KI_PAIRWISE | KI_MIC,
            .replay = k.replay,
            .nonce = s.snonce,
            .data = s.own_rsn,
        });
        try sign(s.akm, &s.ptk.kck, f);
        return .{ .reply = f };
    }

    /// A third message after the handshake ended is the AP sending it
    /// again because the fourth was lost: it is answered again, but the
    /// keys are not installed a second time, which would reset their
    /// packet numbers (the key reinstallation attack).
    fn message3(s: *Supplicant, k: *const Key) Error!Step {
        if (s.state == .wait_msg1) return error.Unexpected;
        const again = s.state == .done;
        if (!k.has(KI_INSTALL) or !k.has(KI_ENCRYPTED) or !k.has(KI_SECURE)) return error.Unexpected;
        try s.checkReplay(k);
        if (!std.mem.eql(u8, &k.nonce, &s.anonce)) return error.Unexpected;
        try verify(s.akm, &s.ptk.kck, k);
        var plain: [256]u8 = undefined;
        const kd = try s.unwrap(k, &plain);
        defer crypto.secureZero(u8, &plain);
        const rsn = kd.rsn orelse return error.RsnMismatch;
        if (!std.mem.eql(u8, rsn, s.ap_rsn)) return error.RsnMismatch;
        s.replay = k.replay;
        s.state = .done;
        const ver = try descriptorVersion(s.akm);
        const f = try build(&s.out, .{
            .eapol_version = k.eapol_version,
            .info = ver | KI_PAIRWISE | KI_MIC | KI_SECURE,
            .replay = k.replay,
        });
        try sign(s.akm, &s.ptk.kck, f);
        if (again) return .{ .reply = f };
        return .{ .reply = f, .install = .{ .ptk = s.ptk, .gtk = kd.gtk, .gtk_rsc = k.rsc, .igtk = kd.igtk } };
    }

    fn groupMessage1(s: *Supplicant, k: *const Key) Error!Step {
        if (s.state != .done) return error.Unexpected;
        if (!k.has(KI_MIC) or !k.has(KI_SECURE) or !k.has(KI_ENCRYPTED)) return error.Unexpected;
        try s.checkReplay(k);
        try verify(s.akm, &s.ptk.kck, k);
        var plain: [256]u8 = undefined;
        const kd = try s.unwrap(k, &plain);
        defer crypto.secureZero(u8, &plain);
        const gtk = kd.gtk orelse return error.BadKeyData;
        s.replay = k.replay;
        const ver = try descriptorVersion(s.akm);
        const f = try build(&s.out, .{
            .eapol_version = k.eapol_version,
            .info = ver | KI_MIC | KI_SECURE,
            .replay = k.replay,
        });
        try sign(s.akm, &s.ptk.kck, f);
        return .{ .reply = f, .install = .{ .gtk = gtk, .gtk_rsc = k.rsc } };
    }

    fn unwrap(s: *Supplicant, k: *const Key, plain: *[256]u8) Error!KeyData {
        if (k.data.len < 24 or k.data.len % 8 != 0 or k.data.len - 8 > plain.len) return error.BadKeyData;
        const out = plain[0 .. k.data.len - 8];
        kdf.aesUnwrap(16, &s.ptk.kek, k.data, out) catch return error.BadKeyData;
        return parseKeyData(out);
    }
};

// The authenticator.

/// What the authenticator's side of a handshake gives back.
pub const AuthStep = struct {
    /// The next frame to send, if any.
    reply: ?[]const u8 = null,
    /// The pairwise key, once the fourth message is taken.
    ptk: ?kdf.Ptk = null,
};

/// The AP's side of the 4-way handshake with one station (clause
/// 12.7.6): the first message, then the third once the second's MIC
/// shows the station has the same PMK, then the keys once the fourth
/// comes. The ANonce is the caller's, from a random source. Frames that
/// fail a check change nothing; a second message with a wrong MIC is
/// `error.BadMic` (the wrong passphrase).
pub const Authenticator = struct {
    akm: ie.Suite,
    pairwise: ie.Suite,
    pmk: [32]u8,
    aa: [6]u8,
    spa: [6]u8,
    anonce: [32]u8,
    /// The RSN element of the AP's beacons, and the one the station sent
    /// in its association request.
    own_rsn: []const u8,
    sta_rsn: []const u8,
    gtk: Gtk,
    gtk_rsc: [8]u8 = @splat(0),
    igtk: ?Igtk = null,

    state: enum { start, wait_msg2, wait_msg4, done } = .start,
    replay: u64 = 0,
    ptk: kdf.Ptk = undefined,
    out: [max_frame]u8 = undefined,

    /// The first message (again, if it was lost: with a new replay
    /// counter).
    pub fn start(a: *Authenticator) Error![]const u8 {
        if (a.state == .wait_msg4 or a.state == .done) return error.Unexpected;
        const ver = try descriptorVersion(a.akm);
        a.replay += 1;
        a.state = .wait_msg2;
        return build(&a.out, .{
            .info = ver | KI_PAIRWISE | KI_ACK,
            .key_len = @intCast(kdf.tkLen(a.pairwise) orelse return error.UnsupportedSuite),
            .replay = a.replay,
            .nonce = a.anonce,
        });
    }

    pub fn receive(a: *Authenticator, f: []const u8) Error!AuthStep {
        const k = try parse(f);
        const ver = try descriptorVersion(a.akm);
        if (k.info & KI_VERSION_MASK != ver) return error.BadDescriptor;
        if (!k.has(KI_PAIRWISE) or !k.has(KI_MIC) or k.has(KI_ACK) or k.has(KI_REQUEST) or k.has(KI_ERROR)) return error.Unexpected;
        if (k.replay != a.replay) return error.Replay;
        return switch (a.state) {
            .wait_msg2 => a.message2(&k),
            .wait_msg4 => a.message4(&k),
            else => error.Unexpected,
        };
    }

    fn message2(a: *Authenticator, k: *const Key) Error!AuthStep {
        if (k.has(KI_SECURE)) return error.Unexpected;
        const ptk = try kdf.derivePtk(a.akm, a.pairwise, &a.pmk, a.aa, a.spa, a.anonce, k.nonce);
        try verify(a.akm, &ptk.kck, k);
        if (!std.mem.eql(u8, k.data, a.sta_rsn)) return error.RsnMismatch;
        a.ptk = ptk;
        // The key data: the AP's RSN element, the group key and the
        // integrity group key, padded and wrapped.
        var plain: [224]u8 = undefined;
        defer crypto.secureZero(u8, &plain);
        if (a.own_rsn.len > 64) return error.NoSpace;
        var len: usize = 0;
        @memcpy(plain[0..a.own_rsn.len], a.own_rsn);
        len += a.own_rsn.len;
        len += (try putGtkKde(plain[len..], &a.gtk)).len;
        if (a.igtk) |*g| len += (try putIgtkKde(plain[len..], g)).len;
        len = try padKeyData(&plain, len);
        var wrapped: [232]u8 = undefined;
        kdf.aesWrap(16, &a.ptk.kek, plain[0..len], wrapped[0 .. len + 8]) catch return error.BadKeyData;
        const ver = try descriptorVersion(a.akm);
        a.replay += 1;
        const f = try build(&a.out, .{
            .info = ver | KI_PAIRWISE | KI_INSTALL | KI_ACK | KI_MIC | KI_SECURE | KI_ENCRYPTED,
            .key_len = @intCast(a.ptk.tk_len),
            .replay = a.replay,
            .nonce = a.anonce,
            .rsc = a.gtk_rsc,
            .data = wrapped[0 .. len + 8],
        });
        try sign(a.akm, &a.ptk.kck, f);
        a.state = .wait_msg4;
        return .{ .reply = f };
    }

    fn message4(a: *Authenticator, k: *const Key) Error!AuthStep {
        if (!k.has(KI_SECURE)) return error.Unexpected;
        try verify(a.akm, &a.ptk.kck, k);
        a.state = .done;
        return .{ .ptk = a.ptk };
    }
};
