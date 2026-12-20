//! A password checked against the hash `/etc/shadow` keeps for it, in
//! the two forms Debian's `passwd` and `chpasswd` write: yescrypt
//! (`$y$`, Debian's default since 12) and SHA-512 crypt (`$6$`, what
//! `chpasswd -c SHA512` and `openssl passwd -6` write). Each is computed
//! as libxcrypt computes it (yescrypt from its reference implementation,
//! `yescrypt-ref.c` and `yescrypt-common.c`; SHA-512 crypt from Ulrich
//! Drepper's specification) and the result compared with the stored one
//! in constant time. Any other form (`$1$`, `$5$`, `$2b$`, DES, `$7$`,
//! yescrypt with a ROM) is never a match.
//!
//! A password's hash made as Debian's `passwd` makes it (yescrypt with
//! its default cost), for `login` and `myos-install` to set one.
//!
//! And `/etc/passwd`, `/etc/shadow` and `/etc/group` read and written as
//! Linux keeps them: lines of fields separated by `:`; a password set in
//! them, and one system's accounts carried into another's (MyOS's into
//! Debian's tree). No system calls: tested on the host
//! (`tests/host/pwhash_test.zig`).

const std = @import("std");
const Sha512 = std.crypto.hash.sha2.Sha512;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// The most memory a yescrypt hash may ask for: Debian's default (cost 5)
/// takes 16 MiB, `YESCRYPT_COST_FACTOR` 8 128 MiB. A hash that asks for
/// more is not checked (a match is never made).
pub const YESCRYPT_MAX_BYTES: u64 = 256 << 20;

/// The longest password taken: what a person types at a prompt.
pub const MAX_PASSWORD = 512;

/// True if `password` hashes to `stored` (a whole hash field of
/// `/etc/shadow`). A field that is empty, locked (`!`, `*`) or of a form
/// not known is never a match. `gpa` gives yescrypt its memory; without
/// it the answer is no.
pub fn verify(gpa: std.mem.Allocator, password: []const u8, stored: []const u8) bool {
    if (password.len > MAX_PASSWORD) return false;
    if (std.mem.startsWith(u8, stored, "$6$")) return verifySha512(password, stored);
    if (std.mem.startsWith(u8, stored, "$y$")) return verifyYescrypt(gpa, password, stored) catch false;
    return false;
}

/// The same amount of work `verify` does for Debian's default hash, for a
/// name that has none: whether a name exists is not told by how long the
/// answer takes.
pub fn spend(gpa: std.mem.Allocator, password: []const u8) void {
    _ = verify(gpa, password, "$y$j9T$F5Jx5fExrKuPp53xLKQ..1$GmcwIgvdUC9qLWcKCi6gklUa1dM3ziD43YxYNURLKy0");
}

/// `a` and `b` equal, in a time that depends on their length alone.
pub fn ctEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var d: u8 = 0;
    for (a, b) |x, y| d |= x ^ y;
    return d == 0;
}

const itoa64 = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

fn atoi64(c: u8) u32 {
    return switch (c) {
        '.' => 0,
        '/' => 1,
        '0'...'9' => c - '0' + 2,
        'A'...'Z' => c - 'A' + 12,
        'a'...'z' => c - 'a' + 38,
        else => 64,
    };
}

// SHA-512 crypt.

const ROUNDS_DEFAULT = 5000;
const ROUNDS_MIN = 1000;
const ROUNDS_MAX = 999_999_999;

/// The order SHA-512 crypt writes the digest's bytes in, three at a time.
const sha512_order = [_][3]u8{
    .{ 0, 21, 42 },  .{ 22, 43, 1 },  .{ 44, 2, 23 },  .{ 3, 24, 45 },
    .{ 25, 46, 4 },  .{ 47, 5, 26 },  .{ 6, 27, 48 },  .{ 28, 49, 7 },
    .{ 50, 8, 29 },  .{ 9, 30, 51 },  .{ 31, 52, 10 }, .{ 53, 11, 32 },
    .{ 12, 33, 54 }, .{ 34, 55, 13 }, .{ 56, 14, 35 }, .{ 15, 36, 57 },
    .{ 37, 58, 16 }, .{ 59, 17, 38 }, .{ 18, 39, 60 }, .{ 40, 61, 19 },
    .{ 62, 20, 41 },
};

fn addRepeated(h: *Sha512, block: []const u8, len: usize) void {
    var left = len;
    while (left > block.len) : (left -= block.len) h.update(block);
    h.update(block[0..left]);
}

