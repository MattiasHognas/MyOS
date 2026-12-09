//! What `tools/mkgpt` does to a disk, apart from the file: its command
//! line read into a `Plan`, and the plan carried out on a block device
//! with the kernel's own GPT code (`src/kernel/block/gpt.zig`). Kept apart
//! from `main.zig` so that the host tests (`tests/host/gpt_test.zig`) run
//! it on a disk in memory and read the result back with the kernel's
//! parser.
//!
//! The GUIDs are worked out from the disk's size and the partitions, so
//! the same command line makes the same bytes: a fixture can be compared,
//! and rebuilt without changing.

const std = @import("std");
const block = @import("block");
const gpt = block.gpt;

/// The usage line, for a command line that is not one.
pub const usage =
    \\usage: mkgpt [--size <bytes>[K|M|G]] [--block-size 512|4096] [--mark] <image> <name>:<first>:<last>[:<type>]...
    \\  Writes a GPT onto <image>: a protective MBR, both headers and both entry
    \\  arrays, with a partition for each <name>:<first>:<last> (blocks,
    \\  inclusive; the first is partition 1) of the type <type>: linux ("Linux
    \\  filesystem data", the default), esp, bios (a BIOS boot partition) or
    \\  a GUID.
    \\  --size        make the image, of that many bytes (else it must exist)
    \\  --block-size  the disk's block size (default 512)
    \\  --mark        write a line into the first and the last block of each
    \\                partition, for tests that read them back
;

/// The largest image `--size` makes: 1 TiB, sparse.
pub const MAX_SIZE: u64 = 1 << 40;

/// One partition to make: its name and its first and last block.
pub const Spec = struct {
    name: []const u8,
    first: u64,
    last: u64,
    type_guid: gpt.Guid = gpt.LINUX_DATA,
};

/// A command line, read.
pub const Plan = struct {
    image: []const u8 = "",
    /// Bytes to make the image with; null: it exists.
    size: ?u64 = null,
    block_size: u32 = 512,
    mark: bool = false,
    parts: [gpt.MAX_PARTITIONS]Spec = undefined,
    count: usize = 0,

    /// The partitions asked for.
    pub fn specs(p: *const Plan) []const Spec {
        return p.parts[0..p.count];
    }
};

pub const ArgError = error{
    /// Not a command line `usage` describes.
    Usage,
    /// More partitions than a table holds.
    TooManyPartitions,
    BadSize,
    BadBlockSize,
    /// A partition not written `<name>:<first>:<last>`.
    BadPartition,
};

/// Read the arguments after the program's name.
pub fn parseArgs(args: []const []const u8, plan: *Plan) ArgError!void {
    plan.* = .{};
    var i: usize = 0;
    while (i < args.len and std.mem.startsWith(u8, args[i], "--")) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--mark")) {
            plan.mark = true;
        } else if (std.mem.eql(u8, a, "--size") or std.mem.eql(u8, a, "--block-size")) {
            i += 1;
            if (i == args.len) return error.Usage;
            if (a[2] == 's') {
                plan.size = parseSize(args[i]) orelse return error.BadSize;
            } else {
                const bs = std.fmt.parseInt(u32, args[i], 10) catch return error.BadBlockSize;
                if (bs != 512 and bs != 4096) return error.BadBlockSize;
                plan.block_size = bs;
            }
        } else return error.Usage;
    }
    if (i == args.len) return error.Usage;
    plan.image = args[i];
    for (args[i + 1 ..]) |arg| {
        if (plan.count == plan.parts.len) return error.TooManyPartitions;
        plan.parts[plan.count] = parseSpec(arg) orelse return error.BadPartition;
        plan.count += 1;
    }
    if (plan.size) |s| {
        if (s % plan.block_size != 0) return error.BadSize;
    }
}

