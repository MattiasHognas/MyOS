//! Host tests for the FAT32 reader (`src/kernel/fs/fat32.zig`) and the
//! tool that makes FAT32 volumes (`tools/mkfat`): volumes made in memory
//! read back; boot sectors damaged field by field; FAT12, FAT16 and exFAT
//! refused; damaged cluster chains and directory entries; names at their
//! limits; a directory of thousands of entries; 512- and 4096-byte
//! sectors; device errors; random damage with a fixed seed that never
//! crashes, hangs or reads off the device; and, where the host has them,
//! Linux's own `mkfs.fat`, `mcopy` and `fsck.fat` on both sides.
//!
//! The devices are the block layer's (`block.Device`): a sparse one here
//! (a FAT32 volume is at least 32 MiB, mostly zeros), which records any
//! request the reader makes outside it, and the layer's own memory device.

const std = @import("std");
const block = @import("block");
const fat32 = @import("fat32");
const mkfat = @import("mkfat");
const Node = mkfat.Node;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

/// A device of zeros but for the blocks written to it.
const Sparse = struct {
    block_size: u32,
    blocks: u64,
    map: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    /// A block whose reads fail, as a bad sector does.
    fail: ?u64 = null,
    /// Asked for something off the device, or with a wrong buffer: never.
    outside: bool = false,
    reads: u64 = 0,

    const ops: block.Ops = .{ .read = read, .write = write };

    fn init(bytes: u64, block_size: u32) Sparse {
        return .{ .block_size = block_size, .blocks = bytes / block_size };
    }

    fn deinit(s: *Sparse) void {
        var it = s.map.valueIterator();
        while (it.next()) |b| gpa.free(b.*);
        s.map.deinit(gpa);
    }

    fn device(s: *Sparse) block.Device {
        return .{ .name = "sparse", .block_size = s.block_size, .blocks = s.blocks, .ctx = s, .ops = &ops };
    }

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block.Error!void {
        const s: *Sparse = @ptrCast(@alignCast(ctx));
        s.reads += 1;
        for (0..count) |i| {
            const n = lba + i;
            if (s.fail == n) return error.Io;
            const out = buf[i * s.block_size ..][0..s.block_size];
            if (s.map.get(n)) |b| @memcpy(out, b) else @memset(out, 0);
        }
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block.Error!void {
        const s: *Sparse = @ptrCast(@alignCast(ctx));
        for (0..count) |i| {
            const n = lba + i;
            const in = data[i * s.block_size ..][0..s.block_size];
            const slot = s.map.getOrPut(gpa, n) catch return error.Io;
            if (!slot.found_existing) {
                slot.value_ptr.* = gpa.alloc(u8, s.block_size) catch {
                    s.map.removeByPtr(slot.key_ptr);
                    return error.Io;
                };
            }
            @memcpy(slot.value_ptr.*, in);
        }
    }

    /// Bytes `offset ..< offset + buf.len` of the device.
    fn get(s: *Sparse, offset: u64, buf: []u8) void {
        const dev = s.device();
        var scratch: [4096]u8 = undefined;
        block.device.readBytes(&dev, offset, buf, scratch[0..s.block_size]) catch unreachable;
    }

    /// Change bytes of the device.
    fn put(s: *Sparse, offset: u64, data: []const u8) void {
        const dev = s.device();
        var scratch: [4096]u8 = undefined;
        block.device.writeBytes(&dev, offset, data, scratch[0..s.block_size]) catch unreachable;
    }

    fn putInt(s: *Sparse, comptime T: type, offset: u64, v: T) void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        s.put(offset, &b);
    }

    fn getInt(s: *Sparse, comptime T: type, offset: u64) T {
        var b: [@sizeOf(T)]u8 = undefined;
        s.get(offset, &b);
        return std.mem.readInt(T, &b, .little);
    }
};