/// `password` and `stored` (`$6$[rounds=N$]salt$hash`) as SHA-512 crypt.
fn verifySha512(password: []const u8, stored: []const u8) bool {
    var rest = stored[3..];
    var rounds: u32 = ROUNDS_DEFAULT;
    if (std.mem.startsWith(u8, rest, "rounds=")) {
        const end = std.mem.indexOfScalar(u8, rest, '$') orelse return false;
        const n = std.fmt.parseInt(u64, rest["rounds=".len..end], 10) catch return false;
        rounds = @intCast(std.math.clamp(n, ROUNDS_MIN, ROUNDS_MAX));
        rest = rest[end + 1 ..];
    }
    const salt_end = std.mem.indexOfScalar(u8, rest, '$') orelse return false;
    const salt = rest[0..@min(salt_end, 16)];
    const want = rest[salt_end + 1 ..];
    if (want.len != 86) return false;

    var digest = sha512Crypt(password, salt, rounds);
    defer std.crypto.secureZero(u8, &digest);
    var text: [86]u8 = undefined;
    var at: usize = 0;
    for (sha512_order) |o| {
        var w: u32 = @as(u32, digest[o[0]]) << 16 | @as(u32, digest[o[1]]) << 8 | digest[o[2]];
        for (0..4) |_| {
            text[at] = itoa64[w & 63];
            w >>= 6;
            at += 1;
        }
    }
    var w: u32 = digest[63];
    for (0..2) |_| {
        text[at] = itoa64[w & 63];
        w >>= 6;
        at += 1;
    }
    return ctEql(&text, want);
}

fn sha512Crypt(p: []const u8, s: []const u8, rounds: u32) [64]u8 {
    var b: [64]u8 = undefined;
    var h = Sha512.init(.{});
    h.update(p);
    h.update(s);
    h.update(p);
    h.final(&b);

    var a: [64]u8 = undefined;
    h = Sha512.init(.{});
    h.update(p);
    h.update(s);
    addRepeated(&h, &b, p.len);
    var n = p.len;
    while (n > 0) : (n >>= 1) {
        if (n & 1 != 0) h.update(&b) else h.update(p);
    }
    h.final(&a);

    var dp: [64]u8 = undefined;
    h = Sha512.init(.{});
    for (0..p.len) |_| h.update(p);
    h.final(&dp);
    var dsb: [64]u8 = undefined;
    h = Sha512.init(.{});
    for (0..16 + @as(usize, a[0])) |_| h.update(s);
    h.final(&dsb);

    // P and S as the rounds take them: the digests repeated to their
    // lengths.
    var pbuf: [MAX_PASSWORD]u8 = undefined;
    for (0..p.len) |i| pbuf[i] = dp[i % 64];
    const pp = pbuf[0..p.len];
    var sbuf: [16]u8 = undefined;
    for (0..s.len) |i| sbuf[i] = dsb[i % 64];
    const ss = sbuf[0..s.len];

    var c = a;
    for (0..rounds) |i| {
        h = Sha512.init(.{});
        if (i & 1 != 0) h.update(pp) else h.update(&c);
        if (i % 3 != 0) h.update(ss);
        if (i % 7 != 0) h.update(pp);
        if (i & 1 != 0) h.update(&c) else h.update(pp);
        h.final(&c);
    }
    std.crypto.secureZero(u8, &pbuf);
    std.crypto.secureZero(u8, &dp);
    return c;
}

// yescrypt.

const RW: u32 = 0x002;
const RW_FLAVOR_MASK: u32 = 0x3fc;
/// Rounds 6, gather 4, simple 2, S-boxes of 12 KiB: the only flavor of
/// the read-write mode libxcrypt computes.
const RW_DEFAULT_FLAVOR: u32 = 0x004 | 0x010 | 0x020 | 0x080;
const PREHASH: u32 = 0x10000000;

const PWX_SIMPLE = 2;
const PWX_GATHER = 4;
const PWX_ROUNDS = 6;
const S_WIDTH = 8;
const PWX_WORDS = PWX_GATHER * PWX_SIMPLE * 2;
const S_BYTES = 3 * (1 << S_WIDTH) * PWX_SIMPLE * 8;
const S_WORDS = S_BYTES / 4;
const S_MASK: u32 = ((1 << S_WIDTH) - 1) * PWX_SIMPLE * 8;

const Params = struct {
    flags: u32 = 0,
    n: u64 = 0,
    r: u32 = 0,
    p: u32 = 1,
    t: u32 = 0,
};

/// A number as yescrypt's settings write one: a variable count of
/// characters, the first saying how many follow.
fn decodeUint32(src: []const u8, at: *usize, min: u32) ?u32 {
    if (at.* >= src.len) return null;
    var c = atoi64(src[at.*]);
    at.* += 1;
    if (c > 63) return null;
    var start: u32 = 0;
    var end: u32 = 47;
    var chars: u32 = 1;
    var bits: u6 = 0;
    var dst: u64 = min;
    while (c > end) {
        dst += @as(u64, end + 1 - start) << bits;
        start = end + 1;
        end = start + (62 - end) / 2;
        chars += 1;
        bits += 6;
    }
    dst += @as(u64, c - start) << bits;
    while (chars > 1) : (chars -= 1) {
        if (at.* >= src.len) return null;
        c = atoi64(src[at.*]);
        at.* += 1;
        if (c > 63) return null;
        bits -= 6;
        dst += @as(u64, c) << bits;
    }
    return std.math.cast(u32, dst);
}

