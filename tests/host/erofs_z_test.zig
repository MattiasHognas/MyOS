//! Host tests for compressed files in the EROFS reader
//! (`src/kernel/fs/erofs.zig`) and in `tools/mkerofs`: a tree of text,
//! zeros, noise, a mix of them and small files at the sizes where
//! extents and lclusters change, compressed with LZ4 in both index forms,
//! with pclusters of one block and of four (big pclusters), with and
//! without the last extent inline (ztailpacking), at block sizes from 512
//! to 4096, reads back whole, in pieces of every size, and at random
//! places; damaged pclusters and indexes are errors, never other bytes
//! where the damage is to the structure; forms not read here are
//! `error.Unsupported`; random damage never crashes, hangs or reads off
//! the device. Where the host has them, images Linux's `mkfs.erofs -zlz4`
//! and `-zlz4hc` make (big pclusters, ztailpacking, deduplication too)
//! read back as their source, and `fsck.erofs` accepts and extracts what
//! `mkerofs` makes; without them those tests say so in one line and are
//! skipped.

const std = @import("std");
const block = @import("block");
const erofs = @import("erofs");
const mkerofs = @import("mkerofs");
const Node = mkerofs.Node;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

/// A device in memory under the reader; a request off it is recorded.
const Image = struct {
    bytes: []u8,
    mem: block.memory.Memory,
    dev: block.Device,
    vol: *erofs.Volume,
    outside: bool = false,

    fn make(nodes: []const Node, o: mkerofs.Options) !*Image {
        return fromBytes(try mkerofs.make(gpa, nodes, o));
    }

    /// Take `bytes` (allocated with `gpa`, padded here to 4 KiB).
    fn fromBytes(raw: []u8) !*Image {
        var bytes = raw;
        if (bytes.len % 4096 != 0) {
            const padded = try gpa.alloc(u8, std.mem.alignForward(usize, bytes.len, 4096));
            @memset(padded, 0);
            @memcpy(padded[0..bytes.len], bytes);
            gpa.free(bytes);
            bytes = padded;
        }
        const img = try gpa.create(Image);
        img.* = .{ .bytes = bytes, .mem = .{ .bytes = bytes, .block_size = 512 }, .dev = undefined, .vol = try gpa.create(erofs.Volume) };
        img.dev = img.mem.device("erofs");
        return img;
    }

    fn deinit(img: *Image) void {
        gpa.destroy(img.vol);
        gpa.free(img.bytes);
        gpa.destroy(img);
    }

    fn open(img: *Image) !*erofs.Volume {
        try img.vol.open(.{ .ctx = img, .block_size = 512, .blocks = img.dev.blocks, .read = readFn });
        return img.vol;
    }

    fn readFn(ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void {
        const img: *Image = @ptrCast(@alignCast(@constCast(ctx)));
        img.dev.read(lba, count, buf) catch {
            img.outside = true;
            return error.Io;
        };
    }

    fn inode(img: *Image, path: []const u8) !erofs.Inode {
        var ino: erofs.Inode = undefined;
        try img.vol.lookupInto(path, &ino);
        return ino;
    }

    /// The file at `path`, read in pieces of `piece` bytes.
    fn contents(img: *Image, path: []const u8, piece: usize) ![]u8 {
        const ino = try img.inode(path);
        const out = try gpa.alloc(u8, @intCast(ino.size));
        errdefer gpa.free(out);
        var at: usize = 0;
        while (at < out.len) {
            const n = try img.vol.read(&ino, at, out[at..@min(out.len, at + piece)]);
            if (n == 0) return error.Short;
            at += n;
        }
        return out;
    }
};

/// Lines of text: compresses well, in matches near and far.
const tens = [_]usize{ 1, 10, 100, 1000, 10_000, 100_000 };

fn textByte(i: usize) u8 {
    const words = "the quick brown fox jumps over the lazy dog while the cat sleeps ";
    const line = i / 72;
    const col = i % 72;
    if (col == 71) return '\n';
    if (col < 6) return '0' + @as(u8, @intCast((line / tens[5 - col]) % 10));
    return words[(col + line * 7) % words.len];
}

fn makeText(comptime n: usize) [n]u8 {
    @setEvalBranchQuota(10 * n + 1000);
    var b: [n]u8 = undefined;
    for (&b, 0..) |*x, i| x.* = textByte(i);
    return b;
}

fn makeNoise(comptime n: usize, comptime seed: u64) [n]u8 {
    @setEvalBranchQuota(20 * n + 1000);
    var b: [n]u8 = undefined;
    var s: u64 = seed;
    for (&b) |*x| {
        s = s *% 6364136223846793005 +% 1442695040888963407;
        x.* = @truncate(s >> 56);
    }
    return b;
}

const text = makeText(100_000);
const noise = makeNoise(30_000, 7);
const zeros: [600_000]u8 = @splat(0);
/// Text, noise, zeros, text: extents of every kind one after another.
const mixed = text[0..20_000] ++ noise[0..9_000] ++ zeros[0..70_000] ++ text[50_000..61_234];

/// Small files at the sizes where things change (for 4 KiB blocks, and
/// many for 512).
const small = [_]usize{ 1, 100, 511, 512, 513, 4095, 4096, 4097, 8191, 8192, 8193, 12_289 };

fn smallName(comptime n: usize) []const u8 {
    return std.fmt.comptimePrint("s{d}", .{n});
}

const tree = blk: {
    var nodes: [6 + small.len]Node = undefined;
    nodes[0] = .{ .name = "text.txt", .data = &text };
    nodes[1] = .{ .name = "noise.bin", .data = &noise };
    nodes[2] = .{ .name = "zeros.bin", .data = &zeros };
    nodes[3] = .{ .name = "mixed.bin", .data = mixed };
    nodes[4] = .{ .name = "empty", .data = "" };
    nodes[5] = .{ .name = "flat.txt", .data = text[0..9000], .compress = .none };
    for (small, 0..) |n, i| nodes[6 + i] = .{ .name = smallName(n), .data = text[1000..][0..n] };
    const final = nodes;
    break :blk final;
};

fn sourceOf(name: []const u8) []const u8 {
    for (tree) |n| if (std.mem.eql(u8, n.name, name[1..])) return n.data;
    unreachable;
}

/// Every file of `tree` reads back, whole in pieces of several sizes and
/// at random places.
fn checkTree(img: *Image, seed: u64) !void {
    _ = try img.open();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    for (tree) |n| {
        var path_buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "/{s}", .{n.name});
        for ([_]usize{ 4096, 1000, 65_536 + 3 }) |piece| {
            const got = try img.contents(path, piece);
            defer gpa.free(got);
            try expectEqualSlices(u8, n.data, got);
        }
        if (n.data.len == 0) continue;
        const ino = try img.inode(path);
        var buf: [9000]u8 = undefined;
        for (0..20) |_| {
            const at = r.uintLessThan(usize, n.data.len);
            const len = @min(n.data.len - at, r.intRangeAtMost(usize, 1, buf.len));
            try expectEqual(len, try img.vol.read(&ino, at, buf[0..len]));
            try expectEqualSlices(u8, n.data[at..][0..len], buf[0..len]);
        }
        // Past the end: nothing.
        try expectEqual(@as(usize, 0), try img.vol.read(&ino, n.data.len, &buf));
    }
    try expect(!img.outside);
}

