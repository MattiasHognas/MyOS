//! GUID Partition Tables (UEFI specification, chapter 5): reading one off
//! a disk, and writing one (what `tools/mkgpt` and the host tests make
//! their disk images with).
//!
//! A disk with a GPT starts with a protective MBR (block 0, one partition
//! record of type 0xEE, so that tools that know only MBRs see the disk as
//! taken). Block 1 holds the primary header, which says where the array of
//! partition entries is (normally from block 2) and which blocks
//! partitions may use. The last block holds a backup header, with its own
//! copy of the array just before it. Each header has a CRC32 of itself and
//! one of the array.
//!
//! Everything on the disk is untrusted. A header is believed only if its
//! signature, revision, size and checksum are right, if every block it
//! names is on the device and outside the blocks partitions may use, and
//! if its entry size and count are within bounds (an entry of 128 to 4096
//! bytes, a power of two; an array of at most 1 MiB, read a block at a
//! time). An entry is believed only if the array's checksum is right, the
//! partition lies in the usable blocks and no two partitions overlap; at
//! most 128 entries may be used (Linux allows 256). When the primary
//! header or its array fails, the backup is tried; when both fail, the
//! disk has no partitions this code will expose. When the primary is good,
//! the backup is checked too, and what is wrong with it is reported (not
//! repaired: nothing here writes to a disk it reads). No arithmetic on what was read can overflow.
//!
//! The disk is read one block at a time through a scratch buffer the
//! caller supplies, so nothing here needs more than that and the `Table`
//! it fills. No kernel dependencies (tested on the host,
//! `tests/host/gpt_test.zig`).

const std = @import("std");
const blk = @import("device.zig");

const Crc32 = std.hash.Crc32;

/// A GUID as it is stored on the disk: its first three fields
/// little-endian, the last two as bytes.
pub const Guid = [16]u8;

/// The type of a partition that is not used.
pub const UNUSED: Guid = @splat(0);
/// Linux filesystem data (what `tools/mkgpt` gives its partitions).
pub const LINUX_DATA: Guid = guid("0FC63DAF-8483-4772-8E79-3D69D8477DE4");
/// The EFI system partition.
pub const EFI_SYSTEM: Guid = guid("C12A7328-F81F-11D2-BA4B-00A0C93EC93B");
/// A BIOS boot partition: where a boot loader started by the BIOS keeps
/// the code it loads after the MBR's (Limine's second stage).
pub const BIOS_BOOT: Guid = guid("21686148-6449-6E6F-744E-656564454649");

/// The most used entries (partitions) a table may have, and the number of
/// entries `write` makes a table with (as every partitioning tool does).
pub const MAX_PARTITIONS = 128;
/// The largest entry array read: 8192 entries of 128 bytes. Every byte
/// of it is read for its checksum, a block at a time, so this bounds how
/// long a damaged header can keep the reader busy.
pub const MAX_ARRAY_BYTES = 1 << 20;
pub const MIN_ENTRY_SIZE = 128;
pub const MAX_ENTRY_SIZE = 4096;
/// The size of the header's fields; `header_size` may be more.
pub const HEADER_SIZE = 92;
pub const SIGNATURE = "EFI PART";
pub const REVISION: u32 = 0x0001_0000; // 1.0
/// UTF-16 code units in an entry's name.
pub const NAME_UNITS = 36;
/// The longest name in UTF-8: each code unit becomes at most three bytes.
pub const MAX_NAME = NAME_UNITS * 3;

pub const ParseError = blk.Error || error{
    /// No protective MBR: the disk is blank, or partitioned otherwise.
    NotGpt,
    /// A header without "EFI PART" at its start.
    BadSignature,
    /// A revision other than 1.0.
    BadRevision,
    /// A header smaller than its fields or larger than a block.
    BadHeaderSize,
    /// The header's checksum is wrong.
    BadHeaderCrc,
    /// A block the header names is off the device, or in the wrong place:
    /// not where the header was read, inside the blocks partitions may
    /// use, or an empty usable range.
    BadLba,
    /// An entry size that is not a power of two from 128 to 4096 bytes.
    BadEntrySize,
    /// An entry array larger than `MAX_ARRAY_BYTES`.
    TooManyEntries,
    /// The entry array's checksum is wrong.
    BadEntriesCrc,
    /// A partition that ends before it starts or lies outside the usable blocks.
    BadPartition,
    /// Two partitions share blocks.
    Overlap,
    /// More than `MAX_PARTITIONS` used entries.
    TooManyPartitions,
    /// The backup is a good table, but not the same one as the primary
    /// (`Table.backup_error` only).
    Mismatch,
};

