//! Host tests for the EROFS reader (`src/kernel/fs/erofs.zig`) and the
//! tool that makes EROFS images (`tools/mkerofs`): trees made in memory
//! read back at every block size; every layout (flat-plain, flat-inline,
//! chunk-based with a block map and with indexes, holes); inline tails at
//! the sizes where they move; compact and extended inodes, extended
//! attributes before the tail; directories of one entry and of thousands
//! over many blocks, names at their limits and not ASCII, lookups of
//! missing names everywhere; symbolic links short and long; devices,
//! FIFOs, sockets, hard links; the superblock damaged field by field,
//! inodes and directory blocks damaged, device errors; random damage with
//! a fixed seed that never crashes, hangs or reads off the device; and,
//! where the host has them, images that Linux's `mkfs.erofs` and
//! composefs's `mkcomposefs` make, and `fsck.erofs` on what `mkerofs`
//! makes.

const std = @import("std");
const block = @import("block");
const erofs = @import("erofs");
const mkerofs = @import("mkerofs");
const Node = mkerofs.Node;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

/// The reader's view of a block device in memory: a request the block
/// layer refuses is recorded, since the reader must never make one; a
/// block can be made to fail, as a bad sector does.
const Probe = struct {
    dev: block.Device,
    outside: bool = false,
    fail: ?u64 = null,

    fn disk(p: *Probe) erofs.Disk {
        return .{ .ctx = p, .block_size = p.dev.block_size, .blocks = p.dev.blocks, .read = readFn };
    }

    fn readFn(ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void {
        const p: *Probe = @ptrCast(@alignCast(@constCast(ctx)));
        if (p.fail) |f| if (f >= lba and f - lba < count) return error.Io;
        p.dev.read(lba, count, buf) catch |e| {
            if (e == error.OutOfRange or e == error.BadBuffer) p.outside = true;
            return error.Io;
        };
    }
};

/// An image made by `tools/mkerofs`, on a device in memory, and the
/// reader on it.
const Image = struct {
    bytes: []u8,
    mem: block.memory.Memory,
    probe: Probe,
    vol: *erofs.Volume,
    block_size: u32,

    fn make(tree: []const Node, o: mkerofs.Options) !*Image {
        const bytes = try mkerofs.make(gpa, tree, o);
        errdefer gpa.free(bytes);
        return fromBytes(bytes, o.block_size, 512);
    }

    /// Take `bytes` (allocated with `gpa`) as the device, of blocks of
    /// `device_block` bytes.
    fn fromBytes(bytes: []u8, block_size: u32, device_block: u32) !*Image {
        const img = try gpa.create(Image);
        errdefer gpa.destroy(img);
        img.vol = try gpa.create(erofs.Volume);
        img.bytes = bytes;
        img.block_size = block_size;
        img.mem = .{ .bytes = bytes, .block_size = device_block };
        img.probe = .{ .dev = img.mem.device("erofs") };
        return img;
    }

    fn deinit(img: *Image) void {
        gpa.destroy(img.vol);
        gpa.free(img.bytes);
        gpa.destroy(img);
    }

    /// Open the volume (again: with an empty buffer, after a change).
    fn open(img: *Image) erofs.OpenError!*erofs.Volume {
        img.probe = .{ .dev = img.mem.device("erofs"), .fail = img.probe.fail };
        try img.vol.open(img.probe.disk());
        return img.vol;
    }

    fn inode(img: *Image, path: []const u8) !erofs.Inode {
        var ino: erofs.Inode = undefined;
        try img.vol.lookupInto(path, &ino);
        return ino;
    }

    /// Where the inode of `path` is in the image.
    fn inodeOffset(img: *Image, path: []const u8) !usize {
        const ino = try img.inode(path);
        return @intCast(img.vol.meta_blkaddr * img.block_size + ino.nid * erofs.SLOT);
    }

    /// The whole of the file at `path`, read in pieces of `piece` bytes.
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
        try expectEqual(@as(usize, 0), try img.vol.read(&ino, at, out[0..0]));
        return out;
    }

    /// Put the superblock's checksum right after a change to it.
    fn resum(img: *Image) void {
        mkerofs.setChecksum(img.bytes, img.block_size);
    }

    fn putInt(img: *Image, comptime T: type, at: usize, v: T) void {
        std.mem.writeInt(T, img.bytes[at..][0..@sizeOf(T)], v, .little);
    }

    fn getInt(img: *Image, comptime T: type, at: usize) T {
        return std.mem.readInt(T, img.bytes[at..][0..@sizeOf(T)], .little);
    }
};

/// A directory's listing: names joined with '|', each with its type
/// after a ':' (f, d, l, c, b, p, s).
fn listing(v: *erofs.Volume, path: []const u8, out: []u8) ![]const u8 {
    var dir: erofs.Inode = undefined;
    try v.lookupInto(path, &dir);
    var cookie: u64 = 0;
    var name: [erofs.NAME_MAX]u8 = undefined;
    var e: erofs.DirEntry = undefined;
    var len: usize = 0;
    while (try v.nextEntry(&dir, &cookie, &name, &e)) {
        if (len != 0) {
            out[len] = '|';
            len += 1;
        }
        @memcpy(out[len..][0..e.name.len], e.name);
        len += e.name.len;
        out[len] = ':';
        out[len + 1] = "?fdcbpsl"[e.file_type];
        len += 2;
    }
    return out[0..len];
}

const MIB = 1024 * 1024;

const big = blk: {
    @setEvalBranchQuota(100_000);
    var b: [20000]u8 = undefined;
    for (&b, 0..) |*x, i| x.* = mkerofs.patternByte(i);
    break :blk b;
};

const long_target = rep("t", 4095);

