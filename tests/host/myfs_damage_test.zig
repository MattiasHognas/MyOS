//! Host tests for myfs (`src/kernel/fs/myfs/`) on damaged volumes and at
//! its limits, and for `tools/mkfs-myfs`'s pure part:
//!
//! - damage field by field: each field of both superblocks, a tree node's
//!   header and layout, a pointer's checksum, keys out of order and out of
//!   range, a directory entry, an inode, an extent, a data block, the
//!   free-space map; each with its checksums made right again where the
//!   point is that the field's own check finds it. Opening refuses, an
//!   operation gives `Corrupt`, and the check names the damage;
//! - a seeded mutation loop (seed 7, 300 rounds): random bytes of used
//!   blocks changed, the checksums sometimes made right again, then the
//!   volume opened, walked, changed and committed, and checked: nothing
//!   may crash, hang, or ask the device for a block outside it;
//! - limits: a full volume, names of 255 bytes, 3000 entries in one
//!   directory, 300 directories deep, a file of 1000 extents, sparse
//!   files up to the largest size;
//! - devices: block sizes, read-only, failing writes, unknown features;
//! - `mkfs-myfs`: its command line, and the same bytes for the same one.

const std = @import("std");
const block = @import("block");
const myfs = @import("myfs");
const mkfs = @import("mkfs_myfs");
const fsck = @import("fsck_myfs");
const t = @import("myfs_test.zig");
const fmt = myfs.format;
const Volume = myfs.Volume;
const Disk = t.Disk;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;

const gpa = std.testing.allocator;
const ROOT = myfs.ROOT_INO;
const BS = fmt.BLOCK;
const Problem = myfs.check.Problem;

// Looking inside an image

fn blockOf(d: *Disk, b: u64) *[BS]u8 {
    return d.bytes[@intCast(b * BS)..][0..BS];
}

fn newest(d: *Disk) !fmt.Superblock {
    const dev = d.device();
    var buf: [BS]u8 = undefined;
    return Volume.newestSuperblock(&dev, &buf);
}

/// Give superblock `slot` a correct checksum again.
fn resealSuper(d: *Disk, slot: u1) void {
    const b = blockOf(d, fmt.SB_BLOCK[slot]);
    fmt.put(u32, b, fmt.SB_CSUM_AT, fmt.crc(b[0..fmt.SB_CSUM_AT]));
}

/// Give every node of the newest tree, and its superblock, correct
/// checksums for what they hold now, so that only the structural checks
/// can find what was changed. False if there is no valid superblock.
fn resealTree(d: *Disk) bool {
    const sb = newest(d) catch return false;
    const sbb = blockOf(d, fmt.SB_BLOCK[sb.slot]);
    fmt.put(u32, sbb, fmt.Superblock.fields.root_csum, resealNode(d, sb.root.block, sb.root_level, 0));
    resealSuper(d, sb.slot);
    return true;
}

fn resealNode(d: *Disk, b: u64, level: u8, depth: usize) u32 {
    if (b >= d.bytes.len / BS or depth > fmt.MAX_LEVEL) return 0;
    const n = blockOf(d, b);
    if (level > 0 and n[4] == level) {
        const count = @min(fmt.get(u16, n, 6), fmt.MAX_CHILDREN);
        for (0..count) |i| {
            const at = fmt.NODE_HEADER + i * fmt.CHILD_SIZE;
            const child = fmt.get(u64, n, at + fmt.Key.SIZE);
            fmt.put(u32, n, at + fmt.Key.SIZE + 8, resealNode(d, child, level - 1, depth + 1));
        }
    }
    return fmt.crc(n);
}

const Spot = struct { leaf: u64, index: usize, key: fmt.Key, value: []u8 };

/// The first item of the newest tree of kind `kind` (and of inode `ino`
/// unless it is 0), in key order.
fn findItem(d: *Disk, kind: fmt.Kind, ino: u64) !Spot {
    const sb = try newest(d);
    return findIn(d, sb.root.block, sb.root_level, kind, ino) orelse error.NotFound;
}

fn findIn(d: *Disk, b: u64, level: u8, kind: fmt.Kind, ino: u64) ?Spot {
    const n = blockOf(d, b);
    const count = fmt.get(u16, n, 6);
    if (level > 0) {
        for (0..count) |i| {
            const at = fmt.NODE_HEADER + i * fmt.CHILD_SIZE;
            if (findIn(d, fmt.get(u64, n, at + fmt.Key.SIZE), level - 1, kind, ino)) |s| return s;
        }
        return null;
    }
    for (0..count) |i| {
        const at = fmt.NODE_HEADER + i * fmt.ITEM_SIZE;
        const key = fmt.Key.decode(n[at..][0..fmt.Key.SIZE]);
        if (key.kind == @backingInt(kind) and (ino == 0 or key.ino == ino)) {
            const voff = fmt.get(u16, n, at + fmt.Key.SIZE);
            const vsize = fmt.get(u16, n, at + fmt.Key.SIZE + 2);
            return .{ .leaf = b, .index = i, .key = key, .value = n[voff..][0..vsize] };
        }
    }
    return null;
}

/// Inode numbers of what `populated` makes.
const ETC = 2;
const MOTD = 3;
const BIG = 4;

/// A volume with something of everything: directories, files of a few
/// sizes (one with a hole), links of both kinds, a FIFO, and a directory
/// of 300 entries, so that the tree has two levels. The newest commit
/// (generation 5, superblock 1) and the one before it (4) are valid and
/// hold different states: the short link sets a feature, which takes two
/// commits (3 and 4), and one more before them puts the newest in slot 1.
fn populated(size: usize) !*Disk {
    const d = try Disk.init(size, 512);
    errdefer d.deinit();
    const v = try t.makeOn(d);
    defer v.close();
    const etc = try v.mkdir(ROOT, "etc", 0o755, 0, 0);
    const motd = try v.create(etc, "motd", .{});
    _ = try v.write(motd, 0, "Welcome to MyOS\n");
    const big = try v.create(ROOT, "big", .{ .mode = 0o600, .uid = 1000, .gid = 100 });
    try expectEqual(ETC, etc);
    try expectEqual(MOTD, motd);
    try expectEqual(BIG, big);
    try v.commit();
    var data: [3 * BS]u8 = undefined;
    for (&data, 0..) |*x, i| x.* = @truncate(i * 31 + 7);
    _ = try v.write(big, 0, &data);
    _ = try v.write(big, 20 * BS + 5, "after the hole");
    _ = try v.symlink(ROOT, "motd", "etc/motd", 0, 0);
    try v.link(motd, ROOT, "motd.hard");
    _ = try v.create(ROOT, "fifo", .{ .type = .fifo });
    const many = try v.mkdir(ROOT, "many", 0o755, 0, 0);
    var name: [16]u8 = undefined;
    for (0..300) |i| _ = try v.create(many, try std.fmt.bufPrint(&name, "entry{d}", .{i}), .{});
    try v.commit();
    _ = try v.write(big, 0, "changed");
    try v.commit();
    try expect(v.tree.root_level >= 1);
    return d;
}

fn openError(d: *Disk) ?anyerror {
    const v = t.openOn(d) catch |e| return e;
    v.close();
    return null;
}

/// Check the image and expect `p` among what is found.
fn expectProblem(d: *Disk, p: Problem) !void {
    const r = try t.report(d);
    if (r.count(p) == 0) {
        std.debug.print("expected \"{s}\"; found:\n", .{p.message()});
        t.printReport(&r);
        return error.TestUnexpectedResult;
    }
}

/// Walk all of a volume: what a damaged one gives instead.
fn walkError(v: *Volume) ?anyerror {
    _ = t.digest(v) catch |e| return e;
    return null;
}

// Superblocks

test "myfs: a valid image checks clean and opens at its newest commit" {
    const d = try populated(2 << 20);
    defer d.deinit();
    try t.expectClean(d);
    const r = try t.report(d);
    try expect(r.other_valid);
    try expectEqual(5, r.generation);
    const v = try t.openOn(d);
    defer v.close();
    try expectEqual(5, v.generation());
    var buf: [32]u8 = undefined;
    try expectEqualStrings("changed", buf[0..try v.read(try v.resolve("/big"), 0, buf[0..7])]);
}

test "myfs: each field of the newest superblock damaged: the older one is used" {
    const F = fmt.Superblock.fields;
    const Damage = struct { at: usize, size: u8, value: u64 };
    const cases = [_]Damage{
        // (A version, block size or incompatible feature not known here
        // refuses the volume instead: the test after this one.)
        .{ .at = F.magic, .size = 1, .value = 'X' },
        .{ .at = F.blocks, .size = 8, .value = 1 << 40 },
        .{ .at = F.blocks, .size = 8, .value = 4 },
        .{ .at = F.generation, .size = 8, .value = 4 }, // the other slot's parity
        .{ .at = F.generation, .size = 8, .value = 0 },
        .{ .at = F.slot, .size = 4, .value = 0 },
        .{ .at = F.root_level, .size = 1, .value = fmt.MAX_LEVEL + 1 },
        .{ .at = F.root_level + 1, .size = 1, .value = 1 },
        .{ .at = F.root_block, .size = 8, .value = 1 },
        .{ .at = F.root_block, .size = 8, .value = 1 << 50 },
        .{ .at = F.bitmap_blocks, .size = 4, .value = 7 },
        .{ .at = F.index_blocks, .size = 4, .value = 7 },
        .{ .at = F.index_blocks + 4, .size = 1, .value = 1 },
        .{ .at = F.next_ino, .size = 8, .value = 1 },
        .{ .at = F.inodes, .size = 8, .value = 0 },
        .{ .at = F.used_blocks, .size = 8, .value = 0 },
        .{ .at = F.hash_key + 16, .size = 1, .value = 1 },
        .{ .at = fmt.SB_INDEX_AT + 4, .size = 1, .value = 1 }, // past the index checksums it has
    };
    const base = try populated(2 << 20);
    defer base.deinit();
    const sb = try newest(base);
    try expectEqual(1, sb.slot);
    for (cases) |c| {
        const d = try base.copy();
        defer d.deinit();
        const b = blockOf(d, fmt.SB_BLOCK[1]);
        switch (c.size) {
            1 => b[c.at] = @truncate(c.value),
            4 => fmt.put(u32, b, c.at, @truncate(c.value)),
            else => fmt.put(u64, b, c.at, c.value),
        }
        resealSuper(d, 1);
        const v = t.openOn(d) catch |e| {
            std.debug.print("superblock field at {d}: {s}\n", .{ c.at, @errorName(e) });
            return e;
        };
        defer v.close();
        try expectEqual(4, v.generation());
        const r = try t.report(d);
        try expect(r.ok());
        try expectEqual(0, r.slot.?);
        try expect(!r.other_valid);
    }
    // And its checksum alone.
    const d = try base.copy();
    defer d.deinit();
    blockOf(d, fmt.SB_BLOCK[1])[fmt.SB_CSUM_AT] ^= 1;
    const v = try t.openOn(d);
    defer v.close();
    try expectEqual(4, v.generation());
}

