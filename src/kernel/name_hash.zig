//! The keyed hash of a name that the kernel's tables of names use: the
//! VFS's cache of names (`names_core.zig`) and the index of the image's
//! tar archive (`fs/tar.zig`). A module of its own, so that both have
//! the one function, on the host too, where each is a module of its own.

const std = @import("std");

/// `name` (its ASCII letters in lower case with `fold`) hashed eight
/// bytes at a time, each mixed in by a whole product of 128 bits folded
/// to 64 (as wyhash does), and folded to 32 bits at the end: a multiply
/// for the key and one for every eight bytes of the name, where FNV-1a
/// took one for every byte, one after another (16 for a name of eight).
/// Keyed with `seed`, a secret of the boot (and whatever else the caller
/// mixes into it): what slot a name goes to is not known to a program,
/// which cannot make names that all go to one (FNV-1a was keyed with
/// nothing). (The standard library's hashes take kilobytes of stack
/// unoptimized.)
pub fn hashOf(seed: u64, name: []const u8, fold: bool) u32 {
    var h = mix(seed ^ 0x2d358dccaa6c78a5, 0x8bb84b93962eacc9 ^ name.len);
    var at: usize = 0;
    while (name.len - at >= 8) : (at += 8) {
        const word = std.mem.readInt(u64, name[at..][0..8], .little);
        h = mix(h ^ (if (fold) lowerWord(word) else word), 0x4b33a62ed433d4a3);
    }
    if (at < name.len) {
        var tail: u64 = 0;
        for (name[at..], 0..) |c, i| tail |= @as(u64, c) << @intCast(8 * i);
        h = mix(h ^ (if (fold) lowerWord(tail) else tail), 0x4d5a2da51de1aa47);
    }
    return @truncate(h ^ (h >> 32));
}

/// The two halves of `a * b`, one over the other.
inline fn mix(a: u64, b: u64) u64 {
    const product = @as(u128, a) * b;
    return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
}

/// The ASCII capitals of the eight bytes of `w` in lower case (what
/// `std.ascii.toLower` does to each).
fn lowerWord(w: u64) u64 {
    var out: u64 = 0;
    for (0..8) |i| {
        const c: u8 = @truncate(w >> @intCast(8 * i));
        out |= @as(u64, std.ascii.toLower(c)) << @intCast(8 * i);
    }
    return out;
}