/// What a header says, once it has been checked.
pub const Header = struct {
    /// Where this header is.
    my_lba: u64,
    /// Where the other copy is.
    alternate_lba: u64,
    /// The blocks partitions may use, inclusive.
    first_usable: u64,
    last_usable: u64,
    disk_guid: Guid,
    /// Where the entry array starts, and its shape.
    entries_lba: u64,
    entries: u32,
    entry_size: u32,
    entries_crc: u32,

    /// Bytes in the entry array (no overflow: both are 32-bit).
    pub fn arrayBytes(h: Header) u64 {
        return @as(u64, h.entries) * h.entry_size;
    }

    /// Blocks the entry array takes on a device of `block_size`.
    pub fn arrayBlocks(h: Header, block_size: u32) u64 {
        return std.math.divCeil(u64, h.arrayBytes(), block_size) catch unreachable;
    }
};

/// A used entry of the table.
pub const Partition = struct {
    /// The entry's place in the array, from 0 (Linux names partition
    /// `index + 1`).
    index: u32,
    type_guid: Guid,
    unique_guid: Guid,
    /// First and last block, inclusive, on the disk.
    first_lba: u64,
    last_lba: u64,
    attributes: u64,
    name_buf: [MAX_NAME]u8,
    name_len: u8,

    /// The name, in UTF-8 (a code unit that is not valid UTF-16 becomes U+FFFD).
    pub fn name(p: *const Partition) []const u8 {
        return p.name_buf[0..p.name_len];
    }

    /// Size in blocks (never zero, never overflows: last < the disk's size).
    pub fn blocks(p: *const Partition) u64 {
        return p.last_lba - p.first_lba + 1;
    }
};

/// Which copy of the table was used.
pub const Source = enum { primary, backup };

/// A partition table read from a disk. Large (about 22 KiB), so made by
/// the caller where it has room: the kernel puts it on the heap.
pub const Table = struct {
    source: Source = .primary,
    /// Why the primary copy was not used, when the backup was.
    primary_error: ?ParseError = null,
    /// What is wrong with the backup copy, when the primary was used and
    /// the backup is not a good copy of it (null: it is). Worth a warning:
    /// the next damage to the primary loses the table.
    backup_error: ?ParseError = null,
    header: Header = undefined,
    partitions: [MAX_PARTITIONS]Partition = undefined,
    count: usize = 0,

    /// The used entries, in the order of the array.
    pub fn slice(t: *const Table) []const Partition {
        return t.partitions[0..t.count];
    }
};

// Where the fields are in a header.
const H_SIGNATURE = 0;
const H_REVISION = 8;
const H_SIZE = 12;
const H_CRC = 16;
const H_RESERVED = 20;
const H_MY_LBA = 24;
const H_ALTERNATE_LBA = 32;
const H_FIRST_USABLE = 40;
const H_LAST_USABLE = 48;
const H_DISK_GUID = 56;
const H_ENTRIES_LBA = 72;
const H_ENTRIES = 80;
const H_ENTRY_SIZE = 84;
const H_ENTRIES_CRC = 88;

// Where the fields are in an entry.
const E_TYPE = 0;
const E_UNIQUE = 16;
const E_FIRST = 32;
const E_LAST = 40;
const E_ATTRIBUTES = 48;
const E_NAME = 56;

// The MBR's partition records and signature.
const MBR_RECORDS = 446;
const MBR_SIGNATURE = 510;
const MBR_PROTECTIVE: u8 = 0xEE;

