//! What `tools/mkfat` puts on a disk, apart from the files: a FAT32
//! filesystem holding a tree of directories and files, written to a block
//! device (`src/kernel/block/device.zig`). Kept apart from `main.zig` (the
//! command line and the host's files) so that the host tests
//! (`tests/host/fat32_test.zig`) make images in memory with it and read
//! them back with the kernel's reader (`src/kernel/fs/fat32.zig`).
//!
//! The layout is what Microsoft's specification (fatgen103) describes and
//! `mkfs.fat` makes: 32 reserved sectors with the boot sector at 0, the
//! FSInfo sector at 1 and their backups at 6 and 7; two FATs; the root
//! directory from cluster 2. Clusters are given out in order, each
//! directory and file one contiguous run, directories before what is in
//! them. Names that are not a plain 8.3 name get a long name, and a short
//! one made as the specification says (upper case, the characters a short
//! name cannot have replaced, a "~1" tail); 8.3 names in lower case are
//! kept short with Windows NT's case bits, which Linux reads too.
//!
//! Nothing comes from the clock or chance: every time on the volume is
//! `Options.time` (or a node's own), and the volume ID is worked out from
//! it and the size, so the same tree and options make the same bytes.

const std = @import("std");
const block = @import("block");
const fat32 = @import("fat32");

/// 2026-01-01 00:00 UTC, the time on an image when no other is given.
pub const DEFAULT_TIME: i64 = 1_767_225_600;

/// A file or a directory to put on the volume.
pub const Node = struct {
    name: []const u8,
    /// A file's bytes; null for a directory (or a file read from `source`).
    data: ?[]const u8 = null,
    /// A file's bytes read as they are written, for a file too large to
    /// hold in memory (what `myos-install` puts on a disk); null: `data`.
    source: ?Source = null,
    /// A directory's contents.
    children: []const Node = &.{},
    /// Seconds since 1970; null: `Options.time`.
    mtime: ?i64 = null,
    /// Attributes to set besides the directory bit (read-only, hidden...).
    attributes: u8 = 0,

    /// Whether the node is a directory.
    pub fn isDir(n: *const Node) bool {
        return n.data == null and n.source == null;
    }

    /// A file's size in bytes (0 for a directory).
    pub fn len(n: *const Node) u64 {
        if (n.source) |s| return s.len;
        return if (n.data) |d| d.len else 0;
    }
};

/// A file's bytes, read a piece at a time: `read` fills `buf` with the
/// bytes from `offset` (all of it: the file is `len` bytes).
pub const Source = struct {
    len: u64,
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, offset: u64, buf: []u8) error{Io}!void,
};

/// How the volume is laid out.
pub const Options = struct {
    /// Bytes in a logical sector: 512 to 4096, and at least the device's
    /// block size.
    sector_size: u32 = 512,
    /// Bytes in a cluster; 0: chosen from the volume's size, as `mkfs.fat`
    /// chooses.
    cluster_size: u32 = 0,
    reserved: u32 = 32,
    fats: u32 = 2,
    /// The volume label (up to 11 characters, kept as given in upper
    /// case); also put in the root directory. Null: "NO NAME", and no
    /// label entry.
    label: ?[]const u8 = null,
    /// Seconds since 1970: every time on the volume, and the volume ID.
    time: i64 = DEFAULT_TIME,
    /// The volume's first block on its disk (the BPB's "hidden sectors").
    hidden: u32 = 0,
    /// The device is all zeros already (a new sparse image): sectors that
    /// would be written as zeros are left alone, so the image stays sparse.
    zeroed: bool = false,
};

pub const MakeError = block.Error || std.mem.Allocator.Error || error{
    BadSectorSize,
    BadClusterSize,
    /// Fewer clusters than FAT32 needs (65525).
    TooSmall,
    TooLarge,
    /// The files do not fit.
    NoSpace,
    /// A name a FAT volume cannot have: empty, "." or "..", longer than 255
    /// UTF-16 units, not UTF-8, a character Windows forbids or a control
    /// character, or ending in a dot or a space.
    BadName,
    /// Two names in one directory that FAT does not tell apart (case).
    Duplicate,
    /// More than a directory can hold (65536 entries).
    TooManyEntries,
    /// A file of 4 GiB or more.
    FileTooLarge,
    BadLabel,
    /// No short name left for a name (999999 tries).
    NoShortName,
};