/// yescrypt's salt text to bytes (little-endian groups of six bits); null
/// for one that does not decode whole.
fn decode64(out: []u8, src: []const u8) ?[]u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        var value: u32 = 0;
        var bits: u5 = 0;
        while (i < src.len) {
            const c = atoi64(src[i]);
            if (c > 63) return null;
            i += 1;
            value |= c << bits;
            bits += 6;
            if (bits >= 24) break;
        }
        if (bits < 12) return null;
        while (true) {
            if (n == out.len) return null;
            out[n] = @truncate(value);
            n += 1;
            value >>= 8;
            bits -= 8;
            if (bits < 8) {
                if (value != 0) return null;
                break;
            }
        }
    }
    return out[0..n];
}

fn encode64(out: []u8, src: []const u8) []u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        var value: u32 = 0;
        var bits: u32 = 0;
        while (true) {
            value |= @as(u32, src[i]) << @intCast(bits);
            i += 1;
            bits += 8;
            if (bits >= 24 or i >= src.len) break;
        }
        var b: u32 = 0;
        while (b < bits) : (b += 6) {
            out[n] = itoa64[value & 63];
            n += 1;
            value >>= 6;
        }
    }
    return out[0..n];
}

fn verifyYescrypt(gpa: std.mem.Allocator, password: []const u8, stored: []const u8) !bool {
    var text: [43]u8 = undefined;
    const want = (try yescryptText(gpa, password, stored, &text)) orelse return false;
    return ctEql(&text, want);
}

/// The hash `password` gives with the settings and salt of `stored` (a
/// whole yescrypt field), as its 43 characters into `out`; and the
/// stored hash, to hold it to. Null where the settings are not taken.
fn yescryptText(gpa: std.mem.Allocator, password: []const u8, stored: []const u8, out: *[43]u8) !?[]const u8 {
    var at: usize = 3;
    var params: Params = .{};
    const flavor = decodeUint32(stored, &at, 0) orelse return null;
    if (flavor < RW) return null; // scrypt itself and the WORM mode: not what Debian writes
    if (flavor > RW + (RW_FLAVOR_MASK >> 2)) return null;
    params.flags = RW + ((flavor - RW) << 2);
    const n_log2 = decodeUint32(stored, &at, 1) orelse return null;
    if (n_log2 > 63) return null;
    params.n = @as(u64, 1) << @intCast(n_log2);
    params.r = decodeUint32(stored, &at, 1) orelse return null;
    if (at < stored.len and stored[at] != '$') {
        const have = decodeUint32(stored, &at, 1) orelse return null;
        if (have & 1 != 0) params.p = decodeUint32(stored, &at, 2) orelse return null;
        if (have & 2 != 0) params.t = decodeUint32(stored, &at, 1) orelse return null;
        if (have & 4 != 0) return null; // upgrades: libxcrypt refuses them too
        if (have & 8 != 0) return null; // a ROM: none is kept
        if (have & ~@as(u32, 15) != 0) return null;
    }
    if (at >= stored.len or stored[at] != '$') return null;
    at += 1;
    const salt_end = std.mem.lastIndexOfScalar(u8, stored, '$') orelse return null;
    if (salt_end < at) return null;
    var salt_buf: [64]u8 = undefined;
    const salt = decode64(&salt_buf, stored[at..salt_end]) orelse return null;
    const want = stored[salt_end + 1 ..];
    if (want.len != 43) return null;

    var hash: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &hash);
    try kdf(gpa, password, salt, params, &hash);
    _ = encode64(out, &hash);
    return want;
}

/// Debian's default settings: yescrypt, `YESCRYPT_COST_FACTOR` 5 (16 MiB).
const YESCRYPT_DEFAULT = "$y$j9T$";
/// The length of a hash `makeYescrypt` writes: the settings, a salt of 16
/// bytes (22 characters), `$` and the hash.
pub const YESCRYPT_LEN = YESCRYPT_DEFAULT.len + 22 + 1 + 43;

/// The `/etc/shadow` field for `password`, as Debian 13's `passwd` and
/// `chpasswd` write it with their defaults, with the salt `salt` (16
/// random bytes, the caller's), into `buf`.
pub fn makeYescrypt(gpa: std.mem.Allocator, password: []const u8, salt: *const [16]u8, buf: *[YESCRYPT_LEN]u8) ![]const u8 {
    if (password.len > MAX_PASSWORD) return error.TooLong;
    const s = YESCRYPT_DEFAULT.len;
    @memcpy(buf[0..s], YESCRYPT_DEFAULT);
    _ = encode64(buf[s..][0..22], salt);
    buf[s + 22] = '$';
    @memset(buf[s + 23 ..], '.');
    var text: [43]u8 = undefined;
    defer std.crypto.secureZero(u8, &text);
    _ = (try yescryptText(gpa, password, buf, &text)) orelse unreachable;
    @memcpy(buf[s + 23 ..], &text);
    return buf;
}