/// A tree with something of every kind.
const sample = [_]Node{
    .{ .name = "README", .data = "Hello from an EROFS image.\n" },
    .{ .name = "empty", .data = "" },
    .{ .name = "bin", .kind = .directory, .children = &.{
        .{ .name = "tool", .data = "#!/bin/sh\necho tool\n", .mode = 0o4755, .uid = 0, .gid = 50 },
        .{ .name = "sh", .kind = .symlink, .data = "tool" },
    } },
    .{ .name = "data", .kind = .directory, .children = &.{
        .{ .name = "big.bin", .data = &big },
        .{ .name = "deep", .kind = .directory, .children = &.{
            .{ .name = "nested.txt", .data = "three levels down\n", .uid = 1000, .gid = 1000, .mode = 0o600 },
        } },
    } },
    .{ .name = "dev", .kind = .directory, .children = &.{
        .{ .name = "null", .kind = .char_device, .major = 1, .minor = 3, .mode = 0o666 },
        .{ .name = "sda", .kind = .block_device, .major = 8, .minor = 0x12345, .mode = 0o660 },
        .{ .name = "fifo", .kind = .fifo },
        .{ .name = "sock", .kind = .socket },
    } },
    .{ .name = "Ünïcödé ñame.txt", .data = "non-ASCII names work\n" },
    .{ .name = "hard", .kind = .hardlink, .data = "README" },
    .{ .name = "long-link", .kind = .symlink, .data = long_target },
    .{ .name = "abs-link", .kind = .symlink, .data = "/etc/motd" },
    .{ .name = "attrs", .data = "after the attributes", .xattrs = &.{
        .{ .index = 1, .name = "mime_type", .value = "text/plain" },
        .{ .index = 6, .name = "selinux", .value = "system_u:object_r:etc_t:s0" },
    } },
    .{ .name = "late", .data = "an extended inode", .mtime = mkerofs.DEFAULT_TIME + 5, .mtime_nsec = 123_456_789, .uid = 70000 },
    .{ .name = "early", .data = "before the epoch", .mtime = 1_000_000_000 },
};

test "a tree of every kind of thing reads back, at every block size" {
    for ([_]u32{ 512, 1024, 2048, 4096 }) |bs| {
        for ([_]bool{ false, true }) |extended| {
            const img = try Image.make(&sample, .{ .block_size = bs, .label = "MYOS TEST", .extended = extended });
            defer img.deinit();
            const v = try img.open();
            try expect(v.checksummed);
            try expectEqualStrings("MYOS TEST", v.label());
            try expectEqual(bs, v.block_size);

            var names: [4096]u8 = undefined;
            try expectEqualStrings("README:f|abs-link:l|attrs:f|bin:d|data:d|dev:d|early:f|empty:f|hard:f|late:f|long-link:l|Ünïcödé ñame.txt:f", try listing(v, "/", &names));
            try expectEqualStrings("big.bin:f|deep:d", try listing(v, "/data", &names));
            try expectEqualStrings("fifo:p|null:c|sda:b|sock:s", try listing(v, "/dev", &names));

            const files = [_]struct { []const u8, []const u8 }{
                .{ "/README", "Hello from an EROFS image.\n" },
                .{ "/empty", "" },
                .{ "/bin/tool", "#!/bin/sh\necho tool\n" },
                .{ "/data/big.bin", &big },
                .{ "/data/deep/nested.txt", "three levels down\n" },
                .{ "/data/deep/../deep/./nested.txt", "three levels down\n" },
                .{ "/Ünïcödé ñame.txt", "non-ASCII names work\n" },
                .{ "/hard", "Hello from an EROFS image.\n" },
                .{ "/attrs", "after the attributes" },
            };
            for (files) |f| {
                for ([_]usize{ 1, 7, 256, 4096, 100_000 }) |piece| {
                    const got = try img.contents(f[0], piece);
                    defer gpa.free(got);
                    try expectEqualSlices(u8, f[1], got);
                }
            }
            // Reads at offsets, across blocks, and past the end.
            const b = try img.inode("/data/big.bin");
            var piece: [5000]u8 = undefined;
            for ([_]u64{ 0, 1, bs - 1, bs, bs + 1, 3 * bs - 7, 15000, 19999 }) |off| {
                const n = try v.read(&b, off, &piece);
                try expectEqual(@min(piece.len, big.len - off), n);
                try expectEqualSlices(u8, big[off..][0..n], piece[0..n]);
            }
            try expectEqual(@as(usize, 0), try v.read(&b, big.len, &piece));
            try expectEqual(@as(usize, 0), try v.read(&b, 1 << 40, &piece));

            // Metadata.
            const tool = try img.inode("/bin/tool");
            try expectEqual(erofs.S.IFREG | 0o4755, tool.mode);
            try expectEqual(@as(u16, 0o4755), tool.permissions());
            try expectEqual(@as(u32, 50), tool.gid);
            try expectEqual(@as(i64, mkerofs.DEFAULT_TIME * std.time.ns_per_s), tool.mtime);
            try expectEqual(extended, tool.extended);
            const nested = try img.inode("/data/deep/nested.txt");
            try expect(nested.uid == 1000 and nested.gid == 1000 and nested.mode == erofs.S.IFREG | 0o600);
            const late = try img.inode("/late");
            try expect(late.extended and late.uid == 70000);
            try expectEqual(@as(i64, (mkerofs.DEFAULT_TIME + 5) * std.time.ns_per_s + 123_456_789), late.mtime);
            const early = try img.inode("/early");
            try expect(early.extended and early.mtime == 1_000_000_000 * std.time.ns_per_s);
            const readme = try img.inode("/README");
            const hard = try img.inode("/hard");
            try expect(readme.nid == hard.nid and readme.nlink == 2);
            const rootdir = try img.inode("/");
            try expect(rootdir.kind == .directory and rootdir.nlink == 5 and rootdir.mode == erofs.S.IFDIR | 0o755);
            try expectEqual(@as(u32, 3), (try img.inode("/data")).nlink);
            const null_dev = try img.inode("/dev/null");
            try expect(null_dev.kind == .char_device and null_dev.major() == 1 and null_dev.minor() == 3 and null_dev.size == 0);
            const sda = try img.inode("/dev/sda");
            try expect(sda.kind == .block_device and sda.major() == 8 and sda.minor() == 0x12345);
            try expect((try img.inode("/dev/fifo")).kind == .fifo and (try img.inode("/dev/sock")).kind == .socket);
            // The parent of a directory, through its "..".
            try expectEqual(rootdir.nid, (try img.inode("/data/..")).nid);

            // Symbolic links, short and long.
            var target: [4096]u8 = undefined;
            const sh = try img.inode("/bin/sh");
            try expect(sh.kind == .symlink and sh.mode == erofs.S.IFLNK | 0o777);
            try expectEqual(@as(usize, 4), try v.readLink(&sh, &target));
            try expectEqualStrings("tool", target[0..4]);
            const long = try img.inode("/long-link");
            try expectEqual(@as(usize, 4095), try v.readLink(&long, &target));
            try expectEqualStrings(long_target, target[0..4095]);
            try expectEqual(@as(usize, 4095), try v.readLink(&long, target[0..10])); // as far as it fits
            try expectEqualStrings("/etc/motd", target[0..try v.readLink(&(try img.inode("/abs-link")), &target)]);
            // A link in the middle of a path is not followed.
            try expectError(error.NotDirectory, img.inode("/bin/sh/x"));

            // Not there, and not directories.
            try expectError(error.NotFound, img.inode("/missing"));
            try expectError(error.NotFound, img.inode("/data/deep/missing"));
            try expectError(error.NotDirectory, img.inode("/README/x"));
            try expectError(error.NameTooLong, img.inode("/" ++ rep("n", 256)));
            try expect(!img.probe.outside);
        }
    }
}