/// The ways a superblock with a right checksum is one this code may not
/// open: a version, a block size, an incompatible feature it does not
/// know.
const Unknown = struct { at: usize, size: u8, value: u64 };
const unknowns = [_]Unknown{
    .{ .at = fmt.Superblock.fields.version, .size = 4, .value = 2 },
    .{ .at = fmt.Superblock.fields.block_size, .size = 4, .value = 8192 },
    .{ .at = fmt.Superblock.fields.incompat, .size = 8, .value = fmt.INCOMPAT_INLINE_LINKS | 1 << 40 },
};

/// Superblock `slot` of `d` given `u`, its checksum made right.
fn makeUnknown(d: *Disk, slot: u1, u: Unknown) void {
    const b = blockOf(d, fmt.SB_BLOCK[slot]);
    switch (u.size) {
        4 => fmt.put(u32, b, u.at, @truncate(u.value)),
        else => fmt.put(u64, b, u.at, u.value),
    }
    resealSuper(d, slot);
}

test "myfs: a newest superblock this code may not open refuses the volume, the check says why and is not clean" {
    const base = try populated(2 << 20);
    defer base.deinit();
    for (unknowns) |u| {
        const d = try base.copy();
        defer d.deinit();
        makeUnknown(d, 1, u);
        // Not opened, read-write or read-only: the older superblock is
        // not taken instead.
        try expectEqual(@as(?anyerror, error.Unsupported), openError(d));
        const dev = d.device();
        try expectError(error.Unsupported, Volume.open(gpa, &dev, .{ .read_only = true }));
        var buf: [BS]u8 = undefined;
        try expectError(error.Unsupported, Volume.newestSuperblock(&dev, &buf));
        // What it does not know, for the message.
        const why = Volume.refusal(&dev, &buf).?;
        try expectEqual(5, why.generation);
        switch (u.at) {
            fmt.Superblock.fields.version => try expectEqual(2, why.version),
            fmt.Superblock.fields.block_size => try expectEqual(8192, why.block_size),
            else => try expectEqual(@as(u64, 1 << 40), why.unknown_incompat),
        }
        var text: [160]u8 = undefined;
        try expect(std.mem.indexOf(u8, why.describe(&text), "generation 5") != null);
        // The check: not checked, no damage said, not clean; fsck-myfs
        // exits with 4.
        const r = try t.report(d);
        try expect(!r.ok());
        try expect(r.refused != null);
        try expectEqual(@as(?u1, null), r.slot);
        for (r.counts) |c| try expectEqual(0, c);
        try expectEqual(4, fsck.exitStatus(&r));
        // The same in slot 0, newer than slot 1.
        const e = try base.copy();
        defer e.deinit();
        const b = blockOf(e, fmt.SB_BLOCK[0]);
        fmt.put(u64, b, fmt.Superblock.fields.generation, 6);
        makeUnknown(e, 0, u);
        try expectEqual(@as(?anyerror, error.Unsupported), openError(e));
        try expectEqual(4, fsck.exitStatus(&try t.report(e)));
    }
    // With its checksum not right, it is damage, not a newer format: the
    // older one is used, as before.
    for (unknowns) |u| {
        const d = try base.copy();
        defer d.deinit();
        makeUnknown(d, 1, u);
        blockOf(d, fmt.SB_BLOCK[1])[fmt.SB_CSUM_AT] ^= 1;
        const v = try t.openOn(d);
        defer v.close();
        try expectEqual(4, v.generation());
        const dev = d.device();
        var buf: [BS]u8 = undefined;
        try expectEqual(null, Volume.refusal(&dev, &buf));
        const r = try t.report(d);
        try expect(r.ok());
        try expectEqual(0, fsck.exitStatus(&r));
    }
    // And the volume as it was is clean, for fsck-myfs too.
    try expectEqual(0, fsck.exitStatus(&try t.report(base)));
}

test "myfs: an older superblock this code may not open is passed over" {
    const base = try populated(2 << 20);
    defer base.deinit();
    for (unknowns) |u| {
        const d = try base.copy();
        defer d.deinit();
        makeUnknown(d, 0, u);
        const v = try t.openOn(d);
        defer v.close();
        try expectEqual(5, v.generation());
        const r = try t.report(d);
        try expect(r.ok());
        try expect(r.refused == null);
        try expect(!r.other_valid);
        try expectEqual(0, fsck.exitStatus(&r));
        // Its next commit writes over it.
        _ = try v.create(ROOT, "new", .{});
        try v.commit();
        try expectEqual(6, v.generation());
        try t.expectClean(d);
        try expect((try t.report(d)).other_valid);
    }
}

/// The incompatible features of superblock `slot` of `d`, which must be valid.
fn incompatIn(d: *Disk, slot: u1) !u64 {
    return (try fmt.Superblock.decode(blockOf(d, fmt.SB_BLOCK[slot]), slot, d.bytes.len / BS)).incompat;
}

test "myfs: the commit that first sets an incompatible feature is followed by a second, so both superblocks have it" {
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    {
        const v = try t.makeOn(d);
        defer v.close();
        _ = try v.create(ROOT, "f", .{});
        try v.commit();
        try expectEqual(2, v.generation());
        // A commit with no new feature is one commit.
        _ = try v.create(ROOT, "g", .{});
        try v.commit();
        try expectEqual(3, v.generation());
        // The whiteouts' feature: two commits, both superblocks with it.
        try v.whiteout(ROOT, "w");
        try v.commit();
        try expectEqual(5, v.generation());
        try expect(!v.isBehind());
        try expect(!v.isChanged());
        for ([_]u1{ 0, 1 }) |s| try expectEqual(fmt.INCOMPAT_WHITEOUTS, try incompatIn(d, s));
        try t.expectClean(d);
        // Once both have it, one commit again.
        try v.whiteout(ROOT, "w2");
        try v.commit();
        try expectEqual(6, v.generation());
        // The inline links' feature, in two halves as the kernel commits:
        // the first leaves the volume behind and changed, and the next
        // commit is the second.
        _ = try v.symlink(ROOT, "l", "f", 0, 0);
        try expect(try v.commitBegin(true));
        const flushed = v.commitFlush();
        v.commitEnd();
        try flushed;
        try expectEqual(7, v.generation());
        try expect(v.isBehind());
        try expect(v.isChanged());
        try expectEqual(fmt.INCOMPAT_WHITEOUTS, try incompatIn(d, 0));
        try v.commit();
        try expectEqual(8, v.generation());
        try expect(!v.isBehind());
        for ([_]u1{ 0, 1 }) |s| try expectEqual(fmt.KNOWN_INCOMPAT, try incompatIn(d, s));
        try t.expectClean(d);
    }
    // Opened again, a volume whose superblocks both have its features
    // takes one commit.
    const v = try t.openOn(d);
    defer v.close();
    _ = try v.create(ROOT, "h", .{});
    try v.commit();
    try expectEqual(9, v.generation());
}

test "myfs: both superblocks damaged: nothing opens, and the check says so" {
    const d = try populated(2 << 20);
    defer d.deinit();
    blockOf(d, 0)[100] ^= 1;
    blockOf(d, 1)[100] ^= 1;
    try expectEqual(@as(?anyerror, error.Corrupt), openError(d));
    try expectProblem(d, .no_superblock);
    @memset(blockOf(d, 0), 0);
    @memset(blockOf(d, 1), 0);
    try expectEqual(@as(?anyerror, error.NotMyfs), openError(d));
    // A version or a feature this code does not know.
    const e = try populated(2 << 20);
    defer e.deinit();
    for ([_]u1{ 0, 1 }) |s| {
        fmt.put(u64, blockOf(e, fmt.SB_BLOCK[s]), fmt.Superblock.fields.incompat, 1 << 3);
        resealSuper(e, s);
    }
    try expectEqual(@as(?anyerror, error.Unsupported), openError(e));
}

test "myfs: an unknown read-only-compatible feature: read-only only" {
    const d = try populated(2 << 20);
    defer d.deinit();
    for ([_]u1{ 0, 1 }) |s| {
        fmt.put(u64, blockOf(d, fmt.SB_BLOCK[s]), fmt.Superblock.fields.ro_compat, 1 << 5);
        fmt.put(u64, blockOf(d, fmt.SB_BLOCK[s]), fmt.Superblock.fields.compat, 1 << 9);
        resealSuper(d, s);
    }
    try expectEqual(@as(?anyerror, error.Unsupported), openError(d));
    const dev = d.device();
    const v = try Volume.open(gpa, &dev, .{ .read_only = true });
    defer v.close();
    _ = try v.resolve("/etc/motd");
    try expectError(error.ReadOnly, v.mkdir(ROOT, "x", 0o755, 0, 0));
    try expectError(error.ReadOnly, v.commit());
}

