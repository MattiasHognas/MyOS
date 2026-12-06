//! Applying `R_X86_64_RELATIVE` relocations to a loaded position-independent
//! image.
//!
//! A driver loaded as a binary of its own is a position-independent image
//! (`ET_DYN`): the loader maps it wherever it fits and adds a base to every
//! address in it. The absolute addresses an image holds in its data -- a
//! table of function pointers among them -- are fixed up by
//! `R_X86_64_RELATIVE` relocations: each says "write `base + addend` to the
//! eight bytes at `base + offset`". This module finds those relocations
//! through the image's dynamic section and applies them. It has no kernel
//! dependencies, so it is tested and fuzzed on the host, like `elf_image.zig`.
//!
//! Only `R_X86_64_RELATIVE` relocations are applied. An image that needs
//! anything else -- a symbol resolved by name, a copy relocation -- is
//! `error.Unsupported`: the loader does not resolve symbols by name.

const std = @import("std");

/// One relocation entry, as a position-independent image holds it
/// (`ELF64_Rela`): where in the image the relocated value goes, what kind
/// of relocation it is, and the value the image's base is added to.
pub const Rela = extern struct {
    /// Offset from the image's base of the eight bytes to write.
    offset: u64,
    /// The relocation kind in the low 32 bits (the symbol index in the
    /// high 32, which is zero for `R_X86_64_RELATIVE`).
    info: u64,
    /// The value the image's base is added to.
    addend: i64,
};

/// The relocation kind this module applies: the image's base plus the
/// entry's addend, written to the entry's offset.
const R_X86_64_RELATIVE: u32 = 8;
/// Size of one relocation entry, which `DT_RELAENT` has to match.
const RELA_ENT: u64 = @sizeOf(Rela);

const EHDR_SIZE = 64;
/// Size of one program header.
const PHDR_SIZE = 56;
const PT_DYNAMIC = 2;
/// Dynamic tags: where the relocation entries are, how many bytes they
/// take and how big one is.
const DT_RELA: u64 = 7;
const DT_RELASZ: u64 = 8;
const DT_RELAENT: u64 = 9;
const DT_NULL: u64 = 0;

/// Ways `apply` can reject an image.
pub const Error = error{
    /// Not a 64-bit little-endian x86-64 executable, or a header or program
    /// header table too short or outside the file to find the dynamic
    /// section in.
    BadImage,
    /// A relocation that is not `R_X86_64_RELATIVE`, or relocation entries
    /// of a size other than an eight-byte `ELF64_Rela`: the image needs
    /// something the loader does not do.
    Unsupported,
    /// The relocation entries or a relocation's target lie outside the
    /// loaded image.
    OutOfBounds,
};

/// Read a little-endian u16 from `b` at byte offset `o`.
fn r16(b: []const u8, o: usize) u16 {
    return std.mem.readInt(u16, b[o..][0..2], .little);
}

/// Read a little-endian u32 from `b` at byte offset `o`.
fn r32(b: []const u8, o: usize) u32 {
    return std.mem.readInt(u32, b[o..][0..4], .little);
}

/// Read a little-endian u64 from `b` at byte offset `o`.
fn r64(b: []const u8, o: usize) u64 {
    return std.mem.readInt(u64, b[o..][0..8], .little);
}

/// Apply the `R_X86_64_RELATIVE` relocations of the ELF image `file` to the
/// copy of it loaded at `base`, whose bytes run from `base[0]` to the end of
/// the slice. The image's address 0 is at `base`, so a relocation's target
/// is the eight bytes at `base[r_offset..]` and the value written there is
/// `base + addend`.
///
/// The relocations are found through the image's dynamic section: `file`
/// names it with a `PT_DYNAMIC` program header, and its `DT_RELA`,
/// `DT_RELASZ` and `DT_RELAENT` tags say where the entries are (in the loaded
/// image, at their addresses) and how many there are. An image with no
/// dynamic section, or with no `DT_RELA`, has no relocations and nothing to
/// do. Nothing in the file is trusted and all arithmetic on its values is
/// overflow checked.
pub fn apply(file: []const u8, base: []u8) Error!void {
    if (file.len < EHDR_SIZE or r32(file, 0) != 0x464C_457F) return error.BadImage; // "\x7fELF"
    if (file[4] != 2 or file[5] != 1 or r16(file, 18) != 0x3E) return error.BadImage;
    const phentsize = r16(file, 54);
    const phnum: u64 = r16(file, 56);
    if (phentsize != PHDR_SIZE or phnum == 0) return error.BadImage;
    const phoff = r64(file, 32);
    if (phoff > file.len or file.len - phoff < phnum * PHDR_SIZE) return error.BadImage;

    // The dynamic section, as `file` names it.
    var dyn_off: ?u64 = null;
    var dyn_size: u64 = 0;
    for (0..phnum) |i| {
        const ph = file[@intCast(phoff + i * PHDR_SIZE)..][0..PHDR_SIZE];
        if (r32(ph, 0) == PT_DYNAMIC) {
            dyn_off = r64(ph, 8);
            dyn_size = r64(ph, 32);
            break;
        }
    }
    const doff = dyn_off orelse return; // no dynamic section: no relocations
    if (doff > file.len or file.len - doff < dyn_size) return error.BadImage;

    // Its tags: where the relocation entries are and how big they are. The
    // tag values are the image's own addresses, which the loader does not
    // relocate, so they are read from the file as they were written.
    var dt_rela: ?u64 = null;
    var dt_relasz: u64 = 0;
    var dt_relaent: u64 = 0;
    var o: u64 = 0;
    while (o + 16 <= dyn_size) : (o += 16) {
        const tag = r64(file, @intCast(doff + o));
        const val = r64(file, @intCast(doff + o + 8));
        if (tag == DT_NULL) break;
        if (tag == DT_RELA) dt_rela = val;
        if (tag == DT_RELASZ) dt_relasz = val;
        if (tag == DT_RELAENT) dt_relaent = val;
    }
    const rela = dt_rela orelse return; // no relocation entries
    if (dt_relaent != RELA_ENT) return error.Unsupported;
    const rela_end = std.math.add(u64, rela, dt_relasz) catch return error.OutOfBounds;
    if (rela_end > base.len) return error.OutOfBounds;

    const load_base: u64 = @intFromPtr(base.ptr);
    var at: u64 = rela;
    while (at < rela_end) : (at += RELA_ENT) {
        const eo: usize = @intCast(at);
        const r_offset = std.mem.readInt(u64, base[eo..][0..8], .little);
        const r_info = std.mem.readInt(u64, base[eo + 8 ..][0..8], .little);
        const r_addend = std.mem.readInt(i64, base[eo + 16 ..][0..8], .little);
        if (@as(u32, @truncate(r_info)) != R_X86_64_RELATIVE) return error.Unsupported;
        const target_end = std.math.add(u64, r_offset, 8) catch return error.OutOfBounds;
        if (target_end > base.len) return error.OutOfBounds;
        const value = load_base +% @as(u64, @bitCast(r_addend));
        std.mem.writeInt(u64, base[@intCast(r_offset)..][0..8], value, .little);
    }
}