/// What `make` made.
pub const Summary = struct {
    sector_size: u32,
    sectors_per_cluster: u32,
    total_sectors: u32,
    fat_sectors: u32,
    clusters: u32,
    /// Clusters taken by the directories and files.
    used: u32,
};

/// One directory or file, with where it went.
const Placed = struct {
    node: *const Node,
    first: u32 = 0,
    count: u32 = 0,
    /// Its short name, its case bits, and whether it has a long name.
    short: [11]u8 = @splat(' '),
    case: u8 = 0,
    long: bool = false,
    /// Indexes into the list of placed nodes: a directory's children, and
    /// its parent's first cluster (0 for the root, as ".." says).
    children: []u32 = &.{},
    parent_first: u32 = 0,
};

/// The geometry worked out for a device.
const Geometry = struct {
    ss: u32,
    spc: u32,
    total: u32,
    fat_sectors: u32,
    clusters: u32,

    fn dataStart(g: Geometry, o: Options) u64 {
        return o.reserved + @as(u64, o.fats) * g.fat_sectors;
    }

    fn clusterBytes(g: Geometry) u32 {
        return g.ss * g.spc;
    }
};

fn geometry(dev: *const block.Device, o: Options) MakeError!Geometry {
    const ss = o.sector_size;
    if (ss < 512 or ss > 4096 or !std.math.isPowerOfTwo(ss) or ss < dev.block_size) return error.BadSectorSize;
    if (o.reserved < 2 or o.reserved > 0xFFFF or o.fats < 1 or o.fats > 4) return error.BadSectorSize;
    const bytes = dev.bytes() orelse return error.TooLarge;
    const total64 = bytes / ss;
    if (total64 > std.math.maxInt(u32)) return error.TooLarge;
    const total: u32 = @intCast(total64);
    // mkfs.fat's choice for FAT32: 512-byte clusters up to 260 MiB, 4 KiB
    // to 8 GiB, 8 KiB to 16 GiB, 16 KiB to 32 GiB, 32 KiB above.
    var cb = o.cluster_size;
    if (cb == 0) {
        const mib = bytes >> 20;
        cb = if (mib < 260) 512 else if (mib < 8192) 4096 else if (mib < 16384) 8192 else if (mib < 32768) 16384 else 32768;
        cb = @max(cb, ss);
    }
    if (cb < ss or !std.math.isPowerOfTwo(cb) or cb / ss > 128) return error.BadClusterSize;
    const spc = cb / ss;
    // The FAT's size and the cluster count depend on each other: from a
    // FAT of one sector up until the FAT holds every cluster.
    var fat_sectors: u64 = 1;
    var clusters: u64 = 0;
    for (0..64) |_| {
        const meta = o.reserved + o.fats * fat_sectors;
        if (meta >= total) return error.TooSmall;
        clusters = (total - meta) / spc;
        const need = ((clusters + 2) * 4 + ss - 1) / ss;
        if (need <= fat_sectors) break;
        fat_sectors = need;
    }
    if (clusters < fat32.MIN_CLUSTERS) return error.TooSmall;
    if (clusters > fat32.MAX_CLUSTERS) return error.TooLarge;
    return .{ .ss = ss, .spc = spc, .total = total, .fat_sectors = @intCast(fat_sectors), .clusters = @intCast(clusters) };
}