fn salsa20(b: *[16]u32, rounds: u32) void {
    var x: [16]u32 = undefined;
    for (0..16) |i| x[i * 5 % 16] = b[i];
    var i: u32 = 0;
    while (i < rounds) : (i += 2) {
        quarter(&x, 4, 0, 12, 8);
        quarter(&x, 9, 5, 1, 13);
        quarter(&x, 14, 10, 6, 2);
        quarter(&x, 3, 15, 11, 7);
        quarter(&x, 1, 0, 3, 2);
        quarter(&x, 6, 5, 4, 7);
        quarter(&x, 11, 10, 9, 8);
        quarter(&x, 12, 15, 14, 13);
    }
    for (0..16) |j| b[j] +%= x[j * 5 % 16];
}

/// One of Salsa20's quarter-rounds, as the reference writes it:
/// `x[a] ^= R(x[b]+x[c], 7); x[d] ^= R(x[a]+x[b], 9); ...`.
inline fn quarter(x: *[16]u32, a: usize, b: usize, c: usize, d: usize) void {
    x[a] ^= std.math.rotl(u32, x[b] +% x[c], 7);
    x[d] ^= std.math.rotl(u32, x[a] +% x[b], 9);
    x[c] ^= std.math.rotl(u32, x[d] +% x[a], 13);
    x[b] ^= std.math.rotl(u32, x[c] +% x[d], 18);
}

fn blk(s: []u32, i: usize) *[16]u32 {
    return s[i * 16 ..][0..16];
}

fn blkxor(dst: []u32, src: []const u32) void {
    for (dst, src) |*d, v| d.* ^= v;
}

fn blockmixSalsa8(b: []u32, y: []u32, r: usize) void {
    var x: [16]u32 = blk(b, 2 * r - 1).*;
    for (0..2 * r) |i| {
        blkxor(&x, blk(b, i));
        salsa20(&x, 8);
        blk(y, i).* = x;
    }
    for (0..r) |i| blk(b, i).* = blk(y, i * 2).*;
    for (0..r) |i| blk(b, i + r).* = blk(y, i * 2 + 1).*;
}

const Pwx = struct {
    s: []u32,
    // The three S-boxes, as offsets in words into `s`.
    s0: usize = 0,
    s1: usize = 0,
    s2: usize = 0,
    w: usize = 0,
};

fn pwxform(x: *[PWX_WORDS]u32, ctx: *Pwx) void {
    const s = ctx.s;
    var w = ctx.w;
    for (0..PWX_ROUNDS) |i| {
        for (0..PWX_GATHER) |j| {
            const xl = x[j * 4];
            const xh = x[j * 4 + 1];
            const p0 = ctx.s0 + (xl & S_MASK) / 4;
            const p1 = ctx.s1 + (xh & S_MASK) / 4;
            for (0..PWX_SIMPLE) |k| {
                const s0 = @as(u64, s[p0 + 2 * k + 1]) << 32 | s[p0 + 2 * k];
                const s1 = @as(u64, s[p1 + 2 * k + 1]) << 32 | s[p1 + 2 * k];
                const lo = x[j * 4 + 2 * k];
                const hi = x[j * 4 + 2 * k + 1];
                var v = @as(u64, hi) * lo;
                v +%= s0;
                v ^= s1;
                x[j * 4 + 2 * k] = @truncate(v);
                x[j * 4 + 2 * k + 1] = @truncate(v >> 32);
                if (i != 0 and i != PWX_ROUNDS - 1) {
                    s[ctx.s2 + 2 * w] = @truncate(v);
                    s[ctx.s2 + 2 * w + 1] = @truncate(v >> 32);
                    w += 1;
                }
            }
        }
    }
    const s0 = ctx.s0;
    const s1 = ctx.s1;
    ctx.s0 = ctx.s2;
    ctx.s1 = s0;
    ctx.s2 = s1;
    ctx.w = w & ((1 << S_WIDTH) * PWX_SIMPLE - 1);
}

fn blockmixPwxform(b: []u32, ctx: *Pwx, r: usize) void {
    const r1 = 128 * r / (PWX_WORDS * 4);
    var x: [PWX_WORDS]u32 = b[(r1 - 1) * PWX_WORDS ..][0..PWX_WORDS].*;
    for (0..r1) |i| {
        const bi = b[i * PWX_WORDS ..][0..PWX_WORDS];
        if (r1 > 1) blkxor(&x, bi);
        pwxform(&x, ctx);
        bi.* = x;
    }
    var i = (r1 - 1) * PWX_WORDS * 4 / 64;
    salsa20(blk(b, i), 2);
    i += 1;
    while (i < 2 * r) : (i += 1) {
        blkxor(blk(b, i), blk(b, i - 1));
        salsa20(blk(b, i), 2);
    }
}

