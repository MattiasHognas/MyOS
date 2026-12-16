//! AES (FIPS 197), encryption only, with 128- and 256-bit keys, and the
//! two modes RSN's data protection uses on it: CCM (RFC 3610, as CCMP
//! does: a 13-octet nonce, a 2-octet length) and GCM (NIST SP 800-38D,
//! a 12-octet nonce). Both only ever run the block cipher forwards.
//!
//! Written for the kernel's stack: a block at a time over byte arrays,
//! every frame a few hundred bytes at the most in any build (std.crypto's
//! AES keeps wide batches and tables on the stack, kilobytes in Debug).
//! Constant-time: no table is indexed by a key or by data (a table's
//! cache lines would tell them), and no branch depends on either. The
//! S-box is computed, bitsliced, by a circuit of logic gates for the 16
//! octets of a block at once (`subBytes`); GHASH multiplies with masks.
//! It is slow next to AES-NI (see `docs/decisions.md`).

const std = @import("std");

/// SubBytes on 16 octets at once, bitsliced: bit `b` of every octet in
/// `q[b]`, the S-box as Boyar and Peralta's circuit of 113 XOR, AND and
/// NOT gates (as BearSSL's `aes_ct` has it). No table, no branch: the
/// same operations whatever the octets are.
fn subBytes(s: *[16]u8) void {
    var q: [8]u16 = @splat(0);
    for (0..16) |i| {
        for (0..8) |b| q[b] |= @as(u16, (s[i] >> @intCast(b)) & 1) << @intCast(i);
    }
    sboxBits(&q);
    for (0..16) |i| {
        var v: u8 = 0;
        for (0..8) |b| v |= (@as(u8, @truncate(q[b] >> @intCast(i))) & 1) << @intCast(b);
        s[i] = v;
    }
}

