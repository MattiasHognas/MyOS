//! An LZ4 block compressor, for the compressed files `tools/mkerofs`
//! makes (`image.zig`), and the tests of the kernel's decoder
//! (`src/kernel/fs/lz4.zig`). Writes the LZ4 block format
//! (`lz4_Block_format.md`) with its end conditions: the last five bytes
//! are literals and the last match starts at least 12 bytes before the
//! end, so that any LZ4 decoder takes what it makes. Greedy, with one
//! candidate a position from a table of 4-byte hashes, as LZ4's fast
//! mode: small and plain rather than tight.
//!
//! `fit` is EROFS's fixed-size output: the longest start of the input
//! whose block fits a given size.

const std = @import("std");

const MIN_MATCH = 4;
/// The last bytes that are always literals, and how far before the end
/// the last match may start.
const LAST_LITERALS = 5;
const MF_LIMIT = 12;
const MAX_DISTANCE = 65535;
const HASH_BITS = 12;

/// The largest block `src` can make: every byte a literal, and the
/// length bytes.
pub fn bound(n: usize) usize {
    return n + n / 255 + 16;
}

/// Compress `src` into `dst`: the block's size, or null if it does not
/// fit `dst`.
pub fn compress(src: []const u8, dst: []u8) ?usize {
    var table: [1 << HASH_BITS]u32 = @splat(std.math.maxInt(u32));
    var w: Writer = .{ .dst = dst };
    var anchor: usize = 0;
    var i: usize = 0;
    if (src.len >= MF_LIMIT + 1) {
        const last_start = src.len - MF_LIMIT;
        while (i < last_start) {
            const h = hash(src[i..][0..4]);
            const c = table[h];
            table[h] = @intCast(i);
            if (c != std.math.maxInt(u32) and i - c <= MAX_DISTANCE and std.mem.eql(u8, src[c..][0..4], src[i..][0..4])) {
                var len: usize = MIN_MATCH;
                const limit = src.len - LAST_LITERALS;
                while (i + len < limit and src[c + len] == src[i + len]) len += 1;
                w.sequence(src[anchor..i], i - c, len) orelse return null;
                i += len;
                anchor = i;
            } else {
                i += 1;
            }
        }
    }
    w.last(src[anchor..]) orelse return null;
    return w.at;
}

/// The longest start of `src` (from `min` bytes on) whose block fits
/// `cap` bytes, with the block left in `dst` (`cap` bytes or more): how
/// much was taken and the block's size, or null if not even `min` bytes
/// fit. A binary search: the length found fits, though a longer one
/// might as well.
pub fn fit(src: []const u8, cap: usize, min: usize, dst: []u8) ?Fit {
    const out = dst[0..@min(cap, dst.len)];
    const m = @min(min, src.len);
    if (compress(src[0..m], out) == null) return null;
    if (compress(src, out)) |n| return .{ .taken = src.len, .size = n };
    var lo = m; // fits
    var hi = src.len; // does not
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (compress(src[0..mid], out) != null) lo = mid else hi = mid;
    }
    // Made again: the last try may have been one that did not fit.
    return .{ .taken = lo, .size = compress(src[0..lo], out).? };
}

pub const Fit = struct { taken: usize, size: usize };

fn hash(b: *const [4]u8) usize {
    const v = std.mem.readInt(u32, b, .little);
    return @intCast((v *% 2654435761) >> (32 - HASH_BITS));
}

const Writer = struct {
    dst: []u8,
    at: usize = 0,

    fn byte(w: *Writer, b: u8) ?void {
        if (w.at >= w.dst.len) return null;
        w.dst[w.at] = b;
        w.at += 1;
    }

    fn length(w: *Writer, n: usize) ?void {
        var left = n;
        while (left >= 255) : (left -= 255) w.byte(255) orelse return null;
        w.byte(@intCast(left)) orelse return null;
    }

    fn bytes(w: *Writer, b: []const u8) ?void {
        if (w.dst.len - w.at < b.len) return null;
        @memcpy(w.dst[w.at..][0..b.len], b);
        w.at += b.len;
    }

    fn sequence(w: *Writer, lit: []const u8, dist: usize, len: usize) ?void {
        const ml = len - MIN_MATCH;
        w.byte(@as(u8, @intCast(@min(lit.len, 15))) << 4 | @as(u8, @intCast(@min(ml, 15)))) orelse return null;
        if (lit.len >= 15) w.length(lit.len - 15) orelse return null;
        w.bytes(lit) orelse return null;
        w.byte(@truncate(dist)) orelse return null;
        w.byte(@truncate(dist >> 8)) orelse return null;
        if (ml >= 15) w.length(ml - 15) orelse return null;
    }

    fn last(w: *Writer, lit: []const u8) ?void {
        w.byte(@as(u8, @intCast(@min(lit.len, 15))) << 4) orelse return null;
        if (lit.len >= 15) w.length(lit.len - 15) orelse return null;
        w.bytes(lit) orelse return null;
    }
};