fn le(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

fn putLe(comptime T: type, b: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
}

fn inRange(x: u64, lo: u64, hi: u64) bool {
    return x >= lo and x <= hi;
}

/// Check the protective MBR in block 0: the boot signature, and a
/// partition record of type 0xEE (a hybrid MBR, with other records next
/// to it, is accepted). `error.NotGpt` if it is not there.
pub fn readMbr(d: *const blk.Device, scratch: []u8) ParseError!void {
    try d.read(0, 1, scratch);
    if (scratch[MBR_SIGNATURE] != 0x55 or scratch[MBR_SIGNATURE + 1] != 0xAA) return error.NotGpt;
    for (0..4) |i| {
        if (scratch[MBR_RECORDS + i * 16 + 4] == MBR_PROTECTIVE) return;
    }
    return error.NotGpt;
}

/// Read and check the header in block `lba` (1 for the primary, the last
/// block for the backup). The entry array is checked by `readEntries`.
pub fn readHeader(d: *const blk.Device, lba: u64, scratch: []u8) ParseError!Header {
    if (scratch.len != d.block_size) return error.BadBuffer;
    try d.read(lba, 1, scratch);
    const b = scratch;
    if (!std.mem.eql(u8, b[H_SIGNATURE..][0..8], SIGNATURE)) return error.BadSignature;
    if (le(u32, b, H_REVISION) != REVISION) return error.BadRevision;
    const size = le(u32, b, H_SIZE);
    if (size < HEADER_SIZE or size > d.block_size) return error.BadHeaderSize;
    // The checksum is of the header with its own field taken as zero.
    var crc = Crc32.init();
    crc.update(b[0..H_CRC]);
    crc.update(&@as([4]u8, @splat(0)));
    crc.update(b[H_RESERVED..size]);
    if (crc.final() != le(u32, b, H_CRC)) return error.BadHeaderCrc;

    const h: Header = .{
        .my_lba = le(u64, b, H_MY_LBA),
        .alternate_lba = le(u64, b, H_ALTERNATE_LBA),
        .first_usable = le(u64, b, H_FIRST_USABLE),
        .last_usable = le(u64, b, H_LAST_USABLE),
        .disk_guid = b[H_DISK_GUID..][0..16].*,
        .entries_lba = le(u64, b, H_ENTRIES_LBA),
        .entries = le(u32, b, H_ENTRIES),
        .entry_size = le(u32, b, H_ENTRY_SIZE),
        .entries_crc = le(u32, b, H_ENTRIES_CRC),
    };
    if (h.entry_size < MIN_ENTRY_SIZE or h.entry_size > MAX_ENTRY_SIZE or !std.math.isPowerOfTwo(h.entry_size))
        return error.BadEntrySize;
    if (h.arrayBytes() > MAX_ARRAY_BYTES) return error.TooManyEntries;

    // Every block named is on the device; the usable range is not empty
    // and holds neither the MBR, nor a header, nor the array.
    if (h.my_lba != lba) return error.BadLba;
    if (h.alternate_lba >= d.blocks or h.alternate_lba == h.my_lba or h.alternate_lba == 0) return error.BadLba;
    if (h.first_usable == 0 or h.first_usable > h.last_usable or h.last_usable >= d.blocks) return error.BadLba;
    if (inRange(h.my_lba, h.first_usable, h.last_usable)) return error.BadLba;
    if (inRange(h.alternate_lba, h.first_usable, h.last_usable)) return error.BadLba;
    const n = h.arrayBlocks(d.block_size);
    if (n > 0) {
        const end = std.math.add(u64, h.entries_lba, n) catch return error.BadLba; // one past the array
        if (h.entries_lba == 0 or end > d.blocks) return error.BadLba;
        if (h.my_lba >= h.entries_lba and h.my_lba < end) return error.BadLba;
        if (h.entries_lba <= h.last_usable and end > h.first_usable) return error.BadLba;
    }
    return h;
}

/// Read the entry array header `h` describes into `out`, checking its
/// checksum, every used entry's blocks and that no two overlap. On an
/// error `out` holds no partitions. `h` is one `readHeader` returned; one
/// made otherwise is still bounded, by `MAX_ARRAY_BYTES` and the device.
pub fn readEntries(d: *const blk.Device, h: Header, scratch: []u8, out: *Table) ParseError!void {
    out.count = 0;
    if (scratch.len != d.block_size) return error.BadBuffer;
    const bs: u64 = d.block_size;
    const array_bytes = h.arrayBytes();
    if (array_bytes > MAX_ARRAY_BYTES) return error.TooManyEntries;
    if (h.entry_size < MIN_ENTRY_SIZE or !std.math.isPowerOfTwo(h.entry_size)) return error.BadEntrySize;
    var crc = Crc32.init();
    var count: usize = 0;
    // A bad entry is reported after the checksum: an array that is
    // damaged says so, whatever its damage looks like.
    var bad_entry = false;
    var too_many = false;
    var next: u32 = 0; // the next entry to look at
    var block: u64 = 0;
    // One block of the array at a time (at most 2048 of them). Entry
    // sizes and block sizes are both powers of two, so an entry's first
    // 128 bytes (all that is read of it) are always inside one block.
    while (block * bs < array_bytes) : (block += 1) {
        const lba = std.math.add(u64, h.entries_lba, block) catch return error.BadLba;
        try d.read(lba, 1, scratch);
        const start = block * bs;
        const len: usize = @intCast(@min(bs, array_bytes - start));
        crc.update(scratch[0..len]);
        while (next < h.entries and @as(u64, next) * h.entry_size < start + len) : (next += 1) {
            const at: usize = @intCast(@as(u64, next) * h.entry_size - start);
            const e = scratch[at..][0..MIN_ENTRY_SIZE];
            if (std.mem.eql(u8, e[E_TYPE..][0..16], &UNUSED)) continue;
            if (count == MAX_PARTITIONS) {
                too_many = true;
                continue;
            }
            const p = &out.partitions[count];
            p.* = .{
                .index = next,
                .type_guid = e[E_TYPE..][0..16].*,
                .unique_guid = e[E_UNIQUE..][0..16].*,
                .first_lba = le(u64, e, E_FIRST),
                .last_lba = le(u64, e, E_LAST),
                .attributes = le(u64, e, E_ATTRIBUTES),
                .name_buf = undefined,
                .name_len = 0,
            };
            if (p.first_lba > p.last_lba or p.first_lba < h.first_usable or p.last_lba > h.last_usable or p.last_lba >= d.blocks) {
                bad_entry = true;
                continue;
            }
            p.name_len = nameToUtf8(e[E_NAME..][0 .. NAME_UNITS * 2], &p.name_buf);
            count += 1;
        }
    }
    if (crc.final() != h.entries_crc) return error.BadEntriesCrc;
    if (bad_entry) return error.BadPartition;
    if (too_many) return error.TooManyPartitions;
    // At most 128 * 127 / 2 comparisons.
    const parts = out.partitions[0..count];
    for (parts, 0..) |a, i| {
        for (parts[i + 1 ..]) |b| {
            if (a.first_lba <= b.last_lba and b.first_lba <= a.last_lba) return error.Overlap;
        }
    }
    out.header = h;
    out.count = count;
}

/// The checksum of the entry array `h` describes, read a block at a time.
fn arrayCrc(d: *const blk.Device, h: Header, scratch: []u8) ParseError!u32 {
    const bs: u64 = d.block_size;
    const array_bytes = h.arrayBytes();
    if (array_bytes > MAX_ARRAY_BYTES) return error.TooManyEntries;
    var crc = Crc32.init();
    var block: u64 = 0;
    while (block * bs < array_bytes) : (block += 1) {
        const lba = std.math.add(u64, h.entries_lba, block) catch return error.BadLba;
        try d.read(lba, 1, scratch);
        crc.update(scratch[0..@intCast(@min(bs, array_bytes - block * bs))]);
    }
    return crc.final();
}

/// Check the backup copy of the good primary header `p`: a header where
/// `p` says it is, pointing back at the primary, with an array whose
/// checksum is right, describing the same table. Returns what is wrong,
/// or null if nothing is.
fn checkBackup(d: *const blk.Device, p: Header, scratch: []u8) ?ParseError {
    const b = readHeader(d, p.alternate_lba, scratch) catch |e| return e;
    if (b.alternate_lba != p.my_lba or b.first_usable != p.first_usable or b.last_usable != p.last_usable or
        !std.mem.eql(u8, &b.disk_guid, &p.disk_guid) or b.entries != p.entries or b.entry_size != p.entry_size or
        b.entries_crc != p.entries_crc) return error.Mismatch;
    const crc = arrayCrc(d, b, scratch) catch |e| return e;
    if (crc != b.entries_crc) return error.BadEntriesCrc;
    return null;
}

/// Read the partition table of `d` into `out`, from the primary copy or,
/// if that fails, the backup at the last block (`out.source` says which,
/// and `out.primary_error` why the primary was not used). When the
/// primary is used, the backup it names is checked too, and
/// `out.backup_error` says what is wrong with it. `scratch` must be
/// exactly one block. Fails with the primary's error if both copies
/// fail, and with `error.NotGpt` if the disk has no protective MBR (a
/// blank or otherwise partitioned disk: not damage).
pub fn parse(d: *const blk.Device, scratch: []u8, out: *Table) ParseError!void {
    out.* = .{};
    if (scratch.len != d.block_size) return error.BadBuffer;
    try readMbr(d, scratch);
    const primary_error = if (readCopy(d, 1, scratch, out)) {
        out.source = .primary;
        out.backup_error = checkBackup(d, out.header, scratch);
        return;
    } else |e| e;
    // The primary is damaged, so where it says the backup is cannot be
    // believed either: the backup is in the last block.
    const last = d.blocks - 1; // block 0 was read, so there is one
    if (last > 1) {
        if (readCopy(d, last, scratch, out)) {
            out.source = .backup;
            out.primary_error = primary_error;
            return;
        } else |_| {}
    }
    out.count = 0;
    return primary_error;
}

fn readCopy(d: *const blk.Device, lba: u64, scratch: []u8, out: *Table) ParseError!void {
    const h = try readHeader(d, lba, scratch);
    try readEntries(d, h, scratch, out);
}

/// Convert a name of `NAME_UNITS` UTF-16LE code units, ended by the
/// first zero unit, to UTF-8 in `out`, and return its length. A code unit
/// that is not valid UTF-16 (a lone surrogate) becomes U+FFFD.
pub fn nameToUtf8(raw: []const u8, out: *[MAX_NAME]u8) u8 {
    var len: usize = 0;
    var i: usize = 0;
    const units = raw.len / 2;
    while (i < units) : (i += 1) {
        const u = le(u16, raw, i * 2);
        if (u == 0) break;
        var cp: u21 = u;
        if (std.unicode.utf16IsHighSurrogate(u)) {
            const lo: u16 = if (i + 1 < units) le(u16, raw, (i + 1) * 2) else 0;
            if (std.unicode.utf16IsLowSurrogate(lo)) {
                cp = 0x10000 + ((@as(u21, u) - 0xD800) << 10) + (lo - 0xDC00);
                i += 1;
            } else cp = std.unicode.replacement_character;
        } else if (std.unicode.utf16IsLowSurrogate(u)) cp = std.unicode.replacement_character;
        // At most 3 bytes per code unit read (4 for the two of a pair), so
        // `out` always has room.
        len += std.unicode.utf8Encode(cp, out[len..]) catch unreachable;
    }
    return @intCast(len);
}

/// Convert a UTF-8 name to UTF-16LE in `out` (zero-filled after it).
/// `error.NameTooLong` if it needs more than `NAME_UNITS` code units,
/// `error.BadName` if it is not UTF-8.
pub fn nameToUtf16(name: []const u8, out: *[NAME_UNITS * 2]u8) error{ NameTooLong, BadName }!void {
    @memset(out, 0);
    const view = std.unicode.Utf8View.init(name) catch return error.BadName;
    var it = view.iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x10000) {
            if (n + 1 > NAME_UNITS) return error.NameTooLong;
            putLe(u16, out, n * 2, @intCast(cp));
            n += 1;
        } else {
            if (n + 2 > NAME_UNITS) return error.NameTooLong;
            const v = cp - 0x10000;
            putLe(u16, out, n * 2, @intCast(0xD800 + (v >> 10)));
            putLe(u16, out, n * 2 + 2, @intCast(0xDC00 + (v & 0x3FF)));
            n += 2;
        }
    }
}