/// The reader's view of a block device: requests the layer refuses are
/// recorded, since the reader must never make one.
const Probe = struct {
    dev: block.Device,
    outside: bool = false,

    fn disk(p: *Probe) fat32.Disk {
        return .{ .ctx = p, .block_size = p.dev.block_size, .blocks = p.dev.blocks, .read = readFn };
    }

    fn readFn(ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void {
        const p: *Probe = @ptrCast(@alignCast(@constCast(ctx)));
        p.dev.read(lba, count, buf) catch |e| {
            if (e == error.OutOfRange or e == error.BadBuffer) p.outside = true;
            return error.Io;
        };
    }
};

/// A volume made by `tools/mkfat` on a sparse device, and the reader on it.
const Image = struct {
    sparse: Sparse,
    probe: Probe,
    vol: *fat32.Volume,

    fn make(bytes: u64, block_size: u32, tree: []const Node, o: mkfat.Options) !*Image {
        const img = try gpa.create(Image);
        errdefer gpa.destroy(img);
        img.sparse = Sparse.init(bytes, block_size);
        errdefer img.sparse.deinit();
        img.vol = try gpa.create(fat32.Volume);
        errdefer gpa.destroy(img.vol);
        const dev = img.sparse.device();
        var opts = o;
        opts.zeroed = true;
        _ = try mkfat.make(gpa, &dev, tree, opts);
        img.probe = .{ .dev = dev };
        return img;
    }

    fn deinit(img: *Image) void {
        gpa.destroy(img.vol);
        img.sparse.deinit();
        gpa.destroy(img);
    }

    /// Open the volume again (with empty buffers: after a change).
    fn open(img: *Image) fat32.OpenError!*fat32.Volume {
        img.probe = .{ .dev = img.sparse.device() };
        try img.vol.open(img.probe.disk());
        return img.vol;
    }

    /// The whole of the file at `path`, read in pieces of `piece` bytes.
    fn contents(img: *Image, path: []const u8, piece: usize) ![]u8 {
        const v = img.vol;
        const e = try v.lookup(path);
        if (e.kind != .file) return error.IsDirectory;
        const out = try gpa.alloc(u8, e.size);
        errdefer gpa.free(out);
        var at: usize = 0;
        while (at < out.len) {
            const n = try v.read(e.first_cluster, e.size, at, out[at..@min(out.len, at + piece)]);
            if (n == 0) return error.Short;
            at += n;
        }
        return out;
    }

    /// Byte offset on the device of the FAT entry of cluster `c` in FAT `f`.
    fn fatOffset(img: *Image, f: u32, c: u32) u64 {
        const v = img.vol;
        return (@as(u64, v.reserved) + @as(u64, f) * v.fat_sectors) * v.bytes_per_sector + @as(u64, c) * 4;
    }

    /// Set the FAT entry of cluster `c` in every FAT.
    fn setFat(img: *Image, c: u32, value: u32) void {
        for (0..img.vol.fat_count) |f| img.sparse.putInt(u32, img.fatOffset(@intCast(f), c), value);
    }

    fn getFat(img: *Image, c: u32) u32 {
        return img.sparse.getInt(u32, img.fatOffset(0, c));
    }

    /// Byte offset on the device of the directory entry an `Entry` came from.
    fn entryOffset(e: fat32.Entry) u64 {
        return e.location * fat32.ENTRY_SIZE;
    }

    fn clusterOffset(img: *Image, c: u32) u64 {
        const v = img.vol;
        return (@as(u64, v.data_start) + @as(u64, c - 2) * v.sectors_per_cluster) * v.bytes_per_sector;
    }
};

fn pattern(comptime n: usize) [n]u8 {
    @setEvalBranchQuota(n * 10 + 1000);
    var b: [n]u8 = undefined;
    for (&b, 0..) |*x, i| x.* = mkfat.patternByte(i);
    return b;
}

const MIB = 1 << 20;
const big = pattern(50 * 1024); // 100 clusters of 512 bytes

const sample = [_]Node{
    .{ .name = "README.TXT", .data = "Hello from a FAT32 volume.\n" },
    .{ .name = "notes.txt", .data = "lower case, kept short\n" },
    .{ .name = "A file with a long name.txt", .data = "long names work\n" },
    .{ .name = "Ünïcödé ñame.txt", .data = "non-ASCII\n" },
    .{ .name = "empty.dat", .data = "" },
    .{ .name = "big.bin", .data = &big },
    .{ .name = "ro.txt", .data = "read only", .attributes = fat32.ATTR.READ_ONLY, .mtime = 1_000_000_000 },
    .{ .name = "docs", .children = &.{
        .{ .name = "guide", .children = &.{
            .{ .name = "deep", .children = &.{
                .{ .name = "nested file.md", .data = "three levels down\n" },
            } },
        } },
        .{ .name = "Empty Dir", .children = &.{} },
    } },
};

/// The names of a directory's entries, in order, joined by '|'.
fn listing(v: *fat32.Volume, dir: u32, buf: []u8) ![]const u8 {
    var cookie: u64 = 0;
    var name: [fat32.MAX_NAME_UTF8]u8 = undefined;
    var len: usize = 0;
    while (try v.nextEntry(dir, &cookie, &name)) |e| {
        if (len != 0) {
            buf[len] = '|';
            len += 1;
        }
        @memcpy(buf[len..][0..e.name.len], e.name);
        len += e.name.len;
    }
    return buf[0..len];
}

/// What a lookup of `path` gives, compared field by field (or the same
/// error) on two volumes: `scanned` without an index, `indexed` with one.
fn expectSameLookup(scanned: *fat32.Volume, indexed: *fat32.Volume, path: []const u8) !void {
    var a: fat32.Entry = undefined;
    var b: fat32.Entry = undefined;
    const ra = scanned.lookupInto(path, &a);
    const rb = indexed.lookupInto(path, &b);
    if (ra) |_| {
        rb catch |e| {
            std.debug.print("{s}: found by a scan, {s} with the index\n", .{ path, @errorName(e) });
            return e;
        };
    } else |ea| {
        if (rb) |_| {
            std.debug.print("{s}: {s} by a scan, found with the index\n", .{ path, @errorName(ea) });
            return error.TestUnexpectedResult;
        } else |eb| try expectEqual(ea, eb);
        return;
    }
    try expectEqualStrings(a.name, b.name);
    try expectEqualStrings(a.shortName(), b.shortName());
    try expectEqual(a.kind, b.kind);
    try expectEqual(a.location, b.location);
    try expectEqual(a.first_cluster, b.first_cluster);
    try expectEqual(a.size, b.size);
    try expectEqual(a.mtime, b.mtime);
    try expectEqual(a.dir, b.dir);
    try expectEqual(a.slot, b.slot);
    try expectEqual(a.long_slots, b.long_slots);
}

/// A second volume on `img`'s device that indexes every directory, however
/// small (the caller gives it back with `deinit` and `destroy`).
fn indexedVolume(img: *Image) !*fat32.Volume {
    const v = try gpa.create(fat32.Volume);
    errdefer gpa.destroy(v);
    try v.open(img.probe.disk());
    v.index_alloc = gpa;
    v.index_min = 0;
    return v;
}

/// Each of `paths` looked up as `img`'s volume finds it by a scan, and
/// the same through an index of each directory (twice: as the index is
/// made, and from it).
fn expectIndexedSame(img: *Image, paths: []const []const u8) !void {
    const v = try indexedVolume(img);
    defer gpa.destroy(v);
    defer v.deinit();
    for (0..2) |_| for (paths) |p| try expectSameLookup(img.vol, v, p);
    try expect(v.index_builds > 0);
}

test "a volume mkfat made reads back: names, sizes, contents, nested paths" {
    const img = try Image.make(40 * MIB, 512, &sample, .{ .label = "Test Vol" });
    defer img.deinit();
    const v = try img.open();
    try expectEqual(@as(u32, 512), v.bytes_per_sector);
    try expect(v.cluster_count >= fat32.MIN_CLUSTERS);
    try expectEqualSlices(u8, "TEST VOL   ", &v.label);
    try expectEqual(@as(?bool, true), v.backup_matches);
    try expect(v.free_hint != null and !v.dirty);

    var buf: [1024]u8 = undefined;
    // The label entry, "." and ".." are not listed; names are as given.
    try expectEqualStrings("README.TXT|notes.txt|A file with a long name.txt|Ünïcödé ñame.txt|empty.dat|big.bin|ro.txt|docs", try listing(v, v.root_cluster, &buf));
    const docs = try v.lookup("/docs");
    try expectEqual(fat32.Kind.directory, docs.kind);
    try expectEqualStrings("guide|Empty Dir", try listing(v, docs.first_cluster, &buf));
    try expectEqualStrings("", try listing(v, (try v.lookup("/docs/Empty Dir")).first_cluster, &buf));

    const files = [_]struct { []const u8, []const u8 }{
        .{ "/README.TXT", "Hello from a FAT32 volume.\n" },
        .{ "/notes.txt", "lower case, kept short\n" },
        .{ "/A file with a long name.txt", "long names work\n" },
        .{ "/Ünïcödé ñame.txt", "non-ASCII\n" },
        .{ "/docs/guide/deep/nested file.md", "three levels down\n" },
        .{ "/empty.dat", "" },
        .{ "/big.bin", &big },
    };
    for (files) |f| {
        const got = try img.contents(f[0], 4096);
        defer gpa.free(got);
        try expectEqualSlices(u8, f[1], got);
    }
    // Without regard to case, and by the short name too.
    try expectEqualStrings("README.TXT", (try v.lookup("/readme.txt")).name);
    try expectEqualStrings("A file with a long name.txt", (try v.lookup("/a FILE with A LONG name.TXT")).name);
    const aliased = try v.lookup("/AFILEW~1.TXT");
    try expectEqualStrings("A file with a long name.txt", aliased.name);
    try expectEqualStrings("AFILEW~1.TXT", aliased.shortName());
    try expectEqualStrings("notes.txt", (try v.lookup("/NOTES.TXT")).shortName()); // the case bits
    try expectEqualStrings("nested file.md", (try v.lookup("/DOCS/Guide/./deep/NESTED FILE.MD")).name);
    // "..", from the disk's own entries.
    try expectEqual(docs.first_cluster, (try v.lookup("/docs/guide/..")).first_cluster);
    try expectEqual(v.root_cluster, (try v.lookup("/docs/..")).first_cluster);

    try expectError(error.NotFound, v.lookup("/nothing"));
    try expectError(error.NotFound, v.lookup("/docs/nothing"));
    try expectError(error.NotDirectory, v.lookup("/README.TXT/x"));
    try expectError(error.NameTooLong, v.lookup("/" ++ comptime rep("x", 800)));
    try expectEqual(fat32.Kind.directory, (try v.lookup("/")).kind);

    // Sizes, attributes, times.
    const ro = try v.lookup("/ro.txt");
    try expectEqual(@as(u32, 9), ro.size);
    try expect(ro.attributes & fat32.ATTR.READ_ONLY != 0);
    try expectEqual(@as(i64, 1_000_000_000) * std.time.ns_per_s, ro.mtime);
    try expectEqual(@as(i64, 1_000_000_000) * std.time.ns_per_s, ro.ctime);
    try expectEqual(@as(i64, 999_993_600) * std.time.ns_per_s, ro.atime); // the day only
    const readme = try v.lookup("/README.TXT");
    try expectEqual(mkfat.DEFAULT_TIME * std.time.ns_per_s, readme.mtime);
    // A different place for every file: an inode number.
    try expect(readme.location != ro.location and readme.location != 0);
    try expectEqual(readme.location, (try v.lookup("/readme.txt")).location);
    // An empty file has no clusters, and reads as nothing.
    const empty = try v.lookup("/empty.dat");
    try expectEqual(@as(u32, 0), empty.first_cluster);
    var b: [8]u8 = undefined;
    try expectEqual(@as(usize, 0), try v.read(empty.first_cluster, empty.size, 0, &b));
    // Through an index of each directory, the same.
    try expectIndexedSame(img, &.{
        "/README.TXT",                       "/readme.txt",                   "/notes.txt",    "/NOTES.TXT",
        "/A file with a long name.txt",      "/a FILE with A LONG name.TXT",  "/AFILEW~1.TXT", "/afilew~1.txt",
        "/Ünïcödé ñame.txt",
        "/ünïcödé ñame.txt",
        "/ÜNÏCÖDÉ ÑAME.TXT",
        "/empty.dat",                        "/big.bin",                      "/ro.txt",       "/docs",
        "/DOCS/Guide/./deep/NESTED FILE.MD", "/docs/guide/..",                "/docs/..",      "/docs/Empty Dir",
        "/docs/empty dir/x",                 "/nothing",                      "/docs/nothing", "/README.TXT/x",
        "/A file with a long name",          "/A file with a long name.txt.", "/README",       "/" ++ comptime rep("x", 64),
    });
    try expect(!img.probe.outside);
}

test "a file read at any offset and length, in any size of piece" {
    const img = try Image.make(40 * MIB, 512, &sample, .{});
    defer img.deinit();
    const v = try img.open();
    const e = try v.lookup("/big.bin");
    var prng = std.Random.DefaultPrng.init(0xFA7_3201);
    const r = prng.random();
    var buf: [8192]u8 = undefined;
    for (0..2000) |_| {
        const off = r.uintLessThan(u64, big.len + 100);
        const len = r.uintLessThan(usize, buf.len) + 1;
        const n = try v.read(e.first_cluster, e.size, off, buf[0..len]);
        const want = if (off >= big.len) 0 else @min(len, big.len - off);
        try expectEqual(want, n);
        if (n != 0) try expectEqualSlices(u8, big[@intCast(off)..][0..n], buf[0..n]);
    }
    // Pieces of 1, 256 and 511 bytes, straddling sectors and clusters.
    for ([_]usize{ 1, 256, 511, 513, 4096 }) |piece| {
        const got = try img.contents("/big.bin", piece);
        defer gpa.free(got);
        try expectEqualSlices(u8, &big, got);
    }
    try expect(!img.probe.outside);
}

test "what is kept between calls: each FAT sector and data sector read once in a sequential read" {
    // 1 MiB in pieces of 256 bytes, as the kernel's `read` moves it.
    const data = try gpa.alloc(u8, MIB);
    defer gpa.free(data);
    for (data, 0..) |*x, i| x.* = mkfat.patternByte(i);
    const tree = [_]Node{.{ .name = "one.mib", .data = data }};
    const img = try Image.make(40 * MIB, 512, &tree, .{});
    defer img.deinit();
    const v = try img.open();
    const e = try v.lookup("/one.mib");
    const before = img.sparse.reads;
    var buf: [256]u8 = undefined;
    var at: u64 = 0;
    while (at < data.len) : (at += buf.len) {
        try expectEqual(buf.len, try v.read(e.first_cluster, e.size, at, &buf));
        try expectEqualSlices(u8, data[@intCast(at)..][0..buf.len], &buf);
    }
    // 2048 data sectors, and 2048 FAT entries in windows of 1024.
    const reads = img.sparse.reads - before;
    try expect(reads <= 2048 + 3);
    // Large reads go straight to the buffer, a cluster at a time.
    const all = try gpa.alloc(u8, MIB);
    defer gpa.free(all);
    const before2 = img.sparse.reads;
    try expectEqual(all.len, try v.read(e.first_cluster, e.size, 0, all));
    try expectEqualSlices(u8, data, all);
    try expect(img.sparse.reads - before2 <= 2048 + 3);
}

test "512-, 1024- and 4096-byte sectors, on devices of 512- and 4096-byte blocks" {
    const cases = [_]struct { sector: u32, dev_block: u32, cluster: u32 }{
        .{ .sector = 4096, .dev_block = 4096, .cluster = 4096 },
        .{ .sector = 4096, .dev_block = 512, .cluster = 4096 },
        .{ .sector = 1024, .dev_block = 512, .cluster = 2048 },
        .{ .sector = 512, .dev_block = 512, .cluster = 8192 },
    };
    for (cases) |c| {
        // Enough clusters to be FAT32, a few more.
        const bytes = (@as(u64, fat32.MIN_CLUSTERS) + 2000) * c.cluster + MIB;
        const img = try Image.make(bytes, c.dev_block, &sample, .{ .sector_size = c.sector, .cluster_size = c.cluster });
        defer img.deinit();
        const v = try img.open();
        try expectEqual(c.sector, v.bytes_per_sector);
        try expectEqual(c.cluster, v.cluster_bytes);
        for ([_]usize{ 100, 4096, 70000 }) |piece| {
            const got = try img.contents("/big.bin", piece);
            defer gpa.free(got);
            try expectEqualSlices(u8, &big, got);
        }
        const nested = try img.contents("/docs/guide/deep/nested file.md", 7);
        defer gpa.free(nested);
        try expectEqualStrings("three levels down\n", nested);
        try expect(!img.probe.outside);
    }
    // A sector smaller than the device's block is not read.
    const img = try Image.make(40 * MIB, 512, &sample, .{});
    defer img.deinit();
    var probe: Probe = .{ .dev = img.sparse.device() };
    probe.dev.block_size = 4096;
    probe.dev.blocks = img.sparse.blocks / 8;
    try expectError(error.Unsupported, img.vol.open(probe.disk()));
}

test "the boot sector, damaged field by field" {
    const img = try Image.make(40 * MIB, 512, &sample, .{});
    defer img.deinit();
    _ = try img.open();
    const Damage = struct { at: u64, size: u8, value: u32, want: anyerror };
    const bpb = fat32.bpb;
    const cases = [_]Damage{
        .{ .at = bpb.signature, .size = 2, .value = 0, .want = error.NotFat },
        .{ .at = bpb.jump, .size = 1, .value = 0, .want = error.NotFat },
        .{ .at = 2, .size = 1, .value = 0, .want = error.NotFat }, // EB xx without the 90
        .{ .at = bpb.bytes_per_sector, .size = 2, .value = 0, .want = error.BadBootSector },
        .{ .at = bpb.bytes_per_sector, .size = 2, .value = 256, .want = error.BadBootSector },
        .{ .at = bpb.bytes_per_sector, .size = 2, .value = 600, .want = error.BadBootSector },
        .{ .at = bpb.bytes_per_sector, .size = 2, .value = 8192, .want = error.BadBootSector },
        .{ .at = bpb.sectors_per_cluster, .size = 1, .value = 0, .want = error.BadBootSector },
        .{ .at = bpb.sectors_per_cluster, .size = 1, .value = 3, .want = error.BadBootSector },
        .{ .at = bpb.reserved, .size = 2, .value = 0, .want = error.BadBootSector },
        .{ .at = bpb.fats, .size = 1, .value = 0, .want = error.BadBootSector },
        .{ .at = bpb.media, .size = 1, .value = 0x12, .want = error.BadBootSector },
        .{ .at = bpb.root_entries, .size = 2, .value = 512, .want = error.BadBootSector },
        .{ .at = bpb.fat_size16, .size = 2, .value = 600, .want = error.BadBootSector },
        .{ .at = bpb.fat_size32, .size = 4, .value = 0, .want = error.BadBootSector },
        .{ .at = bpb.fat_size32, .size = 4, .value = 8, .want = error.BadBootSector }, // too small for the clusters
        .{ .at = bpb.fat_size32, .size = 4, .value = 0xFFFF_FFFF, .want = error.BadBootSector },
        .{ .at = bpb.total32, .size = 4, .value = 0, .want = error.BadBootSector },
        .{ .at = bpb.total32, .size = 4, .value = 40 * 2048 + 1, .want = error.DeviceTooSmall },
        .{ .at = bpb.total32, .size = 4, .value = 0xFFFF_FFFF, .want = error.BadBootSector },
        .{ .at = bpb.total32, .size = 4, .value = 20000, .want = error.Fat16 },
        .{ .at = bpb.total32, .size = 4, .value = 3000, .want = error.Fat12 },
        .{ .at = bpb.total32, .size = 4, .value = 1000, .want = error.BadBootSector }, // smaller than its metadata
        .{ .at = bpb.version, .size = 2, .value = 1, .want = error.Unsupported },
        .{ .at = bpb.ext_flags, .size = 2, .value = 0x83, .want = error.BadBootSector }, // FAT 3 of 2
        .{ .at = bpb.root_cluster, .size = 4, .value = 0, .want = error.BadBootSector },
        .{ .at = bpb.root_cluster, .size = 4, .value = 1, .want = error.BadBootSector },
        .{ .at = bpb.root_cluster, .size = 4, .value = 0x0FFF_FFFF, .want = error.BadBootSector },
        .{ .at = bpb.oem, .size = 4, .value = std.mem.readInt(u32, "EXFA", .little), .want = error.ExFat },
    };
    var saved: [512]u8 = undefined;
    img.sparse.get(0, &saved);
    for (cases) |c| {
        defer img.sparse.put(0, &saved);
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, c.value, .little);
        if (c.want == error.ExFat) img.sparse.put(fat32.bpb.oem + 4, "T   ");
        img.sparse.put(c.at, bytes[0..c.size]);
        _ = img.open() catch |e| {
            if (e != c.want) {
                std.debug.print("damage at {d} = {x}: {s}, wanted {s}\n", .{ c.at, c.value, @errorName(e), @errorName(c.want) });
                return error.TestUnexpectedError;
            }
            try expect(!img.probe.outside);
            continue;
        };
        std.debug.print("damage at {d} = {x} was accepted\n", .{ c.at, c.value });
        return error.TestExpectedError;
    }
    // Still good afterwards; with mirroring off and FAT 2 active, read through FAT 2.
    _ = try img.open();
    img.sparse.putInt(u16, bpb.ext_flags, 0x81);
    const v = try img.open();
    try expectEqual(@as(u32, 1), v.active_fat);
    const got = try img.contents("/big.bin", 1000);
    defer gpa.free(got);
    try expectEqualSlices(u8, &big, got);
}

