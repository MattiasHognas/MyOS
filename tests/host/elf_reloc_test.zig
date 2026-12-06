//! Host unit tests for `src/kernel/elf_reloc.zig`, using an ELF image and
//! the loaded copy it is applied to, both built in memory.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const elf_reloc = @import("elf_reloc");
const Rela = elf_reloc.Rela;
const apply = elf_reloc.apply;

const R_X86_64_RELATIVE: u64 = 8;

// Where in the loaded copy the relocation entries live (the `DT_RELA`
// value), and the file's layout: a 64-byte ELF header, one program header
// at 64, and the dynamic section at `DYN_OFF`.
const RELA_VADDR: u64 = 0x100;
const DYN_OFF: u64 = 128;
const DYN_SIZE: u64 = 64; // DT_RELA, DT_RELASZ, DT_RELAENT, DT_NULL

var file_buf: [DYN_OFF + DYN_SIZE]u8 = undefined;
var base_buf: [0x200]u8 = undefined;

/// Build an ELF image whose dynamic section names `relocs` as
/// `relasz` bytes of `relaent`-sized entries at `base_buf[RELA_VADDR..]`.
/// The entries themselves are copied into the loaded copy where the image
/// would have them. A test then tweaks the built image for a rejection
/// case.
fn build(relocs: []const Rela, relaent: u64, relasz: u64) void {
    @memset(&base_buf, 0);
    const rb = std.mem.sliceAsBytes(relocs);
    @memcpy(base_buf[RELA_VADDR..][0..rb.len], rb);

    @memset(&file_buf, 0);
    @memcpy(file_buf[0..4], "\x7fELF");
    file_buf[4] = 2; // ELFCLASS64
    file_buf[5] = 1; // ELFDATA2LSB
    file_buf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, file_buf[16..18], 3, .little); // ET_DYN
    std.mem.writeInt(u16, file_buf[18..20], 0x3E, .little); // EM_X86_64
    std.mem.writeInt(u32, file_buf[20..24], 1, .little);
    std.mem.writeInt(u64, file_buf[32..40], 64, .little); // e_phoff
    std.mem.writeInt(u16, file_buf[52..54], 64, .little); // e_ehsize
    std.mem.writeInt(u16, file_buf[54..56], 56, .little); // e_phentsize
    std.mem.writeInt(u16, file_buf[56..58], 1, .little); // e_phnum
    const ph = file_buf[64..][0..56];
    std.mem.writeInt(u32, ph[0..4], 2, .little); // PT_DYNAMIC
    std.mem.writeInt(u64, ph[8..16], DYN_OFF, .little); // p_offset
    std.mem.writeInt(u64, ph[32..40], DYN_SIZE, .little); // p_filesz
    const dyn = file_buf[DYN_OFF..][0..DYN_SIZE];
    std.mem.writeInt(u64, dyn[0..8], 7, .little); // DT_RELA
    std.mem.writeInt(u64, dyn[8..16], RELA_VADDR, .little);
    std.mem.writeInt(u64, dyn[16..24], 8, .little); // DT_RELASZ
    std.mem.writeInt(u64, dyn[24..32], relasz, .little);
    std.mem.writeInt(u64, dyn[32..40], 9, .little); // DT_RELAENT
    std.mem.writeInt(u64, dyn[40..48], relaent, .little);
    std.mem.writeInt(u64, dyn[48..56], 0, .little); // DT_NULL
}

test "elf reloc: applies an R_X86_64_RELATIVE relocation" {
    const relocs = [_]Rela{.{ .offset = 0x10, .info = R_X86_64_RELATIVE, .addend = 0x1000 }};
    build(&relocs, @sizeOf(Rela), relocs.len * @sizeOf(Rela));
    const base = base_buf[0..];
    try apply(file_buf[0..], base);
    const want: u64 = @intFromPtr(base.ptr) + 0x1000;
    try expectEqual(want, std.mem.readInt(u64, base[0x10..][0..8], .little));
}