/// The GUID written as text ("0FC63DAF-8483-4772-8E79-3D69D8477DE4"),
/// or null if `text` is not one.
pub fn parseGuid(text: []const u8) ?Guid {
    if (text.len != 36) return null;
    var raw: [16]u8 = undefined; // in the order the text has them
    var n: usize = 0;
    var i: usize = 0;
    while (i < 36) {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (text[i] != '-') return null;
            i += 1;
            continue;
        }
        raw[n] = std.fmt.parseInt(u8, text[i..][0..2], 16) catch return null;
        n += 1;
        i += 2;
    }
    // The first three fields are stored little-endian.
    return .{ raw[3], raw[2], raw[1], raw[0], raw[5], raw[4], raw[7], raw[6] } ++ raw[8..16].*;
}

/// A GUID constant, from its text.
pub fn guid(comptime text: []const u8) Guid {
    @setEvalBranchQuota(10_000);
    return comptime parseGuid(text) orelse @compileError("not a GUID: " ++ text);
}

/// `g` as text, in `buf`.
pub fn guidText(g: Guid, buf: *[36]u8) []const u8 {
    const order = [16]u8{ 3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15 };
    const hex = "0123456789ABCDEF";
    var at: usize = 0;
    for (order, 0..) |src, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            buf[at] = '-';
            at += 1;
        }
        buf[at] = hex[g[src] >> 4];
        buf[at + 1] = hex[g[src] & 0xF];
        at += 2;
    }
    return buf;
}