test "FSInfo, the backup boot sector and the dirty bits are told, not refused" {
    const img = try Image.make(40 * MIB, 512, &sample, .{});
    defer img.deinit();
    var v = try img.open();
    const free = v.free_hint.?;
    try expect(free < v.cluster_count);
    img.sparse.putInt(u32, 512 + fat32.fsinfo.lead, 0); // its signature
    v = try img.open();
    try expectEqual(@as(?u32, null), v.free_hint);
    img.sparse.putInt(u32, 512 + fat32.fsinfo.lead, fat32.fsinfo.LEAD_SIG);
    img.sparse.putInt(u32, 512 + fat32.fsinfo.free, v.cluster_count + 1); // more free than there are
    v = try img.open();
    try expectEqual(@as(?u32, null), v.free_hint);
    img.sparse.putInt(u32, 6 * 512 + fat32.bpb.volume_id, 1234); // the backup differs
    v = try img.open();
    try expectEqual(@as(?bool, false), v.backup_matches);
    img.sparse.putInt(u16, fat32.bpb.backup, 0); // no backup
    v = try img.open();
    try expectEqual(@as(?bool, null), v.backup_matches);
    img.setFat(1, 0x07FF_FFFF); // not cleanly unmounted
    v = try img.open();
    try expect(v.dirty);
}

test "FAT12, FAT16 and exFAT are refused, and what is no FAT at all" {
    var mem_bytes: [64 * 1024]u8 = undefined;
    @memset(&mem_bytes, 0);
    var mem: block.memory.Memory = .{ .bytes = &mem_bytes, .block_size = 512 };
    var probe: Probe = .{ .dev = mem.device("mem") };
    const v = try gpa.create(fat32.Volume);
    defer gpa.destroy(v);
    try expectError(error.NotFat, v.open(probe.disk())); // zeros
    // A FAT16 boot sector as mkfs.fat writes one, on 16 MiB.
    const b = mem_bytes[0..512];
    b[0] = 0xEB;
    b[1] = 0x3C;
    b[2] = 0x90;
    std.mem.writeInt(u16, b[11..13], 512, .little);
    b[13] = 4;
    std.mem.writeInt(u16, b[14..16], 4, .little);
    b[16] = 2;
    std.mem.writeInt(u16, b[17..19], 512, .little);
    b[21] = 0xF8;
    std.mem.writeInt(u16, b[22..24], 32, .little);
    std.mem.writeInt(u32, b[32..36], 32768, .little);
    std.mem.writeInt(u16, b[510..512], 0xAA55, .little);
    try expectError(error.Fat16, v.open(probe.disk()));
    std.mem.writeInt(u32, b[32..36], 8000, .little);
    std.mem.writeInt(u16, b[22..24], 6, .little);
    try expectError(error.Fat12, v.open(probe.disk()));
    // Small volumes in the 16-bit total field.
    std.mem.writeInt(u16, b[19..21], 2000, .little);
    try expectError(error.Fat12, v.open(probe.disk()));
    // exFAT: its name where the OEM name is, and no BPB.
    @memset(b[0..510], 0);
    b[0] = 0xEB;
    b[1] = 0x76;
    b[2] = 0x90;
    @memcpy(b[3..11], "EXFAT   ");
    try expectError(error.ExFat, v.open(probe.disk()));
    // NTFS's boot sector has a jump and a signature but no FAT fields.
    @memcpy(b[3..11], "NTFS    ");
    try expectError(error.BadBootSector, v.open(probe.disk()));
    try expect(!probe.outside);
}