fn sboxBits(q: *[8]u16) void {
    const x0 = q[7];
    const x1 = q[6];
    const x2 = q[5];
    const x3 = q[4];
    const x4 = q[3];
    const x5 = q[2];
    const x6 = q[1];
    const x7 = q[0];
    // The top linear transformation.
    const y14 = x3 ^ x5;
    const y13 = x0 ^ x6;
    const y9 = x0 ^ x3;
    const y8 = x0 ^ x5;
    const t0 = x1 ^ x2;
    const y1 = t0 ^ x7;
    const y4 = y1 ^ x3;
    const y12 = y13 ^ y14;
    const y2 = y1 ^ x0;
    const y5 = y1 ^ x6;
    const y3 = y5 ^ y8;
    const t1 = x4 ^ y12;
    const y15 = t1 ^ x5;
    const y20 = t1 ^ x1;
    const y6 = y15 ^ x7;
    const y10 = y15 ^ t0;
    const y11 = y20 ^ y9;
    const y7 = x7 ^ y11;
    const y17 = y10 ^ y11;
    const y19 = y10 ^ y8;
    const y16 = t0 ^ y11;
    const y21 = y13 ^ y16;
    const y18 = x0 ^ y16;
    // The non-linear middle.
    const t2 = y12 & y15;
    const t3 = y3 & y6;
    const t4 = t3 ^ t2;
    const t5 = y4 & x7;
    const t6 = t5 ^ t2;
    const t7 = y13 & y16;
    const t8 = y5 & y1;
    const t9 = t8 ^ t7;
    const t10 = y2 & y7;
    const t11 = t10 ^ t7;
    const t12 = y9 & y11;
    const t13 = y14 & y17;
    const t14 = t13 ^ t12;
    const t15 = y8 & y10;
    const t16 = t15 ^ t12;
    const t17 = t4 ^ t14;
    const t18 = t6 ^ t16;
    const t19 = t9 ^ t14;
    const t20 = t11 ^ t16;
    const t21 = t17 ^ y20;
    const t22 = t18 ^ y19;
    const t23 = t19 ^ y21;
    const t24 = t20 ^ y18;
    const t25 = t21 ^ t22;
    const t26 = t21 & t23;
    const t27 = t24 ^ t26;
    const t28 = t25 & t27;
    const t29 = t28 ^ t22;
    const t30 = t23 ^ t24;
    const t31 = t22 ^ t26;
    const t32 = t31 & t30;
    const t33 = t32 ^ t24;
    const t34 = t23 ^ t33;
    const t35 = t27 ^ t33;
    const t36 = t24 & t35;
    const t37 = t36 ^ t34;
    const t38 = t27 ^ t36;
    const t39 = t29 & t38;
    const t40 = t25 ^ t39;
    const t41 = t40 ^ t37;
    const t42 = t29 ^ t33;
    const t43 = t29 ^ t40;
    const t44 = t33 ^ t37;
    const t45 = t42 ^ t41;
    const z0 = t44 & y15;
    const z1 = t37 & y6;
    const z2 = t33 & x7;
    const z3 = t43 & y16;
    const z4 = t40 & y1;
    const z5 = t29 & y7;
    const z6 = t42 & y11;
    const z7 = t45 & y17;
    const z8 = t41 & y10;
    const z9 = t44 & y12;
    const z10 = t37 & y3;
    const z11 = t33 & y4;
    const z12 = t43 & y13;
    const z13 = t40 & y5;
    const z14 = t29 & y2;
    const z15 = t42 & y9;
    const z16 = t45 & y14;
    const z17 = t41 & y8;
    // The bottom linear transformation.
    const t46 = z15 ^ z16;
    const t47 = z10 ^ z11;
    const t48 = z5 ^ z13;
    const t49 = z9 ^ z10;
    const t50 = z2 ^ z12;
    const t51 = z2 ^ z5;
    const t52 = z7 ^ z8;
    const t53 = z0 ^ z3;
    const t54 = z6 ^ z7;
    const t55 = z16 ^ z17;
    const t56 = z12 ^ t48;
    const t57 = t50 ^ t53;
    const t58 = z4 ^ t46;
    const t59 = z3 ^ t54;
    const t60 = t46 ^ t57;
    const t61 = z14 ^ t57;
    const t62 = t52 ^ t58;
    const t63 = t49 ^ t58;
    const t64 = z4 ^ t59;
    const t65 = t61 ^ t62;
    const t66 = z1 ^ t63;
    const s0 = t59 ^ t63;
    const s6 = t56 ^ ~t62;
    const s7 = t48 ^ ~t60;
    const t67 = t64 ^ t65;
    const s3 = t53 ^ t66;
    const s4 = t51 ^ t66;
    const s5 = t47 ^ t65;
    const s1 = t64 ^ ~s3;
    const s2 = t55 ^ ~t67;
    q.* = .{ s7, s6, s5, s4, s3, s2, s1, s0 };
}

/// The S-box of one octet (for the key schedule, and the tests).
pub fn sub(b: u8) u8 {
    var s: [16]u8 = @splat(0);
    s[0] = b;
    subBytes(&s);
    return s[0];
}

fn subWord(w: [4]u8) [4]u8 {
    var s: [16]u8 = @splat(0);
    s[0..4].* = w;
    subBytes(&s);
    return s[0..4].*;
}

fn xtime(b: u8) u8 {
    return (b << 1) ^ (0x1b & (0 -% (b >> 7)));
}