// Writing a table.

/// A partition to write into a new table.
pub const NewPartition = struct {
    type_guid: Guid = LINUX_DATA,
    unique_guid: Guid,
    /// First and last block, inclusive.
    first_lba: u64,
    last_lba: u64,
    attributes: u64 = 0,
    /// UTF-8, at most `NAME_UNITS` UTF-16 code units.
    name: []const u8,
};

pub const WriteError = blk.Error || error{
    /// More than `MAX_PARTITIONS` partitions.
    TooManyPartitions,
    /// A partition that ends before it starts or lies outside the usable blocks.
    BadPartition,
    Overlap,
    NameTooLong,
    BadName,
    /// The device has no room for two headers, two arrays and a block to use.
    TooSmall,
};

/// Where `write` puts things on a device of `blocks` blocks of
/// `block_size` bytes: an array of `MAX_PARTITIONS` entries of 128 bytes in
/// each copy, the usable blocks between them. Null if the device is too
/// small for that.
pub fn layout(block_size: u32, blocks: u64) ?Header {
    const array_blocks: u64 = std.math.divCeil(u64, MAX_PARTITIONS * MIN_ENTRY_SIZE, block_size) catch return null;
    const reserved = 3 + 2 * array_blocks + 1; // the MBR, two headers, two arrays, and one block to use
    if (blocks < reserved) return null;
    return .{
        .my_lba = 1,
        .alternate_lba = blocks - 1,
        .first_usable = 2 + array_blocks,
        .last_usable = blocks - 2 - array_blocks,
        .disk_guid = UNUSED,
        .entries_lba = 2,
        .entries = MAX_PARTITIONS,
        .entry_size = MIN_ENTRY_SIZE,
        .entries_crc = 0,
    };
}