/// Make a FAT32 filesystem on all of `dev` holding `root` (the root
/// directory's contents). `gpa` is for the layout, freed before it returns.
pub fn make(gpa: std.mem.Allocator, dev: *const block.Device, root: []const Node, o: Options) MakeError!Summary {
    const g = try geometry(dev, o);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Lay out: every node in the order it is given clusters.
    var placed: std.ArrayList(Placed) = .empty;
    const root_node: Node = .{ .name = "", .children = root };
    try placed.append(arena, .{ .node = &root_node });
    var next_free: u64 = 2;
    var i: usize = 0;
    while (i < placed.items.len) : (i += 1) {
        const node = placed.items[i].node;
        if (!node.isDir()) continue;
        const kids = node.children;
        const base: u32 = @intCast(placed.items.len);
        for (kids) |*k| try placed.append(arena, .{ .node = k });
        const indexes = try arena.alloc(u32, kids.len);
        for (indexes, 0..) |*x, j| x.* = base + @as(u32, @intCast(j));
        placed.items[i].children = indexes;
        try nameChildren(arena, placed.items, indexes);
        // Its own clusters.
        var slots: u64 = if (i == 0) @intFromBool(o.label != null) else 2;
        for (indexes) |x| slots += 1 + longEntries(placed.items[x]);
        if (slots > fat32.MAX_DIR_ENTRIES) return error.TooManyEntries;
        const count = @max(1, (slots * fat32.ENTRY_SIZE + g.clusterBytes() - 1) / g.clusterBytes());
        placed.items[i].first = @intCast(next_free);
        placed.items[i].count = @intCast(count);
        next_free += count;
        if (next_free > @as(u64, g.clusters) + 2) return error.NoSpace;
        // Its files' clusters come right after it; its directories', later.
        for (indexes) |x| {
            const p = &placed.items[x];
            p.parent_first = if (i == 0) 0 else placed.items[i].first;
            if (p.node.isDir()) continue;
            const size = p.node.len();
            if (size > std.math.maxInt(u32)) return error.FileTooLarge;
            const n = (size + g.clusterBytes() - 1) / g.clusterBytes();
            if (n == 0) continue;
            p.first = @intCast(next_free);
            p.count = @intCast(n);
            next_free += n;
            if (next_free > @as(u64, g.clusters) + 2) return error.NoSpace;
        }
    }
    const used: u32 = @intCast(next_free - 2);

    const sector = try arena.alloc(u8, g.ss);
    const dev_scratch = try arena.alloc(u8, dev.block_size);
    try writeReserved(dev, g, o, used, sector, dev_scratch);
    try writeFats(arena, dev, g, o, placed.items, @intCast(next_free), sector, dev_scratch);
    const cluster = try arena.alloc(u8, g.clusterBytes());
    for (placed.items, 0..) |*p, at| {
        if (p.count == 0) continue;
        if (p.node.isDir()) {
            const bytes = try arena.alloc(u8, @as(usize, p.count) * g.clusterBytes());
            @memset(bytes, 0);
            fillDirectory(bytes, placed.items, p, at == 0, o);
            try writeAt(dev, clusterOffset(g, o, p.first), bytes, dev_scratch);
        } else if (p.node.source) |s| {
            try writeSource(arena, dev, clusterOffset(g, o, p.first), s, g.clusterBytes(), dev_scratch);
        } else {
            const data = p.node.data.?;
            const whole = data.len - data.len % g.clusterBytes();
            try writeAt(dev, clusterOffset(g, o, p.first), data[0..whole], dev_scratch);
            if (whole < data.len) {
                @memset(cluster, 0);
                @memcpy(cluster[0 .. data.len - whole], data[whole..]);
                try writeAt(dev, clusterOffset(g, o, p.first) + whole, cluster, dev_scratch);
            }
        }
    }
    try dev.flush();
    return .{ .sector_size = g.ss, .sectors_per_cluster = g.spc, .total_sectors = g.total, .fat_sectors = g.fat_sectors, .clusters = g.clusters, .used = used };
}

/// The file `s` at `offset`, through a buffer of up to 256 KiB (whole
/// clusters of `cluster` bytes), its last cluster padded with zeros.
fn writeSource(arena: std.mem.Allocator, dev: *const block.Device, offset: u64, s: Source, cluster: u32, scratch: []u8) MakeError!void {
    const chunk: usize = @max(cluster, (256 * 1024 / cluster) * cluster);
    const buf = try arena.alloc(u8, chunk);
    var done: u64 = 0;
    while (done < s.len) {
        const n: usize = @intCast(@min(chunk, s.len - done));
        s.read(s.ctx, done, buf[0..n]) catch return error.Io;
        const whole = std.mem.alignForward(usize, n, cluster);
        @memset(buf[n..whole], 0);
        try writeAt(dev, offset + done, buf[0..whole], scratch);
        done += n;
    }
}