test "every layout of a file's data, holes and devices of larger blocks" {
    var holes: [40000]u8 = @splat(0);
    @memcpy(holes[9000..9010], "not a hole");
    @memcpy(holes[39990..], "at the end");
    const tree = [_]Node{
        .{ .name = "big.bin", .data = &big },
        .{ .name = "holes", .data = &holes },
        .{ .name = "zeros", .data = &(@as([10000]u8, @splat(0))) },
        .{ .name = "small", .data = "small" },
        .{ .name = "dir", .kind = .directory, .children = &.{.{ .name = "x", .data = "x" }} },
    };
    const cases = [_]struct { mkerofs.Layout, u5, erofs.Layout }{
        .{ .inline_tail, 0, .flat_inline },
        .{ .plain, 0, .flat_plain },
        .{ .chunk_map, 0, .chunk_based },
        .{ .chunk_map, 2, .chunk_based },
        .{ .chunk_indexes, 0, .chunk_based },
        .{ .chunk_indexes, 3, .chunk_based },
    };
    for ([_]u32{ 512, 4096 }) |bs| {
        for (cases) |c| {
            for ([_]u32{ 512, bs }) |device_block| {
                const bytes = try mkerofs.make(gpa, &tree, .{ .block_size = bs, .layout = c[0], .chunk_bits = c[1] });
                const img = try Image.fromBytes(bytes, bs, device_block);
                defer img.deinit();
                const v = try img.open();
                try expectEqual(c[2], (try img.inode("/big.bin")).layout);
                if (c[2] == .chunk_based) try expect(v.feature_incompat & erofs.incompat.CHUNKED_FILE != 0);
                // Directories are always flat-inline.
                try expectEqual(erofs.Layout.flat_inline, (try img.inode("/dir")).layout);
                for ([_]struct { []const u8, []const u8 }{ .{ "/big.bin", &big }, .{ "/holes", &holes }, .{ "/zeros", &(@as([10000]u8, @splat(0))) }, .{ "/small", "small" }, .{ "/dir/x", "x" } }) |f| {
                    for ([_]usize{ 3, 512, 4096, 50000 }) |piece| {
                        const got = try img.contents(f[0], piece);
                        defer gpa.free(got);
                        try expectEqualSlices(u8, f[1], got);
                    }
                }
                try expect(!img.probe.outside);
            }
        }
    }
    // Chunks of zeros take no blocks.
    const with_holes = try mkerofs.make(gpa, &.{.{ .name = "zeros", .data = &(@as([100000]u8, @splat(0))) }}, .{ .layout = .chunk_map });
    defer gpa.free(with_holes);
    try expect(with_holes.len <= 2 * 4096);
    // A block size the device's blocks are larger than is not read.
    const bytes = try mkerofs.make(gpa, &tree, .{ .block_size = 512 });
    const img = try Image.fromBytes(bytes, 512, 4096);
    defer img.deinit();
    try expectError(error.Unsupported, img.open());
}

test "inline tails: empty, exactly a block, one over, filling the inode's block, one too many" {
    const bs = 4096;
    // With only one file, the root's inode (32 bytes) and its tail of
    // entries (".", "..", "f": 36 + 4 bytes) come first, then the file's
    // inode at byte 96 of the block: its tail has the 3968 bytes after it.
    const room = bs - 128;
    const cases = [_]struct { usize, erofs.Layout }{
        .{ 0, .flat_inline },
        .{ 1, .flat_inline },
        .{ bs, .flat_plain }, // no tail
        .{ bs + 1, .flat_inline },
        .{ bs + room, .flat_inline }, // fills the rest of the block
        .{ bs + room + 1, .flat_inline }, // moves to the next block
        .{ bs + bs - 32, .flat_inline }, // fills that one
        .{ bs + bs - 31, .flat_plain }, // fits no block with its inode
        .{ 3 * bs - 1, .flat_plain },
    };
    const data = try gpa.alloc(u8, 3 * bs);
    defer gpa.free(data);
    for (data, 0..) |*b, i| b.* = mkerofs.patternByte(i);
    for (cases) |c| {
        const img = try Image.make(&.{.{ .name = "f", .data = data[0..c[0]] }}, .{});
        defer img.deinit();
        const v = try img.open();
        const f = try img.inode("/f");
        try expectEqual(c[1], f.layout);
        try expectEqual(@as(u64, c[0]), f.size);
        if (c[0] == bs + room) try expectEqual(@as(u64, bs), (f.data_at % bs) + (f.size - bs));
        if (c[0] == bs + room + 1) try expectEqual(@as(u64, bs + 32), f.data_at - v.meta_blkaddr * bs);
        for ([_]usize{ 1, 100, bs, 3 * bs }) |piece| {
            const got = try img.contents("/f", piece);
            defer gpa.free(got);
            try expectEqualSlices(u8, data[0..c[0]], got);
        }
    }
}

