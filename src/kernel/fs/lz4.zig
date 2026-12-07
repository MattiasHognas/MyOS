//! LZ4 blocks, decoded: what EROFS's compressed files are made of
//! (`erofs.zig`). The format is the LZ4 block format (`lz4_Block_format.md`
//! of the LZ4 project): sequences, each a token whose high four bits are
//! a count of literals and whose low four bits a match length less 4
//! (15 in either: more bytes follow, each added, while they are 255),
//! the literals, then a match: a two-byte offset back into what was
//! decoded (1 to 65535; 0 is damage) and the length. The last sequence has
//! literals only: the block ends after them.
//!
//! Decoded as a stream that can stop anywhere and go on later: `run`
//! produces bytes up to a limit, stopping in the middle of a literal run
//! or a match if the limit falls there, and keeps where it stopped. What
//! is produced goes into a window of the last 64 KiB (`WINDOW`, every
//! offset reaches into it), from which the caller copies what it wants,
//! so a pcluster that decodes to megabytes is never held whole. Stopping
//! before the end is EROFS's "partial decoding": a file's page needs the
//! extent decoded up to the page's end, not past it.
//!
//! The input is untrusted: every length is checked against what is left
//! of the input before it is copied, every offset against what was
//! decoded, and a length that runs off the input is `error.Damaged`,
//! never a read past it. Input comes from a source (`Source` below) in
//! pieces, so a pcluster is read from the volume's blocks as it is
//! decoded, without a buffer of its size. No allocation, no kernel
//! dependencies: tested on the host (`tests/host/lz4_test.zig`).

const std = @import("std");

/// The window: the largest offset is 65535, so the last 65536 bytes are
/// all a match can reach.
pub const WINDOW = 1 << 16;
const MASK: u64 = WINDOW - 1;
/// The shortest match.
const MIN_MATCH = 4;

pub const Error = error{
    /// The block does not make sense: an offset of 0 or before the
    /// start, a length running off the input.
    Damaged,
    /// The source could not be read.
    Io,
};

/// Input in pieces: a source has a method `at(pos: u64) Error![]const u8`
/// giving the input from byte `pos` on, at least one byte, as far as it
/// likes; an empty slice at the end. The slice need only stay good until
/// the next call. `Slice` is the simplest.
pub const Slice = struct {
    bytes: []const u8,

    pub fn at(s: *const Slice, pos: u64) Error![]const u8 {
        if (pos >= s.bytes.len) return &.{};
        return s.bytes[@intCast(pos)..];
    }
};

/// Where a stream is: in a sequence's literals, its match, between them,
/// or at a token; or past the end.
pub const Phase = enum { token, literals, offset, match, end };

/// A block being decoded. Starts with `.{}` at the input's start and an
/// empty window.
pub const Stream = struct {
    /// Bytes of input taken.
    in: u64 = 0,
    /// Bytes produced.
    out: u64 = 0,
    phase: Phase = .token,
    /// Literals of the current sequence still to copy.
    lit: u64 = 0,
    /// The match length field of the current token (its low four bits).
    code: u8 = 0,
    /// Bytes of the current match still to copy, and how far back.
    match: u64 = 0,
    dist: u64 = 0,

    /// Decode until `limit` bytes have been produced in all, or the block
    /// ends (`phase` is then `.end`, and `out` may be below `limit`).
    /// Each byte goes into `window` at its position modulo `WINDOW`.
    pub fn run(s: *Stream, src: anytype, window: *[WINDOW]u8, limit: u64) Error!void {
        var r: Reader(@TypeOf(src)) = .{ .src = src, .pos = s.in };
        defer s.in = r.pos;
        while (s.out < limit) {
            switch (s.phase) {
                .end => return,
                .token => {
                    // No input left: the block ended after the last
                    // sequence's literals (or is empty).
                    if (!try r.more()) {
                        s.phase = .end;
                        return;
                    }
                    const token = try r.byte();
                    s.lit = try r.length(token >> 4);
                    s.code = token & 0x0F;
                    s.phase = .literals;
                },
                .literals => {
                    while (s.lit > 0 and s.out < limit) {
                        const piece = try r.piece(@min(s.lit, limit - s.out));
                        put(window, s.out, piece);
                        s.out += piece.len;
                        s.lit -= piece.len;
                    }
                    if (s.lit == 0) s.phase = .offset;
                },
                .offset => {
                    // The last sequence: literals and nothing after them.
                    if (!try r.more()) {
                        s.phase = .end;
                        return;
                    }
                    const lo = try r.byte();
                    const hi = try r.byte();
                    const dist = @as(u64, lo) | (@as(u64, hi) << 8);
                    if (dist == 0 or dist > s.out) return error.Damaged;
                    s.dist = dist;
                    s.match = (try r.length(s.code)) + MIN_MATCH;
                    s.phase = .match;
                },
                .match => {
                    const n = @min(s.match, limit - s.out);
                    copyMatch(window, s.out, s.dist, n);
                    s.out += n;
                    s.match -= n;
                    if (s.match == 0) s.phase = .token;
                },
            }
        }
        // At the limit between a sequence's literals and its offset, the
        // phase says so: the next `run` reads the offset.
        if (s.phase == .literals and s.lit == 0) s.phase = .offset;
    }
};

