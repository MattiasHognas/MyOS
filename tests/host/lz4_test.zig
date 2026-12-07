//! Host tests for the kernel's LZ4 decoder (`src/kernel/fs/lz4.zig`) and
//! the compressor `tools/mkerofs` writes with (`tools/mkerofs/lz4.zig`):
//! blocks the LZ4 project's own `lz4` made (fast and high compression)
//! decode to their text; blocks written by hand for each part of the
//! format (literal and match lengths at 14, 15 and past 255, overlapping
//! matches, the 64 KiB distance, an empty block); the stream stopped at
//! every point and taken up again gives the same bytes; damaged blocks
//! (offset 0, before the start, lengths off the input, cut short) are
//! errors; and with a fixed seed, blocks cut, bytes changed and random
//! bytes never read or write out of bounds, never hang, and never give
//! more than was asked.

const std = @import("std");
const erofs = @import("erofs");
const mkerofs = @import("mkerofs");
const fixtures = @import("lz4_fixtures");
const lz4 = erofs.lz4;
const enc = mkerofs.lz4;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

var window: [lz4.WINDOW]u8 = undefined;

/// The one block of an LZ4 frame (`lz4_Frame_format.md`): magic, the
/// flags byte, the block descriptor, the content size if the flags say,
/// the header checksum, then the block's size (top bit: stored as it is)
/// and its bytes.
fn frameBlock(frame: []const u8) ![]const u8 {
    if (std.mem.readInt(u32, frame[0..4], .little) != 0x184D2204) return error.NotFrame;
    const flg = frame[4];
    var at: usize = 6 + @as(usize, if (flg & 0x08 != 0) 8 else 0) + 1;
    const size = std.mem.readInt(u32, frame[at..][0..4], .little);
    at += 4;
    if (size & 0x8000_0000 != 0) return error.Stored;
    return frame[at..][0..size];
}

/// Decode `block` (whose text is `n` bytes) whole.
fn decoded(block: []const u8, n: usize) ![]u8 {
    const out = try gpa.alloc(u8, n);
    errdefer gpa.free(out);
    try lz4.decodeAll(block, out, &window);
    return out;
}

test "blocks the lz4 tool made, fast and high compression, decode to their text" {
    for ([_][]const u8{ fixtures.text_lz4, fixtures.text_hc_lz4 }) |frame| {
        const block = try frameBlock(frame);
        try expect(block.len < fixtures.text.len / 4);
        const out = try decoded(block, fixtures.text.len);
        defer gpa.free(out);
        try expectEqualSlices(u8, fixtures.text, out);
        // One byte too few or too many asked for: not the block's size.
        const short = try gpa.alloc(u8, fixtures.text.len - 1);
        defer gpa.free(short);
        try expectError(error.Damaged, lz4.decodeAll(block, short, &window));
        const long = try gpa.alloc(u8, fixtures.text.len + 1);
        defer gpa.free(long);
        try expectError(error.Damaged, lz4.decodeAll(block, long, &window));
    }
}

/// Decode `block` stopping every `step` bytes (and once at each limit
/// given), copying out of the window as `erofs.zig` does.
fn stepped(block: []const u8, out: []u8, step: u64) !void {
    var s: lz4.Stream = .{};
    const src: lz4.Slice = .{ .bytes = block };
    var done: u64 = 0;
    while (done < out.len) {
        if (s.phase == .end) return error.Short;
        try s.run(&src, &window, @min(out.len, s.out + step));
        lz4.copyOut(&window, done, out[@intCast(done)..@intCast(s.out)]);
        done = s.out;
    }
}

test "stopped anywhere and taken up again, a stream gives the same bytes" {
    const block = try frameBlock(fixtures.text_hc_lz4);
    const out = try gpa.alloc(u8, fixtures.text.len);
    defer gpa.free(out);
    for ([_]u64{ 1, 2, 3, 7, 13, 64, 255, 256, 1000, 4096, 5000, 32768 }) |step| {
        @memset(out, 0xAA);
        try stepped(block, out, step);
        try expectEqualSlices(u8, fixtures.text, out);
    }
    // A part from the middle: decoded up to it, the rest left.
    var s: lz4.Stream = .{};
    const src: lz4.Slice = .{ .bytes = block };
    try s.run(&src, &window, 10_000);
    try expectEqual(@as(u64, 10_000), s.out);
    var piece: [100]u8 = undefined;
    lz4.copyOut(&window, 9_900, &piece);
    try expectEqualSlices(u8, fixtures.text[9_900..10_000], &piece);
    try expect(s.phase != .end and s.in < block.len);
}