/// An expanded key: 11 or 15 round keys.
pub const Key = struct {
    rk: [15][16]u8 = undefined,
    rounds: u8,

    /// From a 16- or 32-octet key.
    pub fn init(key: []const u8) Key {
        var k: Key = undefined;
        k.expand(key);
        return k;
    }

    /// `init` in place: the round keys written where they are kept
    /// (the words of the schedule are the round keys' columns in
    /// order), nothing of them on the stack.
    pub fn expand(k: *Key, key: []const u8) void {
        std.debug.assert(key.len == 16 or key.len == 32);
        const nk = key.len / 4;
        k.rounds = if (nk == 4) 10 else 14;
        const words = 4 * (@as(usize, k.rounds) + 1);
        const w: *[60][4]u8 = @ptrCast(&k.rk);
        for (0..nk) |i| w[i] = key[4 * i ..][0..4].*;
        var rcon: u8 = 1;
        var i = nk;
        while (i < words) : (i += 1) {
            var t = w[i - 1];
            if (i % nk == 0) {
                t = subWord(.{ t[1], t[2], t[3], t[0] });
                t[0] ^= rcon;
                rcon = xtime(rcon);
            } else if (nk > 6 and i % nk == 4) {
                t = subWord(t);
            }
            for (0..4) |j| w[i][j] = w[i - nk][j] ^ t[j];
        }
    }

    pub fn wipe(k: *Key) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&k.rk));
    }

    /// One block.
    pub fn encrypt(k: *const Key, in: [16]u8) [16]u8 {
        var s = in;
        k.encryptInPlace(&s);
        return s;
    }

    /// One block, in place (no copies on the way down the kernel's
    /// stack).
    pub fn encryptInPlace(k: *const Key, s: *[16]u8) void {
        for (0..16) |i| s[i] ^= k.rk[0][i];
        var r: usize = 1;
        while (r <= k.rounds) : (r += 1) {
            // SubBytes, then ShiftRows: row `i % 4` of column `i / 4`
            // takes the octet `i % 4` columns further on.
            subBytes(s);
            var t: [16]u8 = undefined;
            for (0..16) |i| {
                const row = i % 4;
                const col = i / 4;
                t[i] = s[((col + row) % 4) * 4 + row];
            }
            if (r != k.rounds) {
                for (0..4) |c| {
                    const a = t[4 * c ..][0..4].*;
                    const all = a[0] ^ a[1] ^ a[2] ^ a[3];
                    for (0..4) |j| t[4 * c + j] = a[j] ^ all ^ xtime(a[j] ^ a[(j + 1) % 4]);
                }
            }
            for (0..16) |i| s[i] = t[i] ^ k.rk[r][i];
        }
    }
};

fn xorInto(dst: []u8, a: []const u8, b: []const u8) void {
    for (dst, a, b) |*d, x, y| d.* = x ^ y;
}

// CCM, as CCMP uses it: L = 2 (lengths below 64 KiB), a 13-octet
// nonce, a MIC of `mic.len` octets (8 or 16), additional data under
// 64 KiB less a little.

fn ccmCtr(a: *[16]u8, nonce: *const [13]u8, i: u16) void {
    a[0] = 1; // L - 1
    a[1..14].* = nonce.*;
    std.mem.writeInt(u16, a[14..16], i, .big);
}

/// The CBC-MAC of the message (`m`, the plaintext) and `ad`, into `x`.
fn ccmMac(k: *const Key, x: *[16]u8, mic_len: usize, nonce: *const [13]u8, ad: []const u8, m: []const u8) void {
    x[0] = @as(u8, if (ad.len != 0) 0x40 else 0) | @as(u8, @intCast((mic_len - 2) / 2)) << 3 | 1;
    x[1..14].* = nonce.*;
    std.mem.writeInt(u16, x[14..16], @intCast(m.len), .big);
    k.encryptInPlace(x);
    // The additional data, its length first, in blocks padded with
    // zeros: XORed into `x` as it comes.
    if (ad.len != 0) {
        x[0] ^= @intCast(ad.len >> 8);
        x[1] ^= @truncate(ad.len);
        var fill: usize = 2;
        for (ad) |c| {
            x[fill] ^= c;
            fill += 1;
            if (fill == 16) {
                k.encryptInPlace(x);
                fill = 0;
            }
        }
        if (fill != 0) k.encryptInPlace(x);
    }
    var at: usize = 0;
    while (at < m.len) : (at += 16) {
        const n = @min(16, m.len - at);
        for (0..n) |i| x[i] ^= m[at + i];
        k.encryptInPlace(x);
    }
}

fn ccmXor(k: *const Key, nonce: *const [13]u8, out: []u8, in: []const u8) void {
    var at: usize = 0;
    var i: u16 = 1;
    var s: [16]u8 = undefined;
    while (at < in.len) : ({
        at += 16;
        i += 1;
    }) {
        ccmCtr(&s, nonce, i);
        k.encryptInPlace(&s);
        const n = @min(16, in.len - at);
        xorInto(out[at..][0..n], in[at..][0..n], s[0..n]);
    }
}