test "myfs: the newest superblock's other pointers damaged: refused, not guessed around" {
    const base = try populated(2 << 20);
    defer base.deinit();
    // The root's checksum.
    {
        const d = try base.copy();
        defer d.deinit();
        blockOf(d, 1)[fmt.Superblock.fields.root_csum] ^= 1;
        resealSuper(d, 1);
        try expectEqual(@as(?anyerror, error.Corrupt), openError(d));
        try expectProblem(d, .node_checksum);
    }
    // An index checksum of the free-space map.
    {
        const d = try base.copy();
        defer d.deinit();
        blockOf(d, 1)[fmt.SB_INDEX_AT] ^= 1;
        resealSuper(d, 1);
        try expectEqual(@as(?anyerror, error.Corrupt), openError(d));
        try expectProblem(d, .index_checksum);
    }
    // The count of used blocks, and of inodes.
    {
        const d = try base.copy();
        defer d.deinit();
        const b = blockOf(d, 1);
        fmt.put(u64, b, fmt.Superblock.fields.used_blocks, fmt.get(u64, b, fmt.Superblock.fields.used_blocks) + 1);
        resealSuper(d, 1);
        try expectEqual(@as(?anyerror, error.Corrupt), openError(d));
        try expectProblem(d, .used_count);
    }
    {
        const d = try base.copy();
        defer d.deinit();
        const b = blockOf(d, 1);
        fmt.put(u64, b, fmt.Superblock.fields.inodes, fmt.get(u64, b, fmt.Superblock.fields.inodes) - 1);
        resealSuper(d, 1);
        try expectProblem(d, .inode_count);
    }
    // The next inode number below one in use.
    {
        const d = try base.copy();
        defer d.deinit();
        fmt.put(u64, blockOf(d, 1), fmt.Superblock.fields.next_ino, 200);
        fmt.put(u64, blockOf(d, 1), fmt.Superblock.fields.inodes, 199);
        resealSuper(d, 1);
        try expectProblem(d, .inode_number);
    }
    // The older one describing another volume.
    {
        const d = try base.copy();
        defer d.deinit();
        blockOf(d, 0)[fmt.Superblock.fields.uuid] ^= 1;
        resealSuper(d, 0);
        try expectProblem(d, .superblocks_disagree);
    }
}

// The free-space map

test "myfs: a damaged free-space map is refused and named" {
    const base = try populated(2 << 20);
    defer base.deinit();
    const sb = try newest(base);
    const l = sb.layout;
    {
        const d = try base.copy();
        defer d.deinit();
        blockOf(d, l.bitmapBlock(sb.slot, 0))[100] ^= 0x10;
        try expectEqual(@as(?anyerror, error.Corrupt), openError(d));
        try expectProblem(d, .bitmap_checksum);
    }
    {
        const d = try base.copy();
        defer d.deinit();
        blockOf(d, l.indexBlock(sb.slot, 0))[30] ^= 1;
        try expectEqual(@as(?anyerror, error.Corrupt), openError(d));
        try expectProblem(d, .index_checksum);
    }
    // A block marked that nothing uses, and one used that is not marked:
    // the map and its checksums made right again.
    for ([_]bool{ true, false }) |mark| {
        const d = try base.copy();
        defer d.deinit();
        const bm = blockOf(d, l.bitmapBlock(sb.slot, 0));
        const b: u64 = if (mark) l.blocks - 1 else sb.root.block;
        const bit = @as(u8, 1) << @intCast(b % 8);
        if (mark) bm[@intCast(b / 8)] |= bit else bm[@intCast(b / 8)] &= ~bit;
        const ix = blockOf(d, l.indexBlock(sb.slot, 0));
        fmt.put(u32, ix, fmt.INDEX_HEADER, fmt.crc(bm));
        const sbb = blockOf(d, fmt.SB_BLOCK[sb.slot]);
        fmt.put(u32, sbb, fmt.SB_INDEX_AT, fmt.crc(ix));
        const used = fmt.get(u64, sbb, fmt.Superblock.fields.used_blocks);
        fmt.put(u64, sbb, fmt.Superblock.fields.used_blocks, if (mark) used + 1 else used - 1);
        resealSuper(d, sb.slot);
        try expectProblem(d, if (mark) .marked_unused else .unmarked_used);
    }
    // A superblock or a map block not marked.
    {
        const d = try base.copy();
        defer d.deinit();
        const bm = blockOf(d, l.bitmapBlock(sb.slot, 0));
        bm[0] &= ~@as(u8, 1);
        const ix = blockOf(d, l.indexBlock(sb.slot, 0));
        fmt.put(u32, ix, fmt.INDEX_HEADER, fmt.crc(bm));
        const sbb = blockOf(d, fmt.SB_BLOCK[sb.slot]);
        fmt.put(u32, sbb, fmt.SB_INDEX_AT, fmt.crc(ix));
        fmt.put(u64, sbb, fmt.Superblock.fields.used_blocks, fmt.get(u64, sbb, fmt.Superblock.fields.used_blocks) - 1);
        resealSuper(d, sb.slot);
        try expectEqual(@as(?anyerror, error.Corrupt), openError(d));
        try expectProblem(d, .fixed_block_free);
    }
}

// Tree nodes

test "myfs: a tree node damaged: its parent's checksum finds it, and so do operations" {
    const base = try populated(2 << 20);
    defer base.deinit();
    const spot = try findItem(base, .dirent, 0); // in some leaf below the root
    const d = try base.copy();
    defer d.deinit();
    blockOf(d, spot.leaf)[2000] ^= 0x40;
    try expectProblem(d, .node_checksum);
    const v = t.openOn(d) catch |e| {
        try expectEqual(error.Corrupt, e);
        return;
    };
    defer v.close();
    try expectEqual(@as(?anyerror, error.Corrupt), walkError(v));
}

test "myfs: each field of a node's header and layout damaged, checksums made right: each found" {
    const base = try populated(2 << 20);
    defer base.deinit();
    const sb = try newest(base);
    const spot = try findItem(base, .extent, BIG);
    const Case = struct { block: u64, at: usize, value: u8, problem: Problem };
    const leaf = spot.leaf;
    const root = sb.root.block;
    const item = fmt.NODE_HEADER + spot.index * fmt.ITEM_SIZE;
    const cases = [_]Case{
        .{ .block = leaf, .at = 0, .value = 'X', .problem = .node_header }, // magic
        .{ .block = leaf, .at = 4, .value = 1, .problem = .node_header }, // level
        .{ .block = leaf, .at = 5, .value = 1, .problem = .node_header }, // padding
        .{ .block = leaf, .at = 7, .value = 0xFF, .problem = .node_header }, // count
        .{ .block = leaf, .at = 15, .value = 0x7F, .problem = .node_header }, // generation from the future
        .{ .block = leaf, .at = 16, .value = 0x55, .problem = .node_header }, // its own block number
        .{ .block = leaf, .at = 24, .value = 1, .problem = .node_header }, // reserved
        .{ .block = leaf, .at = item + fmt.Key.SIZE, .value = 0x11, .problem = .node_layout }, // where its value is
        .{ .block = leaf, .at = item + fmt.Key.SIZE + 2, .value = 0x33, .problem = .node_layout }, // its size
        .{ .block = leaf, .at = item + 7, .value = 0x80, .problem = .key_range }, // the inode, far outside the leaf
        .{ .block = root, .at = fmt.NODE_HEADER + fmt.CHILD_SIZE + 7, .value = 0x80, .problem = .key_order }, // a child's key
        .{ .block = root, .at = fmt.NODE_HEADER + fmt.Key.SIZE + 6, .value = 0x40, .problem = .node_out_of_range }, // a child's block
    };
    for (cases) |c| {
        const d = try base.copy();
        defer d.deinit();
        blockOf(d, c.block)[c.at] ^= c.value;
        try expect(resealTree(d));
        try expectProblem(d, c.problem);
        const v = t.openOn(d) catch |e| {
            try expectEqual(error.Corrupt, e);
            continue;
        };
        defer v.close();
        try expectEqual(@as(?anyerror, error.Corrupt), walkError(v));
    }
}

test "myfs: a key in order within its node but outside what its parent gives it" {
    const base = try populated(2 << 20);
    defer base.deinit();
    const d = try base.copy();
    defer d.deinit();
    // The first leaf (which holds the root's inode) is not the last; its
    // last key is moved far past the next leaf's first.
    const s = try findItem(d, .inode, ROOT);
    const n = blockOf(d, s.leaf);
    const count = fmt.get(u16, n, 6);
    n[fmt.NODE_HEADER + (count - 1) * fmt.ITEM_SIZE + 7] = 0x7F;
    try expect(resealTree(d));
    try expectProblem(d, .key_range);
    const v = t.openOn(d) catch |e| {
        try expectEqual(error.Corrupt, e);
        return;
    };
    defer v.close();
    try expectEqual(@as(?anyerror, error.Corrupt), walkError(v));
}

test "myfs: a pointer's checksum damaged: the child is refused" {
    const base = try populated(2 << 20);
    defer base.deinit();
    const sb = try newest(base);
    const d = try base.copy();
    defer d.deinit();
    // The last child of the root, with its checksum changed and the root resealed.
    const r = blockOf(d, sb.root.block);
    const count = fmt.get(u16, r, 6);
    r[fmt.NODE_HEADER + (count - 1) * fmt.CHILD_SIZE + fmt.Key.SIZE + 8] ^= 1;
    const sbb = blockOf(d, fmt.SB_BLOCK[sb.slot]);
    fmt.put(u32, sbb, fmt.Superblock.fields.root_csum, fmt.crc(r));
    resealSuper(d, sb.slot);
    try expectProblem(d, .node_checksum);
    const v = t.openOn(d) catch |e| {
        try expectEqual(error.Corrupt, e);
        return;
    };
    defer v.close();
    try expectEqual(@as(?anyerror, error.Corrupt), walkError(v));
}