test "runs of chains are kept: a read anywhere in files walked before takes no step along their chains" {
    const data = try gpa.alloc(u8, MIB);
    defer gpa.free(data);
    for (data, 0..) |*x, i| x.* = mkfat.patternByte(i);
    const tree = [_]Node{ .{ .name = "one.mib", .data = data }, .{ .name = "two.mib", .data = data } };
    const img = try Image.make(40 * MIB, 512, &tree, .{});
    defer img.deinit();
    const v = try img.open();
    const one = try v.lookup("/one.mib");
    const two = try v.lookup("/two.mib");
    var buf: [700]u8 = undefined;
    // Both walked once, to their ends.
    const before = v.walked;
    for ([_]fat32.Entry{ one, two }) |e| {
        try expectEqual(buf.len, try v.read(e.first_cluster, e.size, e.size - buf.len, &buf));
    }
    const walked = v.walked;
    const clusters = (MIB + v.cluster_bytes - 1) / v.cluster_bytes;
    try expect(walked - before >= 2 * (clusters - 2) and walked - before <= 2 * clusters);
    // Now anywhere in either, in any order: the right bytes, and no step
    // (but the one or two from a read's first cluster into its next).
    var prng = std.Random.DefaultPrng.init(0xFA7_C4C4E);
    const r = prng.random();
    for (0..600) |_| {
        const e = if (r.boolean()) one else two;
        const off = r.uintLessThan(u64, e.size - buf.len);
        try expectEqual(buf.len, try v.read(e.first_cluster, e.size, off, &buf));
        try expectEqualSlices(u8, data[@intCast(off)..][0..buf.len], &buf);
    }
    try expect(v.walked - walked <= 2 * 600);
}

test "cluster chains: loops, free, bad and out-of-range clusters, chains shorter and longer than the size" {
    const img = try Image.make(40 * MIB, 512, &sample, .{});
    defer img.deinit();
    var v = try img.open();
    const e = try v.lookup("/big.bin");
    const first = e.first_cluster;
    const count = v.cluster_count;
    try expectEqual(first + 1, img.getFat(first));
    const Case = struct { cluster: u32, value: u32 };
    const cases = [_]Case{
        .{ .cluster = first + 50, .value = first + 10 }, // a loop
        .{ .cluster = first + 50, .value = first + 50 }, // to itself
        .{ .cluster = first + 50, .value = 0 }, // free
        .{ .cluster = first + 50, .value = 1 }, // reserved
        .{ .cluster = first + 50, .value = fat32.BAD },
        .{ .cluster = first + 50, .value = count + 2 }, // past the last cluster
        .{ .cluster = first + 50, .value = 0x0FFF_FFF0 },
        .{ .cluster = first + 50, .value = 0x0FFF_FFFF }, // ends early
        .{ .cluster = first + 99, .value = first + 100 }, // runs on past its size
        .{ .cluster = first + 99, .value = first }, // loops back at its end
    };
    for (cases) |c| {
        const before = img.getFat(c.cluster);
        defer img.setFat(c.cluster, before);
        img.setFat(c.cluster, c.value);
        v = try img.open();
        // The start of the file reads; its end does not.
        var buf: [512]u8 = undefined;
        try expectEqual(@as(usize, 512), try v.read(first, e.size, 0, &buf));
        try expectError(error.Damaged, img.contents("/big.bin", 4096));
        // Nor does a read at the end on its own.
        try expectError(error.Damaged, v.read(first, e.size, e.size - 10, &buf));
        try expect(!img.probe.outside);
    }
    // The reserved high bits of an entry are not part of it.
    img.setFat(first + 3, 0xF000_0000 | (first + 4));
    v = try img.open();
    const got = try img.contents("/big.bin", 4096);
    gpa.free(got);
    // A first cluster that is not a cluster, a size larger than the volume.
    var buf: [16]u8 = undefined;
    for ([_]u32{ 0, 1, count + 2, 0x0FFF_FFFF }) |bad| try expectError(error.Damaged, v.read(bad, 100, 0, &buf));
    try expectError(error.Damaged, v.read(first, 0xFFFF_FFFF, 0, &buf));
}

test "a directory's chain: a loop ends the listing, a broken one is damage" {
    var names: [400][16]u8 = undefined;
    var tree: [400]Node = undefined;
    for (&tree, &names, 0..) |*n, *nb, i| n.* = .{ .name = std.fmt.bufPrint(nb, "File {d:0>4}.txt", .{i}) catch unreachable, .data = "x" };
    const root = [_]Node{.{ .name = "many", .children = &tree }};
    const img = try Image.make(40 * MIB, 512, &root, .{});
    defer img.deinit();
    var v = try img.open();
    const dir = (try v.lookup("/many")).first_cluster;
    // 400 entries of three slots: 75 clusters.
    try expectEqual(dir + 1, img.getFat(dir));
    var cookie: u64 = 0;
    var name: [255]u8 = undefined;
    var n: usize = 0;
    while (try v.nextEntry(dir, &cookie, &name)) |_| n += 1;
    try expectEqual(@as(usize, 400), n);
    // A loop: the listing is bounded and the loop is found.
    img.setFat(dir + 40, dir + 2);
    v = try img.open();
    cookie = 0;
    n = 0;
    const result = while (true) {
        const got = v.nextEntry(dir, &cookie, &name) catch |e| break e;
        if (got == null) break error.NoLoopFound;
        n += 1;
    };
    try expectEqual(error.Damaged, result);
    try expect(n < 1000);
    try expectError(error.Damaged, v.lookup("/many/File 0399.txt"));
    // Into a free cluster.
    img.setFat(dir + 40, 0);
    v = try img.open();
    try expectError(error.Damaged, v.lookup("/many/File 0399.txt"));
    try expectEqualStrings("File 0001.txt", (try v.lookup("/many/file 0001.TXT")).name);
    // A directory entry pointing at no cluster.
    img.setFat(dir + 40, dir + 41);
    v = try img.open();
    const many = try v.lookup("/many");
    img.sparse.putInt(u16, Image.entryOffset(many) + 26, 0);
    img.sparse.putInt(u16, Image.entryOffset(many) + 20, 0);
    v = try img.open();
    try expectError(error.Damaged, v.lookup("/many"));
    try expectError(error.Damaged, v.lookup("/many/File 0001.txt"));
    try expect(!img.probe.outside);
}

/// A short directory entry.
fn shortEntry(name: *const [11]u8, attr: u8, case: u8, cluster: u32, size: u32) [32]u8 {
    var e: [32]u8 = @splat(0);
    @memcpy(e[0..11], name);
    e[11] = attr;
    e[12] = case;
    std.mem.writeInt(u16, e[20..22], @intCast(cluster >> 16), .little);
    std.mem.writeInt(u16, e[26..28], @truncate(cluster), .little);
    std.mem.writeInt(u32, e[28..32], size, .little);
    std.mem.writeInt(u16, e[24..26], (46 << 9) | (1 << 5) | 1, .little); // 2026-01-01
    return e;
}

/// The long-name entries for `units` and the short name `short`, last
/// piece first, into `out`; returns how many.
fn longEntries(units: []const u16, short: *const [11]u8, out: [][32]u8) usize {
    const count = (units.len + 12) / 13;
    const offsets = [13]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
    for (0..count) |k| {
        const seq = count - k;
        var e: [32]u8 = @splat(0);
        e[0] = @intCast(seq | @as(usize, if (k == 0) fat32.LAST_LONG_ENTRY else 0));
        e[11] = fat32.ATTR.LONG_NAME;
        e[13] = fat32.checksum(short);
        for (offsets, 0..) |off, j| {
            const u = (seq - 1) * 13 + j;
            std.mem.writeInt(u16, e[off..][0..2], if (u < units.len) units[u] else if (u == units.len) 0 else 0xFFFF, .little);
        }
        out[k] = e;
    }
    return count;
}

fn ascii16(comptime s: []const u8) [s.len]u16 {
    var u: [s.len]u16 = undefined;
    for (s, 0..) |c, i| u[i] = c;
    return u;
}