pub fn ccmEncrypt(key: []const u8, c: []u8, mic: []u8, m: []const u8, ad: []const u8, nonce: [13]u8) void {
    var k: Key = undefined;
    k.expand(key);
    defer k.wipe();
    var t: [16]u8 = undefined;
    ccmMac(&k, &t, mic.len, &nonce, ad, m);
    ccmXor(&k, &nonce, c, m);
    var s0: [16]u8 = undefined;
    ccmCtr(&s0, &nonce, 0);
    k.encryptInPlace(&s0);
    xorInto(mic, t[0..mic.len], s0[0..mic.len]);
}

/// Decrypts `c` into `m` and checks the MIC; on a mismatch `m` is
/// zeroed and `error.AuthenticationFailed` returned.
pub fn ccmDecrypt(key: []const u8, m: []u8, c: []const u8, mic: []const u8, ad: []const u8, nonce: [13]u8) error{AuthenticationFailed}!void {
    var k: Key = undefined;
    k.expand(key);
    defer k.wipe();
    ccmXor(&k, &nonce, m, c);
    var t: [16]u8 = undefined;
    ccmMac(&k, &t, mic.len, &nonce, ad, m);
    var s0: [16]u8 = undefined;
    ccmCtr(&s0, &nonce, 0);
    k.encryptInPlace(&s0);

    var diff: u8 = 0;
    for (0..mic.len) |i| diff |= t[i] ^ s0[i] ^ mic[i];
    if (diff != 0) {
        std.crypto.secureZero(u8, m);
        return error.AuthenticationFailed;
    }
}

// GCM with a 12-octet nonce and a 16-octet tag.

/// X * Y in GF(2^128) with GCM's bit order.
fn gmul(x: u128, y: u128) u128 {
    var z: u128 = 0;
    var v = y;
    var i: u7 = 0;
    while (true) : (i += 1) {
        const bit: u128 = (x >> (127 - i)) & 1;
        z ^= v & (0 -% bit);
        const lsb: u128 = v & 1;
        v = (v >> 1) ^ ((0xE1 << 120) & (0 -% lsb));
        if (i == 127) break;
    }
    return z;
}

const Ghash = struct {
    h: u128,
    y: u128 = 0,

    fn blocks(g: *Ghash, data: []const u8) void {
        var at: usize = 0;
        while (at < data.len) : (at += 16) {
            var b: [16]u8 = @splat(0);
            const n = @min(16, data.len - at);
            @memcpy(b[0..n], data[at..][0..n]);
            g.y = gmul(g.y ^ std.mem.readInt(u128, &b, .big), g.h);
        }
    }
};

fn gcmXor(k: *const Key, nonce: *const [12]u8, out: []u8, in: []const u8) void {
    var cb: [16]u8 = undefined;
    cb[0..12].* = nonce.*;
    var at: usize = 0;
    var i: u32 = 2;
    while (at < in.len) : ({
        at += 16;
        i += 1;
    }) {
        std.mem.writeInt(u32, cb[12..16], i, .big);
        var s = cb;
        k.encryptInPlace(&s);
        const n = @min(16, in.len - at);
        xorInto(out[at..][0..n], in[at..][0..n], s[0..n]);
    }
}

fn gcmTag(k: *const Key, nonce: *const [12]u8, ad: []const u8, c: []const u8) [16]u8 {
    var b: [16]u8 = @splat(0);
    k.encryptInPlace(&b);
    var g: Ghash = .{ .h = std.mem.readInt(u128, &b, .big) };
    g.blocks(ad);
    g.blocks(c);
    std.mem.writeInt(u64, b[0..8], @as(u64, ad.len) * 8, .big);
    std.mem.writeInt(u64, b[8..16], @as(u64, c.len) * 8, .big);
    g.blocks(&b);
    b[0..12].* = nonce.*;
    std.mem.writeInt(u32, b[12..16], 1, .big);
    k.encryptInPlace(&b);
    std.mem.writeInt(u128, &b, g.y ^ std.mem.readInt(u128, &b, .big), .big);
    return b;
}