/// `<digits>[K|M|G]`, in bytes, nonzero and at most `MAX_SIZE`.
pub fn parseSize(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    const shift: u6 = switch (text[text.len - 1]) {
        'K' => 10,
        'M' => 20,
        'G' => 30,
        else => 0,
    };
    const digits = if (shift == 0) text else text[0 .. text.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    const bytes = std.math.shlExact(u64, n, shift) catch return null;
    if (bytes == 0 or bytes > MAX_SIZE) return null;
    return bytes;
}

/// `<name>:<first>:<last>[:<type>]`, or null. The type is `linux` (the
/// default), `esp`, `bios` or a GUID.
pub fn parseSpec(arg: []const u8) ?Spec {
    var it = std.mem.splitScalar(u8, arg, ':');
    const name = it.next().?;
    const first = std.fmt.parseInt(u64, it.next() orelse return null, 0) catch return null;
    const last = std.fmt.parseInt(u64, it.next() orelse return null, 0) catch return null;
    const type_guid: gpt.Guid = if (it.next()) |t| typeOf(t) orelse return null else gpt.LINUX_DATA;
    if (it.next() != null) return null;
    return .{ .name = name, .first = first, .last = last, .type_guid = type_guid };
}

fn typeOf(text: []const u8) ?gpt.Guid {
    if (std.mem.eql(u8, text, "linux")) return gpt.LINUX_DATA;
    if (std.mem.eql(u8, text, "esp")) return gpt.EFI_SYSTEM;
    if (std.mem.eql(u8, text, "bios")) return gpt.BIOS_BOOT;
    return gpt.parseGuid(text);
}

/// A GUID from `seed` and `what`, marked as a random (version 4) one.
pub fn madeGuid(seed: u64, what: []const u8) gpt.Guid {
    var g: gpt.Guid = undefined;
    std.mem.writeInt(u64, g[0..8], std.hash.Wyhash.hash(seed, what), .little);
    std.mem.writeInt(u64, g[8..16], std.hash.Wyhash.hash(seed +% 1, what), .little);
    g[7] = (g[7] & 0x0F) | 0x40; // version 4 (the high byte of the third field)
    g[8] = (g[8] & 0x3F) | 0x80; // the RFC 4122 variant
    return g;
}

/// The line `--mark` writes at the start of partition `number`'s (from
/// 1) first block (`last` false) or last block, in `buf`.
pub fn markText(buf: []u8, number: usize, last: bool) []const u8 {
    const which = if (last) "last" else "first";
    return std.fmt.bufPrint(buf, "mkgpt: the {s} block of partition {d}\n", .{ which, number }) catch unreachable;
}

pub const MakeError = gpt.WriteError || gpt.ParseError || error{
    /// The table written did not read back as it was written.
    NoReadBack,
};

/// Write the table of `specs` to `disk`, and with `mark` the lines of
/// `markText`; then read it back with the kernel's parser. `scratch` is
/// one block; `table` is room to read the table into.
pub fn make(disk: *const block.Device, scratch: []u8, table: *gpt.Table, specs: []const Spec, mark: bool) MakeError!void {
    if (specs.len > gpt.MAX_PARTITIONS) return error.TooManyPartitions;
    const seed = std.math.mul(u64, disk.blocks, disk.block_size) catch disk.blocks;
    var parts: [gpt.MAX_PARTITIONS]gpt.NewPartition = undefined;
    for (specs, 0..) |s, i| {
        var what: [64]u8 = undefined;
        const key = std.fmt.bufPrint(&what, "{d}:{d}:{d}", .{ i, s.first, s.last }) catch unreachable;
        parts[i] = .{ .type_guid = s.type_guid, .unique_guid = madeGuid(seed, key), .first_lba = s.first, .last_lba = s.last, .name = s.name };
    }
    try gpt.write(disk, scratch, madeGuid(seed, "disk"), parts[0..specs.len]);
    if (mark) {
        for (specs, 1..) |s, n| {
            for ([_]bool{ false, true }) |last| {
                @memset(scratch, 0);
                _ = markText(scratch, n, last);
                try disk.write(if (last) s.last else s.first, 1, scratch);
            }
        }
        try disk.flush();
    }
    // Read back as the kernel will.
    try gpt.parse(disk, scratch, table);
    if (table.source != .primary or table.backup_error != null or table.count != specs.len) return error.NoReadBack;
    for (table.slice(), specs) |p, s| {
        if (p.first_lba != s.first or p.last_lba != s.last or !std.mem.eql(u8, p.name(), s.name)) return error.NoReadBack;
    }
}