fn integerify(b: []const u32, r: usize) u64 {
    const x = b[(2 * r - 1) * 16 ..];
    return @as(u64, x[13]) << 32 | x[0];
}

fn p2floor(v: u64) u64 {
    var x = v;
    while (x & (x - 1) != 0) x &= x - 1;
    return x;
}

fn wrap(x: u64, i: u64) u64 {
    const n = p2floor(i);
    return (x & (n - 1)) + (i - n);
}

fn smix1(b: []u32, r: usize, n: u64, rw: bool, v: []u32, xy: []u32, ctx: ?*Pwx) void {
    const s = 32 * r;
    const x = xy[0..s];
    const y = xy[s..];
    for (0..2 * r) |k| {
        for (0..16) |i| x[k * 16 + i] = b[k * 16 + (i * 5 % 16)];
    }
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        @memcpy(v[i * s ..][0..s], x);
        if (rw and i > 1) {
            const j = wrap(integerify(x, r), i);
            blkxor(x, v[j * s ..][0..s]);
        }
        if (ctx) |c| blockmixPwxform(x, c, r) else blockmixSalsa8(x, y, r);
    }
    for (0..2 * r) |k| {
        for (0..16) |idx| b[k * 16 + (idx * 5 % 16)] = x[k * 16 + idx];
    }
}

fn smix2(b: []u32, r: usize, n: u64, nloop: u64, rw: bool, v: []u32, xy: []u32, ctx: ?*Pwx) void {
    const s = 32 * r;
    const x = xy[0..s];
    const y = xy[s..];
    for (0..2 * r) |k| {
        for (0..16) |i| x[k * 16 + i] = b[k * 16 + (i * 5 % 16)];
    }
    var i: u64 = 0;
    while (i < nloop) : (i += 1) {
        const j = integerify(x, r) & (n - 1);
        blkxor(x, v[j * s ..][0..s]);
        if (rw) @memcpy(v[j * s ..][0..s], x);
        if (ctx) |c| blockmixPwxform(x, c, r) else blockmixSalsa8(x, y, r);
    }
    for (0..2 * r) |k| {
        for (0..16) |idx| b[k * 16 + (idx * 5 % 16)] = x[k * 16 + idx];
    }
}

fn smix(b: []u32, r: usize, n: u64, p: u32, t: u32, rw: bool, v: []u32, xy: []u32, ctxs: []Pwx, passwd: *[32]u8) void {
    const s = 32 * r;
    var nchunk = n / p;
    var nloop_all = nchunk;
    if (rw) {
        if (t <= 1) {
            if (t != 0) nloop_all *= 2;
            nloop_all = (nloop_all + 2) / 3;
        } else {
            nloop_all *= t - 1;
        }
    } else if (t != 0) {
        if (t == 1) nloop_all += (nloop_all + 1) / 2;
        nloop_all *= t;
    }
    var nloop_rw: u64 = if (rw) nloop_all / p else 0;
    nchunk &= ~@as(u64, 1);
    nloop_all = (nloop_all + 1) & ~@as(u64, 1);
    nloop_rw = (nloop_rw + 1) & ~@as(u64, 1);

    var vchunk: u64 = 0;
    for (0..p) |i| {
        const np = if (i < p - 1) nchunk else n - vchunk;
        const bp = b[i * s ..][0..s];
        const vp = v[vchunk * s ..];
        var ctx: ?*Pwx = null;
        if (rw) {
            const c = &ctxs[i];
            ctx = c;
            smix1(bp, 1, S_BYTES / 128, false, c.s, xy, null);
            c.s2 = 0;
            c.s1 = c.s2 + (1 << S_WIDTH) * PWX_SIMPLE * 2;
            c.s0 = c.s1 + (1 << S_WIDTH) * PWX_SIMPLE * 2;
            c.w = 0;
            if (i == 0) {
                var out: [32]u8 = undefined;
                HmacSha256.create(&out, passwd, std.mem.sliceAsBytes(bp[s - 16 ..][0..16]));
                passwd.* = out;
            }
        }
        smix1(bp, r, np, rw, vp, xy, ctx);
        smix2(bp, r, p2floor(np), nloop_rw, rw, vp, xy, ctx);
        vchunk += nchunk;
    }
    for (0..p) |i| {
        const bp = b[i * s ..][0..s];
        smix2(bp, r, n, nloop_all - nloop_rw, false, v, xy, if (rw) &ctxs[i] else null);
    }
}