test "directories: one entry, thousands over many blocks, names at the limit, lookups between" {
    const n = 3000;
    const name_bufs = try gpa.alloc([16]u8, n);
    defer gpa.free(name_bufs);
    const many = try gpa.alloc(Node, n);
    defer gpa.free(many);
    for (many, name_bufs, 0..) |*node, *nb, i| node.* = .{ .name = std.fmt.bufPrint(nb, "e{d:0>5}", .{i * 2}) catch unreachable, .data = nb[0..6] };
    const long_a = rep("a", 255);
    const long_z = rep("z", 255);
    const tree = [_]Node{
        .{ .name = "one", .kind = .directory, .children = &.{.{ .name = "only", .data = "only" }} },
        .{ .name = "none", .kind = .directory },
        .{ .name = "many", .kind = .directory, .children = many },
        .{
            .name = "long",
            .kind = .directory,
            .children = &.{
                .{ .name = long_a, .data = "a" },
                .{ .name = rep("ö", 127), .data = "o" }, // 254 bytes of UTF-8
                .{ .name = long_z, .data = "z" },
                .{ .name = "-", .data = "below the dot" },
            },
        },
    };
    for ([_]u32{ 512, 4096 }) |bs| {
        const img = try Image.make(&tree, .{ .block_size = bs });
        defer img.deinit();
        const v = try img.open();
        var names: [64 * 1024]u8 = undefined;
        try expectEqualStrings("only:f", try listing(v, "/one", &names));
        try expectEqualStrings("", try listing(v, "/none", &names));
        try expectEqualStrings("-:f|" ++ long_a ++ ":f|" ++ long_z ++ ":f|" ++ rep("ö", 127) ++ ":f", try listing(v, "/long", &names));
        const dir = try img.inode("/many");
        try expect(dir.size > 10 * bs);
        // The listing has them all, in order.
        var cookie: u64 = 0;
        var nb: [255]u8 = undefined;
        var e: erofs.DirEntry = undefined;
        var count: usize = 0;
        while (try v.nextEntry(&dir, &cookie, &nb, &e)) : (count += 1) {
            var want: [16]u8 = undefined;
            try expectEqualStrings(std.fmt.bufPrint(&want, "e{d:0>5}", .{count * 2}) catch unreachable, e.name);
            try expect(cookie < dir.size or count == n - 1);
        }
        try expectEqual(@as(usize, n), count);
        try expect(!try v.nextEntry(&dir, &cookie, &nb, &e)); // and stays at the end
        // Every name is found, and none of those between them, before the
        // first or after the last.
        for (0..n) |i| {
            var buf: [16]u8 = undefined;
            const name = std.fmt.bufPrint(&buf, "/many/e{d:0>5}", .{i * 2}) catch unreachable;
            const got = try img.contents(name, 64);
            defer gpa.free(got);
            try expectEqualStrings(name[6..12], got);
            const between = std.fmt.bufPrint(&buf, "/many/e{d:0>5}", .{i * 2 + 1}) catch unreachable;
            try expectError(error.NotFound, img.inode(between));
        }
        for ([_][]const u8{ "/many/a", "/many/e", "/many/e0", "/many/e05999x", "/many/f", "/many/zzz", "/many/" ++ rep("e", 255) }) |missing| try expectError(error.NotFound, img.inode(missing));
        for ([_][]const u8{ long_a, long_z, rep("ö", 127), "-" }) |name| {
            var buf: [300]u8 = undefined;
            _ = try img.inode(std.fmt.bufPrint(&buf, "/long/{s}", .{name}) catch unreachable);
        }
        try expectError(error.NotFound, img.inode("/one/a"));
        try expectError(error.NotFound, img.inode("/one/z"));
        try expectError(error.NotFound, img.inode("/none/x"));
        // A name that does not fit the caller's buffer.
        cookie = 0;
        const long_dir = try img.inode("/long");
        try expect(try v.nextEntry(&long_dir, &cookie, nb[0..10], &e)); // "-"
        try expectError(error.NameTooLong, v.nextEntry(&long_dir, &cookie, nb[0..10], &e));
        try expect(!img.probe.outside);
    }
}

