//! Host tests for GUID Partition Tables (`src/kernel/block/gpt.zig`):
//! tables written by the module's own writer read back, then damaged in
//! every field the reader checks, in one copy or both; blank, foreign and
//! truncated disks; and random damage, which must be refused or read as
//! partitions that are on the disk.

const std = @import("std");
const block = @import("block");
const gpt = block.gpt;
const Device = block.Device;
const Memory = block.memory.Memory;
const hf = gpt.header_fields;
const ef = gpt.entry_fields;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualSlices = std.testing.expectEqualSlices;
const expectEqualStrings = std.testing.expectEqualStrings;

const BS = 512;
const BLOCKS = 2048; // 1 MiB: usable blocks 34 ..= 2014
const DISK_GUID = gpt.guid("01234567-89AB-CDEF-0123-456789ABCDEF");

const PARTS = [_]gpt.NewPartition{
    .{ .unique_guid = gpt.guid("11111111-2222-3333-4444-555555555555"), .first_lba = 100, .last_lba = 499, .name = "one", .attributes = 1 << 60 },
    .{ .type_guid = gpt.EFI_SYSTEM, .unique_guid = gpt.guid("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"), .first_lba = 500, .last_lba = 999, .name = "two" },
};

/// A disk image in memory, with its device and a table to read into.
const Disk = struct {
    bytes: []u8,
    mem: Memory,
    table: *gpt.Table,
    scratch: []u8,

    fn init(n_blocks: u64, bs: u32) !*Disk {
        const a = std.testing.allocator;
        const d = try a.create(Disk);
        d.* = .{
            .bytes = try a.alloc(u8, @intCast(n_blocks * bs)),
            .mem = undefined,
            .table = try a.create(gpt.Table),
            .scratch = try a.alloc(u8, bs),
        };
        @memset(d.bytes, 0);
        d.mem = .{ .bytes = d.bytes, .block_size = bs };
        return d;
    }

    /// A disk with the two partitions of `PARTS`.
    fn partitioned(n_blocks: u64, bs: u32) !*Disk {
        const d = try init(n_blocks, bs);
        const dev = d.device();
        try gpt.write(&dev, d.scratch, DISK_GUID, &PARTS);
        return d;
    }

    fn deinit(d: *Disk) void {
        const a = std.testing.allocator;
        a.free(d.bytes);
        a.free(d.scratch);
        a.destroy(d.table);
        a.destroy(d);
    }

    fn device(d: *Disk) Device {
        return d.mem.device("disk");
    }

    fn parse(d: *Disk) gpt.ParseError!void {
        const dev = d.device();
        return gpt.parse(&dev, d.scratch, d.table);
    }

    fn blocks(d: *const Disk) u64 {
        return d.bytes.len / d.mem.block_size;
    }

    fn blockAt(d: *Disk, lba: u64) []u8 {
        return d.bytes[@intCast(lba * d.mem.block_size)..][0..d.mem.block_size];
    }

    fn primary(d: *Disk) []u8 {
        return d.blockAt(1);
    }

    fn backup(d: *Disk) []u8 {
        return d.blockAt(d.blocks() - 1);
    }

    /// The entry array a header points at, as bytes.
    fn array(d: *Disk, header: []u8) []u8 {
        const lba = std.mem.readInt(u64, header[hf.entries_lba..][0..8], .little);
        const n = std.mem.readInt(u32, header[hf.entries..][0..4], .little);
        const size = std.mem.readInt(u32, header[hf.entry_size..][0..4], .little);
        return d.bytes[@intCast(lba * d.mem.block_size)..][0 .. @as(usize, n) * size];
    }

    /// Make header `header` (and its array's checksum) agree with what it
    /// now says: damage that only the other checks can find.
    fn reseal(d: *Disk, header: []u8) void {
        std.mem.writeInt(u32, header[hf.entries_crc..][0..4], std.hash.Crc32.hash(d.array(header)), .little);
        gpt.resealHeader(header);
    }
};

fn put(comptime T: type, b: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
}