// Items

/// Damage an item's value at `at` by `x`, make the checksums right, and
/// expect `p` from the check and `Corrupt` from walking the volume.
fn damageItem(base: *Disk, kind: fmt.Kind, ino: u64, at: usize, x: u8, p: Problem, walk_fails: bool) !void {
    const d = try base.copy();
    defer d.deinit();
    const s = try findItem(d, kind, ino);
    s.value[at] ^= x;
    try expect(resealTree(d));
    try expectProblem(d, p);
    if (!walk_fails) return;
    const v = t.openOn(d) catch |e| {
        try expectEqual(error.Corrupt, e);
        return;
    };
    defer v.close();
    try expectEqual(@as(?anyerror, error.Corrupt), walkError(v));
}

test "myfs: a directory entry damaged, field by field" {
    const base = try populated(2 << 20);
    defer base.deinit();
    try damageItem(base, .dirent, ROOT, fmt.Dirent.HEADER, 1, .dirent_bad, true); // a name's byte: its hash is wrong
    try damageItem(base, .dirent, ROOT, 9, 1, .dirent_bad, true); // its length
    try damageItem(base, .dirent, ROOT, 8, 0xFF, .dirent_bad, true); // its type, none at all
    try damageItem(base, .dirent, ROOT, 8, 4 ^ 8, .dirent_type, false); // another type
    try damageItem(base, .dirent, ROOT, 7, 0x40, .dirent_target_missing, false); // what it names
}

test "myfs: an inode damaged, field by field" {
    const base = try populated(2 << 20);
    defer base.deinit();
    try damageItem(base, .inode, BIG, 1, 0x80, .inode_bad, true); // mode: no such type
    try damageItem(base, .inode, BIG, 12, 3, .link_count, false); // its links
    try damageItem(base, .inode, BIG, 16 + 2, 0x01, .extent_past_size, false); // its size, smaller
    try damageItem(base, .inode, BIG, 24, 1, .inode_blocks, false); // its block count
    try damageItem(base, .inode, BIG, 67, 0xFF, .inode_bad, true); // a time's nanoseconds
    try damageItem(base, .inode, BIG, 96, 1, .inode_bad, true); // flags
    try damageItem(base, .inode, ETC, 88, 2, .directory_parent, false); // a directory's parent
    try damageItem(base, .inode, ETC, 12, 1, .directory_nlink, false); // its links
    try damageItem(base, .inode, ETC, 16, 1, .directory_size, false); // its size
}

test "myfs: an extent damaged, field by field, and its data" {
    const base = try populated(2 << 20);
    defer base.deinit();
    try damageItem(base, .extent, BIG, 6, 0x40, .extent_bad, true); // where it starts: off the volume
    try damageItem(base, .extent, BIG, 8, 0x40, .extent_bad, true); // its length
    try damageItem(base, .extent, BIG, 12, 1, .extent_bad, true); // flags
    try damageItem(base, .extent, BIG, fmt.Extent.HEADER, 1, .data_checksum, true); // a block's checksum
    // Two extents of one file over the same blocks: the second key moved
    // into the first.
    {
        const d = try base.copy();
        defer d.deinit();
        // BIG's extents: block 0 (rewritten), blocks 1 and 2, block 20.
        // The third is moved to start inside the second.
        const s = try findItem(d, .extent, BIG);
        try expectEqual(0, s.key.off);
        const n = blockOf(d, s.leaf);
        const at = fmt.NODE_HEADER + (s.index + 2) * fmt.ITEM_SIZE;
        const k = fmt.Key.decode(n[at..][0..fmt.Key.SIZE]);
        try expectEqual(BIG, k.ino);
        try expectEqual(20, k.off);
        var kb: [fmt.Key.SIZE]u8 = undefined;
        (fmt.Key{ .ino = k.ino, .kind = k.kind, .off = 2 }).encode(&kb);
        @memcpy(n[at..][0..fmt.Key.SIZE], &kb);
        try expect(resealTree(d));
        try expectProblem(d, .extent_overlap);
    }
    // The data block itself.
    {
        const d = try base.copy();
        defer d.deinit();
        const s = try findItem(d, .extent, BIG);
        const start = fmt.get(u64, s.value, 0);
        blockOf(d, start)[10] ^= 1;
        try expectProblem(d, .data_checksum);
        const v = try t.openOn(d);
        defer v.close();
        var buf: [16]u8 = undefined;
        try expectError(error.Corrupt, v.read(BIG, 0, &buf));
        // The rest of the file is still there.
        try expectEqual(14, try v.read(BIG, 20 * BS + 5, &buf));
    }
    // A block of one file given to another too.
    {
        const d = try base.copy();
        defer d.deinit();
        const big = try findItem(d, .extent, BIG);
        const motd = try findItem(d, .extent, MOTD);
        @memcpy(motd.value[0..8], big.value[0..8]);
        @memcpy(motd.value[fmt.Extent.HEADER..][0..4], big.value[fmt.Extent.HEADER..][0..4]);
        try expect(resealTree(d));
        try expectProblem(d, .block_twice);
    }
}

// The mutation loop

// Seed 7, 300 rounds: in each, up to 8 random bytes of blocks the volume
// uses are changed (half the time with the checksums made right again);
// the volume is opened, walked, changed, committed and checked. Whatever
// it finds, it must not crash or hang, and must never ask the device for
// anything outside it (the disk never fails, so `Io` would be that).
test "myfs: random damage never crashes, hangs or reaches outside the device (seed 7, 300 rounds)" {
    const base = try populated(1 << 20);
    defer base.deinit();
    var used: std.ArrayList(u64) = .empty;
    defer used.deinit(gpa);
    {
        const v = try t.openOn(base);
        defer v.close();
        var b: u64 = 0;
        while (b < v.sb.layout.blocks) : (b += 1) if (v.space.isUsed(b)) try used.append(gpa, b);
    }
    var rng: std.Random.DefaultPrng = .init(7);
    const rand = rng.random();
    var opened: usize = 0;
    var clean: usize = 0;
    for (0..300) |_| {
        const d = try base.copy();
        defer d.deinit();
        const n = 1 + rand.uintLessThan(usize, 8);
        for (0..n) |_| {
            const b = used.items[rand.uintLessThan(usize, used.items.len)];
            const at = rand.uintLessThan(usize, BS);
            blockOf(d, b)[at] ^= @as(u8, 1) << rand.int(u3);
        }
        if (rand.boolean()) _ = resealTree(d);
        const r = try t.report(d);
        if (r.ok()) clean += 1;
        const v = t.openOn(d) catch |e| {
            try expect(e != error.Io);
            continue;
        };
        defer v.close();
        opened += 1;
        if (walkError(v)) |e| try expect(e != error.Io);
        // Change it: whatever the damage, nothing reaches outside.
        v.now = .{ .sec = 5 };
        const results = [_]?anyerror{
            if (v.create(ROOT, "new", .{})) |ino| (if (v.write(ino, 0, "data")) |_| null else |e| e) else |e| e,
            if (v.unlink(ROOT, "motd.hard")) |_| null else |e| e,
            if (v.rename(ROOT, "big", ROOT, "big2")) |_| null else |e| e,
            if (v.resolve("/many")) |m| (if (v.unlink(m, "entry7")) |_| null else |e| e) else |e| e,
            if (v.commit()) |_| null else |e| e,
        };
        for (results) |e| if (e) |x| try expect(x != error.Io);
        const r2 = try t.report(d);
        _ = r2;
    }
    // The loop reached the volume's insides, not only its checks at the door.
    try expect(opened > 30);
    try expect(clean < 300);
}

// Limits

test "myfs: a full volume gives NoSpace, stays whole, and can be emptied" {
    const d = try Disk.init(160 * BS, 512);
    defer d.deinit();
    var v = try t.makeOn(d);
    defer v.close();
    const f = try v.create(ROOT, "fill", .{});
    var chunk: [BS]u8 = undefined;
    @memset(&chunk, 0xA5);
    var written: u64 = 0;
    while (true) {
        const n = v.write(f, written, &chunk) catch |e| {
            try expectEqual(error.NoSpace, e);
            break;
        };
        written += n;
    }
    try expect(written > 50 * BS);
    try expect(!v.failed);
    try v.commit();
    try t.expectClean(d);
    v.close();
    v = try t.openOn(d);
    try expectEqual(written, (try v.stat(f)).size);
    // Removing works on a full volume (the slack is for it), and the room
    // comes back once that is committed.
    try v.unlink(ROOT, "fill");
    try v.commit();
    try t.expectClean(d);
    const free = v.stats().free;
    try expect(free > 140);
    // Filling with directories ends the same way.
    var name: [16]u8 = undefined;
    var dirs: usize = 0;
    while (true) : (dirs += 1) {
        _ = v.mkdir(ROOT, try std.fmt.bufPrint(&name, "d{d}", .{dirs}), 0o755, 0, 0) catch |e| {
            try expectEqual(error.NoSpace, e);
            break;
        };
        if (dirs % 50 == 49) try v.commit();
    }
    try expect(dirs > 100);
    try v.commit();
    try t.expectClean(d);
}