/// Decode all of `src` into `out`, which must come out exactly full:
/// for tests and for blocks small enough to be held whole. `window` is
/// scratch.
pub fn decodeAll(src: []const u8, out: []u8, window: *[WINDOW]u8) Error!void {
    var s: Stream = .{};
    const in: Slice = .{ .bytes = src };
    var done: usize = 0;
    while (true) {
        const before = s.out;
        try s.run(&in, window, @min(out.len + 1, s.out + WINDOW / 2));
        if (s.out > out.len) return error.Damaged;
        copyOut(window, before, out[done..@intCast(s.out)]);
        done = @intCast(s.out);
        if (s.phase == .end) break;
    }
    if (done != out.len) return error.Damaged;
    if (s.in != src.len) return error.Damaged;
}

/// Copy `out.len` bytes produced from position `from` on out of the
/// window (they must be among the last `WINDOW` produced).
pub fn copyOut(window: *const [WINDOW]u8, from: u64, out: []u8) void {
    var done: usize = 0;
    while (done < out.len) {
        const at: usize = @intCast((from + done) & MASK);
        const n = @min(out.len - done, WINDOW - at);
        @memcpy(out[done..][0..n], window[at..][0..n]);
        done += n;
    }
}

fn put(window: *[WINDOW]u8, pos: u64, bytes: []const u8) void {
    var done: usize = 0;
    while (done < bytes.len) {
        const at: usize = @intCast((pos + done) & MASK);
        const n = @min(bytes.len - done, WINDOW - at);
        @memcpy(window[at..][0..n], bytes[done..][0..n]);
        done += n;
    }
}

/// `n` bytes of a match `dist` back (1 to 65535), from position `pos`, one
/// after another as the format has it: a match longer than its distance
/// repeats what it just wrote. Taken in pieces of at most `dist` bytes,
/// none of which reads what it writes, and none wrapping round the
/// window; a piece whose source and destination do not meet in the
/// window is copied at once, else byte by byte (in order, which reads
/// each byte before it is written over).
fn copyMatch(window: *[WINDOW]u8, pos: u64, dist: u64, n: u64) void {
    var done: u64 = 0;
    while (done < n) {
        const d: usize = @intCast((pos + done) & MASK);
        const s: usize = @intCast((pos + done - dist) & MASK);
        const k: usize = @intCast(@min(n - done, WINDOW - d, WINDOW - s, dist));
        if (d + k <= s or s + k <= d) {
            @memcpy(window[d..][0..k], window[s..][0..k]);
        } else {
            for (0..k) |i| window[d + i] = window[s + i];
        }
        done += k;
    }
}

/// The input as a stream of bytes, through a source's pieces.
fn Reader(comptime Src: type) type {
    return struct {
        src: Src,
        pos: u64,
        cur: []const u8 = &.{},

        const R = @This();

        /// Whether there is input left.
        fn more(r: *R) Error!bool {
            if (r.cur.len == 0) r.cur = try r.src.at(r.pos);
            return r.cur.len != 0;
        }

        fn byte(r: *R) Error!u8 {
            if (!try r.more()) return error.Damaged;
            const b = r.cur[0];
            r.cur = r.cur[1..];
            r.pos += 1;
            return b;
        }

        /// Up to `max` bytes (at least one): input that runs out is
        /// damage.
        fn piece(r: *R, max: u64) Error![]const u8 {
            if (!try r.more()) return error.Damaged;
            const n: usize = @intCast(@min(max, r.cur.len));
            const p = r.cur[0..n];
            r.cur = r.cur[n..];
            r.pos += n;
            return p;
        }

        /// A length from a four-bit field and, at 15, the bytes after it.
        /// Each byte is input, so the sum stays far below 2^64.
        fn length(r: *R, field: u8) Error!u64 {
            var n: u64 = field;
            if (field != 15) return n;
            while (true) {
                const b = try r.byte();
                n += b;
                if (b != 255) return n;
            }
        }
    };
}