/// Write a new partition table with `parts` (in this order, entry 0
/// first) to `d`: the protective MBR (block 0's boot code, its first 446
/// bytes, is kept), the primary header and array, the backup array and
/// header, then a flush. `scratch` must be exactly one block. Nothing is
/// written unless the partitions fit (`layout`) and do not overlap.
pub fn write(d: *const blk.Device, scratch: []u8, disk_guid: Guid, parts: []const NewPartition) WriteError!void {
    if (scratch.len != d.block_size) return error.BadBuffer;
    if (d.ops.write == null) return error.ReadOnly;
    var h = layout(d.block_size, d.blocks) orelse return error.TooSmall;
    h.disk_guid = disk_guid;
    if (parts.len > MAX_PARTITIONS) return error.TooManyPartitions;
    for (parts, 0..) |a, i| {
        if (a.first_lba > a.last_lba or a.first_lba < h.first_usable or a.last_lba > h.last_usable or
            std.mem.eql(u8, &a.type_guid, &UNUSED)) return error.BadPartition;
        var units: [NAME_UNITS * 2]u8 = undefined;
        try nameToUtf16(a.name, &units);
        for (parts[i + 1 ..]) |b| {
            if (a.first_lba <= b.last_lba and b.first_lba <= a.last_lba) return error.Overlap;
        }
    }

    // The protective MBR: one record covering the disk from block 1.
    try d.read(0, 1, scratch);
    @memset(scratch[MBR_RECORDS..MBR_SIGNATURE], 0);
    if (d.block_size > 512) @memset(scratch[512..], 0);
    const r = scratch[MBR_RECORDS..][0..16];
    r[1..4].* = .{ 0x00, 0x02, 0x00 }; // CHS of block 1
    r[4] = MBR_PROTECTIVE;
    r[5..8].* = .{ 0xFF, 0xFF, 0xFF }; // CHS: past what CHS can say
    putLe(u32, r, 8, 1);
    putLe(u32, r, 12, @intCast(@min(d.blocks - 1, std.math.maxInt(u32))));
    scratch[MBR_SIGNATURE] = 0x55;
    scratch[MBR_SIGNATURE + 1] = 0xAA;
    try d.write(0, 1, scratch);

    // Both arrays, a block at a time, summed as they go.
    const array_blocks = h.arrayBlocks(d.block_size);
    const backup_array = h.last_usable + 1;
    const per_block = d.block_size / MIN_ENTRY_SIZE;
    var crc = Crc32.init();
    for (0..array_blocks) |b| {
        @memset(scratch, 0);
        for (0..per_block) |k| {
            const i = b * per_block + k;
            if (i >= parts.len or i >= MAX_PARTITIONS) break;
            const p = parts[i];
            const e = scratch[k * MIN_ENTRY_SIZE ..][0..MIN_ENTRY_SIZE];
            e[E_TYPE..][0..16].* = p.type_guid;
            e[E_UNIQUE..][0..16].* = p.unique_guid;
            putLe(u64, e, E_FIRST, p.first_lba);
            putLe(u64, e, E_LAST, p.last_lba);
            putLe(u64, e, E_ATTRIBUTES, p.attributes);
            nameToUtf16(p.name, e[E_NAME..][0 .. NAME_UNITS * 2]) catch unreachable; // checked above
        }
        // (A block larger than the whole array holds it at its start.)
        crc.update(scratch[0..@min(scratch.len, MAX_PARTITIONS * MIN_ENTRY_SIZE)]);
        try d.write(h.entries_lba + b, 1, scratch);
        try d.write(backup_array + b, 1, scratch);
    }
    h.entries_crc = crc.final();

    // The backup first, so that a table half written has a good copy
    // only where it claims one: the primary is what is looked at first.
    var backup = h;
    backup.my_lba = h.alternate_lba;
    backup.alternate_lba = h.my_lba;
    backup.entries_lba = backup_array;
    writeHeader(backup, scratch);
    try d.write(backup.my_lba, 1, scratch);
    writeHeader(h, scratch);
    try d.write(h.my_lba, 1, scratch);
    try d.flush();
}