test "elf reloc: applies several relocations" {
    const relocs = [_]Rela{
        .{ .offset = 0x10, .info = R_X86_64_RELATIVE, .addend = 0x100 },
        .{ .offset = 0x20, .info = R_X86_64_RELATIVE, .addend = 0x200 },
        .{ .offset = 0x30, .info = R_X86_64_RELATIVE, .addend = 0x300 },
    };
    build(&relocs, @sizeOf(Rela), relocs.len * @sizeOf(Rela));
    const base = base_buf[0..];
    const lb: u64 = @intFromPtr(base.ptr);
    try apply(file_buf[0..], base);
    try expectEqual(lb + 0x100, std.mem.readInt(u64, base[0x10..][0..8], .little));
    try expectEqual(lb + 0x200, std.mem.readInt(u64, base[0x20..][0..8], .little));
    try expectEqual(lb + 0x300, std.mem.readInt(u64, base[0x30..][0..8], .little));
}

test "elf reloc: a relocation that is not RELATIVE is refused" {
    const relocs = [_]Rela{.{ .offset = 0x10, .info = 1, .addend = 0 }}; // R_X86_64_64
    build(&relocs, @sizeOf(Rela), relocs.len * @sizeOf(Rela));
    try expectError(error.Unsupported, apply(file_buf[0..], base_buf[0..]));
}

test "elf reloc: relocation entries of the wrong size are refused" {
    const relocs = [_]Rela{.{ .offset = 0x10, .info = R_X86_64_RELATIVE, .addend = 0 }};
    build(&relocs, 16, relocs.len * 16); // DT_RELAENT is not an ELF64_Rela
    try expectError(error.Unsupported, apply(file_buf[0..], base_buf[0..]));
}

test "elf reloc: a target outside the loaded image is refused" {
    const relocs = [_]Rela{.{ .offset = 0x1FF, .info = R_X86_64_RELATIVE, .addend = 0 }};
    build(&relocs, @sizeOf(Rela), relocs.len * @sizeOf(Rela));
    try expectError(error.OutOfBounds, apply(file_buf[0..], base_buf[0..]));
}

test "elf reloc: relocation entries outside the loaded image are refused" {
    const relocs = [_]Rela{.{ .offset = 0x10, .info = R_X86_64_RELATIVE, .addend = 0 }};
    build(&relocs, @sizeOf(Rela), 0x1000); // DT_RELASZ reaches past the copy
    try expectError(error.OutOfBounds, apply(file_buf[0..], base_buf[0..]));
}

test "elf reloc: an image with no dynamic section does nothing" {
    const relocs = [_]Rela{.{ .offset = 0x10, .info = R_X86_64_RELATIVE, .addend = 0x1000 }};
    build(&relocs, @sizeOf(Rela), relocs.len * @sizeOf(Rela));
    std.mem.writeInt(u32, file_buf[64..68], 1, .little); // the phdr is PT_LOAD, not PT_DYNAMIC
    const before = base_buf[0x10];
    try apply(file_buf[0..], base_buf[0..]);
    try expectEqual(before, base_buf[0x10]); // nothing written
}

test "elf reloc: a dynamic section with no DT_RELA does nothing" {
    const relocs = [_]Rela{.{ .offset = 0x10, .info = R_X86_64_RELATIVE, .addend = 0x1000 }};
    build(&relocs, @sizeOf(Rela), relocs.len * @sizeOf(Rela));
    std.mem.writeInt(u64, file_buf[DYN_OFF..][0..8], 0, .little); // the first tag is DT_NULL
    const before = base_buf[0x10];
    try apply(file_buf[0..], base_buf[0..]);
    try expectEqual(before, base_buf[0x10]);
}

test "elf reloc: a file that is not an ELF executable is refused" {
    const relocs = [_]Rela{.{ .offset = 0x10, .info = R_X86_64_RELATIVE, .addend = 0 }};
    build(&relocs, @sizeOf(Rela), relocs.len * @sizeOf(Rela));
    file_buf[0] = 'X';
    try expectError(error.BadImage, apply(file_buf[0..], base_buf[0..]));
}