test "myfs: names: 255 bytes, any bytes but a slash and NUL, never . or .." {
    const d = try Disk.init(1 << 20, 4096);
    defer d.deinit();
    const v = try t.makeOn(d);
    defer v.close();
    var long: [256]u8 = undefined;
    @memset(&long, 'x');
    const f = try v.create(ROOT, long[0..255], .{});
    try expectEqual(f, (try v.lookup(ROOT, long[0..255])).?.ino);
    try expectError(error.NameTooLong, v.create(ROOT, &long, .{}));
    try expectError(error.NameTooLong, v.lookup(ROOT, &long));
    for ([_][]const u8{ "", ".", "..", "a/b", "a\x00b" }) |bad| try expectError(error.InvalidName, v.create(ROOT, bad, .{}));
    _ = try v.create(ROOT, "\xff\x01 \t\n...", .{});
    try expectError(error.Exists, v.create(ROOT, long[0..255], .{}));
    try expectError(error.NameTooLong, v.symlink(ROOT, "l", &@as([4096]u8, @splat('a')), 0, 0));
    const l = try v.symlink(ROOT, "l", &@as([4095]u8, @splat('a')), 0, 0);
    var buf: [5000]u8 = undefined;
    try expectEqual(4095, try v.readlink(l, &buf));
    try v.commit();
    var cookie: u64 = 0;
    var nb: [255]u8 = undefined;
    var n: usize = 0;
    while (try v.readDir(ROOT, &cookie, &nb)) |e| {
        n += 1;
        try expect(e.name.len > 0);
    }
    try expectEqual(3, n);
    try t.expectClean(d);
}

test "myfs: 3000 entries in one directory, listed, looked up, half removed" {
    const d = try Disk.init(8 << 20, 512);
    defer d.deinit();
    var v = try t.makeOn(d);
    defer v.close();
    const dir = try v.mkdir(ROOT, "big", 0o755, 0, 0);
    var name: [32]u8 = undefined;
    for (0..3000) |i| _ = try v.create(dir, try std.fmt.bufPrint(&name, "file-number-{d}", .{i}), .{});
    try v.commit();
    try expect(v.tree.root_level >= 1);
    try t.expectClean(d);
    var cookie: u64 = 0;
    var nb: [255]u8 = undefined;
    var n: usize = 0;
    var last: u64 = 0;
    while (try v.readDir(dir, &cookie, &nb)) |_| {
        n += 1;
        try expect(cookie > last); // cookies only go forward
        last = cookie;
    }
    try expectEqual(3000, n);
    for (0..3000) |i| {
        const nm = try std.fmt.bufPrint(&name, "file-number-{d}", .{i});
        try expect(try v.lookup(dir, nm) != null);
        if (i % 2 == 0) try v.unlink(dir, nm);
    }
    try expectEqual(1500, (try v.stat(dir)).size);
    try v.commit();
    try t.expectClean(d);
    v.close();
    v = try t.openOn(d);
    cookie = 0;
    n = 0;
    while (try v.readDir(dir, &cookie, &nb)) |_| n += 1;
    try expectEqual(1500, n);
    try expectError(error.NotEmpty, v.rmdir(ROOT, "big"));
}

test "myfs: 300 directories deep" {
    const d = try Disk.init(4 << 20, 512);
    defer d.deinit();
    const v = try t.makeOn(d);
    defer v.close();
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    var dir: u64 = ROOT;
    const top = try v.mkdir(ROOT, "d", 0o755, 0, 0);
    dir = top;
    try path.appendSlice(gpa, "/d");
    for (0..299) |_| {
        dir = try v.mkdir(dir, "d", 0o755, 0, 0);
        try path.appendSlice(gpa, "/d");
    }
    _ = try v.create(dir, "bottom", .{});
    try path.appendSlice(gpa, "/bottom");
    try v.commit();
    try t.expectClean(d);
    _ = try v.resolve(path.items);
    // Moving the top below itself is refused, however deep.
    try expectError(error.Invalid, v.rename(ROOT, "d", dir, "loop"));
    try v.unlink(dir, "bottom");
    try v.commit();
    try t.expectClean(d);
}

test "myfs: a file of 1000 extents, and extents merged when written in order" {
    const d = try Disk.init(16 << 20, 512);
    defer d.deinit();
    var v = try t.makeOn(d);
    defer v.close();
    const f = try v.create(ROOT, "holes", .{});
    var blk: [BS]u8 = undefined;
    for (0..1000) |i| {
        @memset(&blk, @truncate(i));
        _ = try v.write(f, 2 * i * BS, &blk);
    }
    try v.commit();
    try t.expectClean(d);
    try expectEqual(1000, (try v.stat(f)).blocks);
    for (0..1000) |i| {
        try expectEqual(BS, try v.read(f, 2 * i * BS, &blk));
        try expect(std.mem.allEqual(u8, &blk, @truncate(i)));
        if (i == 999) break; // the file ends there
        try expectEqual(BS, try v.read(f, (2 * i + 1) * BS, &blk));
        try expect(std.mem.allEqual(u8, &blk, 0));
    }
    try v.truncate(f, 1000 * BS + 7);
    try expectEqual(501, (try v.stat(f)).blocks);
    try v.commit();
    try t.expectClean(d);
    // 600 blocks written in order: a few extents of 64, so few tree nodes.
    const s = try v.create(ROOT, "seq", .{});
    for (0..600) |i| _ = try v.write(s, i * BS, &blk);
    try v.unlink(ROOT, "holes");
    try v.commit();
    const r = try t.report(d);
    try expect(r.ok());
    try expectEqual(1, r.nodes);
}

test "myfs: sparse files, up to the largest size" {
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    var v = try t.makeOn(d);
    defer v.close();
    const f = try v.create(ROOT, "sparse", .{});
    _ = try v.write(f, 1 << 30, "x");
    var buf: [64]u8 = undefined;
    try expectEqual(64, try v.read(f, 12345, &buf));
    try expect(std.mem.allEqual(u8, &buf, 0));
    try expectEqual(1, try v.read(f, 1 << 30, &buf));
    try expectEqual(0, try v.read(f, (1 << 30) + 1, &buf));
    try expectEqual(1, (try v.stat(f)).blocks);
    const max = fmt.MAX_FILE_SIZE;
    try expectEqual(1, try v.write(f, max - 1, "y"));
    try expectEqual(max, (try v.stat(f)).size);
    try expectError(error.TooLarge, v.write(f, max, "z"));
    try expectError(error.TooLarge, v.write(f, std.math.maxInt(u64), "z"));
    try expectError(error.TooLarge, v.truncate(f, max + 1));
    try v.commit();
    try t.expectClean(d);
    v.close();
    v = try t.openOn(d);
    try expectEqual(1, try v.read(f, max - 1, &buf));
    try expectEqual('y', buf[0]);
    // Truncating to the middle of a block: what was past it reads as
    // zeroes when the file grows again.
    const g = try v.create(ROOT, "tail", .{});
    _ = try v.write(g, 0, "0123456789");
    try v.truncate(g, 4);
    try v.truncate(g, 10);
    try expectEqual(10, try v.read(g, 0, &buf));
    try expectEqualSlices(u8, "0123\x00\x00\x00\x00\x00\x00", buf[0..10]);
    try v.commit();
    try t.expectClean(d);
}

// Devices