/// yescrypt's key derivation (`yescrypt_kdf_body`), read-write mode,
/// 32 bytes out.
fn kdfBody(gpa: std.mem.Allocator, password: []const u8, salt: []const u8, flags: u32, n: u64, r: u32, p: u32, t: u32, out: *[32]u8) !void {
    if (flags & RW == 0) return error.Unsupported;
    if (flags & ~(PREHASH | RW | RW_FLAVOR_MASK) != 0) return error.Unsupported;
    if (flags & RW_FLAVOR_MASK != RW_DEFAULT_FLAVOR) return error.Unsupported;
    if (@as(u64, r) * p >= 1 << 30) return error.Unsupported;
    if (n & (n - 1) != 0 or n <= 1 or r < 1 or p < 1) return error.Unsupported;
    if (n / p <= 1) return error.Unsupported;
    const v_bytes = std.math.mul(u64, 128 * @as(u64, r), n) catch return error.Unsupported;
    if (v_bytes > YESCRYPT_MAX_BYTES) return error.Unsupported;
    if (@as(u64, p) * S_BYTES > YESCRYPT_MAX_BYTES) return error.Unsupported;
    if (n > std.math.maxInt(u64) / (@as(u64, t) + 1)) return error.Unsupported;

    const v = try gpa.alloc(u32, @intCast(v_bytes / 4));
    defer gpa.free(v);
    const b = try gpa.alloc(u32, 32 * @as(usize, r) * p);
    defer {
        std.crypto.secureZero(u32, b);
        gpa.free(b);
    }
    const xy = try gpa.alloc(u32, 64 * @as(usize, r));
    defer gpa.free(xy);
    const sboxes = try gpa.alloc(u32, S_WORDS * @as(usize, p));
    defer gpa.free(sboxes);
    const ctxs = try gpa.alloc(Pwx, p);
    defer gpa.free(ctxs);
    for (ctxs, 0..) |*c, i| c.* = .{ .s = sboxes[i * S_WORDS ..][0..S_WORDS] };

    var sha: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &sha);
    const key: []const u8 = if (flags & PREHASH != 0) "yescrypt-prehash" else "yescrypt";
    HmacSha256.create(&sha, password, key);
    try std.crypto.pwhash.pbkdf2(std.mem.sliceAsBytes(b), &sha, salt, 1, HmacSha256);
    sha = std.mem.sliceAsBytes(b)[0..32].*;
    smix(b, r, n, p, t, true, v, xy, ctxs, &sha);
    try std.crypto.pwhash.pbkdf2(out, &sha, std.mem.sliceAsBytes(b), 1, HmacSha256);
    if (flags & PREHASH == 0) {
        var client: [32]u8 = undefined;
        HmacSha256.create(&client, "Client Key", out);
        Sha256.hash(&client, out, .{});
    }
}

/// `yescrypt_kdf`: the body, after a smaller run of it whose result is the
/// password where the memory asked for is large.
fn kdf(gpa: std.mem.Allocator, password: []const u8, salt: []const u8, params: Params, out: *[32]u8) !void {
    var pw = password;
    var dk: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &dk);
    if (params.p >= 1 and params.n / params.p >= 0x100 and params.n / params.p * params.r >= 0x20000) {
        try kdfBody(gpa, password, salt, params.flags | PREHASH, params.n >> 6, params.r, params.p, 0, &dk);
        pw = &dk;
    }
    try kdfBody(gpa, pw, salt, params.flags, params.n, params.r, params.p, params.t, out);
}

// The account files.

/// The fields of a line of `/etc/passwd`.
pub const Passwd = struct {
    name: []const u8,
    password: []const u8,
    uid: u32,
    gid: u32,
    gecos: []const u8,
    home: []const u8,
    shell: []const u8,
};

/// The line for `name` in `text` (`/etc/passwd`), if there is a whole one.
pub fn findPasswd(text: []const u8, name: []const u8) ?Passwd {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f: [7][]const u8 = undefined;
        if (!fields(line, &f)) continue;
        if (!std.mem.eql(u8, f[0], name)) continue;
        return .{
            .name = f[0],
            .password = f[1],
            .uid = std.fmt.parseInt(u32, f[2], 10) catch return null,
            .gid = std.fmt.parseInt(u32, f[3], 10) catch return null,
            .gecos = f[4],
            .home = f[5],
            .shell = f[6],
        };
    }
    return null;
}

/// The fields of a line of `/etc/shadow` that a login asks.
pub const Shadow = struct {
    hash: []const u8,
    /// The day (since 1970-01-01) the account ends on; null for never.
    expire: ?u64,
};

pub fn findShadow(text: []const u8, name: []const u8) ?Shadow {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f: [9][]const u8 = undefined;
        if (!fields(line, &f)) continue;
        if (!std.mem.eql(u8, f[0], name)) continue;
        return .{
            .hash = f[1],
            .expire = if (f[7].len == 0) null else std.fmt.parseInt(u64, f[7], 10) catch 0,
        };
    }
    return null;
}

/// The groups of `/etc/group` (`text`) that list `name` as a member,
/// into `out`; how many.
pub fn memberOf(text: []const u8, name: []const u8, out: []u32) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f: [4][]const u8 = undefined;
        if (!fields(line, &f)) continue;
        const gid = std.fmt.parseInt(u32, f[2], 10) catch continue;
        var members = std.mem.splitScalar(u8, f[3], ',');
        while (members.next()) |m| {
            if (!std.mem.eql(u8, m, name)) continue;
            if (n < out.len and std.mem.indexOfScalar(u32, out[0..n], gid) == null) {
                out[n] = gid;
                n += 1;
            }
            break;
        }
    }
    return n;
}