test "compressed files read back: both index forms, big pclusters, ztailpacking, every block size" {
    var seed: u64 = 1;
    for ([_]u32{ 4096, 512, 1024, 2048 }) |bs| {
        for ([_]mkerofs.Compress{ .compact, .full }) |form| {
            for ([_]u32{ 1, 4 }) |pc| {
                for ([_]bool{ false, true }) |ztail| {
                    const img = try Image.make(&tree, .{ .block_size = bs, .compress = form, .pcluster_blocks = pc, .ztailpacking = ztail });
                    defer img.deinit();
                    const v = try img.open();
                    const ino = try img.inode("/text.txt");
                    try expectEqual(if (form == .full) erofs.Layout.compressed_full else erofs.Layout.compressed_compact, ino.layout);
                    try expect((try img.inode("/flat.txt")).layout == .flat_inline or bs < 4096);
                    try expect(v.feature_incompat & erofs.incompat.LZ4_0PADDING != 0);
                    // Compressed: far smaller than the text and the zeros.
                    try expect(img.bytes.len < text.len + zeros.len / 2);
                    checkTree(img, seed) catch |e| {
                        std.debug.print("block size {d}, {s}, pclusters of {d}, ztailpacking {}\n", .{ bs, @tagName(form), pc, ztail });
                        return e;
                    };
                    seed += 1;
                }
            }
        }
    }
}