fn clusterOffset(g: Geometry, o: Options, c: u32) u64 {
    return (g.dataStart(o) + @as(u64, c - 2) * g.spc) * g.ss;
}

fn writeAt(dev: *const block.Device, offset: u64, data: []const u8, scratch: []u8) block.Error!void {
    return block.device.writeBytes(dev, offset, data, scratch);
}

/// Write one sector, unless it is zeros on a device that is zeros already.
fn writeSector(dev: *const block.Device, g: Geometry, o: Options, n: u64, data: []const u8, scratch: []u8) block.Error!void {
    if (o.zeroed and std.mem.allEqual(u8, data, 0)) return;
    return writeAt(dev, n * g.ss, data, scratch);
}

fn put(comptime T: type, b: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
}

/// The label as it is stored: upper case, padded with spaces.
fn labelBytes(o: Options) MakeError![11]u8 {
    var out: [11]u8 = @splat(' ');
    const text = o.label orelse return "NO NAME    ".*;
    if (text.len == 0 or text.len > 11) return error.BadLabel;
    for (text, 0..) |c, k| {
        if (c < 0x20 or c >= 0x7F or std.mem.indexOfScalar(u8, "\"*+,./:;<=>?[\\]|", c) != null) return error.BadLabel;
        out[k] = std.ascii.toUpper(c);
    }
    return out;
}

fn volumeId(g: Geometry, o: Options) u32 {
    var h = std.hash.Wyhash.init(0x6d6b_6661_74);
    h.update(std.mem.asBytes(&o.time));
    h.update(std.mem.asBytes(&g.total));
    return @truncate(h.final());
}

/// The reserved sectors: the boot sector, FSInfo, their backups, zeros.
fn writeReserved(dev: *const block.Device, g: Geometry, o: Options, used: u32, sector: []u8, scratch: []u8) MakeError!void {
    const backup: u16 = if (o.reserved >= 8) 6 else 0;
    // The boot sector.
    @memset(sector, 0);
    const b = sector;
    b[0] = 0xEB;
    b[1] = 0x58;
    b[2] = 0x90;
    @memcpy(b[3..11], "MSWIN4.1");
    put(u16, b, fat32.bpb.bytes_per_sector, @intCast(g.ss));
    b[fat32.bpb.sectors_per_cluster] = @intCast(g.spc);
    put(u16, b, fat32.bpb.reserved, @intCast(o.reserved));
    b[fat32.bpb.fats] = @intCast(o.fats);
    b[fat32.bpb.media] = 0xF8;
    put(u16, b, 24, 32); // sectors per track and heads: nothing reads them
    put(u16, b, 26, 64);
    put(u32, b, fat32.bpb.hidden, o.hidden);
    put(u32, b, fat32.bpb.total32, g.total);
    put(u32, b, fat32.bpb.fat_size32, g.fat_sectors);
    put(u32, b, fat32.bpb.root_cluster, 2);
    put(u16, b, fat32.bpb.fsinfo, 1);
    put(u16, b, fat32.bpb.backup, backup);
    b[64] = 0x80; // drive number
    b[fat32.bpb.boot_sig] = 0x29;
    put(u32, b, fat32.bpb.volume_id, volumeId(g, o));
    const label = try labelBytes(o);
    @memcpy(b[fat32.bpb.label..][0..11], &label);
    @memcpy(b[fat32.bpb.fs_type..][0..8], "FAT32   ");
    // Boot code that says the volume cannot start a machine: `int 0x18`.
    b[90] = 0xCD;
    b[91] = 0x18;
    put(u16, b, fat32.bpb.signature, 0xAA55);
    try writeAt(dev, 0, b, scratch);
    if (backup != 0) try writeAt(dev, @as(u64, backup) * g.ss, b, scratch);

    // FSInfo: the free count and where to look for a free cluster.
    @memset(sector, 0);
    put(u32, sector, fat32.fsinfo.lead, fat32.fsinfo.LEAD_SIG);
    put(u32, sector, fat32.fsinfo.struc, fat32.fsinfo.STRUC_SIG);
    put(u32, sector, fat32.fsinfo.free, g.clusters - used);
    put(u32, sector, fat32.fsinfo.next, if (used < g.clusters) used + 2 else 0xFFFF_FFFF);
    put(u32, sector, fat32.fsinfo.trail, fat32.fsinfo.TRAIL_SIG);
    try writeAt(dev, g.ss, sector, scratch);
    if (backup != 0) try writeAt(dev, @as(u64, backup + 1) * g.ss, sector, scratch);

    // The rest of the reserved area is zeros.
    @memset(sector, 0);
    for (2..o.reserved) |n| {
        if (backup != 0 and (n == backup or n == backup + 1)) continue;
        try writeSector(dev, g, o, n, sector, scratch);
    }
}