test "the superblock damaged field by field" {
    const img = try Image.make(&sample, .{});
    defer img.deinit();
    const original = try gpa.dupe(u8, img.bytes[0..4096]);
    defer gpa.free(original);
    const sbo = erofs.SUPER_OFFSET;
    const Case = struct { at: usize, size: u8, value: u64, want: anyerror };
    const cases = [_]Case{
        .{ .at = erofs.sb.magic, .size = 4, .value = 0xE0F5_E1E3, .want = error.NotErofs },
        .{ .at = erofs.sb.blkszbits, .size = 1, .value = 8, .want = error.Unsupported },
        .{ .at = erofs.sb.blkszbits, .size = 1, .value = 13, .want = error.Unsupported },
        .{ .at = erofs.sb.blkszbits, .size = 1, .value = 11, .want = error.BadSuperblock }, // the inodes are elsewhere then
        .{ .at = erofs.sb.dirblkbits, .size = 1, .value = 1, .want = error.Unsupported },
        .{ .at = erofs.sb.feature_incompat, .size = 4, .value = 0x200, .want = error.UnknownFeature },
        .{ .at = erofs.sb.feature_incompat, .size = 4, .value = 0x8000_0000, .want = error.UnknownFeature },
        .{ .at = erofs.sb.feature_incompat, .size = 4, .value = erofs.incompat.BIT48, .want = error.Unsupported },
        .{ .at = erofs.sb.feature_incompat, .size = 4, .value = erofs.incompat.METABOX, .want = error.Unsupported },
        .{ .at = erofs.sb.extslots, .size = 1, .value = 255, .want = error.BadSuperblock },
        .{ .at = erofs.sb.extra_devices, .size = 2, .value = 1, .want = error.Unsupported },
        .{ .at = erofs.sb.blocks, .size = 4, .value = 0, .want = error.BadSuperblock },
        .{ .at = erofs.sb.blocks, .size = 4, .value = 1000, .want = error.DeviceTooSmall },
        .{ .at = erofs.sb.blocks, .size = 4, .value = 0xFFFF_FFFF, .want = error.DeviceTooSmall },
        .{ .at = erofs.sb.meta_blkaddr, .size = 4, .value = 1000, .want = error.BadSuperblock },
        .{ .at = erofs.sb.meta_blkaddr, .size = 4, .value = 0xFFFF_FFFF, .want = error.BadSuperblock },
        .{ .at = erofs.sb.fixed_nsec, .size = 4, .value = 1_000_000_000, .want = error.BadSuperblock },
        .{ .at = erofs.sb.root_nid, .size = 2, .value = 0xFFFF, .want = error.BadSuperblock }, // off the volume
        .{ .at = erofs.sb.root_nid, .size = 2, .value = 1, .want = error.BadSuperblock }, // not an inode's slot
        .{ .at = erofs.sb.epoch, .size = 8, .value = 0x7FFF_FFFF_FFFF_FFFF, .want = error.BadSuperblock }, // no time
    };
    for (cases) |c| {
        @memcpy(img.bytes[0..4096], original);
        const at = sbo + c.at;
        switch (c.size) {
            1 => img.bytes[at] = @intCast(c.value),
            2 => img.putInt(u16, at, @intCast(c.value)),
            4 => img.putInt(u32, at, @intCast(c.value)),
            8 => img.putInt(u64, at, c.value),
            else => unreachable,
        }
        mkerofs.setChecksum(img.bytes, if (c.at == erofs.sb.blkszbits and c.value >= 9 and c.value <= 12) @as(u32, 1) << @intCast(c.value) else img.block_size);
        if (img.open()) |_| {
            std.debug.print("superblock field at {d} set to {x}: opened\n", .{ c.at, c.value });
            return error.TestUnexpectedResult;
        } else |e| {
            if (e != c.want) std.debug.print("superblock field at {d} set to {x}: {s}, not {s}\n", .{ c.at, c.value, @errorName(e), @errorName(c.want) });
            try expectEqual(c.want, e);
        }
        try expect(!img.probe.outside);
    }
    // The root nid pointing at a file.
    @memcpy(img.bytes[0..4096], original);
    _ = try img.open();
    const readme = try img.inode("/README");
    img.putInt(u16, sbo + erofs.sb.root_nid, @intCast(readme.nid));
    img.resum();
    try expectError(error.BadSuperblock, img.open());

    // The checksum: any byte it covers changed, or the sum itself; not one
    // before the superblock, nor with the feature off.
    for ([_]usize{ sbo + 4, sbo + 8 + 3, sbo + 100, sbo + 128, 4095 }) |at| {
        @memcpy(img.bytes[0..4096], original);
        img.bytes[at] ^= 0x10;
        try expectError(error.BadChecksum, img.open());
    }
    @memcpy(img.bytes[0..4096], original);
    img.bytes[1000] ^= 0xFF;
    _ = try img.open();
    img.bytes[sbo + 200] ^= 0xFF;
    img.putInt(u32, sbo + erofs.sb.feature_compat, erofs.compat.MTIME);
    const v = try img.open();
    try expect(!v.checksummed);
    // Compatible features it does not know are no reason to refuse.
    img.putInt(u32, sbo + erofs.sb.feature_compat, 0xFFFF_FFFC);
    _ = try img.open();

    // Too small for a superblock, or a device of blocks it cannot read.
    var tiny: block.memory.Memory = .{ .bytes = img.bytes[0..1024], .block_size = 512 };
    var probe: Probe = .{ .dev = tiny.device("tiny") };
    try expectError(error.NotErofs, img.vol.open(probe.disk()));
    var zeros: [8192]u8 = @splat(0);
    var blank: block.memory.Memory = .{ .bytes = &zeros, .block_size = 512 };
    probe = .{ .dev = blank.device("blank") };
    try expectError(error.NotErofs, img.vol.open(probe.disk()));
    // A failed read.
    @memcpy(img.bytes[0..4096], original);
    img.probe.fail = 2;
    try expectError(error.Io, img.open());
    img.probe.fail = null;
    _ = try img.open();
}

test "the checksum's seed is CRC-32C of the magic and a zero checksum" {
    try expectEqual(erofs.CHECKSUM_SEED, erofs.crc32c(0xFFFF_FFFF, &.{ 0xE2, 0xE1, 0xF5, 0xE0, 0, 0, 0, 0 }));
    // CRC-32C's check value ("123456789"), with its usual inversions.
    try expectEqual(@as(u32, 0xE306_9283), ~erofs.crc32c(0xFFFF_FFFF, "123456789"));
}

