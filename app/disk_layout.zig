//! What `myos-install` (`app/bin/myos-install.zig`) puts on a disk,
//! worked out without touching one: the partitions for a disk of a given
//! size, the boot loader's configuration, Limine's first stage as it goes
//! into the MBR, and the checks that keep the program from the wrong
//! disk. Tested on the host (`tests/host/disk_layout_test.zig`).
//!
//! The layout, every partition on a whole MiB (so on a whole page and on
//! the erase blocks of a flash disk, whatever its block size):
//!
//!   1 bios-boot  1 MiB     Limine's second stage, for a BIOS (a BIOS
//!                          boot partition, as `limine bios-install` wants
//!                          on a GPT disk)
//!   2 esp        256 MiB   the EFI system partition, FAT32: Limine for
//!                          UEFI and for the BIOS's third stage, its
//!                          configuration, the kernel and the archive of
//!                          drivers it is started with
//!   3 root-a     1 GiB     the system's image (EROFS), the one booted
//!   4 root-b     1 GiB     the other image's place (for updates), empty
//!   5 state      the rest, at least 1 GiB: the machine's own files (myfs)
//!
//! The partitions have these names as their labels in the table, and
//! random unique GUIDs, by which the command line names them
//! (`root=PARTUUID=<guid> state=PARTUUID=<guid>`): a second MyOS disk in
//! the machine has the same labels, never the same GUIDs.

const std = @import("std");
const block = @import("block");
const gpt = block.gpt;

const MiB: u64 = 1 << 20;
const GiB: u64 = 1 << 30;

pub const BIOS_BYTES = 1 * MiB;
pub const ESP_BYTES = 256 * MiB;
pub const ROOT_BYTES = 1 * GiB;
pub const MIN_STATE_BYTES = 1 * GiB;
/// Where the first partition starts: the first MiB is the table's.
pub const START_BYTES = 1 * MiB;

/// The partitions, in the table's order.
pub const Part = enum(u8) {
    bios_boot,
    esp,
    root_a,
    root_b,
    state,

    /// Its label in the table.
    pub fn label(p: Part) []const u8 {
        return switch (p) {
            .bios_boot => "bios-boot",
            .esp => "esp",
            .root_a => "root-a",
            .root_b => "root-b",
            .state => "state",
        };
    }

    pub fn typeGuid(p: Part) gpt.Guid {
        return switch (p) {
            .bios_boot => gpt.BIOS_BOOT,
            .esp => gpt.EFI_SYSTEM,
            else => gpt.LINUX_DATA,
        };
    }
};

pub const COUNT = std.enums.values(Part).len;

/// Blocks of a partition, inclusive.
pub const Range = struct {
    first: u64,
    last: u64,

    pub fn blocks(r: Range) u64 {
        return r.last - r.first + 1;
    }
};

/// Where everything goes on one disk.
pub const Layout = struct {
    block_size: u32,
    blocks: u64,
    parts: [COUNT]Range,

    pub fn of(l: *const Layout, p: Part) Range {
        return l.parts[@backingInt(p)];
    }

    /// The partitions as the GPT writer takes them, with the unique GUIDs
    /// `guids` (one a partition).
    pub fn table(l: *const Layout, guids: *const [COUNT]gpt.Guid) [COUNT]gpt.NewPartition {
        var out: [COUNT]gpt.NewPartition = undefined;
        for (&out, 0..) |*n, i| {
            const p: Part = @fromBackingInt(@intCast(i));
            n.* = .{ .type_guid = p.typeGuid(), .unique_guid = guids[i], .first_lba = l.parts[i].first, .last_lba = l.parts[i].last, .name = p.label() };
        }
        return out;
    }
};

pub const LayoutError = error{
    /// A block size other than 512 to 4096 bytes, a power of two.
    BadBlockSize,
    /// The disk is smaller than `minBytes`.
    TooSmall,
};

/// The layout on a disk of `blocks` blocks of `block_size` bytes.
pub fn plan(block_size: u32, blocks: u64) LayoutError!Layout {
    if (block_size < 512 or block_size > 4096 or !std.math.isPowerOfTwo(block_size)) return error.BadBlockSize;
    const disk_bytes = std.math.mul(u64, blocks, block_size) catch std.math.maxInt(u64);
    if (disk_bytes < MIN_BYTES) return error.TooSmall;
    const h = gpt.layout(block_size, blocks) orelse return error.TooSmall;
    const per_mib = MiB / block_size;
    var l: Layout = .{ .block_size = block_size, .blocks = blocks, .parts = undefined };
    var at = START_BYTES / block_size;
    const sizes = [_]u64{ BIOS_BYTES, ESP_BYTES, ROOT_BYTES, ROOT_BYTES };
    for (sizes, 0..) |bytes, i| {
        const n = bytes / block_size;
        l.parts[i] = .{ .first = at, .last = at + n - 1 };
        at += n;
    }
    // The state: to the last whole MiB the table leaves.
    const end = (h.last_usable + 1) / per_mib * per_mib;
    if (end <= at or (end - at) * block_size < MIN_STATE_BYTES) return error.TooSmall;
    l.parts[@backingInt(Part.state)] = .{ .first = at, .last = end - 1 };
    return l;
}

/// The smallest disk `plan` takes, in bytes: the partitions with the
/// least state, and a MiB at the end for the table's backup (which takes
/// 16 KiB and a block).
pub const MIN_BYTES: u64 = START_BYTES + BIOS_BYTES + ESP_BYTES + 2 * ROOT_BYTES + MIN_STATE_BYTES + MiB;