/// Every FAT: the two reserved entries (the media byte; clean and without
/// errors), then each run of clusters chained to its end.
fn writeFats(gpa: std.mem.Allocator, dev: *const block.Device, g: Geometry, o: Options, placed: []const Placed, next_free: u32, sector: []u8, scratch: []u8) MakeError!void {
    var ends = try std.DynamicBitSet.initEmpty(gpa, next_free);
    defer ends.deinit();
    for (placed) |p| {
        if (p.count != 0) ends.set(p.first + p.count - 1);
    }
    const per_sector = g.ss / 4;
    for (0..o.fats) |f| {
        const start = o.reserved + f * g.fat_sectors;
        for (0..g.fat_sectors) |s| {
            @memset(sector, 0);
            for (0..per_sector) |k| {
                const c = s * per_sector + k;
                const value: u32 = if (c == 0) 0x0FFF_FFF8 else if (c == 1) 0x0FFF_FFFF else if (c >= next_free) 0 else if (ends.isSet(c)) 0x0FFF_FFFF else @intCast(c + 1);
                put(u32, sector, k * 4, value);
            }
            try writeSector(dev, g, o, start + s, sector, scratch);
        }
    }
}

/// The entries of directory `p` into `bytes` (zeroed): "." and "..", the
/// label in the root, then each child's long-name entries and short entry.
fn fillDirectory(bytes: []u8, placed: []const Placed, p: *const Placed, is_root: bool, o: Options) void {
    var at: usize = 0;
    const t = o.time;
    if (is_root) {
        if (o.label != null) {
            const label = labelBytes(o) catch unreachable; // checked with the boot sector
            shortEntry(bytes[at..][0..32], label, fat32.ATTR.VOLUME_ID, 0, 0, 0, t);
            at += 32;
        }
    } else {
        shortEntry(bytes[at..][0..32], ".          ".*, fat32.ATTR.DIRECTORY, 0, p.first, 0, p.node.mtime orelse t);
        shortEntry(bytes[at + 32 ..][0..32], "..         ".*, fat32.ATTR.DIRECTORY, 0, p.parent_first, 0, p.node.mtime orelse t);
        at += 64;
    }
    for (p.children) |x| {
        const c = &placed[x];
        if (c.long) at += longEntriesInto(bytes[at..], c);
        const attr: u8 = (c.node.attributes & ~@as(u8, fat32.ATTR.DIRECTORY | fat32.ATTR.VOLUME_ID)) | @as(u8, if (c.node.isDir()) fat32.ATTR.DIRECTORY else 0);
        const size: u32 = @intCast(c.node.len());
        shortEntry(bytes[at..][0..32], c.short, attr, c.case, c.first, size, c.node.mtime orelse t);
        at += 32;
    }
}

fn shortEntry(e: *[32]u8, name: [11]u8, attr: u8, case: u8, first: u32, size: u32, time: i64) void {
    @memcpy(e[0..11], &name);
    e[11] = attr;
    e[12] = case;
    const ft = fat32.toFatTime(time);
    e[13] = @intCast(@mod(time, 2) * 100); // the odd second, in hundredths
    put(u16, e, 14, ft.time);
    put(u16, e, 16, ft.date);
    put(u16, e, 18, ft.date);
    put(u16, e, 20, @intCast(first >> 16));
    put(u16, e, 22, ft.time);
    put(u16, e, 24, ft.date);
    put(u16, e, 26, @truncate(first));
    put(u32, e, 28, size);
}