test "damaged inodes" {
    const img = try Image.make(&sample, .{});
    defer img.deinit();
    const original = try gpa.dupe(u8, img.bytes);
    defer gpa.free(original);
    _ = try img.open();
    const readme = try img.inodeOffset("/README");
    const big_at = try img.inodeOffset("/data/big.bin");
    const sh = try img.inodeOffset("/bin/sh");
    const data_dir = try img.inodeOffset("/data");
    const blocks = img.vol.blocks;
    const Case = struct { at: usize, size: u8, value: u64, path: []const u8, want: anyerror };
    const cases = [_]Case{
        .{ .at = readme, .size = 2, .value = 0x20, .path = "/README", .want = error.Unsupported }, // an i_format bit nobody has
        // A directory compressed: never read here.
        .{ .at = data_dir, .size = 2, .value = 3 << 1, .path = "/data", .want = error.Unsupported },
        .{ .at = readme, .size = 2, .value = 5 << 1, .path = "/README", .want = error.Unsupported },
        .{ .at = readme + 4, .size = 2, .value = 0o170644, .path = "/README", .want = error.Damaged }, // no such type
        .{ .at = readme + 4, .size = 2, .value = 0o000644, .path = "/README", .want = error.Damaged },
        // A size whose tail would cross the inode's block, or whose
        // blocks are off the volume.
        .{ .at = readme + 8, .size = 4, .value = 4000, .path = "/README", .want = error.Damaged },
        .{ .at = big_at + 8, .size = 4, .value = 0xFFFF_FFFF, .path = "/data/big.bin", .want = error.Damaged },
        .{ .at = big_at + 16, .size = 4, .value = blocks - 1, .path = "/data/big.bin", .want = error.Damaged },
        .{ .at = big_at + 16, .size = 4, .value = 0xFFFF_FFFE, .path = "/data/big.bin", .want = error.Damaged },
        // An inline tail moved past the end of its block by attributes.
        .{ .at = readme + 2, .size = 2, .value = 1000, .path = "/README", .want = error.Damaged },
        // Links: empty, longer than a path.
        .{ .at = sh + 8, .size = 4, .value = 0, .path = "/bin/sh", .want = error.Damaged },
        .{ .at = sh + 8, .size = 4, .value = 5000, .path = "/bin/sh", .want = error.Damaged },
    };
    for (cases) |c| {
        @memcpy(img.bytes, original);
        switch (c.size) {
            2 => img.putInt(u16, c.at, @intCast(c.value)),
            4 => img.putInt(u32, c.at, @intCast(c.value)),
            else => unreachable,
        }
        _ = try img.open();
        if (img.inode(c.path)) |_| {
            std.debug.print("inode of {s}, byte {d} set to {x}: read\n", .{ c.path, c.at, c.value });
            return error.TestUnexpectedResult;
        } else |e| try expectEqual(c.want, e);
        try expect(!img.probe.outside);
    }
    // A file marked compressed whose inline tail is no map header: the
    // inode is there, its data is an error (its "header" asks for
    // lclusters of more than a block: "Hello fr", 'r' = 0x72).
    for ([_]u16{ 1 << 1, 3 << 1 }) |fmt| {
        @memcpy(img.bytes, original);
        img.putInt(u16, readme, fmt);
        _ = try img.open();
        const ino = try img.inode("/README");
        var b: [64]u8 = undefined;
        try expectError(error.Unsupported, img.vol.read(&ino, 0, &b));
        try expect(!img.probe.outside);
    }
    // A file of more than the device has, through its extended size.
    @memcpy(img.bytes, original);
    const ext_img = try Image.make(&sample, .{ .extended = true });
    defer ext_img.deinit();
    _ = try ext_img.open();
    const ext_big = try ext_img.inodeOffset("/data/big.bin");
    ext_img.putInt(u64, ext_big + 8, 1 << 50);
    _ = try ext_img.open();
    try expectError(error.Damaged, ext_img.inode("/data/big.bin"));
    // A symbolic link with a zero byte in it.
    _ = try img.open();
    const link = try img.inode("/abs-link");
    img.bytes[@intCast(link.data_at + 3)] = 0;
    _ = try img.open();
    var t: [64]u8 = undefined;
    try expectError(error.Damaged, img.vol.readLink(&(try img.inode("/abs-link")), &t));
    try expect(!img.probe.outside);
}

test "damaged directory blocks and entries" {
    const img = try Image.make(&sample, .{});
    defer img.deinit();
    const original = try gpa.dupe(u8, img.bytes);
    defer gpa.free(original);
    _ = try img.open();
    const root = try img.inode("/");
    const dir: usize = @intCast(root.data_at); // its one block, inline
    const count = img.getInt(u16, dir + 8) / erofs.DIRENT_SIZE;
    try expect(count == 14);
    var names: [8192]u8 = undefined;
    const Case = struct { at: usize, size: u8, value: u64 };
    const cases = [_]Case{
        .{ .at = dir + 8, .size = 2, .value = 0 }, // no entries
        .{ .at = dir + 8, .size = 2, .value = 13 }, // not a whole number of them
        .{ .at = dir + 8, .size = 2, .value = 4092 }, // past the block
        .{ .at = dir + 8, .size = 2, .value = 12 * 200 }, // past the directory's size
        .{ .at = dir + 12 + 8, .size = 2, .value = 0 }, // a name inside the entries
        .{ .at = dir + 12 + 8, .size = 2, .value = 4000 }, // past the block
        .{ .at = dir + 3 * 12 + 8, .size = 2, .value = 0 }, // out of order
        .{ .at = dir + 4 * 12 + 8, .size = 2, .value = 0xFFFF },
        .{ .at = dir + 5 * 12 + 10, .size = 1, .value = 9 }, // a file type nobody has
        .{ .at = dir + 2 * 12, .size = 8, .value = 1 << 63 }, // an inode in the metabox
        .{ .at = dir + 2 * 12, .size = 8, .value = 1 << 40 }, // off the volume
        .{ .at = dir + 2 * 12, .size = 8, .value = 0xFFFF_FFFF_FFFF_FFFF },
    };
    for (cases) |c| {
        @memcpy(img.bytes, original);
        switch (c.size) {
            1 => img.bytes[c.at] = @intCast(c.value),
            2 => img.putInt(u16, c.at, @intCast(c.value)),
            8 => img.putInt(u64, c.at, c.value),
            else => unreachable,
        }
        _ = try img.open();
        // A listing that goes through the damage fails.
        if (listing(img.vol, "/", &names)) |l| {
            // An entry's inode number is only followed by a lookup.
            if (c.value != 1 << 40) {
                std.debug.print("directory damaged at {d} ({x}) listed as {s}\n", .{ c.at - dir, c.value, l });
                return error.TestUnexpectedResult;
            }
            try expectError(error.Damaged, img.inode("/README"));
        } else |e| try expectEqual(error.Damaged, e);
        try expect(!img.probe.outside);
    }
    // Names out of order: "abs-link" made "zbs-link", before "attrs".
    @memcpy(img.bytes, original);
    const name3 = dir + img.getInt(u16, dir + 3 * 12 + 8);
    try expectEqualStrings("abs-link", img.bytes[name3..][0..8]);
    img.bytes[name3] = 'z';
    _ = try img.open();
    try expectError(error.Damaged, listing(img.vol, "/", &names));
    // A slash or a zero byte in a name.
    for ([_]u8{ '/', 0 }) |bad| {
        @memcpy(img.bytes, original);
        img.bytes[name3 + 1] = bad;
        _ = try img.open();
        try expectError(error.Damaged, listing(img.vol, "/", &names));
    }
    // A directory block that is a hole: a directory of several blocks
    // made flat-plain with no first block.
    const names_bufs = try gpa.alloc([8]u8, 100);
    defer gpa.free(names_bufs);
    var nodes: [100]Node = undefined;
    for (&nodes, names_bufs, 0..) |*n, *nb, i| n.* = .{ .name = std.fmt.bufPrint(nb, "f{d:0>3}", .{i}) catch unreachable };
    const many = try Image.make(&.{.{ .name = "d", .kind = .directory, .children = &nodes }}, .{ .block_size = 512 });
    defer many.deinit();
    _ = try many.open();
    const d = try many.inodeOffset("/d");
    try expectEqual(@as(usize, 100), std.mem.count(u8, try listing(many.vol, "/d", &names), ":f"));
    many.putInt(u16, d, 0); // flat-plain, compact
    many.putInt(u32, d + 16, erofs.NULL_ADDR);
    _ = try many.open();
    try expectError(error.Damaged, listing(many.vol, "/d", &names));
    try expectError(error.Damaged, many.inode("/d/f050"));
    try expect(!img.probe.outside and !many.probe.outside);
}