test "an extent read in order is decoded once; a read before its window decodes it again" {
    const img = try Image.make(&tree, .{ .compress = .compact });
    defer img.deinit();
    _ = try img.open();
    const ino = try img.inode("/zeros.bin");
    var page: [4096]u8 = undefined;
    var at: usize = 0;
    while (at < zeros.len) : (at += page.len) {
        const n = try img.vol.read(&ino, at, &page);
        try expect(std.mem.allEqual(u8, page[0..n], 0));
    }
    // Back to the start, then forward again.
    var at2: usize = 200_000;
    while (at2 > 0) : (at2 -= 50_000) {
        const n = try img.vol.read(&ino, at2, &page);
        try expect(n == page.len and std.mem.allEqual(u8, &page, 0));
    }
    const t = try img.inode("/text.txt");
    try expectEqual(@as(usize, 100), try img.vol.read(&t, 90_000, page[0..100]));
    try expectEqualSlices(u8, text[90_000..][0..100], page[0..100]);
    try expectEqual(@as(usize, 100), try img.vol.read(&t, 3, page[0..100]));
    try expectEqualSlices(u8, text[3..][0..100], page[0..100]);
}

/// Where the first pcluster of the file at `path` is: its first block
/// (the file's first extent is never inline: it is not the last).
fn firstPcluster(img: *Image, path: []const u8) !usize {
    const ino = try img.inode(path);
    const bs = img.vol.block_size;
    const header = std.mem.alignForward(u64, ino.data_at, 8);
    if (ino.layout == .compressed_full) {
        const e = img.bytes[@intCast(header + 16)..][0..8];
        return @intCast(@as(u64, std.mem.readInt(u32, e[4..8], .little)) * bs);
    }
    // Compact: lcluster 0 is a HEAD, the pack's base plus one (one-block
    // pclusters) or plus none (big ones).
    const ebase = header + 8;
    const first4 = ((32 - ebase % 32) / 4) & 7;
    const pack_size: u64 = if (first4 == 0 and (ino.size + bs - 1) / bs >= 16) 32 else 8;
    const base = std.mem.readInt(u32, img.bytes[@intCast(ebase + pack_size - 4)..][0..4], .little);
    const big = std.mem.readInt(u16, img.bytes[@intCast(header + 4)..][0..2], .little) & erofs.z.advise.BIG_PCLUSTER_1 != 0;
    return @intCast((@as(u64, base) + @intFromBool(!big)) * bs);
}

test "a damaged pcluster is an error, and the rest of the volume reads" {
    for ([_]mkerofs.Compress{ .compact, .full }) |form| {
        for ([_]u8{ 0x00, 0xFF }) |fill| {
            const img = try Image.make(&tree, .{ .compress = form });
            defer img.deinit();
            _ = try img.open();
            const at = try firstPcluster(img, "/text.txt");
            // The pcluster really is the file's: LZ4 behind its padding.
            try expect(!std.mem.allEqual(u8, img.bytes[at..][0..4096], 0));
            @memset(img.bytes[at..][0..4096], fill);
            _ = try img.open();
            const ino = try img.inode("/text.txt");
            var buf: [4096]u8 = undefined;
            try expectError(error.Damaged, img.vol.read(&ino, 0, &buf));
            try expectError(error.Damaged, img.vol.read(&ino, 100, buf[0..10]));
            // The other files are as they were.
            const got = try img.contents("/mixed.bin", 4096);
            defer gpa.free(got);
            try expectEqualSlices(u8, mixed, got);
            try expect(!img.outside);
        }
    }
}