/// The name as UTF-16 units, in `out` (room for 255); null if it is not
/// UTF-8 or is longer than that.
fn utf16(name: []const u8, out: *[fat32.MAX_LONG_NAME]u16) ?usize {
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(name) catch return null).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            if (n + 2 > out.len) return null;
            const v = cp - 0x10000;
            out[n] = @intCast(0xD800 + (v >> 10));
            out[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
            n += 2;
        } else {
            if (n + 1 > out.len) return null;
            out[n] = @intCast(cp);
            n += 1;
        }
    }
    return n;
}

fn longEntries(p: Placed) u64 {
    if (!p.long) return 0;
    var units: [fat32.MAX_LONG_NAME]u16 = undefined;
    const n = utf16(p.node.name, &units).?; // checked by `nameChildren`
    return (n + 12) / 13;
}

/// The long-name entries of `p`, last piece first, into `out`; returns
/// their bytes.
fn longEntriesInto(out: []u8, p: *const Placed) usize {
    var units: [fat32.MAX_LONG_NAME]u16 = undefined;
    const n = utf16(p.node.name, &units).?;
    const count = (n + 12) / 13;
    const sum = fat32.checksum(&p.short);
    for (0..count) |k| {
        const seq = count - k; // 1-based piece number, the highest first
        const e = out[k * 32 ..][0..32];
        e[0] = @intCast(seq | @as(usize, if (k == 0) fat32.LAST_LONG_ENTRY else 0));
        e[11] = fat32.ATTR.LONG_NAME;
        e[12] = 0;
        e[13] = sum;
        put(u16, e, 26, 0);
        const offsets = [13]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
        for (offsets, 0..) |off, j| {
            const u = (seq - 1) * 13 + j;
            // The name, a 0 after it if there is room, then 0xFFFF.
            const v: u16 = if (u < n) units[u] else if (u == n) 0 else 0xFFFF;
            put(u16, e, off, v);
        }
    }
    return count * 32;
}

/// Characters a short name may have besides letters and digits.
const short_extra = "$%'-_@~`!(){}^#&";

fn shortChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, short_extra, c) != null;
}

/// Check every child's name, and give each a short name: its own if it is
/// a plain 8.3 name (in upper or in lower case), else one made from it.
fn nameChildren(gpa: std.mem.Allocator, placed: []Placed, children: []const u32) MakeError!void {
    var used: std.StringHashMapUnmanaged(void) = .empty;
    defer used.deinit(gpa);
    var long_names: std.StringHashMapUnmanaged(void) = .empty;
    defer long_names.deinit(gpa);
    // Names first: valid, and different from each other without regard to case.
    for (children) |x| {
        const name = placed[x].node.name;
        try checkName(name);
        const folded = try std.ascii.allocLowerString(gpa, name);
        if ((try long_names.getOrPut(gpa, folded)).found_existing) return error.Duplicate;
    }
    // Names that are short names themselves keep them.
    for (children) |x| {
        const p = &placed[x];
        if (plainShort(p.node.name)) |s| {
            const key = try gpa.dupe(u8, &s.name);
            if ((try used.getOrPut(gpa, key)).found_existing) return error.Duplicate;
            p.short = s.name;
            p.case = s.case;
            p.long = false;
        } else p.long = true;
    }
    // The others are given one, with the first numeric tail not taken;
    // the tails tried for a basis are remembered, so that a directory of
    // many names alike takes no longer than one of different names.
    var tails: std.AutoHashMapUnmanaged([11]u8, u32) = .empty;
    defer tails.deinit(gpa);
    for (children) |x| {
        const p = &placed[x];
        if (!p.long) continue;
        const basis = basisName(p.node.name);
        const tried = try tails.getOrPut(gpa, basis);
        if (!tried.found_existing) tried.value_ptr.* = 1;
        var n: u32 = tried.value_ptr.*;
        while (n < 1_000_000) : (n += 1) {
            var tail_buf: [8]u8 = undefined;
            const tail = std.fmt.bufPrint(&tail_buf, "~{d}", .{n}) catch unreachable;
            var name = basis;
            const keep = @min(basisLen(basis), 8 - tail.len);
            @memset(name[keep..8], ' ');
            @memcpy(name[keep..][0..tail.len], tail);
            if (used.contains(&name)) continue;
            try used.put(gpa, try gpa.dupe(u8, &name), {});
            p.short = name;
            tried.value_ptr.* = n + 1;
            break;
        } else return error.NoShortName;
    }
}