test "device errors come back as errors" {
    const img = try Image.make(&sample, .{});
    defer img.deinit();
    _ = try img.open();
    const b = try img.inode("/data/big.bin");
    const blk = b.start * (img.block_size / 512);
    img.probe.fail = blk + 9; // in its third block
    const v = try img.open();
    var out: [20000]u8 = undefined;
    try expectError(error.Io, v.read(&b, 0, &out));
    try expectError(error.Io, v.read(&b, 4096, out[0..100]));
    try expectEqual(@as(usize, 100), try v.read(&b, 0, out[0..100])); // its first block is fine
    // The metadata block: every lookup fails.
    img.probe.fail = img.vol.meta_blkaddr * (img.block_size / 512);
    try expectError(error.Io, img.open());
}

test "random damage never crashes, hangs or reads off the device" {
    var prng = std.Random.DefaultPrng.init(0x0E50F5);
    const r = prng.random();
    for ([_]u32{ 512, 4096 }) |bs| {
        for ([_]mkerofs.Layout{ .inline_tail, .chunk_indexes }) |layout| {
            const img = try Image.make(&sample, .{ .block_size = bs, .layout = layout });
            defer img.deinit();
            const original = try gpa.dupe(u8, img.bytes);
            defer gpa.free(original);
            _ = try img.open();
            // Where the damage goes: the superblock and the inodes with
            // their tails, which is where everything that is looked at is.
            const meta_end: usize = @intCast(@min(img.bytes.len, (img.vol.meta_blkaddr + 3) * bs));
            var opened: usize = 0;
            for (0..1500) |_| {
                @memcpy(img.bytes, original);
                const changes = 1 + r.uintLessThan(usize, 8);
                for (0..changes) |_| {
                    const at = erofs.SUPER_OFFSET + r.uintLessThan(usize, meta_end - erofs.SUPER_OFFSET);
                    img.bytes[at] = switch (r.uintLessThan(u8, 4)) {
                        0 => r.int(u8),
                        1 => img.bytes[at] ^ (@as(u8, 1) << r.int(u3)),
                        2 => 0xFF,
                        else => 0,
                    };
                }
                if (r.boolean()) img.resum();
                const v = img.open() catch continue;
                opened += 1;
                try walk(v, &.{}, 0);
                try expect(!img.probe.outside);
            }
            try expect(opened > 100);
        }
    }
}

/// Look at everything under the directory at `path` as the kernel would:
/// list it, look each entry up, read files and links. Errors are what
/// damage gives; the walk itself is bounded in depth and width.
fn walk(v: *erofs.Volume, path: []const u8, depth: usize) !void {
    if (depth > 6) return;
    var dir: erofs.Inode = undefined;
    v.lookupInto(if (path.len == 0) "/" else path, &dir) catch return;
    if (dir.kind != .directory) return;
    var cookie: u64 = 0;
    var name: [erofs.NAME_MAX]u8 = undefined;
    var e: erofs.DirEntry = undefined;
    var n: usize = 0;
    while (n < 64) : (n += 1) {
        const more = v.nextEntry(&dir, &cookie, &name, &e) catch return;
        if (!more) return;
        var buf: [1024]u8 = undefined;
        const child = std.fmt.bufPrint(&buf, "{s}/{s}", .{ path, e.name }) catch continue;
        var ino: erofs.Inode = undefined;
        v.lookupInto(child, &ino) catch continue;
        var data: [8192]u8 = undefined;
        switch (ino.kind) {
            .file => {
                var off: u64 = 0;
                while (off < ino.size and off < 1 << 20) {
                    const got = v.read(&ino, off, &data) catch break;
                    if (got == 0) break;
                    off += got;
                }
            },
            .symlink => _ = v.readLink(&ino, &data) catch {},
            // The child's path is in this frame's `buf`; `dir` is this
            // frame's own, so the listing goes on where it was after it.
            .directory => try walk(v, child, depth + 1),
            else => {},
        }
    }
}

test "the same tree makes the same bytes; what mkerofs refuses" {
    const a = try mkerofs.make(gpa, &sample, .{});
    defer gpa.free(a);
    const b = try mkerofs.make(gpa, &sample, .{});
    defer gpa.free(b);
    try expectEqualSlices(u8, a, b);
    try expect(std.mem.allEqual(u8, a[0..erofs.SUPER_OFFSET], 0));
    const c = try mkerofs.make(gpa, &sample, .{ .time = mkerofs.DEFAULT_TIME + 1 });
    defer gpa.free(c);
    try expect(!std.mem.eql(u8, a, c));
    const S = struct { []const Node, anyerror };
    for ([_]S{
        .{ &.{ .{ .name = "x" }, .{ .name = "x" } }, error.Duplicate },
        .{ &.{.{ .name = "" }}, error.BadName },
        .{ &.{.{ .name = "." }}, error.BadName },
        .{ &.{.{ .name = ".." }}, error.BadName },
        .{ &.{.{ .name = "a/b" }}, error.BadName },
        .{ &.{.{ .name = rep("n", 256) }}, error.BadName },
        .{ &.{.{ .name = "l", .kind = .symlink, .data = "" }}, error.BadValue },
        .{ &.{.{ .name = "l", .kind = .symlink, .data = rep("t", 4096) }}, error.BadValue },
        .{ &.{.{ .name = "h", .kind = .hardlink, .data = "nothing" }}, error.BadLink },
        .{ &.{ .{ .name = "d", .kind = .directory }, .{ .name = "h", .kind = .hardlink, .data = "d" } }, error.BadLink },
    }) |s| try expectError(s[1], mkerofs.make(gpa, s[0], .{}));
    try expectError(error.BadBlockSize, mkerofs.make(gpa, &sample, .{ .block_size = 8192 }));
    try expectError(error.BadBlockSize, mkerofs.make(gpa, &sample, .{ .block_size = 1000 }));
    try expectError(error.BadValue, mkerofs.make(gpa, &sample, .{ .label = "a label too long" ++ "!" }));
}