test "damaged indexes and map headers are errors; forms not read here are refused" {
    const Change = struct { off: u64, size: u8, value: u32, want: anyerror };
    for ([_]mkerofs.Compress{ .full, .compact }) |form| {
        const img = try Image.make(&tree, .{ .compress = form, .pcluster_blocks = 2 });
        defer img.deinit();
        const original = try gpa.dupe(u8, img.bytes);
        defer gpa.free(original);
        _ = try img.open();
        const ino = try img.inode("/text.txt");
        const header = std.mem.alignForward(u64, ino.data_at, 8);
        const idx0 = header + 16; // full: lcluster 0's index
        const changes = [_]Change{
            // The whole file a fragment; fragments; extent records (full);
            // lclusters of two blocks; LZMA.
            .{ .off = header + 7, .size = 1, .value = 0x80, .want = error.Unsupported },
            .{ .off = header + 4, .size = 2, .value = erofs.z.advise.FRAGMENT_PCLUSTER | erofs.z.advise.BIG_PCLUSTER_1 | erofs.z.advise.BIG_PCLUSTER_2, .want = error.Unsupported },
            .{ .off = header + 7, .size = 1, .value = 1, .want = error.Unsupported },
            .{ .off = header + 6, .size = 1, .value = 0x11, .want = error.Unsupported },
            // Compact: big pclusters for HEAD1 and not HEAD2.
            .{ .off = header + 4, .size = 2, .value = if (form == .compact) erofs.z.advise.COMPACTED_2B | erofs.z.advise.BIG_PCLUSTER_1 else erofs.z.advise.EXTENTS, .want = if (form == .compact) error.Damaged else error.Unsupported },
        };
        for (changes) |c| {
            @memcpy(img.bytes, original);
            switch (c.size) {
                1 => img.bytes[@intCast(c.off)] = @intCast(c.value),
                2 => std.mem.writeInt(u16, img.bytes[@intCast(c.off)..][0..2], @intCast(c.value), .little),
                else => unreachable,
            }
            _ = try img.open();
            const again = try img.inode("/text.txt");
            var buf: [100]u8 = undefined;
            try expectError(c.want, img.vol.read(&again, 50_000, &buf));
        }
        if (form == .full) {
            // lcluster 0: a clusterofs of a block; a pcluster off the
            // volume; lcluster 1 (a CBLKCNT): a count of 0; lcluster 2
            // (a NONHEAD): a delta of 0, and one past the start.
            const full_changes = [_]Change{
                .{ .off = idx0 + 2, .size = 2, .value = 4096, .want = error.Damaged },
                .{ .off = idx0 + 4, .size = 4, .value = 0xFFFF_FFF0, .want = error.Damaged },
                .{ .off = idx0 + 8 + 4, .size = 2, .value = erofs.z.D0_CBLKCNT, .want = error.Damaged },
                .{ .off = idx0 + 16 + 4, .size = 2, .value = 0, .want = error.Damaged },
                .{ .off = idx0 + 16 + 4, .size = 2, .value = 3, .want = error.Damaged },
            };
            for (full_changes) |c| {
                @memcpy(img.bytes, original);
                switch (c.size) {
                    2 => std.mem.writeInt(u16, img.bytes[@intCast(c.off)..][0..2], @intCast(c.value), .little),
                    4 => std.mem.writeInt(u32, img.bytes[@intCast(c.off)..][0..4], c.value, .little),
                    else => unreachable,
                }
                _ = try img.open();
                const again = try img.inode("/text.txt");
                var buf: [100]u8 = undefined;
                try expectError(c.want, img.vol.read(&again, 9000, &buf));
            }
        }
        try expect(!img.outside);
    }
}

test "random damage to compressed files never crashes, hangs or reads off the device" {
    var prng = std.Random.DefaultPrng.init(0x2_E40F5);
    const r = prng.random();
    for ([_]mkerofs.Compress{ .compact, .full }) |form| {
        for ([_]u32{ 1, 4 }) |pc| {
            const img = try Image.make(&tree, .{ .compress = form, .pcluster_blocks = pc, .ztailpacking = pc == 1 });
            defer img.deinit();
            const original = try gpa.dupe(u8, img.bytes);
            defer gpa.free(original);
            _ = try img.open();
            const buf = try gpa.alloc(u8, zeros.len);
            defer gpa.free(buf);
            for (0..300) |_| {
                @memcpy(img.bytes, original);
                for (0..1 + r.uintLessThan(usize, 12)) |_| {
                    // Anywhere after the superblock: inodes, indexes, data.
                    const at = 4096 + r.uintLessThan(usize, img.bytes.len - 4096);
                    img.bytes[at] = switch (r.uintLessThan(u8, 3)) {
                        0 => r.int(u8),
                        1 => img.bytes[at] ^ (@as(u8, 1) << r.int(u3)),
                        else => 0xFF,
                    };
                }
                const v = img.open() catch continue;
                for (tree) |n| {
                    var path_buf: [64]u8 = undefined;
                    const path = try std.fmt.bufPrint(&path_buf, "/{s}", .{n.name});
                    var ino: erofs.Inode = undefined;
                    v.lookupInto(path, &ino) catch continue;
                    if (ino.kind != .file or ino.size > buf.len) continue;
                    const len: usize = @intCast(ino.size);
                    // Whole, then a piece at a random place.
                    _ = v.read(&ino, 0, buf[0..len]) catch {};
                    if (len > 0) {
                        const at = r.uintLessThan(usize, len);
                        _ = v.read(&ino, at, buf[0..@min(len - at, 5000)]) catch {};
                    }
                }
                try expect(!img.outside);
            }
        }
    }
}