fn basisLen(name: [11]u8) usize {
    return std.mem.trimEnd(u8, name[0..8], " ").len;
}

fn checkName(name: []const u8) MakeError!void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.BadName;
    if (name[name.len - 1] == '.' or name[name.len - 1] == ' ') return error.BadName;
    var units: [fat32.MAX_LONG_NAME]u16 = undefined;
    _ = utf16(name, &units) orelse return error.BadName;
    for (name) |c| {
        if (c < 0x20 or c == 0x7F or std.mem.indexOfScalar(u8, "\"*/:<>?\\|", c) != null) return error.BadName;
    }
}

/// `name` as an 8.3 name if it is one: a base of 1 to 8 characters and
/// an extension of up to 3, of the characters short names have, each part
/// all in upper case or all in lower case (Windows NT's case bits).
fn plainShort(name: []const u8) ?struct { name: [11]u8, case: u8 } {
    const dot = std.mem.indexOfScalar(u8, name, '.');
    const base = name[0 .. dot orelse name.len];
    const ext = if (dot) |d| name[d + 1 ..] else "";
    if (base.len == 0 or base.len > 8 or ext.len > 3 or (dot != null and ext.len == 0)) return null;
    if (std.mem.indexOfScalar(u8, ext, '.') != null) return null;
    var out: [11]u8 = @splat(' ');
    var case: u8 = 0;
    for ([_][]const u8{ base, ext }, [_]u8{ 0x08, 0x10 }, [_]usize{ 0, 8 }) |part, bit, at| {
        var upper = false;
        var lower = false;
        for (part, 0..) |c, k| {
            if (!shortChar(c)) return null;
            upper = upper or std.ascii.isUpper(c);
            lower = lower or std.ascii.isLower(c);
            out[at + k] = std.ascii.toUpper(c);
        }
        if (upper and lower) return null;
        if (lower) case |= bit;
    }
    return .{ .name = out, .case = case };
}

/// The basis of a made short name (fatgen103, "Basis-Name Generation"):
/// upper case, characters a short name cannot have as '_', spaces and
/// leading dots dropped, the base from before the last dot and the
/// extension from after it.
fn basisName(name: []const u8) [11]u8 {
    var out: [11]u8 = @splat(' ');
    var start: usize = 0;
    while (start < name.len and name[start] == '.') start += 1;
    const trimmed = name[start..];
    const last_dot = std.mem.lastIndexOfScalar(u8, trimmed, '.');
    const base = trimmed[0 .. last_dot orelse trimmed.len];
    const ext = if (last_dot) |d| trimmed[d + 1 ..] else "";
    var n: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(base).iterator();
    while (view.nextCodepointSlice()) |cs| {
        if (n == 8) break;
        if (cs.len == 1 and (cs[0] == ' ' or cs[0] == '.')) continue;
        out[n] = if (cs.len == 1 and shortChar(cs[0])) std.ascii.toUpper(cs[0]) else '_';
        n += 1;
    }
    if (n == 0) {
        out[0] = '_';
    }
    n = 0;
    view = std.unicode.Utf8View.initUnchecked(ext).iterator();
    while (view.nextCodepointSlice()) |cs| {
        if (n == 3) break;
        if (cs.len == 1 and cs[0] == ' ') continue;
        out[8 + n] = if (cs.len == 1 and shortChar(cs[0])) std.ascii.toUpper(cs[0]) else '_';
        n += 1;
    }
    return out;
}