/// A volume with a directory "/craft" whose first cluster holds `entries`
/// (the rest zero), and the file every entry's cluster points at.
const Crafted = struct {
    img: *Image,
    dir: u32,
    file: u32,

    const seeds = blk: {
        @setEvalBranchQuota(100_000);
        var s: [50]Node = undefined;
        for (&s, 0..) |*n, i| n.* = .{ .name = std.fmt.comptimePrint("S{d:0>2}", .{i}), .data = "" };
        break :blk s;
    };

    fn init(entries: []const [32]u8) !Crafted {
        // "craft" has room for 64 entries in four clusters, one after the other.
        const tree = [_]Node{ .{ .name = "craft", .children = &seeds }, .{ .name = "data", .data = "crafted\n" } };
        const img = try Image.make(40 * MIB, 512, &tree, .{});
        errdefer img.deinit();
        const v = try img.open();
        const dir = (try v.lookup("/craft")).first_cluster;
        const file = (try v.lookup("/data")).first_cluster;
        var bytes: [4 * 512]u8 = @splat(0);
        for (entries, 0..) |e, i| @memcpy(bytes[i * 32 ..][0..32], &e);
        img.sparse.put(img.clusterOffset(dir), &bytes);
        _ = try img.open();
        return .{ .img = img, .dir = dir, .file = file };
    }

    fn names(c: *Crafted, buf: []u8) ![]const u8 {
        return listing(c.img.vol, c.dir, buf);
    }
};

/// Names the crafted directories' entries have, or nearly have, or had,
/// in several cases: each looked up with and without an index.
const craft_paths = [_][]const u8{
    "/craft/A long name.text", "/craft/a LONG NAME.TEXT", "/craft/ALONGN~1.TEX",                        "/craft/alongn~1.tex",
    "/craft/ALONGN~1",         "/craft/A long name",      "/craft/A name long enough for three pieces", "/craft/ANAMEL~1",
    "/craft/anamel~1",         "/craft/OTHER.TXT",        "/craft/other.txt",                           "/craft/GONE.TXT",
    "/craft/hé 😀.t",
    "/craft/HÉ 😀.T",
    "/craft/H_~1.T",           "/craft/BAD~0",            "/craft/bad~3",                               "/craft/a\x01b",
    "/craft/DELETED.TXT",      "/craft/A B.TXT",          "/craft/a b.txt",                             "/craft/A.B.T.T",
    "/craft/lower.txt",        "/craft/LOWER.TXT",        "/craft/mixed.txt",                           "/craft/MIXED.TXT",
    "/craft/NOEXT",            "/craft/noext",
    "/craft/σABC.TXT",
    "/craft/\xe5ABC.TXT",
    "/craft/CAFé.TXT",
    "/craft/café.txt",
    "/craft/LAST.TXT",         "/craft/AFTER.TXT",        "/craft/LABEL",                               "/craft/WEIRD",
    "/craft/.",                "/craft/..",               "/craft/SUBDIR",                              "/craft/S00",
    "/craft/s49",              "/craft/S50",              "/craft/TXT",                                 "/craft/.TXT",
};

test "directory entries: long names checked against their short entry, in order, whole" {
    const name = ascii16("A long name.text");
    const short = "ALONGN~1TEX";
    var lfn: [2][32]u8 = undefined;
    _ = longEntries(&name, short, &lfn);
    var buf: [1024]u8 = undefined;
    // Whole: the long name.
    {
        var c = try Crafted.init(&.{ lfn[0], lfn[1], shortEntry(short, 0, 0, 0, 0) });
        defer c.img.deinit();
        try expectEqualStrings("A long name.text", try c.names(&buf));
        try expectIndexedSame(c.img, &craft_paths);
    }
    // Out of order, a wrong checksum, cut off (the first or the last piece
    // gone), a piece with a cluster number or a type: the short name.
    var swapped = .{ lfn[1], lfn[0] };
    var wrong_sum = lfn;
    wrong_sum[1][13] +%= 1;
    var with_cluster = lfn;
    with_cluster[0][26] = 1;
    var with_type = lfn;
    with_type[1][12] = 1;
    var bad_order = lfn;
    bad_order[0][0] = 0x80 | 2; // a bit no order byte has
    const broken = [_][]const [32]u8{ &swapped, &wrong_sum, lfn[1..2], lfn[0..1], &with_cluster, &with_type, &bad_order };
    for (broken) |pieces| {
        var entries: [4][32]u8 = undefined;
        @memcpy(entries[0..pieces.len], pieces);
        entries[pieces.len] = shortEntry(short, 0, 0, 0, 0);
        var c = try Crafted.init(entries[0 .. pieces.len + 1]);
        defer c.img.deinit();
        try expectEqualStrings("ALONGN~1.TEX", try c.names(&buf));
        try expectIndexedSame(c.img, &craft_paths);
    }
    // A set of three with its middle piece gone, or twice: the numbers
    // must come one after the other, down to 1.
    {
        const name3 = ascii16("A name long enough for three pieces");
        const short3 = "ANAMEL~1   ";
        var p: [3][32]u8 = undefined;
        _ = longEntries(&name3, short3, &p);
        const sets = [_][]const [32]u8{ &.{ p[0], p[2] }, &.{ p[0], p[1], p[1], p[2] } };
        for (sets) |pieces| {
            var entries: [5][32]u8 = undefined;
            @memcpy(entries[0..pieces.len], pieces);
            entries[pieces.len] = shortEntry(short3, 0, 0, 0, 0);
            var c = try Crafted.init(entries[0 .. pieces.len + 1]);
            defer c.img.deinit();
            try expectEqualStrings("ANAMEL~1", try c.names(&buf));
            try expectIndexedSame(c.img, &craft_paths);
        }
        var c = try Crafted.init(&.{ p[0], p[1], p[2], shortEntry(short3, 0, 0, 0, 0) });
        defer c.img.deinit();
        try expectEqualStrings("A name long enough for three pieces", try c.names(&buf));
    }
    // A set with no short entry after it (another set's, or a deleted one,
    // instead) is passed over; the next entry is read as it is.
    {
        var deleted = shortEntry("GONE    TXT", 0, 0, 0, 0);
        deleted[0] = 0xE5;
        const other = shortEntry("OTHER   TXT", 0, 0, 0, 0);
        var c = try Crafted.init(&.{ lfn[0], lfn[1], deleted, lfn[0], lfn[1], other, lfn[1], other });
        defer c.img.deinit();
        try expectEqualStrings("OTHER.TXT|OTHER.TXT", try c.names(&buf));
        try expectIndexedSame(c.img, &craft_paths);
    }
    // UTF-16 to UTF-8, with a surrogate pair; an unpaired surrogate, a
    // slash or a control character makes the long name no name.
    {
        const smile = [_]u16{ 'h', 0xE9, ' ', 0xD83D, 0xDE00, '.', 't' };
        var p: [1][32]u8 = undefined;
        _ = longEntries(&smile, "H_~1    T  ", &p);
        const bad_units = [_][]const u16{ &.{ 'a', 0xD83D, 'b' }, &.{ 'a', 0xDE00 }, &.{ 'a', '/', 'b' }, &.{ 'a', 0x01 }, &.{'.'}, &.{ '.', '.' } };
        var entries: [16][32]u8 = undefined;
        entries[0] = p[0];
        entries[1] = shortEntry("H_~1    T  ", 0, 0, 0, 0);
        var at: usize = 2;
        for (bad_units, 0..) |u, i| {
            var s: [11]u8 = "BAD~0      ".*;
            s[4] = '0' + @as(u8, @intCast(i));
            at += longEntries(u, &s, entries[at..]);
            entries[at] = shortEntry(&s, 0, 0, 0, 0);
            at += 1;
        }
        var c = try Crafted.init(entries[0..at]);
        defer c.img.deinit();
        try expectEqualStrings("hé 😀.t|BAD~0|BAD~1|BAD~2|BAD~3|BAD~4|BAD~5", try c.names(&buf));
        try expectIndexedSame(c.img, &craft_paths);
    }
}

test "directory entries: attributes, short names, deleted entries and the end" {
    var buf: [1024]u8 = undefined;
    var deleted = shortEntry("DELETED TXT", 0, 0, 0, 0);
    deleted[0] = 0xE5;
    var kanji = shortEntry("XABC    TXT", 0, 0, 0, 0);
    kanji[0] = 0x05; // a name that starts with 0xE5
    var oem = shortEntry("CAF?    TXT", 0, 0, 0, 0);
    oem[3] = 0x82; // code page 437's é
    var control = shortEntry("A?B     TXT", 0, 0, 0, 0);
    control[1] = 0x01;
    var slash = shortEntry("A/B     TXT", 0, 0, 0, 0);
    _ = &slash;
    var c = try Crafted.init(&.{
        shortEntry("LABEL      ", fat32.ATTR.VOLUME_ID, 0, 0, 0), // the label
        shortEntry("WEIRD      ", fat32.ATTR.VOLUME_ID | fat32.ATTR.DIRECTORY, 0, 0, 0), // nonsense
        shortEntry(".          ", fat32.ATTR.DIRECTORY, 0, 0, 0),
        shortEntry("..         ", fat32.ATTR.DIRECTORY, 0, 0, 0),
        deleted,
        shortEntry("A B     TXT", 0, 0, 0, 0), // a space inside
        shortEntry("A.B     T.T", 0, 0, 0, 0), // dots inside
        shortEntry("LOWER   TXT", 0, 0x08 | 0x10, 0, 0), // both case bits
        shortEntry("MIXED   TXT", 0, 0x08, 0, 0), // the base's only
        shortEntry("NOEXT      ", fat32.ATTR.HIDDEN | fat32.ATTR.SYSTEM | fat32.ATTR.ARCHIVE, 0, 0, 0),
        kanji,
        oem,
        control,
        slash,
        shortEntry("        TXT", 0, 0, 0, 0), // no base
        shortEntry("SUBDIR     ", fat32.ATTR.DIRECTORY, 0, 0, 0),
        shortEntry("LAST    TXT", 0, 0, 0, 0),
        @splat(0), // the end
        shortEntry("AFTER   TXT", 0, 0, 0, 0), // not looked at
    });
    defer c.img.deinit();
    try expectEqualStrings("A B.TXT|A.B.T.T|lower.txt|mixed.TXT|NOEXT|σABC.TXT|CAFé.TXT|SUBDIR|LAST.TXT", try c.names(&buf));
    const v = c.img.vol;
    try expectEqualStrings("A B.TXT", (try v.lookup("/craft/a b.txt")).name);
    try expectError(error.NotFound, v.lookup("/craft/AFTER.TXT"));
    try expectError(error.NotFound, v.lookup("/craft/LABEL"));
    // A directory with cluster 0 that is not "..": damage, when it is looked up.
    try expectError(error.Damaged, v.lookup("/craft/subdir"));
    try expectError(error.Damaged, v.lookup("/craft/SUBDIR/x"));
    try expectIndexedSame(c.img, &craft_paths);
    try expect(!c.img.probe.outside);
}

