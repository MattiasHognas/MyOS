//! SAE (Simultaneous Authentication of Equals, IEEE Std 802.11-2020
//! clause 12.4), WPA3-Personal's authentication, over group 19 (the
//! NIST P-256 curve): the password element by hunting and pecking
//! (12.4.4.2.2) and by hash-to-element (12.4.4.2.3, the simplified SWU
//! map), the commit and confirm messages, and the KCK, PMK and PMKID
//! the exchange ends in.
//!
//! The curve and its field and scalar arithmetic are std.crypto's
//! P-256. Randomness is the caller's: `Commit.init` takes the two
//! random values, so that this layer has no source of its own and the
//! published vectors can be run.

const std = @import("std");
const crypto = std.crypto;
const kdf = @import("kdf.zig");

const P256 = crypto.ecc.P256;
const Fe = P256.Fe;
const scalar = P256.scalar;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
const HkdfSha256 = crypto.kdf.hkdf.HkdfSha256;

pub const GROUP: u16 = 19;
pub const PRIME_LEN = 32;
pub const COMMIT_LEN = 2 + 32 + 64;

pub const Error = error{ NoPwe, BadGroup, BadScalar, BadElement, Truncated, Reflection, BadConfirm, Identity };

const p_int: u256 = Fe.field_order;
const r_int: u256 = scalar.field_order;

/// a = -3 and b of the curve.
const curve_a = Fe.zero.sub(Fe.fromInt(3) catch unreachable);
const curve_b = P256.B;

fn ySquared(x: Fe) Fe {
    return x.sq().mul(x).add(curve_a.mul(x)).add(curve_b);
}

fn feFromInt(v: u256) Fe {
    var b: [32]u8 = undefined;
    std.mem.writeInt(u256, &b, v, .big);
    return Fe.fromBytes(b, .big) catch unreachable;
}

fn maxMin(a: [6]u8, b: [6]u8) [12]u8 {
    var out: [12]u8 = undefined;
    const a_big = std.mem.order(u8, &a, &b) == .gt;
    @memcpy(out[0..6], if (a_big) &a else &b);
    @memcpy(out[6..12], if (a_big) &b else &a);
    return out;
}

/// Hunting and pecking: pwd-seed = HMAC-SHA256(MAX(A, B) || MIN(A, B),
/// password || counter), pwd-value = KDF-256(pwd-seed, "SAE Hunting and
/// Pecking", p), the first that is an x of the curve. All 40 rounds run
/// whatever round finds it, so the time taken does not tell which.
pub fn pweHuntingPecking(addr1: [6]u8, addr2: [6]u8, password: []const u8) Error!P256 {
    const key = maxMin(addr1, addr2);
    var p_bytes: [32]u8 = undefined;
    std.mem.writeInt(u256, &p_bytes, p_int, .big);
    var found: u1 = 0;
    var x_found = Fe.zero;
    var seed_odd: u1 = 0;
    var counter: u8 = 1;
    while (counter <= 40) : (counter += 1) {
        var h = HmacSha256.init(&key);
        h.update(password);
        h.update(&.{counter});
        var seed: [32]u8 = undefined;
        h.final(&seed);
        var value: [32]u8 = undefined;
        kdf.kdfSha256(&seed, "SAE Hunting and Pecking", &p_bytes, &value);
        const v = std.mem.readInt(u256, &value, .big);
        const in_range: u1 = @intFromBool(v < p_int);
        // Out of range values are reduced only to keep the arithmetic
        // going; they are never taken.
        const out_mask: u256 = @as(u256, 0) -% @as(u256, ~in_range);
        const x = feFromInt(v - (p_int & out_mask));
        const take = in_range & @intFromBool(ySquared(x).isSquare()) & ~found;
        x_found.cMov(x, take);
        seed_odd = (seed_odd & ~take) | (@as(u1, @truncate(seed[31])) & take);
        found |= take;
    }
    if (found == 0) return error.NoPwe;
    const y = ySquared(x_found).sqrt() catch return error.NoPwe;
    var y_pick = y;
    y_pick.cMov(y.neg(), @intFromBool(@as(u1, @intFromBool(y.isOdd())) != seed_odd));
    return P256.fromAffineCoordinates(.{ .x = x_found, .y = y_pick }) catch error.NoPwe;
}