fn get(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

fn expectParts(t: *const gpt.Table) !void {
    try expectEqual(2, t.count);
    const p = t.slice();
    try expectEqual(0, p[0].index);
    try expectEqual(1, p[1].index);
    try expectEqualSlices(u8, &gpt.LINUX_DATA, &p[0].type_guid);
    try expectEqualSlices(u8, &gpt.EFI_SYSTEM, &p[1].type_guid);
    try expectEqualSlices(u8, &PARTS[0].unique_guid, &p[0].unique_guid);
    try expectEqual(100, p[0].first_lba);
    try expectEqual(499, p[0].last_lba);
    try expectEqual(400, p[0].blocks());
    try expectEqual(1 << 60, p[0].attributes);
    try expectEqualStrings("one", p[0].name());
    try expectEqualStrings("two", p[1].name());
}

test "a table written reads back from the primary copy" {
    const d = try Disk.partitioned(BLOCKS, BS);
    defer d.deinit();
    try d.parse();
    try expectEqual(gpt.Source.primary, d.table.source);
    try expectEqual(null, d.table.primary_error);
    try expectEqual(null, d.table.backup_error);
    try expectParts(d.table);
    const h = d.table.header;
    try expectEqual(1, h.my_lba);
    try expectEqual(BLOCKS - 1, h.alternate_lba);
    try expectEqual(34, h.first_usable);
    try expectEqual(BLOCKS - 34, h.last_usable);
    try expectEqualSlices(u8, &DISK_GUID, &h.disk_guid);
    // The backup header is as good on its own.
    const dev = d.device();
    const b = try gpt.readHeader(&dev, BLOCKS - 1, d.scratch);
    try expectEqual(BLOCKS - 33, b.entries_lba);
    try expectEqual(1, b.alternate_lba);
}

test "the writer keeps the boot code at the start of block 0 and writes a protective MBR" {
    const d = try Disk.init(BLOCKS, BS);
    defer d.deinit();
    @memcpy(d.bytes[0..5], "Hello");
    @memset(d.bytes[446..512], 0x77); // an old MBR's records: replaced
    const dev = d.device();
    try gpt.write(&dev, d.scratch, DISK_GUID, &PARTS);
    try expectEqualStrings("Hello", d.bytes[0..5]);
    try expectEqual(0xEE, d.bytes[446 + 4]);
    try expectEqual(1, get(u32, d.bytes, 446 + 8));
    try expectEqual(BLOCKS - 1, get(u32, d.bytes, 446 + 12));
    try expect(std.mem.allEqual(u8, d.bytes[462..510], 0));
    try expectEqualSlices(u8, &.{ 0x55, 0xAA }, d.bytes[510..512]);
}

test "4096-byte blocks" {
    const d = try Disk.partitioned(BLOCKS, 4096);
    defer d.deinit();
    try d.parse();
    try expectParts(d.table);
    try expectEqual(6, d.table.header.first_usable); // MBR, header, 4 blocks of entries
    put(u32, d.primary(), hf.signature, 0);
    try d.parse();
    try expectEqual(gpt.Source.backup, d.table.source);
    try expectParts(d.table);
}

test "GUIDs as text" {
    var buf: [36]u8 = undefined;
    try expectEqualStrings("0FC63DAF-8483-4772-8E79-3D69D8477DE4", gpt.guidText(gpt.LINUX_DATA, &buf));
    try expectEqualSlices(u8, &.{ 0xAF, 0x3D, 0xC6, 0x0F, 0x83, 0x84, 0x72, 0x47, 0x8E, 0x79, 0x3D, 0x69, 0xD8, 0x47, 0x7D, 0xE4 }, &gpt.LINUX_DATA);
    try expectEqual(null, gpt.parseGuid("0FC63DAF-8483-4772-8E79-3D69D8477DE"));
    try expectEqual(null, gpt.parseGuid("0FC63DAF+8483-4772-8E79-3D69D8477DE4"));
    try expectEqual(null, gpt.parseGuid("0FC63DAF-8483-4772-8E79-3D69D8477DZ4"));
}

test "names: UTF-16LE to UTF-8 and back, and what is not valid" {
    var units: [gpt.NAME_UNITS * 2]u8 = undefined;
    var out: [gpt.MAX_NAME]u8 = undefined;
    for ([_][]const u8{ "", "EFI system partition", "Ünïcødé ☃", "a😀b", comptime rep("x", 36), comptime rep("😀", 18) }) |name| {
        try gpt.nameToUtf16(name, &units);
        try expectEqualStrings(name, out[0..gpt.nameToUtf8(&units, &out)]);
    }
    try expectError(error.NameTooLong, gpt.nameToUtf16(comptime rep("x", 37), &units));
    try expectError(error.NameTooLong, gpt.nameToUtf16(comptime rep("x", 35) ++ "😀", &units)); // the pair does not fit
    try expectError(error.BadName, gpt.nameToUtf16("\xFF", &units));
    // A lone surrogate, high or low, becomes U+FFFD; so does a high one in the last unit.
    @memset(&units, 0);
    put(u16, &units, 0, 0xD800);
    put(u16, &units, 2, 'a');
    put(u16, &units, 4, 0xDC00);
    try expectEqualStrings("\u{FFFD}a\u{FFFD}", out[0..gpt.nameToUtf8(&units, &out)]);
    for (0..gpt.NAME_UNITS) |i| put(u16, &units, i * 2, 0xFFFF); // 36 units of 3 bytes: all of `out`
    try expectEqual(gpt.MAX_NAME, gpt.nameToUtf8(&units, &out));
    put(u16, &units, 70, 0xD83D); // the last unit, half a pair
    const n = gpt.nameToUtf8(&units, &out);
    try expectEqualStrings("\u{FFFD}", out[n - 3 .. n]);
    try expect(std.unicode.utf8ValidateSlice(out[0..n]));
}

/// A header field changed to `value` and the checksum made to agree.
const Damage = struct { field: usize, value: u64, size: u8 = 8, err: gpt.ParseError };

const header_damage = [_]Damage{
    .{ .field = hf.signature, .value = 0x5452_4150_2049_4645 + 1, .err = error.BadSignature },
    .{ .field = hf.revision, .value = 0x0002_0000, .size = 4, .err = error.BadRevision },
    .{ .field = hf.revision, .value = 0x0000_0100, .size = 4, .err = error.BadRevision },
    .{ .field = hf.size, .value = 91, .size = 4, .err = error.BadHeaderSize },
    .{ .field = hf.size, .value = BS + 1, .size = 4, .err = error.BadHeaderSize },
    .{ .field = hf.size, .value = 0xFFFF_FFFF, .size = 4, .err = error.BadHeaderSize },
    .{ .field = hf.my_lba, .value = 2, .err = error.BadLba },
    .{ .field = hf.my_lba, .value = 0, .err = error.BadLba },
    .{ .field = hf.my_lba, .value = BLOCKS - 20, .err = error.BadLba }, // somewhere it could be, but is not
    .{ .field = hf.alternate_lba, .value = BLOCKS, .err = error.BadLba }, // off the disk
    .{ .field = hf.alternate_lba, .value = 1, .err = error.BadLba }, // itself
    .{ .field = hf.alternate_lba, .value = 0, .err = error.BadLba },
    .{ .field = hf.alternate_lba, .value = 500, .err = error.BadLba }, // among the partitions
    .{ .field = hf.first_usable, .value = 0, .err = error.BadLba },
    .{ .field = hf.first_usable, .value = 1, .err = error.BadLba }, // the header in the usable range
    .{ .field = hf.first_usable, .value = 20, .err = error.BadLba }, // the array in the usable range
    .{ .field = hf.first_usable, .value = BLOCKS - 33, .err = error.BadLba }, // first > last
    .{ .field = hf.last_usable, .value = BLOCKS, .err = error.BadLba },
    .{ .field = hf.last_usable, .value = BLOCKS - 1, .err = error.BadLba }, // the backup header in it
    .{ .field = hf.last_usable, .value = std.math.maxInt(u64), .err = error.BadLba },
    .{ .field = hf.entries_lba, .value = 0, .err = error.BadLba },
    .{ .field = hf.entries_lba, .value = 1, .err = error.BadLba }, // over the header
    .{ .field = hf.entries_lba, .value = 100, .err = error.BadLba }, // over the partitions
    .{ .field = hf.entries_lba, .value = BLOCKS - 31, .err = error.BadLba }, // off the end
    .{ .field = hf.entries_lba, .value = std.math.maxInt(u64) - 3, .err = error.BadLba }, // overflows
    .{ .field = hf.entry_size, .value = 0, .size = 4, .err = error.BadEntrySize },
    .{ .field = hf.entry_size, .value = 64, .size = 4, .err = error.BadEntrySize },
    .{ .field = hf.entry_size, .value = 192, .size = 4, .err = error.BadEntrySize },
    .{ .field = hf.entry_size, .value = 8192, .size = 4, .err = error.BadEntrySize },
    .{ .field = hf.entry_size, .value = 0x8000_0000, .size = 4, .err = error.BadEntrySize },
    .{ .field = hf.entries, .value = 129, .size = 4, .err = error.BadLba }, // the array runs into the usable blocks
    .{ .field = hf.entries, .value = gpt.MAX_ARRAY_BYTES / 128 + 1, .size = 4, .err = error.TooManyEntries },
    .{ .field = hf.entries, .value = 0xFFFF_FFFF, .size = 4, .err = error.TooManyEntries },
};

fn damage(header: []u8, dm: Damage) void {
    switch (dm.size) {
        4 => put(u32, header, dm.field, @intCast(dm.value)),
        8 => put(u64, header, dm.field, dm.value),
        else => unreachable,
    }
}

test "every header field the reader checks, damaged in the primary: refused, and the backup used" {
    for (header_damage) |dm| {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        damage(d.primary(), dm);
        gpt.resealHeader(d.primary());
        const dev = d.device();
        try expectError(dm.err, gpt.readHeader(&dev, 1, d.scratch));
        d.parse() catch |e| {
            std.debug.print("field {d} = {d}: {s}\n", .{ dm.field, dm.value, @errorName(e) });
            return e;
        };
        try expectEqual(gpt.Source.backup, d.table.source);
        try expectEqual(dm.err, d.table.primary_error.?);
        try expectParts(d.table);
    }
}

test "every header field damaged in both copies: the primary's error" {
    for (header_damage) |dm| {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        damage(d.primary(), dm);
        gpt.resealHeader(d.primary());
        // The backup is damaged in some other way.
        put(u32, d.backup(), hf.crc, get(u32, d.backup(), hf.crc) ^ 1);
        try expectError(dm.err, d.parse());
        try expectEqual(0, d.table.count);
    }
}

test "damage only one rule catches: the usable range past the end, a header inside it" {
    const dev_blocks = BLOCKS;
    {
        // The usable range runs off the disk; the other copy is put
        // before it (in the array, which nothing else forbids).
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        put(u64, d.primary(), hf.last_usable, dev_blocks);
        put(u64, d.primary(), hf.alternate_lba, 33);
        gpt.resealHeader(d.primary());
        const dev = d.device();
        try expectError(error.BadLba, gpt.readHeader(&dev, 1, d.scratch));
    }
    {
        // The usable range starts at the header itself, and there is no
        // array to overlap it.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        put(u64, d.primary(), hf.first_usable, 1);
        put(u32, d.primary(), hf.entries, 0);
        gpt.resealHeader(d.primary());
        const dev = d.device();
        try expectError(error.BadLba, gpt.readHeader(&dev, 1, d.scratch));
    }
}

test "the header's checksum, and the array's" {
    const d = try Disk.partitioned(BLOCKS, BS);
    defer d.deinit();
    const dev = d.device();
    // A field changed without the checksum.
    d.primary()[hf.first_usable] +%= 1;
    try expectError(error.BadHeaderCrc, gpt.readHeader(&dev, 1, d.scratch));
    d.primary()[hf.first_usable] -%= 1;
    // The checksum covers header_size bytes: what is past them is not looked at...
    d.primary()[200] = 0x99;
    try d.parse();
    try expectEqual(gpt.Source.primary, d.table.source);
    // ...but a larger header_size takes them in.
    put(u32, d.primary(), hf.size, 201);
    try expectError(error.BadHeaderCrc, gpt.readHeader(&dev, 1, d.scratch));
    gpt.resealHeader(d.primary());
    _ = try gpt.readHeader(&dev, 1, d.scratch);

    // A byte of the array, in an unused entry: only the checksum shows it.
    d.array(d.primary())[100 * 128] = 1;
    try d.parse();
    try expectEqual(gpt.Source.backup, d.table.source);
    try expectEqual(error.BadEntriesCrc, d.table.primary_error.?);
    try expectParts(d.table);
    // The array's checksum itself.
    const e = d.array(d.backup());
    e[5] ^= 0x10;
    try expectError(error.BadEntriesCrc, d.parse());
}

/// Damage entry `i` of the primary array and make both checksums agree.
fn damageEntry(d: *Disk, i: usize, field: usize, value: u64) void {
    put(u64, d.array(d.primary())[i * 128 ..], field, value);
    d.reseal(d.primary());
}

test "a partition outside the usable blocks, ending before it starts, or overlapping another" {
    const cases = [_]struct { i: usize, field: usize, value: u64, err: gpt.ParseError }{
        .{ .i = 0, .field = ef.first_lba, .value = 33, .err = error.BadPartition }, // in the primary array
        .{ .i = 0, .field = ef.first_lba, .value = 0, .err = error.BadPartition },
        .{ .i = 0, .field = ef.first_lba, .value = 500, .err = error.BadPartition }, // first > last
        .{ .i = 1, .field = ef.last_lba, .value = BLOCKS - 33, .err = error.BadPartition }, // in the backup array
        .{ .i = 1, .field = ef.last_lba, .value = std.math.maxInt(u64), .err = error.BadPartition },
        .{ .i = 1, .field = ef.first_lba, .value = 499, .err = error.Overlap }, // by one block
        .{ .i = 0, .field = ef.last_lba, .value = 500, .err = error.Overlap },
        .{ .i = 0, .field = ef.first_lba, .value = 600, .err = error.BadPartition }, // first > last again
    };
    for (cases) |c| {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        damageEntry(d, c.i, c.field, c.value);
        const dev = d.device();
        const h = try gpt.readHeader(&dev, 1, d.scratch);
        try expectError(c.err, gpt.readEntries(&dev, h, d.scratch, d.table));
        try expectEqual(0, d.table.count);
        try d.parse();
        try expectEqual(gpt.Source.backup, d.table.source);
        try expectEqual(c.err, d.table.primary_error.?);
    }
    // One partition inside another, and the same one twice.
    {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        damageEntry(d, 1, ef.first_lba, 200);
        damageEntry(d, 1, ef.last_lba, 300);
        try d.parse();
        try expectEqual(error.Overlap, d.table.primary_error.?);
    }
    {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        @memcpy(d.array(d.primary())[128..256], d.array(d.primary())[0..128]);
        d.reseal(d.primary());
        try d.parse();
        try expectEqual(error.Overlap, d.table.primary_error.?);
    }
}

test "partitions at the very edges of the usable blocks are fine" {
    const d = try Disk.partitioned(BLOCKS, BS);
    defer d.deinit();
    damageEntry(d, 0, ef.first_lba, 34);
    damageEntry(d, 1, ef.last_lba, BLOCKS - 34);
    try d.parse();
    try expectEqual(gpt.Source.primary, d.table.source);
    try expectEqual(34, d.table.slice()[0].first_lba);
    try expectEqual(BLOCKS - 34, d.table.slice()[1].last_lba);
}

test "an unused entry is skipped and the others keep their numbers" {
    const d = try Disk.partitioned(BLOCKS, BS);
    defer d.deinit();
    @memset(d.array(d.primary())[0..16], 0); // entry 0's type
    d.reseal(d.primary());
    try d.parse();
    try expectEqual(1, d.table.count);
    try expectEqual(1, d.table.slice()[0].index);
    try expectEqualStrings("two", d.table.slice()[0].name());
}

test "other entry sizes: 256 bytes, and 4096 (larger than a block)" {
    for ([_]u32{ 256, 4096 }) |size| {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        // The same 16 KiB array, cut differently: entry 0 stays where it is.
        put(u32, d.primary(), hf.entry_size, size);
        put(u32, d.primary(), hf.entries, 128 * 128 / size);
        // Entry 1 moves to where the new size puts it.
        const a = d.array(d.primary());
        @memcpy(a[size..][0..128], a[128..256]);
        @memset(a[128..256], 0);
        d.reseal(d.primary());
        try d.parse();
        try expectEqual(gpt.Source.primary, d.table.source);
        try expectEqual(2, d.table.count);
        try expectEqualStrings("two", d.table.slice()[1].name());
        try expectEqual(1, d.table.slice()[1].index);
    }
}

test "a table of no entries, and one written with no partitions" {
    {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        put(u32, d.primary(), hf.entries, 0);
        d.reseal(d.primary());
        try d.parse();
        try expectEqual(gpt.Source.primary, d.table.source);
        try expectEqual(0, d.table.count);
    }
    {
        const d = try Disk.init(BLOCKS, BS);
        defer d.deinit();
        const dev = d.device();
        try gpt.write(&dev, d.scratch, DISK_GUID, &.{});
        try d.parse();
        try expectEqual(0, d.table.count);
    }
}

test "blank and foreign disks have no GPT; that is not damage" {
    {
        const d = try Disk.init(BLOCKS, BS); // all zero
        defer d.deinit();
        try expectError(error.NotGpt, d.parse());
    }
    {
        const d = try Disk.init(BLOCKS, BS);
        defer d.deinit();
        @memset(d.bytes, 0xFF);
        try expectError(error.NotGpt, d.parse());
    }
    {
        // An MBR with a partition of another type.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        d.bytes[446 + 4] = 0x83;
        try expectError(error.NotGpt, d.parse());
        // A hybrid MBR, with the 0xEE record second, is fine.
        d.bytes[462 + 4] = 0xEE;
        try d.parse();
        // Without the boot signature it is no MBR at all.
        d.bytes[511] = 0;
        try expectError(error.NotGpt, d.parse());
    }
    {
        // A protective MBR and nothing else.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        @memset(d.bytes[512..], 0);
        try expectError(error.BadSignature, d.parse());
    }
    {
        // A GPT whose MBR was wiped.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        @memset(d.bytes[0..512], 0);
        try expectError(error.NotGpt, d.parse());
    }
}

test "a truncated disk: the table names blocks that are no longer there" {
    for ([_]u64{ 1, 2, 3, 34, 1024, BLOCKS - 1 }) |size| {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        var dev = d.device();
        dev.blocks = size;
        const r = gpt.parse(&dev, d.scratch, d.table);
        try expect(std.meta.isError(r));
        try expectEqual(0, d.table.count);
    }
    {
        // Too short for the header: the read itself is refused.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        var dev = d.device();
        dev.blocks = 1;
        try expectError(error.OutOfRange, gpt.parse(&dev, d.scratch, d.table));
        dev.blocks = 0;
        try expectError(error.OutOfRange, gpt.parse(&dev, d.scratch, d.table));
    }
    {
        // A disk that grew: the backup is not at the end any more, but the
        // primary is good, and is used.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        const grown = try std.testing.allocator.alloc(u8, 2 * BLOCKS * BS);
        defer std.testing.allocator.free(grown);
        @memset(grown, 0);
        @memcpy(grown[0..d.bytes.len], d.bytes);
        var m: Memory = .{ .bytes = grown, .block_size = BS };
        const dev = m.device("grown");
        try gpt.parse(&dev, d.scratch, d.table);
        try expectParts(d.table);
        try expectEqual(null, d.table.backup_error); // where the primary says it is
    }
}

test "the backup is used when the primary is gone, and not needed when it is good" {
    {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        @memset(d.primary(), 0);
        try d.parse();
        try expectEqual(gpt.Source.backup, d.table.source);
        try expectEqual(error.BadSignature, d.table.primary_error.?);
        try expectParts(d.table);
        try expectEqual(BLOCKS - 1, d.table.header.my_lba);
    }
    {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        @memset(d.backup(), 0);
        @memset(d.array(d.primary())[200..300], 0xAB); // the primary's array, damaged too
        try expectError(error.BadEntriesCrc, d.parse());
    }
    {
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        @memset(d.backup(), 0);
        try d.parse();
        try expectEqual(gpt.Source.primary, d.table.source);
        try expectEqual(error.BadSignature, d.table.backup_error.?);
        try expectParts(d.table);
    }
}

/// A device that fails when a given block is read.
const Failing = struct {
    inner: Device,
    bad: u64,
    const ops: block.Ops = .{ .read = read };
    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block.Error!void {
        const f: *Failing = @ptrCast(@alignCast(ctx));
        if (f.bad >= lba and f.bad < lba + count) return error.Io;
        return f.inner.read(lba, count, buf);
    }
};

test "a disk that fails a read: the error, or the other copy" {
    const d = try Disk.partitioned(BLOCKS, BS);
    defer d.deinit();
    var f: Failing = .{ .inner = d.device(), .bad = 0 };
    const dev: Device = .{ .name = "failing", .block_size = BS, .blocks = BLOCKS, .ctx = &f, .ops = &Failing.ops };
    try expectError(error.Io, gpt.parse(&dev, d.scratch, d.table));
    f.bad = 10; // in the primary array
    try gpt.parse(&dev, d.scratch, d.table);
    try expectEqual(gpt.Source.backup, d.table.source);
    try expectEqual(error.Io, d.table.primary_error.?);
    f.bad = 1;
    try gpt.parse(&dev, d.scratch, d.table);
    try expectEqual(gpt.Source.backup, d.table.source);
    // Both copies' arrays unreadable.
    @memset(d.array(d.backup())[0..16], 0x01);
    try expectError(error.Io, gpt.parse(&dev, d.scratch, d.table));
    // A scratch that is not one block.
    try expectError(error.BadBuffer, gpt.parse(&dev, d.scratch[0..256], d.table));
}

test "the writer refuses what it could not write right" {
    const d = try Disk.init(BLOCKS, BS);
    defer d.deinit();
    const dev = d.device();
    const g = gpt.guid("00000000-0000-0000-0000-000000000001");
    const W = gpt.NewPartition;
    try expectError(error.Overlap, gpt.write(&dev, d.scratch, DISK_GUID, &.{ W{ .unique_guid = g, .first_lba = 100, .last_lba = 200, .name = "a" }, W{ .unique_guid = g, .first_lba = 200, .last_lba = 300, .name = "b" } }));
    try expectError(error.BadPartition, gpt.write(&dev, d.scratch, DISK_GUID, &.{W{ .unique_guid = g, .first_lba = 33, .last_lba = 200, .name = "a" }}));
    try expectError(error.BadPartition, gpt.write(&dev, d.scratch, DISK_GUID, &.{W{ .unique_guid = g, .first_lba = 100, .last_lba = BLOCKS - 33, .name = "a" }}));
    try expectError(error.BadPartition, gpt.write(&dev, d.scratch, DISK_GUID, &.{W{ .unique_guid = g, .first_lba = 200, .last_lba = 100, .name = "a" }}));
    try expectError(error.BadPartition, gpt.write(&dev, d.scratch, DISK_GUID, &.{W{ .type_guid = gpt.UNUSED, .unique_guid = g, .first_lba = 100, .last_lba = 200, .name = "a" }}));
    try expectError(error.NameTooLong, gpt.write(&dev, d.scratch, DISK_GUID, &.{W{ .unique_guid = g, .first_lba = 100, .last_lba = 200, .name = comptime rep("n", 37) }}));
    var many: [129]W = undefined;
    for (&many, 0..) |*p, i| p.* = .{ .unique_guid = g, .first_lba = 34 + i, .last_lba = 34 + i, .name = "" };
    try expectError(error.TooManyPartitions, gpt.write(&dev, d.scratch, DISK_GUID, &many));
    try expect(std.mem.allEqual(u8, d.bytes, 0)); // nothing was written
    // 128 one-block partitions fill the array.
    try gpt.write(&dev, d.scratch, DISK_GUID, many[0..128]);
    try d.parse();
    try expectEqual(128, d.table.count);
    try expectEqual(127, d.table.slice()[127].index);

    var small = d.mem;
    small.bytes = d.bytes[0 .. 67 * BS]; // two headers, two arrays, the MBR: no block left to use
    const sdev = small.device("small");
    try expectError(error.TooSmall, gpt.write(&sdev, d.scratch, DISK_GUID, &.{}));
    small.bytes = d.bytes[0 .. 68 * BS];
    const sdev2 = small.device("small");
    try gpt.write(&sdev2, d.scratch, DISK_GUID, &.{});
    small.read_only = true;
    const ro = small.device("ro");
    try expectError(error.ReadOnly, gpt.write(&ro, d.scratch, DISK_GUID, &.{}));
}

test "random damage is refused or read as partitions on the disk, never more" {
    const blocks = 256; // usable 34 ..= 222
    const d = try Disk.init(blocks, BS);
    defer d.deinit();
    const dev = d.device();
    try gpt.write(&dev, d.scratch, DISK_GUID, &.{
        .{ .unique_guid = DISK_GUID, .first_lba = 40, .last_lba = 99, .name = "a" },
        .{ .unique_guid = DISK_GUID, .first_lba = 100, .last_lba = 222, .name = "b" },
    });
    const good = try std.testing.allocator.dupe(u8, d.bytes);
    defer std.testing.allocator.free(good);

    var prng = std.Random.DefaultPrng.init(0x6770_7431);
    const rand = prng.random();
    var parsed: usize = 0;
    var from_backup: usize = 0;
    // Where the table is: the MBR, the primary header and array, the backup array and header.
    const metadata = [_][2]usize{ .{ 0, 34 * BS }, .{ (blocks - 33) * BS, blocks * BS } };
    var touched: [16]usize = undefined;
    for (0..20_000) |_| {
        const n = rand.intRangeAtMost(usize, 1, touched.len);
        for (touched[0..n]) |*at| {
            const r = metadata[rand.uintLessThan(usize, 2)];
            // Mostly the headers and the first entries, where damage is noticed.
            at.* = if (rand.boolean()) rand.intRangeLessThan(usize, r[0], r[1]) else switch (rand.uintLessThan(u8, 3)) {
                0 => 512 + rand.uintLessThan(usize, 92),
                1 => (blocks - 1) * BS + rand.uintLessThan(usize, 92),
                else => 1024 + rand.uintLessThan(usize, 256),
            };
            d.bytes[at.*] = switch (rand.uintLessThan(u8, 4)) {
                0 => 0,
                1 => 0xFF,
                else => rand.int(u8),
            };
        }
        // Sometimes the checksums are made to agree, so that the other checks are reached.
        if (rand.uintLessThan(u8, 3) == 0) {
            const h = if (rand.boolean()) d.primary() else d.backup();
            const lba = get(u64, h, hf.entries_lba);
            const count = get(u32, h, hf.entries);
            const size = get(u32, h, hf.entry_size);
            if (lba < blocks and count <= 128 and size <= 4096 and (lba * BS + @as(u64, count) * size) <= d.bytes.len)
                d.reseal(h)
            else if (get(u32, h, hf.size) <= BS)
                gpt.resealHeader(h);
        }
        if (d.parse()) {
            parsed += 1;
            if (d.table.source == .backup) from_backup += 1;
            const h = d.table.header;
            try expect(h.first_usable <= h.last_usable and h.last_usable < blocks);
            const parts = d.table.slice();
            for (parts, 0..) |p, i| {
                try expect(p.first_lba >= h.first_usable and p.last_lba <= h.last_usable and p.first_lba <= p.last_lba);
                try expect(std.unicode.utf8ValidateSlice(p.name()));
                _ = try block.partition.Partition.init(&dev, p.first_lba, p.blocks());
                for (parts[i + 1 ..]) |q| try expect(p.last_lba < q.first_lba or q.last_lba < p.first_lba);
            }
        } else |_| {
            try expectEqual(0, d.table.count);
        }
        @memcpy(d.bytes, good); // (the reseal may have touched more than the bytes changed)
    }
    // The loop reached both outcomes, and the backup.
    try expect(parsed > 100 and parsed < 20_000 and from_backup > 10);
}

test "a good primary with a damaged or different backup: the primary is used, and what is wrong is told" {
    {
        // The backup header's checksum.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        d.backup()[hf.first_usable] ^= 1;
        try d.parse();
        try expectEqual(gpt.Source.primary, d.table.source);
        try expectEqual(error.BadHeaderCrc, d.table.backup_error.?);
        try expectParts(d.table);
    }
    {
        // The backup's array, in an unused entry.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        d.array(d.backup())[50 * 128] = 1;
        try d.parse();
        try expectEqual(error.BadEntriesCrc, d.table.backup_error.?);
        try expectParts(d.table);
    }
    {
        // A good backup of another table: a partition moved, both sums made to agree.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        put(u64, d.array(d.backup()), ef.last_lba, 450);
        d.reseal(d.backup());
        try d.parse();
        try expectEqual(error.Mismatch, d.table.backup_error.?);
        try expectParts(d.table);
    }
    {
        // A backup that does not point back at the primary.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        put(u64, d.backup(), hf.alternate_lba, 2);
        gpt.resealHeader(d.backup());
        try d.parse();
        try expectEqual(error.Mismatch, d.table.backup_error.?);
    }
    {
        // The primary says the backup is somewhere it is not.
        const d = try Disk.partitioned(BLOCKS, BS);
        defer d.deinit();
        put(u64, d.primary(), hf.alternate_lba, BLOCKS - 2);
        gpt.resealHeader(d.primary());
        try d.parse();
        try expectEqual(gpt.Source.primary, d.table.source);
        try expectEqual(error.BadSignature, d.table.backup_error.?);
    }
}

/// A primary table of 256 entries, the first `used` of them one-block
/// partitions from block 100, its usable blocks after its 64 blocks of
/// entries; the backup zeroed, so only the primary can be read.
fn bigTable(d: *Disk, used: usize) void {
    @memset(d.bytes[BS..], 0);
    const array = d.bytes[2 * BS ..][0 .. 256 * 128];
    for (0..used) |i| {
        const e = array[i * 128 ..][0..128];
        e[0..16].* = gpt.LINUX_DATA;
        put(u64, e, ef.first_lba, 100 + i);
        put(u64, e, ef.last_lba, 100 + i);
    }
    gpt.writeHeader(.{
        .my_lba = 1,
        .alternate_lba = BLOCKS - 1,
        .first_usable = 66,
        .last_usable = BLOCKS - 2,
        .disk_guid = DISK_GUID,
        .entries_lba = 2,
        .entries = 256,
        .entry_size = 128,
        .entries_crc = std.hash.Crc32.hash(array),
    }, d.primary());
}

test "an array of more than 128 entries is read; more than 128 partitions are refused" {
    const d = try Disk.partitioned(BLOCKS, BS);
    defer d.deinit();
    bigTable(d, 128);
    try d.parse();
    try expectEqual(128, d.table.count);
    try expectEqual(127, d.table.slice()[127].index);
    try expectEqual(error.BadSignature, d.table.backup_error.?);
    bigTable(d, 129);
    try expectError(error.TooManyPartitions, d.parse());
    try expectEqual(0, d.table.count);
}

test "a header made by hand is still bounded when its array is read" {
    const d = try Disk.partitioned(BLOCKS, BS);
    defer d.deinit();
    const dev = d.device();
    var h = try gpt.readHeader(&dev, 1, d.scratch);
    h.entries_lba = std.math.maxInt(u64); // refused by the device, without overflow
    try expectError(error.OutOfRange, gpt.readEntries(&dev, h, d.scratch, d.table));
    h.entries_lba = BLOCKS - 1;
    try expectError(error.OutOfRange, gpt.readEntries(&dev, h, d.scratch, d.table));
    h.entries_lba = 2;
    h.entries = std.math.maxInt(u32);
    h.entry_size = 4096;
    try expectError(error.TooManyEntries, gpt.readEntries(&dev, h, d.scratch, d.table));
    h.entries = 128;
    h.entry_size = 100;
    try expectError(error.BadEntrySize, gpt.readEntries(&dev, h, d.scratch, d.table));
    // Usable blocks past the end of the disk: the partitions are still
    // checked against the disk itself.
    h.entry_size = 128;
    h.last_usable = std.math.maxInt(u64);
    const a = d.array(d.primary());
    put(u64, a[128..], ef.last_lba, BLOCKS);
    h.entries_crc = std.hash.Crc32.hash(a);
    try expectError(error.BadPartition, gpt.readEntries(&dev, h, d.scratch, d.table));
}

test "tools/mkgpt: its command line, and what it writes reads back with the kernel's parser" {
    const mkgpt = @import("mkgpt");
    var plan: mkgpt.Plan = undefined;
    // What build.zig makes the QEMU tests' disk with.
    try mkgpt.parseArgs(&.{ "--size", "8M", "--mark", "disk.img", "one:2048:6143", "two:6144:14335" }, &plan);
    try expectEqual(8 << 20, plan.size.?);
    try expectEqual(512, plan.block_size);
    try expect(plan.mark);
    try expectEqualStrings("disk.img", plan.image);
    try expectEqual(2, plan.count);
    try expectEqual(14335, plan.specs()[1].last);

    for ([_]u32{ 512, 4096 }) |bs| {
        const blocks = (8 << 20) / bs;
        const d = try Disk.init(blocks, bs);
        defer d.deinit();
        @memcpy(d.bytes[0..5], "Hello"); // boot code: kept
        const dev = d.device();
        const first: u64 = if (bs == 512) 2048 else 256;
        const specs = [_]mkgpt.Spec{
            .{ .name = "one", .first = first, .last = first + 99 },
            .{ .name = "zwei-☃", .first = first + 100, .last = blocks - 1000 },
        };
        try mkgpt.make(&dev, d.scratch, d.table, &specs, true);
        try d.parse();
        try expectEqual(gpt.Source.primary, d.table.source);
        try expectEqual(null, d.table.backup_error);
        try expectEqual(2, d.table.count);
        try expectEqualStrings("zwei-☃", d.table.slice()[1].name());
        try expectEqual(first + 100, d.table.slice()[1].first_lba);
        try expectEqualSlices(u8, &gpt.LINUX_DATA, &d.table.slice()[0].type_guid);
        try expectEqualStrings("Hello", d.bytes[0..5]);
        var text: [64]u8 = undefined;
        try expect(std.mem.startsWith(u8, d.blockAt(first + 99), mkgpt.markText(&text, 1, true)));
        try expect(std.mem.startsWith(u8, d.blockAt(first + 100), mkgpt.markText(&text, 2, false)));
        // The same command line makes the same bytes.
        const again = try Disk.init(blocks, bs);
        defer again.deinit();
        @memcpy(again.bytes[0..5], "Hello");
        const dev2 = again.device();
        try mkgpt.make(&dev2, again.scratch, again.table, &specs, true);
        try expectEqualSlices(u8, d.bytes, again.bytes);
    }

    // Command lines that are not one, and partitions that do not fit.
    try expectError(error.Usage, mkgpt.parseArgs(&.{}, &plan));
    try expectError(error.Usage, mkgpt.parseArgs(&.{ "--size", "1M" }, &plan));
    try expectError(error.Usage, mkgpt.parseArgs(&.{ "--frob", "x.img" }, &plan));
    try expectError(error.BadSize, mkgpt.parseArgs(&.{ "--size", "0", "x.img" }, &plan));
    try expectError(error.BadSize, mkgpt.parseArgs(&.{ "--size", "100", "x.img" }, &plan)); // not whole blocks
    try expectError(error.BadSize, mkgpt.parseArgs(&.{ "--size", "99999999999G", "x.img" }, &plan));
    try expectError(error.BadBlockSize, mkgpt.parseArgs(&.{ "--block-size", "1024", "x.img" }, &plan));
    try expectError(error.BadPartition, mkgpt.parseArgs(&.{ "x.img", "a:1" }, &plan));
    try expectError(error.BadPartition, mkgpt.parseArgs(&.{ "x.img", "a:1:2:3" }, &plan)); // no such type
    try expectError(error.BadPartition, mkgpt.parseArgs(&.{ "x.img", "a:1:2:esp:4" }, &plan));
    try mkgpt.parseArgs(&.{ "x.img", "a:1:2:bios", "b:3:4:esp", "c:5:6:linux", "d:7:8:0FC63DAF-8483-4772-8E79-3D69D8477DE4" }, &plan);
    try expect(std.mem.eql(u8, &plan.parts[0].type_guid, &gpt.BIOS_BOOT));
    try expect(std.mem.eql(u8, &plan.parts[1].type_guid, &gpt.EFI_SYSTEM));
    try expect(std.mem.eql(u8, &plan.parts[2].type_guid, &gpt.LINUX_DATA));
    try expect(std.mem.eql(u8, &plan.parts[3].type_guid, &gpt.LINUX_DATA));
    try expectError(error.BadPartition, mkgpt.parseArgs(&.{ "x.img", "a:-1:2" }, &plan));
    var many: [130][]const u8 = @splat("p:100:100");
    many[0] = "x.img";
    try expectError(error.TooManyPartitions, mkgpt.parseArgs(&many, &plan));
    try mkgpt.parseArgs(many[0..129], &plan);
    {
        const d = try Disk.init(BLOCKS, BS);
        defer d.deinit();
        const dev = d.device();
        try expectError(error.BadPartition, mkgpt.make(&dev, d.scratch, d.table, &.{.{ .name = "a", .first = 10, .last = 20 }}, false));
        try expectError(error.Overlap, mkgpt.make(&dev, d.scratch, d.table, &.{ .{ .name = "a", .first = 100, .last = 200 }, .{ .name = "b", .first = 200, .last = 300 } }, false));
        try expect(std.mem.allEqual(u8, d.bytes, 0));
        // An image that loses what is written to its last block (the
        // backup header) is caught by the reading back.
        var lossy: Lossy = .{ .inner = dev };
        const ldev: Device = .{ .name = "lossy", .block_size = BS, .blocks = BLOCKS, .ctx = &lossy, .ops = &Lossy.ops };
        try expectError(error.NoReadBack, mkgpt.make(&ldev, d.scratch, d.table, &.{.{ .name = "a", .first = 100, .last = 200 }}, false));
    }
}

/// A device that drops every write to its last block.
const Lossy = struct {
    inner: Device,
    const ops: block.Ops = .{ .read = read, .write = write };
    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block.Error!void {
        const l: *Lossy = @ptrCast(@alignCast(ctx));
        return l.inner.read(lba, count, buf);
    }
    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block.Error!void {
        const l: *Lossy = @ptrCast(@alignCast(ctx));
        if (lba + count == l.inner.blocks) return;
        return l.inner.write(lba, count, data);
    }
};

/// `s` written `n` times over.
fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

test "a partition named as the command line names it: two disks of one layout told apart by PARTUUID" {
    const named = block.named;
    // Two disks with the same labels, as two MyOS disks in one machine
    // have, and each partition with a unique GUID of its own.
    const other = [_]gpt.NewPartition{
        .{ .unique_guid = gpt.guid("99999999-2222-3333-4444-555555555555"), .first_lba = 100, .last_lba = 499, .name = "one" },
        .{ .type_guid = gpt.EFI_SYSTEM, .unique_guid = gpt.guid("BBBBBBBB-BBBB-CCCC-DDDD-EEEEEEEEEEEE"), .first_lba = 500, .last_lba = 999, .name = "two" },
    };
    const first = try Disk.partitioned(BLOCKS, BS);
    defer first.deinit();
    const second = try Disk.init(BLOCKS, BS);
    defer second.deinit();
    {
        const dev = second.device();
        try gpt.write(&dev, second.scratch, DISK_GUID, &other);
    }
    try first.parse();
    try second.parse();
    // Every partition of the machine, the first disk's first, as the
    // kernel registers them.
    var all: [4]gpt.Partition = undefined;
    @memcpy(all[0..2], first.table.slice());
    @memcpy(all[2..4], second.table.slice());
    const Find = struct {
        fn of(parts: []const gpt.Partition, what: []const u8) ?usize {
            const n = named.parse(what) orelse return null;
            for (parts, 0..) |*p, i| if (named.matches(n, p.name(), p.unique_guid)) return i;
            return null;
        }
    };
    // By label: the first disk's, whichever is meant.
    try expectEqual(@as(?usize, 1), Find.of(&all, "LABEL=two"));
    // By unique GUID: the one partition, on either disk, in either case.
    try expectEqual(@as(?usize, 1), Find.of(&all, "PARTUUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"));
    try expectEqual(@as(?usize, 3), Find.of(&all, "PARTUUID=bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee"));
    try expectEqual(@as(?usize, 2), Find.of(&all, "PARTUUID=99999999-2222-3333-4444-555555555555"));
    try expectEqual(@as(?usize, 0), Find.of(&all, "PARTUUID=11111111-2222-3333-4444-555555555555"));
    try expectEqual(@as(?usize, null), Find.of(&all, "PARTUUID=11111111-2222-3333-4444-555555555556"));
    // Names that name nothing.
    try expect(named.parse("PARTUUID=") == null);
    try expect(named.parse("PARTUUID=one") == null);
    try expect(named.parse("PARTUUID=11111111-2222-3333-4444-5555555555550") == null);
    try expect(named.parse("LABEL=") == null);
    try expect(named.parse("/dev/") == null);
    try expectEqualStrings("nvme0n1p2", (named.parse("/dev/nvme0n1p2") orelse return error.Unnamed).device);
    try expectEqualStrings("nvme0n1p2", (named.parse("nvme0n1p2") orelse return error.Unnamed).device);
}