test "names at their limits: 255 UTF-16 units, more than a buffer holds, mkfat's refusals" {
    const n255 = comptime rep("n", 251) ++ ".txt";
    const e_acute = comptime rep("é", 255); // 510 bytes of UTF-8
    const tree = [_]Node{ .{ .name = n255, .data = "longest" }, .{ .name = e_acute, .data = "accents" } };
    const img = try Image.make(40 * MIB, 512, &tree, .{});
    defer img.deinit();
    const v = try img.open();
    try expectEqualStrings(n255, (try v.lookup("/" ++ n255)).name);
    const got = try img.contents("/" ++ e_acute, 3);
    defer gpa.free(got);
    try expectEqualStrings("accents", got);
    // A listing into a buffer of 255 bytes (the kernel's) gets the short
    // name for what does not fit, and the long one for what does.
    var small: [255]u8 = undefined;
    var cookie: u64 = 0;
    try expectEqualStrings(n255, (try v.nextEntry(v.root_cluster, &cookie, &small)).?.name);
    const second = (try v.nextEntry(v.root_cluster, &cookie, &small)).?;
    try expectEqualStrings(second.shortName(), second.name);
    try expectEqualStrings("______~1", second.name);
    // Refused by mkfat: too long, forbidden characters, not UTF-8, two
    // names FAT does not tell apart, "." and "..".
    const refused = [_][]const Node{
        &.{.{ .name = comptime rep("n", 256), .data = "" }},
        &.{.{ .name = "a:b", .data = "" }},
        &.{.{ .name = "a\x01b", .data = "" }},
        &.{.{ .name = "\xff", .data = "" }},
        &.{.{ .name = "trailing.", .data = "" }},
        &.{.{ .name = "..", .data = "" }},
        &.{.{ .name = "", .data = "" }},
        &.{ .{ .name = "Same.txt", .data = "" }, .{ .name = "SAME.TXT", .data = "" } },
    };
    for (refused) |t| {
        var s = Sparse.init(40 * MIB, 512);
        defer s.deinit();
        const dev = s.device();
        if (mkfat.make(gpa, &dev, t, .{ .zeroed = true })) |_| return error.TestExpectedError else |e| try expect(e == error.BadName or e == error.Duplicate);
    }
}

test "a directory of thousands of entries" {
    const count = 3000;
    const names = try gpa.alloc([24]u8, count);
    defer gpa.free(names);
    const tree = try gpa.alloc(Node, count);
    defer gpa.free(tree);
    for (tree, names, 0..) |*n, *nb, i| n.* = .{ .name = std.fmt.bufPrint(nb, "entry number {d}.dat", .{i}) catch unreachable, .data = if (i % 100 == 0) "every hundredth" else "" };
    const root = [_]Node{.{ .name = "big dir", .children = tree }};
    const img = try Image.make(40 * MIB, 512, &root, .{});
    defer img.deinit();
    const v = try img.open();
    const dir = (try v.lookup("/big dir")).first_cluster;
    var cookie: u64 = 0;
    var name: [255]u8 = undefined;
    var n: usize = 0;
    const before = img.sparse.reads;
    while (try v.nextEntry(dir, &cookie, &name)) |e| : (n += 1) {
        var want: [24]u8 = undefined;
        try expectEqualStrings(std.fmt.bufPrint(&want, "entry number {d}.dat", .{n}) catch unreachable, e.name);
    }
    try expectEqual(@as(usize, count), n);
    // Each directory sector once: 3000 entries of 3 slots, 16 to a sector.
    try expect(img.sparse.reads - before <= 9002 / 16 + 1 + 10);
    const last = try v.lookup("/big dir/ENTRY NUMBER 2900.DAT");
    try expectEqual(@as(u32, 15), last.size);
    // mkfat refuses more than a directory can hold.
    const too_many = try gpa.alloc(Node, 22000);
    defer gpa.free(too_many);
    const nb2 = try gpa.alloc([24]u8, too_many.len);
    defer gpa.free(nb2);
    for (too_many, nb2, 0..) |*t, *b, i| t.* = .{ .name = std.fmt.bufPrint(b, "a longer name {d}", .{i}) catch unreachable, .data = "" };
    var s = Sparse.init(40 * MIB, 512);
    defer s.deinit();
    const dev = s.device();
    try expectError(error.TooManyEntries, mkfat.make(gpa, &dev, too_many, .{ .zeroed = true }));
}

test "the last cluster of the volume" {
    const tree = [_]Node{.{ .name = "edge.bin", .data = "at the very end of the volume" }};
    const img = try Image.make(40 * MIB, 512, &tree, .{});
    defer img.deinit();
    var v = try img.open();
    const e = try v.lookup("/edge.bin");
    const last = v.cluster_count + 1;
    // Move the file's one cluster to the volume's last.
    var data: [512]u8 = undefined;
    img.sparse.get(img.clusterOffset(e.first_cluster), &data);
    img.sparse.put(img.clusterOffset(last), &data);
    img.setFat(last, 0x0FFF_FFFF);
    img.setFat(e.first_cluster, 0);
    img.sparse.putInt(u16, Image.entryOffset(e) + 20, @intCast(last >> 16));
    img.sparse.putInt(u16, Image.entryOffset(e) + 26, @truncate(last));
    v = try img.open();
    try expect((img.clusterOffset(last) + 512) / 512 <= v.total_sectors);
    const got = try img.contents("/edge.bin", 100);
    defer gpa.free(got);
    try expectEqualStrings("at the very end of the volume", got);
    // One past it is not a cluster.
    img.setFat(last, 0);
    img.sparse.putInt(u16, Image.entryOffset(e) + 20, @intCast((last + 1) >> 16));
    img.sparse.putInt(u16, Image.entryOffset(e) + 26, @truncate(last + 1));
    v = try img.open();
    try expectError(error.Damaged, img.contents("/edge.bin", 100));
    try expect(!img.probe.outside);
}

test "a device that fails a read: the error comes back, whatever the sector held" {
    const img = try Image.make(40 * MIB, 512, &sample, .{});
    defer img.deinit();
    var v = try img.open();
    const e = try v.lookup("/big.bin");
    const fat_sector = img.fatOffset(0, e.first_cluster) / 512;
    const data_sector = img.clusterOffset(e.first_cluster + 20) / 512;
    const root_sector = img.clusterOffset(v.root_cluster) / 512;
    // The boot sector, the FAT when the volume is opened.
    for ([_]u64{ 0, 1, 32 }) |bad| {
        img.sparse.fail = bad;
        if (bad == 1) {
            // FSInfo's sector unreadable: only the hint is lost.
            v = try img.open();
            try expectEqual(@as(?u32, null), v.free_hint);
        } else try expectError(error.Io, img.open());
    }
    img.sparse.fail = data_sector;
    v = try img.open();
    try expectError(error.Io, img.contents("/big.bin", 4096));
    img.sparse.fail = fat_sector + 1000; // a FAT sector no file uses: fine
    v = try img.open();
    const ok = try img.contents("/big.bin", 4096);
    gpa.free(ok);
    img.sparse.fail = root_sector;
    v = try img.open();
    try expectError(error.Io, v.lookup("/README.TXT"));
    img.sparse.fail = null;
    try expect(!img.probe.outside);
}