/// `root=PARTUUID=<guid>`: a partition named on the kernel's command line
/// by its unique GUID in the table, in Linux's spelling (lower case).
/// Another MyOS disk in the same machine has the same labels, never the
/// same GUIDs.
pub fn partuuid(buf: *[36]u8, g: gpt.Guid) []const u8 {
    const text = gpt.guidText(g, buf);
    for (buf) |*c| c.* = std.ascii.toLower(c.*);
    return text;
}

/// The longest `limineConf`.
pub const LIMINE_CONF_MAX = 1024;

/// The word of the command line that lays no userland over the image
/// (`src/kernel/fs/sysdisk.zig`): the second entry's, MyOS alone.
pub const NO_USERLAND = "userland=none";

/// How long Limine shows its menu before it starts the first entry, in
/// seconds: the shortest whole time it takes (`0` would start the entry
/// at once, with no menu to choose the second one from). A key pressed
/// then stops the count.
pub const MENU_SECONDS = 1;

/// `limine.conf` on the EFI system partition, in `buf`: the kernel and
/// the archive it is started with from the same partition (`boot():`),
/// the image and the state by their partitions' unique GUIDs `root` and
/// `state`. Two entries: the system as it is, and the same with no
/// userland laid over the image (`NO_USERLAND`), MyOS alone, from where
/// a userland that does not start any more is removed.
pub fn limineConf(buf: *[LIMINE_CONF_MAX]u8, root: gpt.Guid, state: gpt.Guid) []const u8 {
    var r: [36]u8 = undefined;
    var s: [36]u8 = undefined;
    const entry =
        \\    protocol: limine
        \\    path: boot():/boot/kernel.elf
        \\    module_path: boot():/boot/initrd.tar
        \\    cmdline: root=PARTUUID={s} state=PARTUUID={s}{s}
        \\    kaslr: yes
        \\    randomise_hhdm_base: no
        \\
    ;
    const head = std.fmt.comptimePrint("timeout: {d}\n\n", .{MENU_SECONDS});
    return std.fmt.bufPrint(buf, head ++ "/MyOS\n" ++ entry ++ "\n/MyOS alone (no userland)\n" ++ entry, .{
        partuuid(&r, root), partuuid(&s, state), "",
        partuuid(&r, root), partuuid(&s, state), " " ++ NO_USERLAND,
    }) catch unreachable;
}

// Limine's boot sector (`limine bios-install` in Limine's `limine.c`):
// its code from the start of `limine-bios-hdd.bin`, with what the disk
// had at bytes 218 to 223 (a timestamp some systems keep there) and from
// 440 on (the disk's signature and the partition records: the protective
// MBR) kept, and the byte offset of the second stage at 0x1A4.
const MBR_STAMP = 218;
const MBR_STAMP_LEN = 6;
const MBR_TABLE = 440;
const STAGE2_AT = 0x1A4;

/// Block 0 of a disk whose block 0 was `old`, with Limine's first stage
/// `head` (the first 512 bytes of `limine-bios-hdd.bin`) and its second
/// stage at byte `stage2` of the disk.
pub fn bootSector(head: *const [512]u8, old: *const [512]u8, stage2: u64) [512]u8 {
    var b = head.*;
    @memcpy(b[MBR_STAMP..][0..MBR_STAMP_LEN], old[MBR_STAMP..][0..MBR_STAMP_LEN]);
    @memcpy(b[MBR_TABLE..], old[MBR_TABLE..]);
    std.mem.writeInt(u64, b[STAGE2_AT..][0..8], stage2, .little);
    return b;
}

/// Block 0 of a disk whose block 0 was `old`, with no boot code: what is
/// kept of `old` as `bootSector` keeps it, zeros in the rest. What the
/// installer writes first, so that a disk it stops on half way does not
/// start the system that was on it before.
pub fn clearedBootSector(old: *const [512]u8) [512]u8 {
    const none: [512]u8 = @splat(0);
    return bootSector(&none, old, 0);
}

/// Whether `name` is the name of a partition of the disk named `disk`,
/// as the kernel names them (`nvme0n1p2`, `sda2`).
pub fn isPartitionOf(name: []const u8, disk: []const u8) bool {
    if (!std.mem.startsWith(u8, name, disk) or name.len == disk.len) return false;
    var rest = name[disk.len..];
    if (disk.len > 0 and std.ascii.isDigit(disk[disk.len - 1])) {
        if (rest[0] != 'p') return false;
        rest = rest[1..];
    }
    if (rest.len == 0 or rest[0] == '0') return false;
    for (rest) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Whether the device `name` is a partition of one of `names`.
pub fn isPartition(name: []const u8, names: []const []const u8) bool {
    for (names) |d| {
        if (isPartitionOf(name, d)) return true;
    }
    return false;
}

/// Whether the line `typed` (as read, with its end of line) is the
/// disk's name `disk`, and nothing else: the confirmation that erases it.
pub fn confirmed(typed: []const u8, disk: []const u8) bool {
    const t = std.mem.trimEnd(u8, typed, "\r\n");
    return disk.len != 0 and std.mem.eql(u8, t, disk);
}

/// `bytes` for a person: "3.5 GiB", "512 MiB", in `buf`.
pub fn sizeText(buf: []u8, bytes: u64) []const u8 {
    const units = [_][]const u8{ "bytes", "KiB", "MiB", "GiB", "TiB" };
    var u: usize = 0;
    var whole = bytes;
    var tenths: u64 = 0;
    while (whole >= 1024 and u + 1 < units.len) : (u += 1) {
        tenths = (whole % 1024) * 10 / 1024;
        whole /= 1024;
    }
    if (u == 0 or tenths == 0) return std.fmt.bufPrint(buf, "{d} {s}", .{ whole, units[u] }) catch buf[0..0];
    return std.fmt.bufPrint(buf, "{d}.{d} {s}", .{ whole, tenths, units[u] }) catch buf[0..0];
}
