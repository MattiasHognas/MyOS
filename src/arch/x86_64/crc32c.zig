//! CRC-32C with the CPU's `crc32` instruction (SSE4.2), for a kernel built
//! without SSE: the instruction works on the general registers and needs
//! no vector state, but the compiler is not told the CPU has it, so it is
//! written out as bytes.

const std = @import("std");
const cpu = @import("cpu.zig");

/// Whether the CPU has the instruction (CPUID 1, ECX bit 20).
pub fn available() bool {
    return cpu.cpuid(1, 0).ecx & (1 << 20) != 0;
}

/// `crc32 %rdx, %rax`: the eight bytes of `word` into `crc`.
inline fn step8(crc: u64, word: u64) u64 {
    return asm (".byte 0xF2, 0x48, 0x0F, 0x38, 0xF1, 0xC2"
        : [ret] "={rax}" (-> u64),
        : [crc] "{rax}" (crc),
          [word] "{rdx}" (word),
    );
}

/// `crc32 %dl, %eax`: one byte.
inline fn step1(crc: u64, byte: u8) u64 {
    return asm (".byte 0xF2, 0x0F, 0x38, 0xF0, 0xC2"
        : [ret] "={rax}" (-> u64),
        : [crc] "{rax}" (crc),
          [byte] "{rdx}" (@as(u64, byte)),
    );
}

/// The CRC-32C of `bytes` (reflected, initial value and final XOR all
/// ones: iSCSI's, ext4's, what `std.hash.crc.@"CRC-32/ISCSI"` gives).
/// Only where `available`.
pub fn hash(bytes: []const u8) u32 {
    var crc: u64 = 0xFFFF_FFFF;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) {
        crc = step8(crc, std.mem.readInt(u64, bytes[i..][0..8], .little));
    }
    while (i < bytes.len) : (i += 1) crc = step1(crc, bytes[i]);
    return ~@as(u32, @truncate(crc));
}

/// Whether `hash` gives what the tables give, on a few inputs of every
/// length up to a block's tail: asked once before it is used.
pub fn agrees() bool {
    var block: [77]u8 = undefined;
    for (&block, 0..) |*b, i| b.* = @truncate(i *% 131 +% 7);
    for (0..block.len + 1) |n| {
        if (hash(block[0..n]) != std.hash.crc.@"CRC-32/ISCSI".hash(block[0..n])) return false;
    }
    return hash("123456789") == 0xE306_9283;
}