const FailingDisk = struct {
    inner: *Disk,
    fail_writes: bool = false,

    const ops: block.Ops = .{ .read = read, .write = write, .flush = flush };

    fn device(f: *FailingDisk) block.Device {
        return .{ .name = "failing", .block_size = f.inner.sector, .blocks = f.inner.bytes.len / f.inner.sector, .ctx = f, .ops = &ops };
    }

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block.Error!void {
        const f: *FailingDisk = @ptrCast(@alignCast(ctx));
        const dev = f.inner.device();
        return dev.read(lba, count, buf);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block.Error!void {
        const f: *FailingDisk = @ptrCast(@alignCast(ctx));
        if (f.fail_writes) return error.Io;
        const dev = f.inner.device();
        return dev.write(lba, count, data);
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const f: *FailingDisk = @ptrCast(@alignCast(ctx));
        if (f.fail_writes) return error.Io;
    }
};

test "myfs: a device that fails: the error sticks, and the last commit is what opens" {
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    var f: FailingDisk = .{ .inner = d };
    const dev = f.device();
    const v = try Volume.make(gpa, &dev, .{ .uuid = @splat(3), .hash_key = @splat(4) });
    _ = try v.mkdir(ROOT, "kept", 0o755, 0, 0);
    try v.commit();
    _ = try v.mkdir(ROOT, "lost", 0o755, 0, 0);
    f.fail_writes = true;
    try expectError(error.Io, v.commit());
    try expectError(error.Failed, v.mkdir(ROOT, "more", 0o755, 0, 0));
    try expectError(error.Failed, v.stat(ROOT));
    try expectError(error.Failed, v.commit());
    v.close();
    f.fail_writes = false;
    const w = try Volume.open(gpa, &dev, .{});
    defer w.close();
    _ = try w.resolve("/kept");
    try expectError(error.NotFound, w.resolve("/lost"));
    try t.expectClean(d);
}

test "myfs: device block sizes, read-only devices, and devices too small" {
    for ([_]u32{ 512, 1024, 2048, 4096 }) |bs| {
        const d = try Disk.init(1 << 20, bs);
        defer d.deinit();
        const v = try t.makeOn(d);
        _ = try v.mkdir(ROOT, "x", 0o755, 0, 0);
        try v.commit();
        v.close();
        try t.expectClean(d);
        const w = try t.openOn(d);
        w.close();
    }
    var big: [8192 * 4]u8 = undefined;
    var mem: block.memory.Memory = .{ .bytes = &big, .block_size = 8192 };
    const dev = mem.device("big-blocks");
    try expectError(error.BadDevice, Volume.make(gpa, &dev, .{ .uuid = @splat(0), .hash_key = @splat(0) }));
    var small: [4096 * 8]u8 = undefined;
    var sm: block.memory.Memory = .{ .bytes = &small, .block_size = 512 };
    const sdev = sm.device("small");
    try expectError(error.BadSize, Volume.make(gpa, &sdev, .{ .uuid = @splat(0), .hash_key = @splat(0) }));
    // A read-only device opens read-only.
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    (try t.makeOn(d)).close();
    var ro: block.memory.Memory = .{ .bytes = d.bytes, .block_size = 512, .read_only = true };
    const rodev = ro.device("ro");
    const v = try Volume.open(gpa, &rodev, .{});
    defer v.close();
    try expectError(error.ReadOnly, v.create(ROOT, "x", .{}));
}

// mkfs-myfs

test "mkfs-myfs: the command line" {
    var p: mkfs.Plan = .{};
    try mkfs.parseArgs(&.{ "--size", "8M", "--seed", "5", "--time", "1700000000", "img" }, &p);
    try expectEqual(8 << 20, p.size.?);
    try expectEqual(5, p.seed);
    try expectEqual(1700000000, p.time);
    try expectEqualStrings("img", p.image);
    try mkfs.parseArgs(&.{ "--offset", "1M", "--length", "4M", "--block-size", "4096", "--from", "dir", "img" }, &p);
    try expectEqual(1 << 20, p.offset);
    try expectEqual(4 << 20, p.length.?);
    try expectEqualStrings("dir", p.from.?);
    try expectError(error.Usage, mkfs.parseArgs(&.{}, &p));
    try expectError(error.Usage, mkfs.parseArgs(&.{ "a", "b" }, &p));
    try expectError(error.Usage, mkfs.parseArgs(&.{ "--what", "x", "img" }, &p));
    try expectError(error.BadBlockSize, mkfs.parseArgs(&.{ "--block-size", "1000", "img" }, &p));
    try expectError(error.BadSize, mkfs.parseArgs(&.{ "--size", "1000", "img" }, &p));
    try expectError(error.BadSize, mkfs.parseArgs(&.{ "--size", "2T", "img" }, &p));
}

test "mkfs-myfs: the same command line and files make the same bytes; fsck reads them" {
    var images: [2]*Disk = undefined;
    for (&images) |*img| {
        img.* = try Disk.init(2 << 20, 512);
        @memset(img.*.bytes, 0xEE); // what was on the disk before does not matter
        const dev = img.*.device();
        var p: mkfs.Plan = .{};
        try mkfs.parseArgs(&.{ "--seed", "9", "--time", "1234", "img" }, &p);
        const v = try mkfs.make(gpa, &dev, &p);
        defer v.close();
        try mkfs.add(v, .{ .path = "/etc", .kind = .directory, .mode = 0o755 });
        try mkfs.add(v, .{ .path = "/etc/hostname", .kind = .file, .mode = 0o644, .data = "myos\n" });
        try mkfs.add(v, .{ .path = "/bin", .kind = .symlink, .mode = 0o777, .data = "usr/bin" });
        try mkfs.add(v, .{ .path = "/big", .kind = .file, .mode = 0o600, .data = &@as([3 * BS + 1]u8, @splat(7)) });
        try v.commit();
    }
    defer for (images) |img| img.deinit();
    // The blocks the volume uses are the same; the rest is what was there.
    try expectEqualSlices(u8, images[0].bytes, images[1].bytes);
    try t.expectClean(images[0]);
    const v = try t.openOn(images[0]);
    defer v.close();
    var buf: [16]u8 = undefined;
    try expectEqualStrings("myos\n", buf[0..try v.read(try v.resolve("/etc/hostname"), 0, &buf)]);
    const i = try v.stat(try v.resolve("/etc/hostname"));
    try expectEqual(1234, i.mtime.sec);
    try expectEqual(0o100644, i.mode);
}

// The orphan list

/// Which inodes the test says are open (`Volume.KeepOpen`).
const OpenSet = struct {
    open: [4]u64 = @splat(0),

    fn keep(s: *OpenSet) myfs.volume.KeepOpen {
        return .{ .ctx = s, .is_open = isOpen };
    }

    fn isOpen(ctx: *anyopaque, ino: u64) bool {
        const s: *OpenSet = @ptrCast(@alignCast(ctx));
        return std.mem.indexOfScalar(u64, &s.open, ino) != null;
    }
};

test "myfs: a file open when its last name goes is an orphan until closed, and a crash frees it" {
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    var open: OpenSet = .{};
    var v = try t.makeOn(d);
    v.keep_open = open.keep();
    const empty_free = v.stats().free;
    const a = try v.create(ROOT, "a", .{});
    var data: [5 * BS]u8 = undefined;
    for (&data, 0..) |*x, i| x.* = @truncate(i * 7 + 3);
    _ = try v.write(a, 0, &data);
    const b = try v.create(ROOT, "b", .{});
    _ = try v.write(b, 0, "replaced by a rename");
    try v.link(a, ROOT, "a2");
    open.open[0] = a;
    open.open[1] = b;
    // Not the last name: nothing happens to the file.
    try v.unlink(ROOT, "a");
    try expect(!try v.isOrphan(a));
    // The last one: an orphan, still read and written, named by nothing.
    try v.unlink(ROOT, "a2");
    try expect(try v.isOrphan(a));
    try expectEqual(0, (try v.stat(a)).nlink);
    var back: [5 * BS]u8 = undefined;
    try expectEqual(data.len, try v.read(a, 0, &back));
    try expectEqualSlices(u8, &data, &back);
    _ = try v.write(a, 5 * BS, "more");
    // A rename over an open file makes it an orphan too.
    const c = try v.create(ROOT, "c", .{});
    try v.rename(ROOT, "c", ROOT, "b");
    try expect(try v.isOrphan(b));
    try expectEqual(c, (try v.lookup(ROOT, "b")).?.ino);
    // On the medium, checked clean: the orphans are listed.
    try v.commit();
    try t.expectClean(d);
    const r = try t.report(d);
    try expectEqual(2, r.orphans);
    // Closing one frees it.
    try v.releaseOrphan(b);
    try expectError(error.NotFound, v.stat(b));
    try expectError(error.Invalid, v.releaseOrphan(c)); // not an orphan
    try v.commit();
    try t.expectClean(d);
    try expectEqual(1, (try t.report(d)).orphans);
    // A crash with `a` still an orphan: opening it read-only leaves it,
    // read-write frees it and commits that.
    v.close();
    const dev = d.device();
    const ro = try Volume.open(gpa, &dev, .{ .read_only = true });
    try expect(try ro.isOrphan(a));
    ro.close();
    // Read-write with `keep_orphans` leaves it too, for the caller to
    // free one at a time (the kernel: its committer, after the mount):
    // `nextOrphan` goes through the list in order.
    const kept = try Volume.open(gpa, &dev, .{ .keep_orphans = true });
    try expect(try kept.isOrphan(a));
    try expectEqual(a, (try kept.nextOrphan(0)).?);
    try expectEqual(null, try kept.nextOrphan(a));
    try expectEqual(null, try kept.nextOrphan(std.math.maxInt(u64)));
    const z = try kept.createUnnamed(0o600, 0, 0);
    try expectEqual(a, (try kept.nextOrphan(0)).?);
    try expectEqual(z, (try kept.nextOrphan(a)).?);
    try kept.releaseOrphan(z);
    try expectEqual(null, try kept.nextOrphan(a));
    kept.close(); // not committed: `a` is on the list still
    v = try t.openOn(d);
    defer v.close();
    try expectError(error.NotFound, v.stat(a));
    try t.expectClean(d);
    try expectEqual(0, (try t.report(d)).orphans);
    _ = try v.unlink(ROOT, "b");
    try v.commit();
    try expectEqual(empty_free, v.stats().free);
}

test "myfs: an orphan list that is wrong is found" {
    // A nameless file not on the list (its blocks would leak), and a list
    // entry for a file that still has a name.
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    var open: OpenSet = .{};
    const v = try t.makeOn(d);
    defer v.close();
    v.keep_open = open.keep();
    const a = try v.create(ROOT, "a", .{});
    _ = try v.create(ROOT, "b", .{});
    open.open[0] = a;
    try v.unlink(ROOT, "a");
    try v.commit();
    try t.expectClean(d);
    // The list's item, found in its leaf, moved to name "b"'s inode: "a"
    // is then nameless and unlisted, and "b" listed though named.
    const found = try findItem(d, .orphan, 0);
    const at = fmt.NODE_HEADER + found.index * fmt.ITEM_SIZE;
    const leaf = blockOf(d, found.leaf);
    var key = found.key;
    key.off = a + 1;
    key.encode(leaf[at..][0..fmt.Key.SIZE]);
    try expect(resealTree(d));
    try expectProblem(d, .orphan_missing);
    try expectProblem(d, .orphan_bad);
}

// Whiteouts and opaque directories

test "myfs: whiteouts and opaque directories: a volume with them checks clean, and each kind of damage to them is found" {
    const base = try Disk.init(1 << 20, 512);
    defer base.deinit();
    const D = 2; // a directory holding one whiteout
    const O = 3; // an opaque directory
    const F = 4; // a file
    {
        const v = try t.makeOn(base);
        defer v.close();
        try expectEqual(D, try v.mkdir(ROOT, "d", 0o755, 0, 0));
        try v.whiteout(D, "w");
        try expectEqual(O, try v.mkdirOpaque(ROOT, "o", 0o755, 0, 0));
        try expectEqual(F, try v.create(ROOT, "f", .{}));
        try v.commit();
    }
    try t.expectClean(base);
    const r = try t.report(base);
    try expectEqual(1, r.whiteouts);
    try expectEqual(1, r.opaque_dirs);
    // A whiteout that names an inode; one whose type is another's.
    try damageItem(base, .dirent, D, 0, 0x05, .dirent_bad, true);
    try damageItem(base, .dirent, D, 8, fmt.DT_WHT ^ 2, .dirent_bad, true);
    // The directory's size not its entries, the whiteout among them.
    try damageItem(base, .inode, D, 16, 1, .directory_size, false);
    // The opaque flag on a file; an inode flag nobody knows.
    try damageItem(base, .inode, F, 96, 1, .inode_bad, true);
    try damageItem(base, .inode, O, 96, 2, .inode_bad, true);
    // The feature not set: both the whiteout and the opaque directory
    // are found.
    const d = try base.copy();
    defer d.deinit();
    const sb = try newest(d);
    const sbb = blockOf(d, fmt.SB_BLOCK[sb.slot]);
    fmt.put(u64, sbb, fmt.Superblock.fields.incompat, 0);
    resealSuper(d, sb.slot);
    const found = try t.report(d);
    try expectEqual(2, found.count(.whiteout_feature));
}

test "myfs: the whiteouts' feature is known, and an unknown one beside it is refused" {
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    {
        const v = try t.makeOn(d);
        defer v.close();
        try v.whiteout(ROOT, "w");
        try v.commit();
    }
    const sb = try newest(d);
    try expectEqual(fmt.INCOMPAT_WHITEOUTS, sb.incompat);
    const b = blockOf(d, fmt.SB_BLOCK[sb.slot]);
    fmt.put(u64, b, fmt.Superblock.fields.incompat, fmt.INCOMPAT_WHITEOUTS | 1 << 2);
    resealSuper(d, sb.slot);
    try expectError(error.Unsupported, fmt.Superblock.decode(b, sb.slot, d.bytes.len / BS));
}

test "myfs: a volume of 8187 blocks filled in pieces of 64 KiB, committed, emptied" {
    const d = try Disk.init(8187 * BS, 512);
    defer d.deinit();
    const v = try t.makeOn(d);
    defer v.close();
    const f = try v.create(ROOT, "fill", .{});
    const piece = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(piece);
    @memset(piece, 0xA5);
    var total: u64 = 0;
    while (true) {
        const n = v.write(f, total, piece) catch |e| {
            try expectEqual(error.NoSpace, e);
            break;
        };
        total += n;
    }
    try expect(total > (8187 - 600) * BS);
    try v.commit();
    try t.expectClean(d);
    try v.unlink(ROOT, "fill");
    try v.commit();
    try t.expectClean(d);
}

test "myfs: the names' hash is SipHash-2-4, the standard library's, for every length" {
    var key: [16]u8 = undefined;
    for (&key, 0..) |*b, i| b.* = @truncate(i * 37 + 5);
    var name: [255]u8 = undefined;
    for (&name, 0..) |*b, i| b.* = @truncate(i * 11 + 1);
    for (0..name.len + 1) |len| {
        const want = std.crypto.auth.siphash.SipHash64(2, 4).toInt(name[0..len], &key);
        try expectEqual(want, fmt.sipHash24(&key, name[0..len]));
    }
}

// Links' targets in the tree

/// A target of `len` bytes, no two lengths the same bytes.
fn targetOf(buf: *[fmt.SYMLINK_MAX]u8, len: usize) []const u8 {
    for (buf[0..len], 0..) |*b, i| b.* = 'a' + @as(u8, @intCast((i * 7 + len) % 26));
    return buf[0..len];
}

/// Whether link `ino` has an item of its target in the newest tree on `d`.
fn hasTargetItem(d: *Disk, ino: u64) bool {
    _ = findItem(d, .link_target, ino) catch return false;
    return true;
}

test "myfs: a link's target of up to 255 bytes is in the tree, beside its inode: no block, and nothing read for it once its inode was; one byte longer is in a block" {
    const d = try Disk.init(1 << 20, 4096);
    defer d.deinit();
    var tb: [fmt.SYMLINK_MAX]u8 = undefined;
    var buf: [fmt.SYMLINK_MAX]u8 = undefined;
    var inos: [4]u64 = undefined;
    const lens = [4]usize{ 1, 7, fmt.INLINE_LINK_MAX, fmt.INLINE_LINK_MAX + 1 };
    {
        const v = try t.makeOn(d);
        defer v.close();
        try v.commit();
        const used = v.stats().blocks - v.stats().free;
        var name: [8]u8 = undefined;
        for (lens, &inos) |len, *ino| {
            ino.* = try v.symlink(ROOT, try std.fmt.bufPrint(&name, "l{d}", .{len}), targetOf(&tb, len), 5, 6);
            const i = try v.stat(ino.*);
            try expectEqual(len, i.size);
            try expectEqual(@as(u64, if (len <= fmt.INLINE_LINK_MAX) 0 else 1), i.blocks);
            try expectEqual(0o120777, i.mode);
            try expectEqual(5, i.uid);
            try expectEqual(6, i.gid);
            try expectEqualStrings(targetOf(&tb, len), buf[0..try v.readlink(ino.*, &buf)]);
        }
        // A buffer too short gets the head, and the whole length is said.
        var short: [3]u8 = undefined;
        try expectEqual(7, try v.readlink(inos[1], &short));
        try expectEqualStrings(targetOf(&tb, 7)[0..3], &short);
        try v.commit();
        // One data block on the whole volume: the long target's.
        var r = try t.report(d);
        try expect(r.ok());
        try expectEqual(3, r.tree_links);
        // (The tree is one leaf here, written to a new block by the commit.)
        try expectEqual(used + 1, r.used_blocks);
    }
    for (inos, lens) |ino, len| try expectEqual(len <= fmt.INLINE_LINK_MAX, hasTargetItem(d, ino));

    // From the medium: once a link's inode was read, its target asks the
    // device for nothing where it is in the tree, and for its block where
    // it is not.
    const v = try t.openOn(d);
    defer v.close();
    for (inos, lens) |ino, len| {
        _ = try v.stat(ino);
        const reads = d.reads;
        const loads = v.tree.loads;
        try expectEqualStrings(targetOf(&tb, len), buf[0..try v.readlink(ino, &buf)]);
        try expectEqual(loads, v.tree.loads);
        try expectEqual(reads + @intFromBool(len > fmt.INLINE_LINK_MAX), d.reads);
    }
}

test "myfs: a link changed across the boundary by unlink and symlink again: its item or its block goes with it, and nothing is left behind" {
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    var tb: [fmt.SYMLINK_MAX]u8 = undefined;
    var buf: [fmt.SYMLINK_MAX]u8 = undefined;
    var v = try t.makeOn(d);
    var open = true;
    defer if (open) v.close();
    try v.commit();
    const empty = (try t.report(d)).used_blocks;
    const lens = [_]usize{ 10, 256, 255, 4095, 1, 300, 255 };
    for (lens, 0..) |len, round| {
        if (round != 0) try v.unlink(ROOT, "l");
        const ino = try v.symlink(ROOT, "l", targetOf(&tb, len), 0, 0);
        try v.commit();
        const r = try t.report(d);
        if (!r.ok()) t.printReport(&r);
        try expect(r.ok());
        const in_tree = len <= fmt.INLINE_LINK_MAX;
        try expectEqual(@as(u64, @intFromBool(in_tree)), r.tree_links);
        try expectEqual(empty + @intFromBool(!in_tree), r.used_blocks);
        try expectEqual(2, r.inodes);
        try expectEqual(in_tree, hasTargetItem(d, ino));
        // Across a reopen too.
        if (round % 2 == 1) {
            v.close();
            open = false;
            v = try t.openOn(d);
            open = true;
        }
        try expectEqualStrings(targetOf(&tb, len), buf[0..try v.readlink(ino, &buf)]);
    }
    // The last one gone: the volume is as it was made.
    try v.unlink(ROOT, "l");
    try v.commit();
    const r = try t.report(d);
    try expect(r.ok());
    try expectEqual(0, r.tree_links);
    try expectEqual(empty, r.used_blocks);
    try expectEqual(1, r.inodes);
}

test "myfs: a link with its target in the tree under the other operations: a second name, a rename over it, a whiteout over it, its times and owner, and open when its last name goes" {
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    var buf: [64]u8 = undefined;
    var open: OpenSet = .{};
    const v = try t.makeOn(d);
    defer v.close();
    v.keep_open = open.keep();
    try v.commit();
    const empty = (try t.report(d)).used_blocks;
    // Two names: the target stays until the second goes.
    const a = try v.symlink(ROOT, "a", "to/a", 0, 0);
    try v.link(a, ROOT, "a2");
    try v.unlink(ROOT, "a");
    try expectEqualStrings("to/a", buf[0..try v.readlink(a, &buf)]);
    try v.setAttr(a, .{ .uid = 7, .gid = 8, .mtime = .{ .sec = 99, .nsec = 5 } });
    try v.commit();
    try t.expectClean(d);
    try expectEqualStrings("to/a", buf[0..try v.readlink(a, &buf)]);
    try expectEqual(7, (try v.stat(a)).uid);
    // A rename over it, by a file and by another link: it goes whole.
    const f = try v.create(ROOT, "f", .{});
    try v.rename(ROOT, "f", ROOT, "a2");
    try expectError(error.NotFound, v.stat(a));
    try expectEqual(f, (try v.lookup(ROOT, "a2")).?.ino);
    const b = try v.symlink(ROOT, "b", "to/b", 0, 0);
    const c = try v.symlink(ROOT, "c", "to/c", 0, 0);
    try v.rename(ROOT, "b", ROOT, "c");
    try expectError(error.NotFound, v.stat(c));
    try expectEqualStrings("to/b", buf[0..try v.readlink(b, &buf)]);
    try v.commit();
    try t.expectClean(d);
    try expectEqual(1, (try t.report(d)).tree_links);
    // A whiteout over it; a link made over a whiteout.
    try v.whiteout(ROOT, "c");
    try expectError(error.NotFound, v.stat(b));
    const e = try v.symlink(ROOT, "c", "to/e", 0, 0);
    try v.commit();
    try t.expectClean(d);
    try expectEqualStrings("to/e", buf[0..try v.readlink(e, &buf)]);
    // Open when its last name goes: on the orphan list with its target,
    // read on, and gone whole when it is closed.
    open.open[0] = e;
    try v.unlink(ROOT, "c");
    try expect(try v.isOrphan(e));
    try expectEqualStrings("to/e", buf[0..try v.readlink(e, &buf)]);
    try v.commit();
    try t.expectClean(d);
    try expectEqual(1, (try t.report(d)).tree_links);
    open.open[0] = 0;
    try v.releaseOrphan(e);
    try v.unlink(ROOT, "a2");
    try v.commit();
    const r = try t.report(d);
    try expect(r.ok());
    try expectEqual(0, r.tree_links);
    try expectEqual(1, r.inodes);
    try expectEqual(empty, r.used_blocks);
}

test "myfs: the feature for targets in the tree: not set by a volume made nor by a long link, set by the first short one, and a volume from before it is read, written and checked as it is" {
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    var tb: [fmt.SYMLINK_MAX]u8 = undefined;
    var buf: [fmt.SYMLINK_MAX]u8 = undefined;
    var old: [3]u64 = undefined;
    {
        // A volume as one made before the feature holds its links: each
        // target in a block, however short.
        const v = try t.makeOn(d);
        defer v.close();
        v.links_in_tree = false;
        old[0] = try v.symlink(ROOT, "short", "etc/motd", 0, 0);
        old[1] = try v.symlink(ROOT, "edge", targetOf(&tb, fmt.INLINE_LINK_MAX), 0, 0);
        old[2] = try v.symlink(ROOT, "long", targetOf(&tb, 1000), 0, 0);
        for (old) |ino| try expectEqual(1, (try v.stat(ino)).blocks);
        try v.commit();
    }
    try expectEqual(@as(u64, 0), (try newest(d)).incompat);
    try t.expectClean(d);
    try expectEqual(0, (try t.report(d)).tree_links);
    for (old) |ino| try expect(!hasTargetItem(d, ino));
    const before = try d.copy();
    defer before.deinit();
    {
        // Opened by this code: read as it is, and a change that makes no
        // short link (a long one, a file, a link removed) leaves the
        // feature off, so that code from before it still opens the volume.
        const v = try t.openOn(d);
        defer v.close();
        try expectEqualStrings("etc/motd", buf[0..try v.readlink(old[0], &buf)]);
        try expectEqualStrings(targetOf(&tb, fmt.INLINE_LINK_MAX), buf[0..try v.readlink(old[1], &buf)]);
        try expectEqualStrings(targetOf(&tb, 1000), buf[0..try v.readlink(old[2], &buf)]);
        _ = try v.symlink(ROOT, "long2", targetOf(&tb, 256), 0, 0);
        _ = try v.create(ROOT, "f", .{});
        try v.unlink(ROOT, "edge");
        try v.commit();
        try expectEqual(@as(u64, 0), (try newest(d)).incompat);
        try t.expectClean(d);
        // The first short link sets it, in the commit that writes the
        // link; the old links stay in their blocks, beside the new one.
        const new = try v.symlink(ROOT, "new", "etc/motd", 0, 0);
        try expectEqual(0, (try v.stat(new)).blocks);
        try expectEqual(@as(u64, 0), (try newest(d)).incompat);
        try v.commit();
        try expectEqual(fmt.INCOMPAT_INLINE_LINKS, (try newest(d)).incompat);
        try t.expectClean(d);
        try expectEqual(1, (try t.report(d)).tree_links);
        try expectEqualStrings("etc/motd", buf[0..try v.readlink(old[0], &buf)]);
        try expectEqualStrings("etc/motd", buf[0..try v.readlink(new, &buf)]);
        // An old link removed gives its block back.
        const used = (try t.report(d)).used_blocks;
        try v.unlink(ROOT, "short");
        try v.commit();
        try t.expectClean(d);
        try expectEqual(used - 1, (try t.report(d)).used_blocks);
    }
    {
        // Opened read-only, a volume from before stays what it was.
        const ro = before.device();
        const v = try Volume.open(gpa, &ro, .{ .read_only = true });
        defer v.close();
        try expectEqualStrings("etc/motd", buf[0..try v.readlink(old[0], &buf)]);
        try expectError(error.ReadOnly, v.symlink(ROOT, "x", "y", 0, 0));
    }
    // The feature is known, and an unknown one beside it is refused.
    const sb = try newest(d);
    const b = blockOf(d, fmt.SB_BLOCK[sb.slot]);
    try expectEqual(fmt.KNOWN_INCOMPAT, fmt.INCOMPAT_WHITEOUTS | fmt.INCOMPAT_INLINE_LINKS);
    fmt.put(u64, b, fmt.Superblock.fields.incompat, fmt.INCOMPAT_INLINE_LINKS | 1 << 2);
    resealSuper(d, sb.slot);
    try expectError(error.Unsupported, fmt.Superblock.decode(b, sb.slot, d.bytes.len / BS));
}

test "myfs: a link's target in the tree damaged: each kind found, and reading the link gives Corrupt, not something else's bytes" {
    const base = try Disk.init(1 << 20, 512);
    defer base.deinit();
    const L = 2; // a link with its target in the tree
    const F = 3; // a file
    const B = 4; // a link with its target in a block
    var tb: [fmt.SYMLINK_MAX]u8 = undefined;
    {
        const v = try t.makeOn(base);
        defer v.close();
        try expectEqual(L, try v.symlink(ROOT, "l", "etc/motd", 0, 0));
        try expectEqual(F, try v.create(ROOT, "f", .{}));
        try expectEqual(B, try v.symlink(ROOT, "b", targetOf(&tb, 300), 0, 0));
        try v.commit();
    }
    try t.expectClean(base);
    // A NUL in it.
    try damageItem(base, .link_target, L, 3, '/', .symlink_target, false);
    // The link's size not the target's length; and blocks said beside it.
    try damageItem(base, .inode, L, 16, 1, .link_target_bad, false);
    try damageItem(base, .inode, L, 24, 1, .link_target_bad, false);
    // The item at something that is not a link (the link's type made a
    // file's).
    try damageItem(base, .inode, L, 1, 0x20, .link_target_bad, false);
    {
        // The item at another offset.
        const d = try base.copy();
        defer d.deinit();
        const s = try findItem(d, .link_target, L);
        var key = s.key;
        key.off = 1;
        key.encode(blockOf(d, s.leaf)[fmt.NODE_HEADER + s.index * fmt.ITEM_SIZE ..][0..fmt.Key.SIZE]);
        try expect(resealTree(d));
        try expectProblem(d, .link_target_bad);
    }
    {
        // The item gone (its kind made one nobody knows): the link has
        // no target, and reading it says so.
        const d = try base.copy();
        defer d.deinit();
        const s = try findItem(d, .link_target, L);
        const leaf = blockOf(d, s.leaf);
        leaf[fmt.NODE_HEADER + s.index * fmt.ITEM_SIZE + 8] = 9;
        try expect(resealTree(d));
        try expectProblem(d, .item_kind);
        try expectProblem(d, .inode_blocks);
        const v = try t.openOn(d);
        defer v.close();
        var buf: [16]u8 = undefined;
        try expectError(error.Corrupt, v.readlink(L, &buf));
    }
    {
        // The item's length not the link's size: reading it gives
        // `Corrupt`, never bytes past the target.
        const d = try base.copy();
        defer d.deinit();
        const s = try findItem(d, .inode, L);
        s.value[16] ^= 0x10;
        try expect(resealTree(d));
        const v = try t.openOn(d);
        defer v.close();
        var buf: [64]u8 = undefined;
        try expectError(error.Corrupt, v.readlink(L, &buf));
    }
    // The feature not set.
    const d = try base.copy();
    defer d.deinit();
    const sb = try newest(d);
    fmt.put(u64, blockOf(d, fmt.SB_BLOCK[sb.slot]), fmt.Superblock.fields.incompat, 0);
    resealSuper(d, sb.slot);
    try expectEqual(1, (try t.report(d)).count(.link_target_feature));
}

test "mkfs-myfs: what it writes is what the volume's own calls write, links of both kinds among them" {
    var tb: [fmt.SYMLINK_MAX]u8 = undefined;
    const long = targetOf(&tb, 700);
    var images: [2]*Disk = undefined;
    for (&images, 0..) |*img, n| {
        img.* = try Disk.init(2 << 20, 512);
        const dev = img.*.device();
        var p: mkfs.Plan = .{};
        try mkfs.parseArgs(&.{ "--seed", "4", "--time", "77", "img" }, &p);
        const v = try mkfs.make(gpa, &dev, &p);
        defer v.close();
        if (n == 0) {
            try mkfs.add(v, .{ .path = "/usr", .kind = .directory, .mode = 0o755 });
            try mkfs.add(v, .{ .path = "/bin", .kind = .symlink, .mode = 0o777, .data = "usr/bin" });
            try mkfs.add(v, .{ .path = "/usr/far", .kind = .symlink, .mode = 0o777, .data = long });
            try mkfs.add(v, .{ .path = "/usr/f", .kind = .file, .mode = 0o644, .data = "f\n" });
        } else {
            // As the kernel makes them (`myfsfs.zig` calls the same).
            v.now = .{ .sec = 77 };
            const usr = try v.mkdir(ROOT, "usr", 0o755, 0, 0);
            _ = try v.symlink(ROOT, "bin", "usr/bin", 0, 0);
            _ = try v.symlink(usr, "far", long, 0, 0);
            const f = try v.create(usr, "f", .{ .mode = 0o644 });
            _ = try v.write(f, 0, "f\n");
        }
        try v.commit();
    }
    defer for (images) |img| img.deinit();
    try expectEqualSlices(u8, images[0].bytes, images[1].bytes);
    try t.expectClean(images[0]);
    const r = try t.report(images[0]);
    try expectEqual(1, r.tree_links);
    try expectEqual(fmt.INCOMPAT_INLINE_LINKS, (try newest(images[0])).incompat);
}