pub fn gcmEncrypt(key: []const u8, c: []u8, tag: *[16]u8, m: []const u8, ad: []const u8, nonce: [12]u8) void {
    var k: Key = undefined;
    k.expand(key);
    defer k.wipe();
    gcmXor(&k, &nonce, c, m);
    tag.* = gcmTag(&k, &nonce, ad, c[0..m.len]);
}

pub fn gcmDecrypt(key: []const u8, m: []u8, c: []const u8, tag: [16]u8, ad: []const u8, nonce: [12]u8) error{AuthenticationFailed}!void {
    var k: Key = undefined;
    k.expand(key);
    defer k.wipe();
    const t = gcmTag(&k, &nonce, ad, c);
    var diff: u8 = 0;
    for (0..16) |i| diff |= t[i] ^ tag[i];
    if (diff != 0) return error.AuthenticationFailed;
    gcmXor(&k, &nonce, m, c);
}

// The MACs of BIP: CMAC and GMAC over a message given in parts (the
// additional data and a frame's body, which are not next to each other
// in memory), a block at a time.

/// Doubling in GF(2^128) as CMAC's subkeys need it (RFC 4493 2.3).
fn dbl(b: [16]u8) [16]u8 {
    const v = std.mem.readInt(u128, &b, .big);
    var out: [16]u8 = undefined;
    std.mem.writeInt(u128, &out, (v << 1) ^ (0x87 & (0 -% (v >> 127))), .big);
    return out;
}

/// AES-CMAC (RFC 4493, NIST SP 800-38B) with a 16- or 32-octet key of
/// the message that is `parts` one after the other.
pub fn cmac(key: []const u8, parts: []const []const u8) [16]u8 {
    var k: Key = undefined;
    k.expand(key);
    defer k.wipe();
    var subkey: [16]u8 = @splat(0);
    k.encryptInPlace(&subkey);
    subkey = dbl(subkey);
    var x: [16]u8 = @splat(0);
    // The last block is held back until it is known to be the last.
    var block: [16]u8 = undefined;
    var n: usize = 0;
    for (parts) |p| for (p) |byte| {
        if (n == 16) {
            for (0..16) |i| x[i] ^= block[i];
            k.encryptInPlace(&x);
            n = 0;
        }
        block[n] = byte;
        n += 1;
    };
    if (n < 16) {
        // Padded, with the second subkey.
        block[n] = 0x80;
        @memset(block[n + 1 ..], 0);
        subkey = dbl(subkey);
    }
    for (0..16) |i| x[i] ^= block[i] ^ subkey[i];
    k.encryptInPlace(&x);
    std.crypto.secureZero(u8, &subkey);
    return x;
}

/// AES-GMAC (NIST SP 800-38D: GCM with no plaintext) with a 12-octet
/// nonce, of the additional data that is `parts` one after the other.
pub fn gmac(key: []const u8, nonce: [12]u8, parts: []const []const u8) [16]u8 {
    var k: Key = undefined;
    k.expand(key);
    defer k.wipe();
    var b: [16]u8 = @splat(0);
    k.encryptInPlace(&b);
    var g: Ghash = .{ .h = std.mem.readInt(u128, &b, .big) };
    var n: usize = 0;
    var total: u64 = 0;
    for (parts) |p| for (p) |byte| {
        b[n] = byte;
        n += 1;
        total += 1;
        if (n == 16) {
            g.blocks(&b);
            n = 0;
        }
    };
    if (n != 0) g.blocks(b[0..n]);
    std.mem.writeInt(u64, b[0..8], total * 8, .big);
    std.mem.writeInt(u64, b[8..16], 0, .big);
    g.blocks(&b);
    b[0..12].* = nonce;
    std.mem.writeInt(u32, b[12..16], 1, .big);
    k.encryptInPlace(&b);
    std.mem.writeInt(u128, &b, g.y ^ std.mem.readInt(u128, &b, .big), .big);
    return b;
}