/// The simplified SWU map of `u` onto P-256, with z = -10.
fn sswu(u: Fe) P256 {
    const z = Fe.zero.sub(Fe.fromInt(10) catch unreachable);
    const u_sq = u.sq();
    const t1 = z.mul(u_sq);
    const m = t1.sq().add(t1);
    const m_zero: u1 = @intFromBool(m.isZero());
    const t = m.invert(); // zero for zero
    var x1 = curve_b.mul(z.mul(curve_a).invert()); // b / (z * a)
    const x1b = curve_b.neg().mul(curve_a.invert()).mul(Fe.one.add(t)); // (-b / a) * (1 + t)
    x1.cMov(x1b, ~m_zero);
    const gx1 = ySquared(x1);
    const x2 = t1.mul(x1);
    const gx2 = ySquared(x2);
    const is_qr: u1 = @intFromBool(gx1.isSquare());
    var v = gx2;
    v.cMov(gx1, is_qr);
    var x = x2;
    x.cMov(x1, is_qr);
    const y = v.sqrt() catch unreachable; // one of gx1, gx2 is a square
    var y_pick = y.neg();
    y_pick.cMov(y, @intFromBool(u.isOdd() == y.isOdd()));
    return P256.fromAffineCoordinates(.{ .x = x, .y = y_pick }) catch unreachable;
}

fn reduceToField(b: *const [48]u8) Fe {
    const v = std.mem.readInt(u384, b, .big);
    return feFromInt(@intCast(v % p_int));
}

/// The password element's precursor for hash-to-element: pwd-seed =
/// HKDF-Extract(SSID, password [|| identifier]), two values expanded
/// from it mapped onto the curve and added.
pub fn passwordToken(ssid: []const u8, password: []const u8, identifier: ?[]const u8) P256 {
    var ext = HkdfSha256.extractInit(ssid);
    ext.update(password);
    if (identifier) |id| ext.update(id);
    var seed: [32]u8 = undefined;
    ext.final(&seed);
    var value: [48]u8 = undefined;
    HkdfSha256.expand(&value, "SAE Hash to Element u1 P1", seed);
    const p1 = sswu(reduceToField(&value));
    HkdfSha256.expand(&value, "SAE Hash to Element u2 P2", seed);
    const p2 = sswu(reduceToField(&value));
    crypto.secureZero(u8, &seed);
    crypto.secureZero(u8, &value);
    return p1.add(p2);
}

/// The password element from the token for one pair of addresses:
/// val = HKDF-Extract(0^32, MAX(A, B) || MIN(A, B)) mod (r - 1) + 1,
/// PWE = val * PT.
pub fn pweFromToken(pt: P256, addr1: [6]u8, addr2: [6]u8) Error!P256 {
    const zero: [32]u8 = @splat(0);
    const addrs = maxMin(addr1, addr2);
    const val_bytes = HkdfSha256.extract(&zero, &addrs);
    const v = std.mem.readInt(u256, &val_bytes, .big) % (r_int - 1) + 1;
    var s: [32]u8 = undefined;
    std.mem.writeInt(u256, &s, v, .big);
    return pt.mul(s, .big) catch error.Identity;
}

fn scalarIsValid(s: [32]u8) bool {
    const v = std.mem.readInt(u256, &s, .big);
    return v > 1 and v < r_int;
}

