//! The firmware files a GB20x boots GSP-RM from, as linux-firmware has
//! them for version 570.144 (`nvidia/gb202/gsp/`, which every GB20x
//! shares): the FMC the FSP loads onto the GSP, the GSP's bootloader, and
//! GSP-RM's image. Parsed and checked here before any of it reaches the
//! card. Written from nouveau's readers of the same files
//! (`gsp/gh100.c` for the FMC, `rm/r535/gsp.c` for the bootloader and
//! the image), nova-core's (`firmware/`) beside them. Imports only std.
//!
//! - The FMC is a 32-bit ELF of exactly one shape: four sections (`hash`,
//!   `signature`, `publickey`, `image`) besides the names, each with a
//!   CRC-32 of its bytes. The hash is the image's SHA-384, and the
//!   signature an ECDSA P-384 signature of the image under the public
//!   key: both are checked here as the FSP will check them.
//! - The bootloader is NVIDIA's binary header (`nvfw_bin_hdr`) and a RISC-V
//!   descriptor (`RM_RISCV_UCODE_DESC`): where its code, data and manifest
//!   are, and its application version.
//! - GSP-RM's image is a 64-bit ELF: its `.fwimage` section is what the
//!   GSP reads through the radix3 table, and `.fwsignature_gb20x` its
//!   signature for this family.

const std = @import("std");

pub const VERSION = "570.144";
/// Where the files are, under `/usr/lib/firmware/` (and `firmware/` in
/// the tree): linux-firmware's `gb203` and the other GB20x are links to
/// this directory, so MyOS ships it alone.
pub const DIR = "nvidia/gb202/gsp/";
pub const FMC_FILE = DIR ++ "fmc-" ++ VERSION ++ ".bin";
pub const BOOTLOADER_FILE = DIR ++ "bootloader-" ++ VERSION ++ ".bin";
pub const GSP_FILE = DIR ++ "gsp-" ++ VERSION ++ ".bin";

pub const Error = error{
    /// The file is not of the shape this version's files have.
    BadFirmware,
    /// The FMC's hash is not its image's SHA-384.
    FmcHash,
    /// The FMC's signature does not verify under its key.
    FmcSignature,
};

/// The sizes the FSP's Chain of Trust (version 2, GB20x) takes: a
/// SHA-384, a P-384 public key (uncompressed: 0x04, x, y) and an ECDSA
/// signature (r, s).
pub const HASH_SIZE = 48;
pub const PKEY_SIZE = 97;
pub const SIG_SIZE = 96;

pub const Fmc = struct {
    image: []const u8,
    hash: *const [HASH_SIZE]u8,
    pkey: *const [PKEY_SIZE]u8,
    sig: *const [SIG_SIZE]u8,
};

const ELF32_HDR = 52;
const ELF32_SHDR = 40;
const SHT_PROGBITS = 1;
const SHT_STRTAB = 3;
const SHF_STRINGS = 0x20;
/// The FMC's blobs' flags: processor- and OS-specific, OS
/// non-conforming, allocated.
const FMC_SHF = 0xf000_0000 | 0x0ff0_0000 | 0x100 | 0x2;

/// The FMC's ELF header, which must be exactly this (nouveau's
/// `elf_header`): 32-bit, little endian, relocatable, no program
/// headers, six sections of 40 bytes right after the header, names in
/// the first.
const FMC_ELF_HEADER = [_]u8{
    0x7f,      'E', 'L', 'F', 1, 1, 1, 0, 0,         0, 0, 0, 0, 0, 0,          0,
    0,         0,   0,   0,   1, 0, 0, 0, 0,         0, 0, 0, 0, 0, 0,          0,
    ELF32_HDR, 0,   0,   0,   0, 0, 0, 0, ELF32_HDR, 0, 0, 0, 0, 0, ELF32_SHDR, 0,
    6,         0,   1,   0,
};

fn le32(b: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, b[off..][0..4], .little);
}
fn le64(b: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, b[off..][0..8], .little);
}
fn le16(b: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, b[off..][0..2], .little);
}

/// The FMC file's parts, every section in the file and its CRC right.
pub fn parseFmc(file: []const u8) Error!Fmc {
    if (file.len < ELF32_HDR + 6 * ELF32_SHDR) return error.BadFirmware;
    if (!std.mem.eql(u8, file[0..FMC_ELF_HEADER.len], &FMC_ELF_HEADER)) return error.BadFirmware;
    const shoff: usize = ELF32_HDR;
    const first: usize = shoff + 6 * ELF32_SHDR;
    var found: [4]?[]const u8 = @splat(null);
    const names_sh = shoff + 1 * ELF32_SHDR;
    const names_off = le32(file, names_sh + 16);
    const names_len = le32(file, names_sh + 20);
    if (names_off < first or @as(u64, names_off) + names_len > file.len) return error.BadFirmware;
    const names = file[names_off..][0..names_len];
    var i: usize = 1;
    while (i < 6) : (i += 1) {
        const sh = shoff + i * ELF32_SHDR;
        const name = le32(file, sh);
        const kind = le32(file, sh + 4);
        const flags = le32(file, sh + 8);
        const off = le32(file, sh + 16);
        const len = le32(file, sh + 20);
        const crc = le32(file, sh + 28);
        if (i == 1) {
            if (kind != SHT_STRTAB or flags != SHF_STRINGS) return error.BadFirmware;
        } else if (kind != SHT_PROGBITS or flags != FMC_SHF) return error.BadFirmware;
        if (off < first or @as(u64, off) + len > file.len) return error.BadFirmware;
        const bytes = file[off..][0..len];
        if (crc != 0 and std.hash.Crc32.hash(bytes) != crc) return error.BadFirmware;
        if (i == 1) continue;
        if (name >= names.len) return error.BadFirmware;
        const s = std.mem.sliceTo(names[name..], 0);
        const slot: usize = if (std.mem.eql(u8, s, "hash")) 0 else if (std.mem.eql(u8, s, "signature")) 1 else if (std.mem.eql(u8, s, "publickey")) 2 else if (std.mem.eql(u8, s, "image")) 3 else return error.BadFirmware;
        if (found[slot] != null) return error.BadFirmware;
        found[slot] = bytes;
    }
    const hash = found[0] orelse return error.BadFirmware;
    const sig = found[1] orelse return error.BadFirmware;
    const pkey = found[2] orelse return error.BadFirmware;
    const image = found[3] orelse return error.BadFirmware;
    if (hash.len != HASH_SIZE or pkey.len != PKEY_SIZE or sig.len != SIG_SIZE or image.len == 0) return error.BadFirmware;
    return .{ .image = image, .hash = hash[0..HASH_SIZE], .pkey = pkey[0..PKEY_SIZE], .sig = sig[0..SIG_SIZE] };
}