// Linux's tools, where the host has them

/// Run a command in `dir`; null if the program is not there.
fn run(dir: std.Io.Dir, argv: []const []const u8) !?std.process.RunResult {
    return std.process.run(gpa, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } }) catch |e| switch (e) {
        error.FileNotFound => null,
        else => e,
    };
}

/// Whether the command ran and succeeded; null if the program is not
/// there. A failure is printed when `required` (else it is an option an
/// older tool does not have: a passing run is quiet, docs/testing.md).
fn ran(dir: std.Io.Dir, argv: []const []const u8, required: bool) !?bool {
    const r = (try run(dir, argv)) orelse return null;
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (!r.term.success()) {
        if (required)
            std.debug.print("{s} {s}: failed ({any}): {s}{s}\n", .{ argv[0], argv[1], r.term, r.stdout, r.stderr });
        // (A tool that crashed has said nothing about the image.)
        if (r.term == .signal) return error.ToolCrashed;
        return false;
    }
    return true;
}

/// A tool missing: in CI, which installs erofs-utils (`scripts/ci-debs.sh`),
/// a failure, said, for a skip there is a check that never ran; elsewhere a
/// skip, counted in the summary and quiet (a passing run writes nothing to
/// stderr: `docs/testing.md`).
fn missing(tool: []const u8) anyerror {
    const ci = std.testing.environ.containsUnempty(gpa, "CI") catch false;
    if (!ci) return error.SkipZigTest;
    std.debug.print("{s}: not installed, though CI installs erofs-utils\n", .{tool});
    return error.ToolMissing;
}

/// Whether the images of `argv` have blocks smaller than a page (`-b`).
fn subPageBlocks(argv: []const []const u8) bool {
    for (argv) |a| {
        if (std.mem.eql(u8, a, "-b")) return true;
    }
    return false;
}

fn writeTree(tmp: *std.testing.TmpDir) !void {
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "tree");
    for (tree) |n| {
        var p: [64]u8 = undefined;
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&p, "tree/{s}", .{n.name}), .data = n.data });
    }
}

