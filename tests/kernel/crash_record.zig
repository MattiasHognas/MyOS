//! The record the crash-replay test writes and checks: a program's own
//! invariant on raw blocks, until a filesystem's `fsck` can be the check.
//!
//! A record is two blocks: the first with a magic, a generation and data
//! made from it, the second with more of that data and a CRC-32 of both.
//! There are two slots for it, in different pages, and generation `g`
//! goes to slot `g % 2`, with a `sync` after each (two superblocks taking
//! turns, as the native filesystem's will). The promise checked: after a
//! crash anywhere, some slot holds a whole record, and the newest one is
//! at least the newest whose `sync` had returned. A record torn by the
//! crash (one block new, one old) fails its CRC and is not believed.
//!
//! Used by the test kernel (`main.zig`'s "persist" scenario) and by
//! `tools/crash-replay`. No dependencies.

const std = @import("std");

pub const BLOCK = 512;
pub const RECORD = 2 * BLOCK;
/// The disk blocks of the two slots: between the GPT's entries and the
/// first partition, in pages of their own (eight blocks a page).
pub const SLOT_LBA = [2]u64{ 400, 408 };

const MAGIC = "MYOSREC1";

/// The record of generation `gen`.
pub fn encode(gen: u64, out: *[RECORD]u8) void {
    @memcpy(out[0..8], MAGIC);
    std.mem.writeInt(u64, out[8..16], gen, .little);
    for (out[16 .. RECORD - 4], 16..) |*b, i| b.* = @truncate(gen *% 131 +% i *% 7 +% i / 256);
    std.mem.writeInt(u32, out[RECORD - 4 ..][0..4], std.hash.Crc32.hash(out[0 .. RECORD - 4]), .little);
}

/// The generation of the record in `in`, or null if it is not a whole one.
pub fn decode(in: *const [RECORD]u8) ?u64 {
    if (!std.mem.eql(u8, in[0..8], MAGIC)) return null;
    if (std.mem.readInt(u32, in[RECORD - 4 ..][0..4], .little) != std.hash.Crc32.hash(in[0 .. RECORD - 4])) return null;
    const gen = std.mem.readInt(u64, in[8..16], .little);
    var want: [RECORD]u8 = undefined;
    encode(gen, &want);
    return if (std.mem.eql(u8, in, &want)) gen else null;
}

/// The slot generation `gen` goes to.
pub fn slotOf(gen: u64) usize {
    return @intCast(gen % 2);
}

/// The newest whole record in a disk image (`image` from block 0), or null.
pub fn newest(image: []const u8) ?u64 {
    var best: ?u64 = null;
    for (SLOT_LBA) |lba| {
        const at: usize = @intCast(lba * BLOCK);
        if (at + RECORD > image.len) continue;
        if (decode(image[at..][0..RECORD])) |g| best = if (best) |b| @max(b, g) else g;
    }
    return best;
}