/// What the FSP checks before it runs the FMC: its image's SHA-384 is the
/// hash, and the signature verifies under the key.
pub fn verifyFmc(fmc: Fmc) Error!void {
    var h: [HASH_SIZE]u8 = undefined;
    std.crypto.hash.sha2.Sha384.hash(fmc.image, &h, .{});
    if (!std.mem.eql(u8, &h, fmc.hash)) return error.FmcHash;
    const E = std.crypto.sign.ecdsa.EcdsaP384Sha384;
    const pk = E.PublicKey.fromSec1(fmc.pkey) catch return error.FmcSignature;
    const sig = E.Signature.fromBytes(fmc.sig.*);
    sig.verify(fmc.image, pk) catch return error.FmcSignature;
}

/// The GSP's bootloader: the bytes the GSP loads, and where in them its
/// monitor's code and data and its manifest are.
pub const Bootloader = struct {
    data: []const u8,
    code_offset: u32,
    data_offset: u32,
    manifest_offset: u32,
    app_version: u32,
};

const BIN_MAGIC = 0x10de;
const BIN_HDR = 24;
/// `RM_RISCV_UCODE_DESC` up to `bSignedAsCode` (version 5).
const RISCV_DESC = 84;

pub fn parseBootloader(file: []const u8) Error!Bootloader {
    if (file.len < BIN_HDR) return error.BadFirmware;
    if (le32(file, 0) & 0xffff != BIN_MAGIC) return error.BadFirmware;
    const hdr_off = le32(file, 12);
    const data_off = le32(file, 16);
    const data_len = le32(file, 20);
    if (@as(u64, hdr_off) + RISCV_DESC > file.len) return error.BadFirmware;
    if (@as(u64, data_off) + data_len > file.len or data_len == 0) return error.BadFirmware;
    const d = file[hdr_off..][0..RISCV_DESC];
    const b: Bootloader = .{
        .data = file[data_off..][0..data_len],
        .app_version = le32(d, 28),
        .manifest_offset = le32(d, 32),
        .data_offset = le32(d, 40),
        .code_offset = le32(d, 48),
    };
    if (b.manifest_offset >= data_len or b.data_offset >= data_len or b.code_offset >= data_len) return error.BadFirmware;
    return b;
}

/// GSP-RM: its image and its signature for GB20x.
pub const Gsp = struct {
    image: []const u8,
    signature: []const u8,
};

pub const SIGNATURE_SECTION = ".fwsignature_gb20x";

/// The named section of a 64-bit little-endian ELF.
pub fn elf64Section(file: []const u8, want: []const u8) Error![]const u8 {
    if (file.len < 64 or !std.mem.eql(u8, file[0..4], "\x7fELF") or file[4] != 2 or file[5] != 1) return error.BadFirmware;
    const shoff = le64(file, 0x28);
    const shentsize = le16(file, 0x3a);
    const shnum = le16(file, 0x3c);
    const shstrndx = le16(file, 0x3e);
    if (shentsize != 64 or shstrndx >= shnum) return error.BadFirmware;
    if (shoff > file.len or @as(u64, shnum) * 64 > file.len - shoff) return error.BadFirmware;
    const strsh: usize = @intCast(shoff + @as(u64, shstrndx) * 64);
    const str_off = le64(file, strsh + 0x18);
    const str_len = le64(file, strsh + 0x20);
    if (str_off > file.len or str_len > file.len - str_off) return error.BadFirmware;
    const names = file[@intCast(str_off)..][0..@intCast(str_len)];
    var i: usize = 0;
    while (i < shnum) : (i += 1) {
        const sh: usize = @intCast(shoff + i * 64);
        const name = le32(file, sh);
        if (name >= names.len) continue;
        if (!std.mem.eql(u8, std.mem.sliceTo(names[name..], 0), want)) continue;
        const off = le64(file, sh + 0x18);
        const len = le64(file, sh + 0x20);
        if (off > file.len or len > file.len - off) return error.BadFirmware;
        return file[@intCast(off)..][0..@intCast(len)];
    }
    return error.BadFirmware;
}

pub fn parseGsp(file: []const u8) Error!Gsp {
    const g: Gsp = .{
        .image = try elf64Section(file, ".fwimage"),
        .signature = try elf64Section(file, SIGNATURE_SECTION),
    };
    if (g.image.len == 0 or g.signature.len == 0) return error.BadFirmware;
    return g;
}