/// The byte at `offset` of a file `--pattern` makes: never the same for
/// long, so a read from the wrong place shows. The tests that read such a
/// file back work it out the same way.
pub fn patternByte(offset: u64) u8 {
    const x = offset *% 0x9E37_79B1;
    return @truncate((x >> 24) ^ (offset >> 9));
}

// ------------------------------------------------------------------
// The command line.

pub const usage =
    \\usage: mkfat [options] <image> [<directory>]
    \\  Makes a FAT32 filesystem in <image> (or in the part of it --offset and
    \\  --length give) holding the files and directories under <directory>.
    \\  --size <bytes>[K|M|G]   make the image, sparse, of that size
    \\  --base <image>          make the image as a copy of another first
    \\  --offset <bytes>        where the filesystem starts (default 0)
    \\  --length <bytes>        how long it is (default: to the end)
    \\  --sector-size 512|1024|2048|4096   logical sector (default 512)
    \\  --cluster-size <bytes>  (default: chosen from the size, as mkfs.fat does)
    \\  --label <text>          the volume label (up to 11 characters)
    \\  --time <seconds>        every time on the volume (default 2026-01-01)
    \\  --host-times            each file's time from the host instead
    \\  --pattern <path>:<bytes>  also a file of that many generated bytes
;

/// A file of `size` generated bytes to add at `path` (`--pattern`).
pub const Pattern = struct { path: []const u8, size: u64 };

/// What the command line asks for.
pub const Plan = struct {
    image: []const u8 = "",
    tree: ?[]const u8 = null,
    size: ?u64 = null,
    base: ?[]const u8 = null,
    offset: u64 = 0,
    length: ?u64 = null,
    host_times: bool = false,
    options: Options = .{},
    patterns: [16]Pattern = undefined,
    pattern_count: usize = 0,
};

pub const ArgError = error{ Usage, BadNumber, TooManyPatterns };

/// `<digits>[K|M|G]`, in bytes.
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
    return std.math.shlExact(u64, n, shift) catch null;
}

/// Read the arguments after the program's name.
pub fn parseArgs(args: []const []const u8, plan: *Plan) ArgError!void {
    plan.* = .{};
    var i: usize = 0;
    while (i < args.len and std.mem.startsWith(u8, args[i], "--")) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--host-times")) {
            plan.host_times = true;
            continue;
        }
        i += 1;
        if (i == args.len) return error.Usage;
        const v = args[i];
        if (std.mem.eql(u8, a, "--size")) {
            plan.size = parseSize(v) orelse return error.BadNumber;
        } else if (std.mem.eql(u8, a, "--base")) {
            plan.base = v;
        } else if (std.mem.eql(u8, a, "--offset")) {
            plan.offset = parseSize(v) orelse return error.BadNumber;
        } else if (std.mem.eql(u8, a, "--length")) {
            plan.length = parseSize(v) orelse return error.BadNumber;
        } else if (std.mem.eql(u8, a, "--sector-size")) {
            plan.options.sector_size = std.fmt.parseInt(u32, v, 10) catch return error.BadNumber;
        } else if (std.mem.eql(u8, a, "--cluster-size")) {
            plan.options.cluster_size = @intCast(@min(parseSize(v) orelse return error.BadNumber, std.math.maxInt(u32)));
        } else if (std.mem.eql(u8, a, "--label")) {
            plan.options.label = v;
        } else if (std.mem.eql(u8, a, "--time")) {
            plan.options.time = std.fmt.parseInt(i64, v, 10) catch return error.BadNumber;
        } else if (std.mem.eql(u8, a, "--pattern")) {
            const colon = std.mem.lastIndexOfScalar(u8, v, ':') orelse return error.Usage;
            if (plan.pattern_count == plan.patterns.len) return error.TooManyPatterns;
            plan.patterns[plan.pattern_count] = .{ .path = v[0..colon], .size = parseSize(v[colon + 1 ..]) orelse return error.BadNumber };
            plan.pattern_count += 1;
        } else return error.Usage;
    }
    if (i == args.len or args.len - i > 2) return error.Usage;
    plan.image = args[i];
    if (args.len - i == 2) plan.tree = args[i + 1];
}