/// One side's commit: its secret `rand`, and the scalar and element it
/// sends.
pub const Commit = struct {
    pwe: P256,
    rand: [32]u8,
    scalar: [32]u8,
    element: P256,

    /// From two random values below the order: scalar = (rand + mask)
    /// mod r, element = -(mask * PWE). A scalar that comes out 0 or 1
    /// must be drawn again (`error.BadScalar`).
    pub fn init(pwe: P256, rand: [32]u8, mask: [32]u8) Error!Commit {
        scalar.rejectNonCanonical(rand, .big) catch return error.BadScalar;
        scalar.rejectNonCanonical(mask, .big) catch return error.BadScalar;
        const s = scalar.add(rand, mask, .big) catch return error.BadScalar;
        if (!scalarIsValid(s)) return error.BadScalar;
        const e = pwe.mul(mask, .big) catch return error.Identity;
        return .{ .pwe = pwe, .rand = rand, .scalar = s, .element = e.neg() };
    }

    /// The commit's fields in an authentication frame: the group, the
    /// scalar, the element's x and y.
    pub fn encode(c: *const Commit, out: *[COMMIT_LEN]u8) void {
        std.mem.writeInt(u16, out[0..2], GROUP, .little);
        out[2..34].* = c.scalar;
        out[34..98].* = encodeElement(c.element);
    }
};

pub fn encodeElement(e: P256) [64]u8 {
    const a = e.affineCoordinates();
    var out: [64]u8 = undefined;
    out[0..32].* = a.x.toBytes(.big);
    out[32..64].* = a.y.toBytes(.big);
    return out;
}

pub const PeerCommit = struct {
    scalar: [32]u8,
    element: P256,
    element_bytes: [64]u8,
    /// What follows the element: an anti-clogging token or the password
    /// identifier element, not looked at here.
    rest: []const u8,
};

/// A peer's commit fields: the group must be 19, the scalar between 1
/// and r exclusive, the element a point of the curve.
pub fn parseCommit(b: []const u8) Error!PeerCommit {
    if (b.len < 2) return error.Truncated;
    if (std.mem.readInt(u16, b[0..2], .little) != GROUP) return error.BadGroup;
    if (b.len < COMMIT_LEN) return error.Truncated;
    const s = b[2..34].*;
    if (!scalarIsValid(s)) return error.BadScalar;
    const xb = b[34..66].*;
    const yb = b[66..98].*;
    const e = P256.fromSerializedAffineCoordinates(xb, yb, .big) catch return error.BadElement;
    e.rejectIdentity() catch return error.BadElement;
    return .{ .scalar = s, .element = e, .element_bytes = b[34..98].*, .rest = b[98..] };
}

pub const Keys = struct {
    kck: [32]u8,
    pmk: [32]u8,
    pmkid: [16]u8,
};

/// K = rand * (peer-scalar * PWE + peer-element), k its x; keyseed =
/// HMAC-SHA256(0^32, k); KCK || PMK = KDF-512(keyseed, "SAE KCK and
/// PMK", (scalar + peer-scalar) mod r); the PMKID is that sum's first
/// 16 octets. A peer that sends back our own commit is refused.
pub fn deriveKeys(own: *const Commit, peer: *const PeerCommit) Error!Keys {
    return deriveKeysSalted(own, peer, &.{});
}

/// `deriveKeys` with the salt of keyseed's HMAC: under hash-to-element
/// the Rejected Groups element's list where a commit carried one
/// (12.4.5.4), zeros otherwise (`salt` empty).
pub fn deriveKeysSalted(own: *const Commit, peer: *const PeerCommit, salt: []const u8) Error!Keys {
    if (std.mem.eql(u8, &own.scalar, &peer.scalar) and
        std.mem.eql(u8, &encodeElement(own.element), &peer.element_bytes)) return error.Reflection;
    const a = own.pwe.mul(peer.scalar, .big) catch return error.Identity;
    const k_point = a.add(peer.element).mul(own.rand, .big) catch return error.Identity;
    const k = k_point.affineCoordinates().x.toBytes(.big);
    const zero: [32]u8 = @splat(0);
    var keyseed: [32]u8 = undefined;
    HmacSha256.create(&keyseed, &k, if (salt.len == 0) &zero else salt);
    const sum = scalar.add(own.scalar, peer.scalar, .big) catch unreachable;
    var keys: [64]u8 = undefined;
    kdf.kdfSha256(&keyseed, "SAE KCK and PMK", &sum, &keys);
    crypto.secureZero(u8, &keyseed);
    const out: Keys = .{ .kck = keys[0..32].*, .pmk = keys[32..64].*, .pmkid = sum[0..16].* };
    crypto.secureZero(u8, &keys);
    return out;
}