/// Fill `b` (one block) with header `h` and its checksum.
pub fn writeHeader(h: Header, b: []u8) void {
    @memset(b, 0);
    b[H_SIGNATURE..][0..8].* = SIGNATURE.*;
    putLe(u32, b, H_REVISION, REVISION);
    putLe(u32, b, H_SIZE, HEADER_SIZE);
    putLe(u64, b, H_MY_LBA, h.my_lba);
    putLe(u64, b, H_ALTERNATE_LBA, h.alternate_lba);
    putLe(u64, b, H_FIRST_USABLE, h.first_usable);
    putLe(u64, b, H_LAST_USABLE, h.last_usable);
    b[H_DISK_GUID..][0..16].* = h.disk_guid;
    putLe(u64, b, H_ENTRIES_LBA, h.entries_lba);
    putLe(u32, b, H_ENTRIES, h.entries);
    putLe(u32, b, H_ENTRY_SIZE, h.entry_size);
    putLe(u32, b, H_ENTRIES_CRC, h.entries_crc);
    putLe(u32, b, H_CRC, Crc32.hash(b[0..HEADER_SIZE]));
}

/// Recompute the checksum of the header in `b` (one block) after a field
/// was changed: what the tests do to damage one field and not the sum.
pub fn resealHeader(b: []u8) void {
    const size = @min(le(u32, b, H_SIZE), b.len);
    putLe(u32, b, H_CRC, 0);
    putLe(u32, b, H_CRC, Crc32.hash(b[0..size]));
}

/// Byte offsets of the header's fields, for tests that damage them.
pub const header_fields = struct {
    pub const signature = H_SIGNATURE;
    pub const revision = H_REVISION;
    pub const size = H_SIZE;
    pub const crc = H_CRC;
    pub const my_lba = H_MY_LBA;
    pub const alternate_lba = H_ALTERNATE_LBA;
    pub const first_usable = H_FIRST_USABLE;
    pub const last_usable = H_LAST_USABLE;
    pub const entries_lba = H_ENTRIES_LBA;
    pub const entries = H_ENTRIES;
    pub const entry_size = H_ENTRY_SIZE;
    pub const entries_crc = H_ENTRIES_CRC;
};

/// Byte offsets of an entry's fields.
pub const entry_fields = struct {
    pub const type_guid = E_TYPE;
    pub const unique_guid = E_UNIQUE;
    pub const first_lba = E_FIRST;
    pub const last_lba = E_LAST;
    pub const attributes = E_ATTRIBUTES;
    pub const name = E_NAME;
};