/// `line` split at `:` into exactly `out.len` fields; false for a line
/// with another count (a comment, a blank line, a damaged one).
fn fields(line: []const u8, out: [][]const u8) bool {
    const l = std.mem.trimEnd(u8, line, "\r");
    if (l.len == 0 or l[0] == '#') return false;
    var it = std.mem.splitScalar(u8, l, ':');
    var n: usize = 0;
    while (it.next()) |f| {
        if (n == out.len) return false;
        out[n] = f;
        n += 1;
    }
    return n == out.len;
}

/// A name a login takes: what `useradd` allows (Debian's
/// `NAME_REGEX` is wider; a name with `:` or a newline never is one).
pub fn isUserName(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    if (s[0] == '-') return false;
    for (s) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
        '$' => {},
        else => return false,
    };
    return true;
}

// The account files written: a password set, and one system's accounts
// carried into another's files. Each returns new text, made with `gpa`
// (an arena's, as its callers use it); what it was given stays as it was.

/// A field a password can match: a hash, not empty, locked (`!`, `*`) or
/// pointing elsewhere (`x`).
pub fn isHash(field: []const u8) bool {
    return field.len > 1 and field[0] == '$';
}

/// Whether `name` has an account (in `passwd`) with no password set at
/// all, as opposed to a locked one: `x` in `/etc/passwd` and no line in
/// `/etc/shadow` (`shadow`), or an empty field. (An empty field lets
/// anyone in without one where Linux's PAM is set up with `nullok`, and
/// is never written here.)
pub fn noPassword(passwd: []const u8, shadow: []const u8, name: []const u8) bool {
    const p = findPasswd(passwd, name) orelse return false;
    if (p.password.len == 0) return true;
    if (!std.mem.eql(u8, p.password, "x")) return false;
    const s = findShadow(shadow, name) orelse return true;
    return s.hash.len == 0;
}

/// The three account files, as text.
pub const Files = struct {
    passwd: []const u8 = "",
    shadow: []const u8 = "",
    group: []const u8 = "",
};

/// `files` with `hash` as the password of `name` (who must be in
/// `files.passwd`): `x` in its `/etc/passwd` line, the hash in its
/// `/etc/shadow` line with `today` (days since 1970) as the day it was
/// changed, or a new line with Debian's defaults where it had none.
pub fn setPassword(gpa: std.mem.Allocator, files: Files, name: []const u8, hash: []const u8, today: u64) !Files {
    var day_buf: [20]u8 = undefined;
    const day = std.fmt.bufPrint(&day_buf, "{d}", .{today}) catch unreachable;
    var passwd: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, files.passwd, '\n');
    while (lines.next()) |line| {
        var f: [7][]const u8 = undefined;
        if (fields(line, &f) and std.mem.eql(u8, f[0], name)) {
            f[1] = "x";
            try joinLine(gpa, &passwd, &f);
        } else try addLine(gpa, &passwd, line);
    }
    var shadow: std.ArrayList(u8) = .empty;
    var found = false;
    lines = std.mem.splitScalar(u8, files.shadow, '\n');
    while (lines.next()) |line| {
        var f: [9][]const u8 = undefined;
        if (fields(line, &f) and std.mem.eql(u8, f[0], name)) {
            f[1] = hash;
            f[2] = day;
            try joinLine(gpa, &shadow, &f);
            found = true;
        } else try addLine(gpa, &shadow, line);
    }
    if (!found) {
        var f = [9][]const u8{ name, hash, day, "0", "99999", "7", "", "", "" };
        try joinLine(gpa, &shadow, &f);
    }
    return .{ .passwd = try passwd.toOwnedSlice(gpa), .shadow = try shadow.toOwnedSlice(gpa), .group = files.group };
}