/// confirm = HMAC-SHA256(KCK, send-confirm || scalar1 || element1 ||
/// scalar2 || element2): our confirm with our values first, the check
/// of the peer's with its values first and its send-confirm.
pub fn confirm(kck: *const [32]u8, send_confirm: u16, scalar1: [32]u8, element1: [64]u8, scalar2: [32]u8, element2: [64]u8) [32]u8 {
    var sc: [2]u8 = undefined;
    std.mem.writeInt(u16, &sc, send_confirm, .little);
    var h = HmacSha256.init(kck);
    h.update(&sc);
    h.update(&scalar1);
    h.update(&element1);
    h.update(&scalar2);
    h.update(&element2);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// Our confirm message's fields: send-confirm, then the confirm.
pub fn encodeConfirm(keys: *const Keys, own: *const Commit, peer: *const PeerCommit, send_confirm: u16, out: *[34]u8) void {
    std.mem.writeInt(u16, out[0..2], send_confirm, .little);
    out[2..34].* = confirm(&keys.kck, send_confirm, own.scalar, encodeElement(own.element), peer.scalar, peer.element_bytes);
}

/// Checks the peer's confirm message's fields.
pub fn checkConfirm(keys: *const Keys, own: *const Commit, peer: *const PeerCommit, msg: []const u8) Error!void {
    if (msg.len < 34) return error.Truncated;
    const sc = std.mem.readInt(u16, msg[0..2], .little);
    const want = confirm(&keys.kck, sc, peer.scalar, peer.element_bytes, own.scalar, encodeElement(own.element));
    if (!crypto.timing_safe.eql([32]u8, want, msg[2..34].*)) return error.BadConfirm;
}

// What a commit carries besides its fields: the anti-clogging token an AP
// under load asks for, and under hash-to-element the groups the AP turned
// down before (12.4.4.2.3, 12.4.6).

/// Extension elements' ids: the Rejected Groups element and the
/// Anti-Clogging Token Container element.
pub const EXT_REJECTED_GROUPS: u8 = 92;
pub const EXT_ANTI_CLOGGING_TOKEN: u8 = 93;
pub const ELEMENT_EXTENSION: u8 = 255;

/// The elements after a hash-to-element commit's element: the Rejected
/// Groups element's list (the groups, two octets each, as they lie: the
/// salt of `deriveKeysSalted`) and the token container's token.
pub const Extras = struct {
    rejected: []const u8 = &.{},
    token: ?[]const u8 = null,
};

pub fn parseExtras(rest: []const u8) Error!Extras {
    var x: Extras = .{};
    var at: usize = 0;
    while (at < rest.len) {
        if (rest.len - at < 2) return error.Truncated;
        const len = rest[at + 1];
        if (rest.len - at - 2 < len) return error.Truncated;
        const data = rest[at + 2 ..][0..len];
        at += 2 + len;
        if (rest[at - 2 - len] != ELEMENT_EXTENSION or len < 1) continue;
        switch (data[0]) {
            EXT_REJECTED_GROUPS => {
                if ((len - 1) % 2 != 0) return error.Truncated;
                x.rejected = data[1..];
            },
            EXT_ANTI_CLOGGING_TOKEN => x.token = data[1..],
            else => {},
        }
    }
    return x;
}

/// Whether the Rejected Groups list names `group`.
pub fn rejects(list: []const u8, group: u16) bool {
    var i: usize = 0;
    while (i + 2 <= list.len) : (i += 2) {
        if (std.mem.readInt(u16, list[i..][0..2], .little) == group) return true;
    }
    return false;
}

/// An extension element `ext` with `data` into `out`: its length.
pub fn putExtension(out: []u8, ext: u8, data: []const u8) Error!usize {
    if (data.len + 1 > 255 or out.len < 3 + data.len) return error.Truncated;
    out[0] = ELEMENT_EXTENSION;
    out[1] = @intCast(1 + data.len);
    out[2] = ext;
    @memcpy(out[3..][0..data.len], data);
    return 3 + data.len;
}