test "random damage with a fixed seed: never a crash, a hang or a read off the device" {
    const img = try Image.make(34 * MIB, 512, &sample, .{});
    defer img.deinit();
    const v0 = try img.open();
    // Where the metadata is: the reserved sectors, the start of each FAT,
    // the root directory and the directories below it.
    const docs = try v0.lookup("/docs");
    const guide = try v0.lookup("/docs/guide");
    const regions = [_][2]u64{
        .{ 0, 8 * 512 },
        .{ img.fatOffset(0, 0), 2 * 512 },
        .{ img.fatOffset(1, 0), 512 },
        .{ img.clusterOffset(v0.root_cluster), 3 * 512 },
        .{ img.clusterOffset(docs.first_cluster), 512 },
        .{ img.clusterOffset(guide.first_cluster), 512 },
    };
    var prng = std.Random.DefaultPrng.init(0xFA7_DA3A);
    const r = prng.random();
    var opened: usize = 0;
    for (0..3000) |_| {
        // Up to 8 changes, each remembered to be undone.
        var undo: [8]struct { at: u64, old: [4]u8 } = undefined;
        const changes = r.intRangeAtMost(usize, 1, undo.len);
        for (undo[0..changes]) |*u| {
            const reg = regions[r.uintLessThan(usize, regions.len)];
            u.at = reg[0] + r.uintLessThan(u64, reg[1] - 4);
            img.sparse.get(u.at, &u.old);
            var new = u.old;
            switch (r.uintLessThan(u8, 4)) {
                0 => new[r.uintLessThan(usize, 4)] ^= @as(u8, 1) << r.int(u3),
                1 => r.bytes(&new),
                2 => new = @splat(0),
                else => new = @splat(0xFF),
            }
            img.sparse.put(u.at, &new);
        }
        defer {
            var k = changes;
            while (k > 0) {
                k -= 1;
                img.sparse.put(undo[k].at, &undo[k].old);
            }
        }
        const v = img.open() catch {
            try expect(!img.probe.outside);
            continue;
        };
        opened += 1;
        var budget: usize = 2000;
        walk(v, v.root_cluster, 0, &budget) catch {};
        try expect(!img.probe.outside);
    }
    try expect(opened > 100);
}

/// Look at everything under a directory, as a program walking it would:
/// at most `budget` entries (damage can make a directory its own child).
fn walk(v: *fat32.Volume, dir: u32, depth: usize, budget: *usize) fat32.Error!void {
    if (depth > 8) return;
    var cookie: u64 = 0;
    var name: [fat32.MAX_NAME_UTF8]u8 = undefined;
    var buf: [3000]u8 = undefined;
    while (try v.nextEntry(dir, &cookie, &name)) |e| {
        if (budget.* == 0) return;
        budget.* -= 1;
        switch (e.kind) {
            .directory => {
                const saved = cookie;
                walk(v, e.first_cluster, depth + 1, budget) catch {};
                cookie = saved;
            },
            .file => {
                var at: u64 = 0;
                while (at < e.size) {
                    const n = v.read(e.first_cluster, e.size, at, &buf) catch break;
                    if (n == 0) break;
                    at += n;
                }
            },
        }
    }
}

/// A file's bytes made as they are asked for (`mkfat.Source`): the
/// pattern byte of each offset, and how often they were asked for.
const Streamed = struct {
    calls: usize = 0,

    fn read(ctx: *anyopaque, offset: u64, buf: []u8) error{Io}!void {
        const s: *Streamed = @ptrCast(@alignCast(ctx));
        s.calls += 1;
        for (buf, 0..) |*b, i| b.* = mkfat.patternByte(offset + i);
    }

    fn fail(_: *anyopaque, _: u64, _: []u8) error{Io}!void {
        return error.Io;
    }
};

test "mkfat: a file read from a source as it is written, of sizes on and off a cluster" {
    for ([_]u64{ 0, 1, 4096, 300 * 1024 + 7, 1024 * 1024 }) |size| {
        var s: Streamed = .{};
        const files = [_]Node{
            .{ .name = "big.bin", .source = .{ .len = size, .ctx = &s, .read = Streamed.read } },
            .{ .name = "small.txt", .data = "beside it\n" },
        };
        const tree = [_]Node{.{ .name = "boot", .children = &files }};
        const img = try Image.make(40 * MIB, 512, &tree, .{});
        defer img.deinit();
        _ = try img.open();
        const got = try img.contents("/boot/big.bin", 5000);
        defer gpa.free(got);
        try expectEqual(size, got.len);
        for (got, 0..) |b, i| try expectEqual(mkfat.patternByte(i), b);
        if (size > 256 * 1024) try expect(s.calls > 1); // read in pieces
        const small = try img.contents("/boot/small.txt", 64);
        defer gpa.free(small);
        try expectEqualSlices(u8, "beside it\n", small);
    }
    // A source that fails: an error, not a volume that lies.
    var x: Streamed = .{};
    const bad = [_]Node{.{ .name = "x", .source = .{ .len = 10, .ctx = &x, .read = Streamed.fail } }};
    try expectError(error.Io, Image.make(40 * MIB, 512, &bad, .{}));
}

test "mkfat: the same tree and options make the same bytes; its command line" {
    var a = Sparse.init(40 * MIB, 512);
    defer a.deinit();
    var b = Sparse.init(40 * MIB, 512);
    defer b.deinit();
    const da = a.device();
    const db = b.device();
    const sa = try mkfat.make(gpa, &da, &sample, .{ .zeroed = true, .label = "SAME" });
    _ = try mkfat.make(gpa, &db, &sample, .{ .zeroed = true, .label = "SAME" });
    try expectEqual(a.map.count(), b.map.count());
    var it = a.map.iterator();
    while (it.next()) |kv| try expectEqualSlices(u8, kv.value_ptr.*, b.map.get(kv.key_ptr.*).?);
    try expectEqual(@as(u32, 1), sa.sectors_per_cluster);
    try expect(sa.used > 100);
    // Too small, a bad sector size.
    var tiny = Sparse.init(16 * MIB, 512);
    defer tiny.deinit();
    const dt = tiny.device();
    try expectError(error.TooSmall, mkfat.make(gpa, &dt, &sample, .{ .zeroed = true }));
    try expectError(error.BadSectorSize, mkfat.make(gpa, &da, &sample, .{ .sector_size = 768 }));
    try expectError(error.BadLabel, mkfat.make(gpa, &da, &sample, .{ .label = "much too long a label" }));

    var plan: mkfat.Plan = undefined;
    try mkfat.parseArgs(&.{ "--size", "64M", "--offset", "1M", "--length", "40M", "--label", "X", "--time", "0", "--pattern", "a/b:300K", "--sector-size", "4096", "--host-times", "img", "dir" }, &plan);
    try expectEqual(@as(?u64, 64 * MIB), plan.size);
    try expectEqual(@as(u64, MIB), plan.offset);
    try expectEqual(@as(?u64, 40 * MIB), plan.length);
    try expectEqualStrings("a/b", plan.patterns[0].path);
    try expectEqual(@as(u64, 300 * 1024), plan.patterns[0].size);
    try expectEqual(@as(u32, 4096), plan.options.sector_size);
    try expect(plan.host_times);
    try expectEqualStrings("img", plan.image);
    try expectEqualStrings("dir", plan.tree.?);
    try expectError(error.Usage, mkfat.parseArgs(&.{}, &plan));
    try expectError(error.Usage, mkfat.parseArgs(&.{ "a", "b", "c" }, &plan));
    try expectError(error.BadNumber, mkfat.parseArgs(&.{ "--size", "x", "img" }, &plan));
    try expectError(error.Usage, mkfat.parseArgs(&.{ "--bogus", "1", "img" }, &plan));
}

test "FAT times to Unix time, and back" {
    try expectEqual(fat32.FAT_EPOCH, fat32.fatTime((0 << 9) | (1 << 5) | 1, 0, 0).?);
    // 2026-11-30 12:34:56.78
    const t = fat32.fatTime((46 << 9) | (11 << 5) | 30, (12 << 11) | (34 << 5) | 28, 78).?;
    try expectEqual(@as(i64, 1_796_042_096) * std.time.ns_per_s + 780 * std.time.ns_per_ms, t);
    try expectEqual(@as(?i64, null), fat32.fatTime(0, 0, 0)); // day 0
    try expectEqual(@as(?i64, null), fat32.fatTime((2 << 5) | 30, 0, 0)); // February 30th
    try expectEqual(@as(?i64, null), fat32.fatTime((13 << 5) | 1, 0, 0));
    try expectEqual(@as(?i64, null), fat32.fatTime((1 << 5) | 1, 24 << 11, 0));
    try expectEqual(@as(?i64, null), fat32.fatTime((1 << 5) | 1, 30, 0)); // 60 seconds
    try expectEqual(@as(?i64, null), fat32.fatTime((1 << 5) | 1, 0, 200));
    const back = fat32.toFatTime(1_796_042_096);
    try expectEqual(@as(u16, (46 << 9) | (11 << 5) | 30), back.date);
    try expectEqual(@as(u16, (12 << 11) | (34 << 5) | 28), back.time);
    try expectEqual(@as(u16, (0 << 9) | (1 << 5) | 1), fat32.toFatTime(0).date); // before 1980: its start
}

// Linux's own tools, where the host has them.

/// Run a command in `dir`; null if the program is not there.
fn run(dir: std.Io.Dir, argv: []const []const u8) !?std.process.RunResult {
    return std.process.run(gpa, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } }) catch |e| switch (e) {
        error.FileNotFound => null,
        else => e,
    };
}

fn ran(dir: std.Io.Dir, argv: []const []const u8) !bool {
    const r = (try run(dir, argv)) orelse return false;
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (!r.term.success()) {
        std.debug.print("{s} failed:\n{s}{s}\n", .{ argv[0], r.stdout, r.stderr });
        return error.ToolFailed;
    }
    return true;
}