// ------------------------------------------------------------------
// Other tools, where the host has them.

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
        std.debug.print("{s} failed ({any}):\n{s}{s}\n", .{ argv[0], r.term, r.stdout, r.stderr });
        // (A tool that crashed has said nothing about the image.)
        return if (r.term == .signal) error.ToolCrashed else error.ToolFailed;
    }
    return true;
}

/// A directory tree on the host for the tools to make images of.
fn hostTree(tmp: *std.testing.TmpDir) !void {
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "tree/sub dir/deeper");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/hello.txt", .data = "hello from the host\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/sub dir/deeper/A rather long file name.data", .data = "deep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/sub dir/big.bin", .data = &big });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/Ünïcödé.txt", .data = "utf-8\n" });
    try tmp.dir.symLink(io, "hello.txt", "tree/link", .{});
}

/// Read the image at `name` in `dir` with the reader and check the tree
/// `hostTree` made; `data` is whether files have their data in it.
fn checkHostImage(dir: std.Io.Dir, name: []const u8, data: bool) !void {
    const bytes = try dir.readFileAlloc(std.testing.io, name, gpa, .unlimited);
    // A whole number of 512-byte blocks for the device.
    const padded = try gpa.alloc(u8, std.mem.alignForward(usize, bytes.len, 4096));
    @memset(padded, 0);
    @memcpy(padded[0..bytes.len], bytes);
    gpa.free(bytes);
    const img = try Image.fromBytes(padded, 4096, 512);
    defer img.deinit();
    const v = try img.open();
    var names: [8192]u8 = undefined;
    const list = try listing(v, "/", &names);
    for ([_][]const u8{ "hello.txt:f", "link:l", "sub dir:d", "Ünïcödé.txt:f" }) |n| try expect(std.mem.indexOf(u8, list, n) != null);
    var t: [64]u8 = undefined;
    const link = try img.inode("/link");
    try expectEqualStrings("hello.txt", t[0..try v.readLink(&link, &t)]);
    const files = [_]struct { []const u8, []const u8 }{
        .{ "/hello.txt", "hello from the host\n" },
        .{ "/sub dir/deeper/A rather long file name.data", "deep\n" },
        .{ "/sub dir/big.bin", &big },
        .{ "/Ünïcödé.txt", "utf-8\n" },
    };
    for (files) |f| {
        const got = try img.contents(f[0], 1000);
        defer gpa.free(got);
        try expectEqual(f[1].len, got.len);
        if (data) try expectEqualSlices(u8, f[1], got);
    }
    try expect(!img.probe.outside);
}

test "Linux's tools: what mkfs.erofs makes (uncompressed) reads back here" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try hostTree(&tmp);
    for ([_][]const []const u8{
        &.{ "mkfs.erofs", "-T0", "linux.img", "tree" },
        &.{ "mkfs.erofs", "-T0", "-Efragments,ztailpacking", "--chunksize=4096", "linux.img", "tree" },
        &.{ "mkfs.erofs", "-T0", "-b", "512", "linux.img", "tree" },
    }) |argv| {
        if (!try ran(tmp.dir, argv)) return error.SkipZigTest;
        try checkHostImage(tmp.dir, "linux.img", true);
    }
}

test "composefs's mkcomposefs: its EROFS images read back here" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try hostTree(&tmp);
    // Its images keep the files' contents elsewhere (in an object store,
    // named by extended attributes): small ones are inline, the rest are
    // chunk-based holes of the right size.
    if (!try ran(tmp.dir, &.{ "mkcomposefs", "--use-epoch", "tree", "composefs.img" })) return error.SkipZigTest;
    try checkHostImage(tmp.dir, "composefs.img", false);
    // The small files are in it.
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, "composefs.img", gpa, .unlimited);
    const padded = try gpa.alloc(u8, std.mem.alignForward(usize, bytes.len, 4096));
    @memset(padded, 0);
    @memcpy(padded[0..bytes.len], bytes);
    gpa.free(bytes);
    const img = try Image.fromBytes(padded, 4096, 512);
    defer img.deinit();
    _ = try img.open();
    const got = try img.contents("/hello.txt", 7);
    defer gpa.free(got);
    try expectEqualStrings("hello from the host\n", got);
    try expect((try img.inode("/sub dir/big.bin")).layout == .chunk_based);
}

test "Linux's tools: fsck.erofs accepts what mkerofs makes and extracts it as it was" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    for ([_]mkerofs.Options{ .{}, .{ .block_size = 512 }, .{ .layout = .chunk_indexes }, .{ .layout = .chunk_map, .chunk_bits = 2 }, .{ .extended = true } }) |o| {
        const bytes = try mkerofs.make(gpa, &sample, o);
        defer gpa.free(bytes);
        try tmp.dir.writeFile(io, .{ .sub_path = "mkerofs.img", .data = bytes });
        _ = tmp.dir.deleteTree(io, "out") catch {};
        const there = ran(tmp.dir, &.{ "fsck.erofs", "--extract=out", "mkerofs.img" }) catch |e| {
            // erofs-utils 1.7.1's fsck.erofs ends with SIGSEGV on blocks
            // smaller than a page; 1.9.4 takes the same images.
            if (e == error.ToolCrashed and o.block_size != 4096) continue;
            return e;
        };
        if (!there) return error.SkipZigTest;
        const readme = try tmp.dir.readFileAlloc(io, "out/README", gpa, .unlimited);
        defer gpa.free(readme);
        try expectEqualStrings("Hello from an EROFS image.\n", readme);
        const b = try tmp.dir.readFileAlloc(io, "out/data/big.bin", gpa, .unlimited);
        defer gpa.free(b);
        try expectEqualSlices(u8, &big, b);
        if (try run(tmp.dir, &.{ "dump.erofs", "--ls", "--path=/data/deep", "mkerofs.img" })) |l| {
            defer gpa.free(l.stdout);
            defer gpa.free(l.stderr);
            try expect(l.term.success() and std.mem.indexOf(u8, l.stdout, "nested.txt") != null);
        }
    }
}

/// `s` `n` times over.
fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        break :blk &final;
    };
}