test "Linux's mkfs.erofs -zlz4 and -zlz4hc: every file reads back as its source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(&tmp);
    const io = std.testing.io;
    // The defaults first (what Done-when asks), then what can be asked of
    // it: high compression's levels, big pclusters, the last extent
    // inline, deduplication (extents that are part of a pcluster),
    // fragments (refused here: `error.Unsupported`, never other bytes),
    // smaller blocks.
    const cases = [_][]const []const u8{
        &.{ "mkfs.erofs", "-zlz4", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4hc", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4hc,12", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4hc", "-C16384", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4", "-C65536", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4hc", "-Eztailpacking", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4hc", "-C16384", "-Eztailpacking", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4", "-Ededupe", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4", "-Enoinline_data", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4hc", "-Efragments", "-T0", "z.img", "tree" },
        &.{ "mkfs.erofs", "-zlz4hc", "-b", "1024", "-T0", "z.img", "tree" },
    };
    var images: usize = 0;
    for (cases, 0..) |argv, i| {
        _ = tmp.dir.deleteFile(io, "z.img") catch {};
        // No mkfs.erofs on this host: `missing`.
        const ok = (try ran(tmp.dir, argv, i < 2)) orelse return missing("mkfs.erofs");
        if (!ok) {
            // The first two are what every mkfs.erofs with LZ4 does; the
            // others ask for what an older one may not have.
            if (i < 2) return error.ToolFailed;
            continue;
        }
        // Beyond the defaults, an image is Linux's word only if Linux's
        // own fsck.erofs reads it back: erofs-utils 1.7.1 writes
        // compressed files on blocks smaller than a page with no map
        // header or indexes after their inodes (seen 2026-12-07, `-b
        // 1024`: the next inode stands where the header should), and its
        // fsck.erofs ends with SIGSEGV on such an image; 1.9.4 writes
        // them whole. That crash, on such an image, is the one image not
        // read; fsck.erofs refusing any image, or crashing on another,
        // fails the test.
        if (i >= 2) {
            _ = tmp.dir.deleteTree(io, "chk") catch {};
            const taken = ran(tmp.dir, &.{ "fsck.erofs", "--extract=chk", "z.img" }, true) catch |e| {
                if (e == error.ToolCrashed and subPageBlocks(argv)) continue;
                std.debug.print("{s} {s}: fsck.erofs crashed on the image\n", .{ argv[1], argv[2] });
                return e;
            } orelse return missing("fsck.erofs");
            if (!taken) return error.ToolFailed;
        }
        images += 1;
        const bytes = try tmp.dir.readFileAlloc(io, "z.img", gpa, .unlimited);
        const img = try Image.fromBytes(bytes);
        defer img.deinit();
        _ = img.open() catch |e| {
            std.debug.print("{s} {s}: not opened: {s}\n", .{ argv[1], argv[2], @errorName(e) });
            return e;
        };
        const fragments = for (argv) |a| {
            if (std.mem.indexOf(u8, a, "fragments") != null) break true;
        } else false;
        var compressed: usize = 0;
        for (tree) |n| {
            var p: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&p, "/{s}", .{n.name});
            const ino = try img.inode(path);
            if (ino.layout == .compressed_full or ino.layout == .compressed_compact) compressed += 1;
            const got = img.contents(path, 4096) catch |e| {
                // Fragments are refused, and only they.
                if (e == error.Unsupported and fragments) continue;
                {
                    const hd_at = std.mem.alignForward(u64, ino.data_at, 8);
                    std.debug.print("{s} {s}: {s}: {s} (layout {s}, size {d}, nid {d}, extended {}, data at {d}, map header {x})\nfrom 64 before data_at: {x}\nsuperblock: {x}\n", .{ argv[1], argv[2], path, @errorName(e), @tagName(ino.layout), ino.size, ino.nid, ino.extended, ino.data_at, img.bytes[@intCast(hd_at)..][0..8], img.bytes[@intCast(ino.data_at - 64)..][0..192], img.bytes[1024..][0..128] });
                }
                return e;
            };
            defer gpa.free(got);
            expectEqualSlices(u8, sourceOf(path), got) catch |e| {
                std.debug.print("{s} {s}: {s} reads other bytes\n", .{ argv[1], argv[2], path });
                return e;
            };
        }
        try expect(compressed >= 3);
        try expect(!img.outside);
    }
    try expect(images >= 2);
}

test "Linux's fsck.erofs accepts what mkerofs compresses and extracts it as it was" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const options = [_]mkerofs.Options{
        .{ .compress = .compact },
        .{ .compress = .full },
        .{ .compress = .compact, .pcluster_blocks = 4 },
        .{ .compress = .full, .pcluster_blocks = 4 },
        .{ .compress = .compact, .ztailpacking = true },
        .{ .compress = .full, .ztailpacking = true, .pcluster_blocks = 2 },
        .{ .compress = .compact, .block_size = 512 },
    };
    for (options) |o| {
        const bytes = try mkerofs.make(gpa, &tree, o);
        defer gpa.free(bytes);
        try tmp.dir.writeFile(io, .{ .sub_path = "mkerofs.img", .data = bytes });
        _ = tmp.dir.deleteTree(io, "out") catch {};
        const ok = (ran(tmp.dir, &.{ "fsck.erofs", "--extract=out", "mkerofs.img" }, true) catch |e| {
            // erofs-utils 1.7.1's fsck.erofs ends with SIGSEGV on blocks
            // smaller than a page; 1.9.4 takes the same images.
            if (e == error.ToolCrashed and o.block_size != 4096) continue;
            return e;
        }) orelse return missing("fsck.erofs");
        if (!ok) {
            std.debug.print("options: {any}\n", .{o});
            return error.ToolFailed;
        }
        for (tree) |n| {
            var p: [64]u8 = undefined;
            const got = try tmp.dir.readFileAlloc(io, try std.fmt.bufPrint(&p, "out/{s}", .{n.name}), gpa, .unlimited);
            defer gpa.free(got);
            try expectEqualSlices(u8, n.data, got);
        }
    }
}