test "Linux's tools: what mkfs.fat and mcopy make reads back here" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "tree/Sub Dir/deeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/Hello.txt", .data = "hello from mcopy\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/Sub Dir/deeper/A rather long file name.data", .data = "deep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/Sub Dir/big.bin", .data = &big });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/Ünïcödé.txt", .data = "utf-8\n" });
    for ([_][]const u8{ "512", "4096" }) |sector| {
        _ = tmp.dir.deleteFile(io, "linux.img") catch {};
        if (!try ran(tmp.dir, &.{ "mkfs.fat", "-F", "32", "-S", sector, "-n", "LINUX", "-C", "linux.img", "300000" })) return error.SkipZigTest;
        if (!try ran(tmp.dir, &.{ "mcopy", "-i", "linux.img", "-s", "tree", "::/" })) return error.SkipZigTest;
        const bytes = try tmp.dir.readFileAlloc(io, "linux.img", gpa, .unlimited);
        defer gpa.free(bytes);
        var mem: block.memory.Memory = .{ .bytes = bytes, .block_size = 512 };
        var probe: Probe = .{ .dev = mem.device("linux") };
        const v = try gpa.create(fat32.Volume);
        defer gpa.destroy(v);
        try v.open(probe.disk());
        try expectEqualSlices(u8, "LINUX      ", &v.label);
        try expectEqual(@as(?bool, true), v.backup_matches);
        var names: [512]u8 = undefined;
        const tree = try v.lookup("/tree");
        const list = try listing(v, tree.first_cluster, &names);
        for ([_][]const u8{ "Hello.txt", "Sub Dir", "Ünïcödé.txt" }) |n| try expect(std.mem.indexOf(u8, list, n) != null);
        const files = [_]struct { []const u8, []const u8 }{
            .{ "/tree/Hello.txt", "hello from mcopy\n" },
            .{ "/tree/sub dir/DEEPER/a rather long file name.data", "deep\n" },
            .{ "/tree/Sub Dir/big.bin", &big },
            .{ "/tree/Ünïcödé.txt", "utf-8\n" },
        };
        for (files) |f| {
            const e = try v.lookup(f[0]);
            const out = try gpa.alloc(u8, e.size);
            defer gpa.free(out);
            try expectEqual(out.len, try v.read(e.first_cluster, e.size, 0, out));
            try expectEqualSlices(u8, f[1], out);
        }
        try expect(!probe.outside);
    }
    // FAT16 and FAT12 from mkfs.fat are refused as such.
    for ([_]struct { []const u8, []const u8, anyerror }{ .{ "16", "20000", error.Fat16 }, .{ "12", "2000", error.Fat12 } }) |c| {
        _ = tmp.dir.deleteFile(io, "small.img") catch {};
        if (!try ran(tmp.dir, &.{ "mkfs.fat", "-F", c[0], "-C", "small.img", c[1] })) return error.SkipZigTest;
        const bytes = try tmp.dir.readFileAlloc(io, "small.img", gpa, .unlimited);
        defer gpa.free(bytes);
        var mem: block.memory.Memory = .{ .bytes = bytes, .block_size = 512 };
        var probe: Probe = .{ .dev = mem.device("small") };
        const v = try gpa.create(fat32.Volume);
        defer gpa.destroy(v);
        try expectError(c[2], v.open(probe.disk()));
    }
}

test "Linux's tools: fsck.fat accepts what mkfat makes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const names = try gpa.alloc([24]u8, 1500);
    defer gpa.free(names);
    const many = try gpa.alloc(Node, names.len);
    defer gpa.free(many);
    for (many, names, 0..) |*n, *nb, i| n.* = .{ .name = std.fmt.bufPrint(nb, "Entry number {d}.dat", .{i}) catch unreachable, .data = if (i % 7 == 0) "seventh" else "" };
    var tree: [sample.len + 1]Node = undefined;
    @memcpy(tree[0..sample.len], &sample);
    tree[sample.len] = .{ .name = "many", .children = many };
    for ([_]struct { u32, u32 }{ .{ 512, 0 }, .{ 4096, 0 }, .{ 512, 4096 } }) |c| {
        const size: u64 = if (c[0] == 4096 or c[1] == 4096) 300 * MIB else 40 * MIB;
        const bytes = try gpa.alloc(u8, size);
        defer gpa.free(bytes);
        @memset(bytes, 0);
        var mem: block.memory.Memory = .{ .bytes = bytes, .block_size = 512 };
        const dev = mem.device("mkfat");
        _ = try mkfat.make(gpa, &dev, &tree, .{ .sector_size = c[0], .cluster_size = c[1], .label = "FROM MKFAT" });
        try tmp.dir.writeFile(io, .{ .sub_path = "mkfat.img", .data = bytes });
        const r = (try run(tmp.dir, &.{ "fsck.fat", "-n", "-v", "mkfat.img" })) orelse return error.SkipZigTest;
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        if (!r.term.success() or std.mem.indexOf(u8, r.stdout, "differ") != null) {
            std.debug.print("fsck.fat on an image of {d}-byte sectors:\n{s}{s}\n", .{ c[0], r.stdout, r.stderr });
            return error.TestUnexpectedResult;
        }
        // And mtools lists the files by their long names.
        if (try run(tmp.dir, &.{ "mdir", "-i", "mkfat.img", "-/", "::/" })) |l| {
            defer gpa.free(l.stdout);
            defer gpa.free(l.stderr);
            try expect(l.term.success());
            try expect(std.mem.indexOf(u8, l.stdout, "nested file.md") != null);
            try expect(std.mem.indexOf(u8, l.stdout, "Entry number 1499.dat") != null);
        }
    }
}

fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

test "vfat's owner and masks from the mount's options, over the mounter's (mount(8), fs/fat/inode.c)" {
    const Owners = fat32.Owners;
    const mounter = Owners.defaultsFor(1000, 100, 0o022);
    // Nothing given: the mounter's real user and group, its umask.
    const none = try Owners.parse("", mounter);
    try expectEqual(mounter, none);
    try expectEqual(@as(u32, 1000), none.uid);
    try expectEqual(@as(u16, 0o022), none.dmask);
    const o = try Owners.parse("uid=0,gid=5,umask=077", mounter);
    try expectEqual(Owners{ .uid = 0, .gid = 5, .fmask = 0o077, .dmask = 0o077 }, o);
    // fmask and dmask alone; the later of umask and either wins.
    try expectEqual(Owners{ .uid = 1000, .gid = 100, .fmask = 0o133, .dmask = 0o022 }, try Owners.parse("fmask=133", mounter));
    try expectEqual(Owners{ .uid = 1000, .gid = 100, .fmask = 0o007, .dmask = 0o027 }, try Owners.parse("umask=007,dmask=027", mounter));
    try expectEqual(Owners{ .uid = 1000, .gid = 100, .fmask = 0o007, .dmask = 0o007 }, try Owners.parse("dmask=027,umask=007", mounter));
    // Linux's other options taken, empty ones skipped.
    _ = try Owners.parse("utf8,shortname=mixed,iocharset=utf8,errors=remount-ro,,flush", mounter);
    // What vfat does not take.
    for ([_][]const u8{ "nosuch", "uid", "uid=", "uid=-1", "uid=4294967295", "gid=x", "umask=8", "umask=", "fmask", "uid=1 " }) |bad| {
        try std.testing.expectError(error.Invalid, Owners.parse(bad, mounter));
    }
}

test "vfat's modes: the masks over rwx for all, a read-only file without its write bits" {
    const A = fat32.ATTR;
    const o: fat32.Owners = .{ .uid = 1, .gid = 2, .fmask = 0o137, .dmask = 0o027 };
    try expectEqual(@as(u16, 0o640), o.modeOf(A.ARCHIVE));
    try expectEqual(@as(u16, 0o440), o.modeOf(A.ARCHIVE | A.READ_ONLY));
    try expectEqual(@as(u16, 0o750), o.modeOf(A.DIRECTORY));
    try expectEqual(@as(u16, 0o750), o.modeOf(A.DIRECTORY | A.READ_ONLY)); // a directory keeps its
    const default: fat32.Owners = .{};
    try expectEqual(@as(u16, 0o755), default.modeOf(0));
    try expectEqual(@as(u16, 0o555), default.modeOf(A.READ_ONLY));
}

test "vfat's chmod: the read and execute bits as shown, the write bits all or (for a file) none (fat_sanitize_mode_change), exhaustive" {
    const A = fat32.ATTR;
    for ([_]u16{ 0o022, 0o002, 0o000, 0o077, 0o222, 0o137, 0o777 }) |m| for ([_]u8{ 0, A.READ_ONLY, A.DIRECTORY }) |attrs| for (0..0o1000) |mode_n| {
        const o: fat32.Owners = .{ .fmask = m, .dmask = m };
        const mode: u16 = @intCast(mode_n);
        const dir = attrs & A.DIRECTORY != 0;
        const shown = o.modeOf(attrs);
        // The model, from Linux's `fat_sanitize_mode_change`.
        const perm = mode & ~m;
        const rx_ok = perm & 0o555 == shown & 0o555;
        const writes: u16 = 0o222 & ~m;
        const w = perm & 0o222;
        const ok = rx_ok and (if (dir) w == writes else (w == 0 or w == writes));
        const got = o.attributesFor(attrs, mode);
        if (!ok) {
            try std.testing.expectError(error.NotPermitted, got);
            continue;
        }
        const now = try got;
        // What it shows after is what was asked, under the mask.
        if (writes != 0) try expectEqual(perm, o.modeOf(now));
        try expectEqual(attrs & A.DIRECTORY, now & A.DIRECTORY);
    };
}

test "vfat's chown: only to the mount's owner and group" {
    const o: fat32.Owners = .{ .uid = 1000, .gid = 100 };
    try expect(o.ownerKept(null, null));
    try expect(o.ownerKept(1000, 100));
    try expect(o.ownerKept(null, 100));
    try expect(!o.ownerKept(0, null));
    try expect(!o.ownerKept(null, 0));
}