test "blocks by hand: lengths at 14, 15, 270, matches overlapping and 65535 back, an empty block" {
    // An empty block: one token of nothing.
    var none: [0]u8 = .{};
    try lz4.decodeAll(&.{0x00}, &none, &window);
    // Literals only, of 14 and 15 (15 needs a length byte of 0) and 270.
    for ([_]usize{ 0, 1, 14, 15, 16, 269, 270, 271, 600 }) |n| {
        var block: std.ArrayList(u8) = .empty;
        defer block.deinit(gpa);
        try block.append(gpa, @as(u8, @intCast(@min(n, 15))) << 4);
        if (n >= 15) {
            var left = n - 15;
            while (left >= 255) : (left -= 255) try block.append(gpa, 255);
            try block.append(gpa, @intCast(left));
        }
        for (0..n) |i| try block.append(gpa, @truncate(i * 7));
        const out = try decoded(block.items, n);
        defer gpa.free(out);
        for (out, 0..) |b, i| try expectEqual(@as(u8, @truncate(i * 7)), b);
    }
    // "ab", then a match 2 back of 4 + 15 + 3 = 22 bytes (overlapping:
    // "abab..."), then the literals "end".
    const block = [_]u8{ 0x2F, 'a', 'b', 2, 0, 3, 0x30, 'e', 'n', 'd' };
    const out = try decoded(&block, 2 + 22 + 3);
    defer gpa.free(out);
    try expectEqualSlices(u8, "abababababababababababab" ++ "end", out);
    // A match of distance 1: a run of one byte.
    const run = [_]u8{ 0x1F, 'z', 1, 0, 255, 10, 0x00 };
    const zs = try decoded(&run, 1 + 4 + 15 + 255 + 10);
    defer gpa.free(zs);
    try expect(std.mem.allEqual(u8, zs, 'z'));
    // The farthest a match reaches: 65535 back, across the window's wrap.
    const far_n = 65535 + 100;
    var far: std.ArrayList(u8) = .empty;
    defer far.deinit(gpa);
    try far.append(gpa, 0xF0); // 65535 literals, then a match of 4
    var left: usize = 65535 - 15;
    while (left >= 255) : (left -= 255) try far.append(gpa, 255);
    try far.append(gpa, @intCast(left));
    for (0..65535) |i| try far.append(gpa, @truncate(i *% 31 +% (i >> 8)));
    far.items[0] = 0xF0 | 0x0F; // and a match of 4 + 15 + 81 = 100
    try far.appendSlice(gpa, &.{ 0xFF, 0xFF, 81, 0x00 });
    const far_out = try decoded(far.items, far_n);
    defer gpa.free(far_out);
    try expectEqualSlices(u8, far_out[0..100], far_out[65535..]);
}

test "damaged blocks are errors" {
    const out_len = 64;
    const cases = [_][]const u8{
        &.{ 0x10, 'a', 0, 0 }, // offset 0
        &.{ 0x10, 'a', 2, 0 }, // before the start
        &.{ 0x00, 1, 0 }, // a match before any byte
        &.{ 0x50, 'a', 'b' }, // literals off the input
        &.{ 0xF0, 255 }, // a length off the input
        &.{ 0x1F, 'a', 1, 0, 255 }, // a match length off the input
        &.{ 0x10, 'a', 1 }, // half an offset
        &.{}, // nothing at all
    };
    for (cases) |block| {
        var s: lz4.Stream = .{};
        const src: lz4.Slice = .{ .bytes = block };
        const r = s.run(&src, &window, out_len);
        if (r) |_| {
            // Not an error only if the block ended short of the bytes.
            try expect(s.phase == .end and s.out < out_len);
        } else |e| try expectEqual(error.Damaged, e);
    }
}

test "the compressor's blocks decode back, and keep the format's end conditions" {
    var prng = std.Random.DefaultPrng.init(0x1234_5678);
    const r = prng.random();
    const src = try gpa.alloc(u8, 200_000);
    defer gpa.free(src);
    const dst = try gpa.alloc(u8, enc.bound(src.len));
    defer gpa.free(dst);
    const back = try gpa.alloc(u8, src.len);
    defer gpa.free(back);
    for (0..40) |round| {
        const n = r.intRangeAtMost(usize, 0, src.len);
        // Text-like, runs, or noise.
        for (src[0..n], 0..) |*b, i| b.* = switch (round % 3) {
            0 => "the quick brown fox "[(i * 3 + i / 50) % 20],
            1 => if (r.uintLessThan(u8, 8) == 0) r.int(u8) else @truncate(i / 300),
            else => r.int(u8),
        };
        const size = enc.compress(src[0..n], dst).?;
        try lz4.decodeAll(dst[0..size], back[0..n], &window);
        try expectEqualSlices(u8, src[0..n], back[0..n]);
        // Too small a buffer: no block.
        if (size > 1) try expect(enc.compress(src[0..n], dst[0 .. size - 1]) == null);
        // `fit`: the start that fits a block of 4096 bytes decodes back.
        if (n > 0) {
            const f = enc.fit(src[0..n], 4096, 1, dst).?;
            try expect(f.size <= 4096 and f.taken >= 1);
            try lz4.decodeAll(dst[0..f.size], back[0..f.taken], &window);
            try expectEqualSlices(u8, src[0..f.taken], back[0..f.taken]);
        }
    }
}

test "random damage never reads or writes out of bounds, hangs, or gives more than asked" {
    var prng = std.Random.DefaultPrng.init(0xE40F5);
    const r = prng.random();
    const good = try frameBlock(fixtures.text_lz4);
    const block = try gpa.alloc(u8, good.len);
    defer gpa.free(block);
    var out: [30_000]u8 = undefined;
    for (0..3000) |round| {
        @memcpy(block, good);
        var len = block.len;
        switch (round % 4) {
            0 => len = r.uintLessThan(usize, block.len), // cut short
            1 => for (0..r.intRangeAtMost(usize, 1, 8)) |_| {
                block[r.uintLessThan(usize, block.len)] = r.int(u8);
            },
            2 => r.bytes(block), // noise
            else => block[r.uintLessThan(usize, block.len)] ^= @as(u8, 1) << r.int(u3),
        }
        // Stopped at a random limit, in random steps: never past it.
        const limit = r.uintLessThan(u64, out.len);
        var s: lz4.Stream = .{};
        const src: lz4.Slice = .{ .bytes = block[0..len] };
        var steps: usize = 0;
        while (s.out < limit and s.phase != .end) : (steps += 1) {
            s.run(&src, &window, @min(limit, s.out + r.intRangeAtMost(u64, 1, 40_000))) catch break;
            try expect(s.out <= limit and s.in <= len);
            try expect(steps < 100_000);
        }
        // Whole: an error, or exactly the size.
        if (lz4.decodeAll(block[0..len], out[0..fixtures.text.len], &window)) |_| {} else |e| try expectEqual(error.Damaged, e);
    }
}