/// The accounts of `mine` carried into `theirs` (another system's files,
/// a userland's tree's): theirs are kept, with what mine has added.
///
/// - An account of mine that theirs lacks (by name) is added, with its
///   `/etc/shadow` line; a group of mine theirs lacks is added, and a
///   group both have gets the members of mine it lacks.
/// - An account both have keeps theirs, but where theirs has no hash a
///   password can match (Debian's `root:*`, never set) it takes mine's
///   password: the hash where mine has one, and none set (`x`, no
///   `/etc/shadow` line) where mine has none, so the console's login asks
///   for one to be chosen. A locked password of mine stays theirs.
///
/// Names, user and group IDs, homes and shells are theirs where both
/// have the name; an ID both use for different names is not looked at.
pub fn carry(gpa: std.mem.Allocator, mine: Files, theirs: Files) !Files {
    var passwd: std.ArrayList(u8) = .empty;
    var shadow: std.ArrayList(u8) = .empty;
    var group: std.ArrayList(u8) = .empty;

    var lines = std.mem.splitScalar(u8, theirs.passwd, '\n');
    while (lines.next()) |line| {
        var f: [7][]const u8 = undefined;
        if (fields(line, &f) and takesMine(mine, theirs, f[0])) {
            f[1] = "x";
            try joinLine(gpa, &passwd, &f);
        } else try addLine(gpa, &passwd, line);
    }
    lines = std.mem.splitScalar(u8, mine.passwd, '\n');
    while (lines.next()) |line| {
        var f: [7][]const u8 = undefined;
        if (!fields(line, &f) or findPasswd(theirs.passwd, f[0]) != null) continue;
        if (f[1].len == 0) f[1] = "x"; // none set, never written empty
        try joinLine(gpa, &passwd, &f);
    }

    lines = std.mem.splitScalar(u8, theirs.shadow, '\n');
    while (lines.next()) |line| {
        var f: [9][]const u8 = undefined;
        if (fields(line, &f) and takesMine(mine, theirs, f[0])) {
            const m = findShadow(mine.shadow, f[0]) orelse continue; // none set: no line
            if (!isHash(m.hash)) continue;
            f[1] = m.hash;
            try joinLine(gpa, &shadow, &f);
        } else try addLine(gpa, &shadow, line);
    }
    lines = std.mem.splitScalar(u8, mine.shadow, '\n');
    while (lines.next()) |line| {
        var f: [9][]const u8 = undefined;
        if (!fields(line, &f) or findShadow(theirs.shadow, f[0]) != null) continue;
        if (f[1].len == 0) continue; // none set: no line
        const theirs_has = findPasswd(theirs.passwd, f[0]) != null;
        if (theirs_has and !(takesMine(mine, theirs, f[0]) and isHash(f[1]))) continue;
        if (!theirs_has and findPasswd(mine.passwd, f[0]) == null) continue;
        try addLine(gpa, &shadow, line);
    }

    lines = std.mem.splitScalar(u8, theirs.group, '\n');
    while (lines.next()) |line| {
        var f: [4][]const u8 = undefined;
        const m = if (fields(line, &f)) findGroupMembers(mine.group, f[0]) else null;
        if (m == null) {
            try addLine(gpa, &group, line);
            continue;
        }
        var members: std.ArrayList(u8) = .empty;
        try members.appendSlice(gpa, f[3]);
        var it = std.mem.splitScalar(u8, m.?, ',');
        while (it.next()) |name| {
            if (name.len == 0 or listed(f[3], name)) continue;
            if (members.items.len != 0) try members.append(gpa, ',');
            try members.appendSlice(gpa, name);
        }
        f[3] = members.items;
        try joinLine(gpa, &group, &f);
    }
    lines = std.mem.splitScalar(u8, mine.group, '\n');
    while (lines.next()) |line| {
        var f: [4][]const u8 = undefined;
        if (!fields(line, &f) or findGroupMembers(theirs.group, f[0]) != null) continue;
        try addLine(gpa, &group, line);
    }
    return .{ .passwd = try passwd.toOwnedSlice(gpa), .shadow = try shadow.toOwnedSlice(gpa), .group = try group.toOwnedSlice(gpa) };
}

/// Whether the account `name`, which both have, takes mine's password:
/// theirs has none a password can match, and mine has a hash or none set.
fn takesMine(mine: Files, theirs: Files, name: []const u8) bool {
    const m = findPasswd(mine.passwd, name) orelse return false;
    const t = findPasswd(theirs.passwd, name) orelse return false;
    if (isHash(t.password)) return false;
    // Their `/etc/shadow` counts only where its `/etc/passwd` says so.
    if (std.mem.eql(u8, t.password, "x")) {
        if (findShadow(theirs.shadow, name)) |s| if (isHash(s.hash)) return false;
    }
    if (noPassword(mine.passwd, mine.shadow, name)) return true;
    if (isHash(m.password)) return false; // a hash in /etc/passwd itself: not carried
    const s = findShadow(mine.shadow, name) orelse return false;
    return isHash(s.hash);
}

/// The members of the group `name` in `text` (`/etc/group`), if it is
/// there.
fn findGroupMembers(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f: [4][]const u8 = undefined;
        if (fields(line, &f) and std.mem.eql(u8, f[0], name)) return f[3];
    }
    return null;
}

fn listed(members: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, members, ',');
    while (it.next()) |m| if (std.mem.eql(u8, m, name)) return true;
    return false;
}

/// `line` and a newline, unless it is the empty piece after the last
/// newline.
fn addLine(gpa: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    if (line.len == 0) return;
    try out.appendSlice(gpa, line);
    try out.append(gpa, '\n');
}

fn joinLine(gpa: std.mem.Allocator, out: *std.ArrayList(u8), f: []const []const u8) !void {
    for (f, 0..) |field, i| {
        if (i != 0) try out.append(gpa, ':');
        try out.appendSlice(gpa, field);
    }
    try out.append(gpa, '\n');
}
