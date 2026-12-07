//! What `tools/mkerofs` writes: an EROFS image of a tree of directories,
//! files, symbolic links, devices, FIFOs and sockets, in memory, its
//! files uncompressed or compressed with LZ4. Kept apart from `main.zig` (the command line and the host's
//! files) so that the host tests (`tests/host/erofs_test.zig`) make images
//! with it and read them back with the kernel's reader
//! (`src/kernel/fs/erofs.zig`), whose constants it writes with.
//!
//! The layout, as the format's header (`erofs_fs.h`) describes it: the
//! first 1024 bytes left alone (a boot sector's, or a partition table
//! mark's), the superblock at 1024, inodes from the block after it, one
//! after another in the order of a walk of the tree (a directory, then
//! what is in it, names in byte order), each at a 32-byte slot, followed
//! by its extended attributes and its inline tail; then the data, in
//! whole blocks, in the same order. An inode is compact (32 bytes) unless
//! what it holds does not fit one (a size of 4 GiB or more, an owner above
//! 65535, a time before the image's or 2^32 seconds after it, nanoseconds)
//! or it is asked to be extended. Every file's last piece goes into the
//! inode's block when it fits there (flat-inline, as `mkfs.erofs` does by
//! default), else into a data block of its own (flat-plain); or files are
//! made chunk-based on request, with a block map or chunk indexes, and
//! a chunk of zeros becomes a hole.
//!
//! Compressed on request (`Options.compress`, or a node's own), as
//! `mkfs.erofs -zlz4` lays them out: a regular file is cut into extents,
//! each the longest piece whose LZ4 block fits a pcluster
//! (`Options.pcluster_blocks` blocks, more than one: "big pclusters"),
//! the block at the pcluster's end behind zero padding; a piece that does
//! not get smaller is stored as it is in one block (PLAIN), and so is the
//! last piece if it is a block or less. The indexes, one an lcluster (a
//! block of the file), after the inode and its attributes, in the
//! `compressed_full` or the `compressed_compact` form (packs of 2 and 16,
//! as `mkfs.erofs` makes by default), the lcluster the file ends in a
//! HEAD of its own if no extent starts there, as `mkfs.erofs` does. With
//! `Options.ztailpacking` the last extent goes inline after the indexes
//! when it is under a block and all of it fits in the inode's block. The
//! pclusters are in blocks after the inodes, in the order of their
//! extents. What is written is the format as `src/kernel/fs/erofs.zig`
//! describes it; the host tests read these images and Linux's own.
//!
//! Nothing comes from the clock or chance: the time of everything is
//! `Options.time` (or a node's own), the UUID is worked out from the
//! image's bytes, so the same tree and options make the same bytes.

const std = @import("std");
const erofs = @import("erofs");
/// The LZ4 compressor compressed files are written with.
pub const lz4 = @import("lz4.zig");

/// 2026-01-01 00:00 UTC, the time on an image when no other is given (as
/// `tools/mkfat`'s).
pub const DEFAULT_TIME: i64 = 1_767_225_600;

/// What an entry of the tree is.
pub const Kind = enum { file, directory, symlink, char_device, block_device, fifo, socket, hardlink };

/// An extended attribute: a prefix by index (1: "user.", 4: "trusted.",
/// 6: "security."), the rest of the name, the value. Written inline after
/// the inode, never read by the kernel: there for tests of what moves.
pub const Xattr = struct { index: u8, name: []const u8, value: []const u8 };

/// Something to put on the image.
pub const Node = struct {
    name: []const u8,
    kind: Kind = .file,
    /// A file's bytes; a symbolic link's target; a hard link's file, as a
    /// path from the root ("bin/sh").
    data: []const u8 = "",
    /// A directory's contents.
    children: []const Node = &.{},
    /// Permission bits (with set-user-ID and the others); null: 0o755 for
    /// a directory, 0o777 for a symbolic link, 0o644 for the rest.
    mode: ?u16 = null,
    uid: u32 = 0,
    gid: u32 = 0,
    /// Seconds since 1970, and nanoseconds; null: `Options.time`.
    mtime: ?i64 = null,
    mtime_nsec: u32 = 0,
    /// A device's number.
    major: u32 = 0,
    minor: u32 = 0,
    xattrs: []const Xattr = &.{},
    /// An extended inode even if a compact one would do.
    extended: bool = false,
    /// A regular file's compression; null: `Options.compress`.
    compress: ?Compress = null,
};

/// Whether a regular file is compressed, and the form of its indexes.
pub const Compress = enum { none, full, compact };

/// How a file's data is laid out.
pub const Layout = enum {
    /// Its last piece in the inode's block when it fits (else `plain`).
    inline_tail,
    /// All of it in blocks of its own.
    plain,
    /// Chunk-based, with a map of 4-byte block addresses.
    chunk_map,
    /// Chunk-based, with 8-byte chunk indexes.
    chunk_indexes,
};

/// How the image is made.
pub const Options = struct {
    /// 512 to 4096 bytes, a power of two.
    block_size: u32 = 4096,
    /// Seconds since 1970: the time of everything, and the superblock's
    /// epoch.
    time: i64 = DEFAULT_TIME,
    /// The volume's name, up to 16 bytes.
    label: ?[]const u8 = null,
    /// A superblock checksum (as `mkfs.erofs` makes by default).
    checksum: bool = true,
    /// How regular files are laid out; directories and symbolic links
    /// are always `inline_tail`.
    layout: Layout = .inline_tail,
    /// Chunk-based: a chunk is the block size times 2 to this.
    chunk_bits: u5 = 0,
    /// Every inode extended.
    extended: bool = false,
    /// Regular files compressed with LZ4 (and not empty ones), with
    /// indexes in this form; a node may say otherwise.
    compress: Compress = .none,
    /// Blocks a compressed extent's pcluster may take: 1, or more for big
    /// pclusters (at most 1 MiB, as Linux reads).
    pcluster_blocks: u32 = 1,
    /// A compressed file's last extent inline after its indexes when it
    /// fits ("ztailpacking").
    ztailpacking: bool = false,
};

pub const MakeError = std.mem.Allocator.Error || error{
    BadBlockSize,
    /// A name a directory entry cannot have: empty, "." or "..", longer
    /// than 255 bytes, with a slash or a zero byte in it.
    BadName,
    /// Two entries of one name in a directory.
    Duplicate,
    /// A symbolic link's target empty or longer than 4095 bytes, or with
    /// a zero byte; a label longer than 16 bytes; an extended attribute
    /// too large for the inode's block.
    BadValue,
    /// A hard link to nothing, or to what is not a regular file.
    BadLink,
    /// More than the format's 32-bit block numbers, or 65536 slots
    /// before the root.
    TooLarge,
};

/// An inode to be written: a node of the tree, and where it goes.
const Item = struct {
    node: *const Node,
    kind: Kind,
    parent: u32,
    /// Its entries' items (directories): its children by name, hard links
    /// standing for their files.
    first_child: u32 = 0,
    child_count: u32 = 0,
    nlink: u32 = 1,
    /// The data: a file's or a link's bytes, or the directory's blocks
    /// (made once the nids are known; their size before).
    size: u64 = 0,
    layout: erofs.Layout = .flat_inline,
    extended: bool = false,
    xattr_size: u32 = 0,
    nid: u64 = 0,
    /// The first data block, and how many blocks of data it has.
    start: u64 = 0,
    data_blocks: u64 = 0,
    /// Chunk-based: the block of each chunk, `erofs.NULL_ADDR` for a hole.
    chunks: []u32 = &.{},
    /// The item of a hard link's file.
    target: u32 = 0,
    /// A compressed file's extents and what follows its inode.
    z: ?*Zfile = null,
};

/// An extent of a compressed file.
const Zextent = struct {
    /// Where it starts in the file, and how long it is.
    la: u64,
    len: u64,
    /// Stored as it is (a PLAIN lcluster), or LZ4.
    plain: bool,
    /// A PLAIN extent's bytes, or the LZ4 block.
    bytes: []const u8,
    /// Its pcluster's blocks (0: inline), and the first.
    blocks: u32,
    pblk: u64 = 0,
};

/// A compressed file, laid out.
const Zfile = struct {
    form: Compress,
    extents: []Zextent,
    /// Lclusters (blocks of the file).
    count: u64,
    /// The bytes of the map header and the indexes.
    meta: u64,
    /// The last extent's bytes inline after them, or empty.
    tail: []const u8 = &.{},
    advise: u16,
};

/// An entry of a directory, as its blocks list it.
const Entry = struct { name: []const u8, item: u32 };

/// Make the image of `tree` (the root directory's contents): its bytes,
/// a whole number of blocks, allocated with `gpa`.
pub fn make(gpa: std.mem.Allocator, tree: []const Node, o: Options) MakeError![]u8 {
    const bs = o.block_size;
    if (bs < erofs.MIN_BLOCK or bs > erofs.MAX_BLOCK or !std.math.isPowerOfTwo(bs)) return error.BadBlockSize;
    if (o.label) |l| if (l.len > 16) return error.BadValue;
    if (o.pcluster_blocks == 0 or @as(u64, o.pcluster_blocks) * bs > erofs.z.PCLUSTER_MAX) return error.BadValue;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. The items, a directory's children after it, each directory's in
    //    byte order of their names.
    const root_node: Node = .{ .name = "", .kind = .directory, .children = tree };
    var items: std.ArrayList(Item) = .empty;
    try items.append(arena, .{ .node = &root_node, .kind = .directory, .parent = 0 });
    var at: u32 = 0;
    while (at < items.items.len) : (at += 1) {
        if (items.items[at].kind != .directory) continue;
        const children = items.items[at].node.children;
        const sorted = try arena.alloc(*const Node, children.len);
        for (sorted, children) |*s, *c| s.* = c;
        std.mem.sort(*const Node, sorted, {}, struct {
            fn less(_: void, a: *const Node, b: *const Node) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.less);
        for (sorted, 0..) |c, i| {
            try checkName(c.name);
            if (i > 0 and std.mem.eql(u8, sorted[i - 1].name, c.name)) return error.Duplicate;
            if (std.mem.eql(u8, c.name, ".") or std.mem.eql(u8, c.name, "..")) return error.BadName;
        }
        items.items[at].first_child = @intCast(items.items.len);
        items.items[at].child_count = @intCast(sorted.len);
        for (sorted) |c| try items.append(arena, .{ .node = c, .kind = c.kind, .parent = at });
    }
    const all = items.items;

    // 2. Links and sizes.
    for (all, 0..) |*it, i| {
        switch (it.kind) {
            .directory => {
                it.nlink = 2;
                for (all[it.first_child..][0..it.child_count]) |c| it.nlink += @intFromBool(c.kind == .directory);
            },
            .hardlink => {
                const t = findPath(all, it.node.data) orelse return error.BadLink;
                if (all[t].kind != .file or t == i) return error.BadLink;
                it.target = t;
                all[t].nlink += 1;
            },
            .symlink => {
                const target = it.node.data;
                if (target.len == 0 or target.len > erofs.MAX_LINK or std.mem.indexOfScalar(u8, target, 0) != null) return error.BadValue;
                it.size = target.len;
            },
            .file => it.size = it.node.data.len,
            else => {},
        }
    }
    for (all) |*it| {
        if (it.kind == .directory) it.size = try dirSize(arena, all, it, bs);
    }

    // Compressed files: their extents, and what follows their inodes.
    var big = false;
    for (all) |*it| {
        if (it.kind != .file or it.size == 0) continue;
        const form = it.node.compress orelse o.compress;
        if (form == .none) continue;
        it.extended = o.extended or it.node.extended or needsExtended(it, o.time);
        const head = @as(u64, if (it.extended) erofs.EXTENDED_SIZE else erofs.COMPACT_SIZE) + try xattrSize(it.node.xattrs);
        it.z = try compressFile(arena, it.node.data, head, form, o);
        big = big or o.pcluster_blocks > 1;
    }

    // 3. Inodes in the metadata area, from the block after the superblock
    //    (and, with big pclusters, LZ4's settings after it).
    const sb_end: u64 = erofs.SUPER_OFFSET + erofs.SB_SIZE + @as(u64, if (big) LZ4_CFGS_SIZE else 0);
    const meta_blkaddr: u64 = std.math.divCeil(u64, sb_end, bs) catch unreachable;
    const meta_start = meta_blkaddr * bs;
    var pos: u64 = meta_start;
    var inode_count: u64 = 0;
    for (all) |*it| {
        if (it.kind == .hardlink) continue;
        inode_count += 1;
        it.extended = o.extended or it.node.extended or needsExtended(it, o.time);
        const inode_size: u64 = if (it.extended) erofs.EXTENDED_SIZE else erofs.COMPACT_SIZE;
        it.xattr_size = try xattrSize(it.node.xattrs);
        const head = inode_size + it.xattr_size;
        if (head > bs) return error.BadValue;
        var tail: u64 = 0;
        const has_data = it.kind == .file or it.kind == .directory or it.kind == .symlink;
        const chunked = it.kind == .file and (o.layout == .chunk_map or o.layout == .chunk_indexes);
        if (it.z) |zf| {
            it.layout = if (zf.form == .full) .compressed_full else .compressed_compact;
            // The inode and its attributes in one block; with an inline
            // extent, all of it up to that extent's end (the indexes may
            // go on into the blocks after, each whole in one).
            const all_of_it = std.mem.alignForward(u64, head, 8) + zf.meta + zf.tail.len;
            pos = std.mem.alignForward(u64, pos, erofs.SLOT);
            const in_one = if (zf.tail.len != 0) all_of_it else head;
            if (pos % bs + in_one > bs) pos = std.mem.alignForward(u64, pos, bs);
            it.nid = (pos - meta_start) / erofs.SLOT;
            pos += all_of_it;
            continue;
        }
        if (has_data and !chunked) {
            it.layout = if (o.layout == .plain and it.kind == .file) .flat_plain else .flat_inline;
            if (it.layout == .flat_inline) {
                tail = it.size % bs;
                if (tail == 0) {
                    it.layout = if (it.size == 0) .flat_inline else .flat_plain;
                } else if (head + tail > bs) {
                    it.layout = .flat_plain;
                    tail = 0;
                }
            }
        } else if (chunked) {
            it.layout = .chunk_based;
        } else {
            it.layout = .flat_plain;
        }
        // In one block with what follows it, or at the start of the next.
        pos = std.mem.alignForward(u64, pos, erofs.SLOT);
        if (pos % bs + head + tail > bs) pos = std.mem.alignForward(u64, pos, bs);
        it.nid = (pos - meta_start) / erofs.SLOT;
        pos += head + tail;
        if (it.layout == .chunk_based) {
            const unit: u64 = if (o.layout == .chunk_indexes) 8 else 4;
            const chunk_size = @as(u64, bs) << o.chunk_bits;
            const n = std.math.divCeil(u64, it.size, chunk_size) catch unreachable;
            pos = std.mem.alignForward(u64, pos, unit) + n * unit;
        }
    }
    if (all[0].nid > std.math.maxInt(u16)) return error.TooLarge;
    for (all) |*it| {
        if (it.kind == .hardlink) it.nid = all[it.target].nid;
    }

    // 4. Data blocks after the inodes.
    var next: u64 = std.math.divCeil(u64, pos, bs) catch unreachable;
    for (all) |*it| {
        if (it.kind == .hardlink) continue;
        switch (it.layout) {
            .compressed_full, .compressed_compact => {
                it.start = next;
                for (it.z.?.extents) |*e| {
                    e.pblk = next;
                    next += e.blocks;
                }
                it.data_blocks = next - it.start;
            },
            .flat_plain, .flat_inline => {
                if (it.kind != .file and it.kind != .directory and it.kind != .symlink) continue;
                const nblocks = std.math.divCeil(u64, it.size, bs) catch unreachable;
                it.data_blocks = if (it.layout == .flat_inline and nblocks > 0) nblocks - 1 else nblocks;
                it.start = if (it.data_blocks == 0) 0 else next;
                next += it.data_blocks;
            },
            .chunk_based => {
                const chunk_size = @as(u64, bs) << o.chunk_bits;
                const n = std.math.divCeil(u64, it.size, chunk_size) catch unreachable;
                it.chunks = try arena.alloc(u32, @intCast(n));
                for (it.chunks, 0..) |*c, i| {
                    const from = i * chunk_size;
                    const piece = it.node.data[@intCast(from)..@intCast(@min(it.size, from + chunk_size))];
                    if (std.mem.allEqual(u8, piece, 0)) {
                        c.* = erofs.NULL_ADDR;
                    } else {
                        if (next >= erofs.NULL_ADDR) return error.TooLarge;
                        c.* = @intCast(next);
                        next += std.math.divCeil(u64, piece.len, bs) catch unreachable;
                    }
                }
            },
            else => unreachable,
        }
    }
    if (next > std.math.maxInt(u32)) return error.TooLarge;
    const total = next;

    // 5. The bytes.
    const out = try gpa.alloc(u8, @intCast(total * bs));
    errdefer gpa.free(out);
    @memset(out, 0);
    for (all, 0..) |*it, i| {
        if (it.kind == .hardlink) continue;
        try writeInode(arena, out, all, it, @intCast(i), meta_start, o);
    }
    writeSuperblock(out, all, total, meta_blkaddr, inode_count, o);
    return out;
}

/// The item at `path` (from the root, slash-separated), or null.
fn findPath(all: []const Item, path: []const u8) ?u32 {
    var cur: u32 = 0;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        const it = &all[cur];
        if (it.kind != .directory) return null;
        var found: ?u32 = null;
        for (it.first_child..it.first_child + it.child_count) |c| {
            if (std.mem.eql(u8, all[c].node.name, part)) found = @intCast(c);
        }
        cur = found orelse return null;
    }
    return cur;
}

fn checkName(name: []const u8) MakeError!void {
    if (name.len == 0 or name.len > erofs.NAME_MAX) return error.BadName;
    if (std.mem.indexOfAny(u8, name, "/\x00") != null) return error.BadName;
}

fn needsExtended(it: *const Item, time: i64) bool {
    const n = it.node;
    const mtime = n.mtime orelse time;
    return it.size > std.math.maxInt(u32) or n.uid > std.math.maxInt(u16) or n.gid > std.math.maxInt(u16) or
        it.nlink > std.math.maxInt(u16) or mtime < time or mtime - time > std.math.maxInt(u32) or n.mtime_nsec != 0;
}

/// The bytes of the inline extended attributes: a 12-byte header, then
/// each entry (4 bytes, its name, its value) aligned to 4.
fn xattrSize(xs: []const Xattr) MakeError!u32 {
    if (xs.len == 0) return 0;
    var size: usize = 12;
    for (xs) |x| {
        if (x.name.len > 255 or x.value.len > 0xFFFF) return error.BadValue;
        size += std.mem.alignForward(usize, 4 + x.name.len + x.value.len, 4);
    }
    if (size > erofs.MAX_BLOCK) return error.BadValue;
    return @intCast(size);
}

/// The entries of directory `it` in order: ".", "..", then its children
/// (who are in byte order already; "." and ".." come before any name
/// that starts with a byte above '.', and after any below it).
fn entries(arena: std.mem.Allocator, all: []const Item, it: *const Item, self: u32) MakeError![]Entry {
    const list = try arena.alloc(Entry, it.child_count + 2);
    list[0] = .{ .name = ".", .item = self };
    list[1] = .{ .name = "..", .item = it.parent };
    for (list[2..], it.first_child..) |*e, c| e.* = .{ .name = all[c].node.name, .item = @intCast(c) };
    std.mem.sort(Entry, list, {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
    return list;
}

/// How many entries from `list[from..]` fit in one directory block.
fn blockFill(list: []const Entry, from: usize, bs: u32) struct { count: usize, used: u64 } {
    var used: u64 = 0;
    var i = from;
    while (i < list.len and used + erofs.DIRENT_SIZE + list[i].name.len <= bs) : (i += 1) used += erofs.DIRENT_SIZE + list[i].name.len;
    return .{ .count = i - from, .used = used };
}

/// The size of a directory's data: full blocks, then the last one as far
/// as it is used.
fn dirSize(arena: std.mem.Allocator, all: []const Item, it: *const Item, bs: u32) MakeError!u64 {
    // Where "." and ".." fall among the names matters: the same order as
    // the blocks are written in.
    const list = try entries(arena, all, it, 0);
    var size: u64 = 0;
    var from: usize = 0;
    while (from < list.len) {
        const f = blockFill(list, from, bs);
        from += f.count;
        size += if (from < list.len) bs else f.used;
    }
    return size;
}

fn fileType(k: Kind) u8 {
    return switch (k) {
        .file, .hardlink => erofs.ft.REG,
        .directory => erofs.ft.DIR,
        .symlink => erofs.ft.SYMLINK,
        .char_device => erofs.ft.CHRDEV,
        .block_device => erofs.ft.BLKDEV,
        .fifo => erofs.ft.FIFO,
        .socket => erofs.ft.SOCK,
    };
}

fn typeBits(k: Kind) u16 {
    return switch (k) {
        .file, .hardlink => erofs.S.IFREG,
        .directory => erofs.S.IFDIR,
        .symlink => erofs.S.IFLNK,
        .char_device => erofs.S.IFCHR,
        .block_device => erofs.S.IFBLK,
        .fifo => erofs.S.IFIFO,
        .socket => erofs.S.IFSOCK,
    };
}

/// The data of item `it`: a file's or link's bytes, or a directory's
/// blocks with their entries' nids.
fn dataOf(arena: std.mem.Allocator, all: []const Item, it: *const Item, self: u32, bs: u32) MakeError![]const u8 {
    if (it.kind != .directory) return it.node.data;
    const list = try entries(arena, all, it, self);
    const out = try arena.alloc(u8, @intCast(it.size));
    @memset(out, 0);
    var from: usize = 0;
    var blk: usize = 0;
    while (from < list.len) : (blk += 1) {
        const f = blockFill(list, from, bs);
        const b = out[blk * bs ..];
        var name_at: usize = f.count * erofs.DIRENT_SIZE;
        for (list[from..][0..f.count], 0..) |e, i| {
            const d = b[i * erofs.DIRENT_SIZE ..];
            const target = &all[e.item];
            put(u64, d, 0, target.nid);
            put(u16, d, 8, @intCast(name_at));
            d[10] = fileType(target.kind);
            @memcpy(b[name_at..][0..e.name.len], e.name);
            name_at += e.name.len;
        }
        from += f.count;
    }
    return out;
}

fn writeInode(arena: std.mem.Allocator, out: []u8, all: []const Item, it: *const Item, self: u32, meta_start: u64, o: Options) MakeError!void {
    const bs = o.block_size;
    const n = it.node;
    const pos: usize = @intCast(meta_start + it.nid * erofs.SLOT);
    const i = out[pos..];
    const inode_size: usize = if (it.extended) erofs.EXTENDED_SIZE else erofs.COMPACT_SIZE;
    const mode = typeBits(it.kind) | (n.mode orelse @as(u16, switch (it.kind) {
        .directory => 0o755,
        .symlink => 0o777,
        else => 0o644,
    }));
    var fmt: u16 = @as(u16, @backingInt(it.layout)) << erofs.format.LAYOUT_SHIFT;
    if (it.extended) fmt |= erofs.format.EXTENDED;
    const icount: u16 = if (it.xattr_size == 0) 0 else @intCast((it.xattr_size - 12) / 4 + 1);
    var iu: u32 = 0;
    switch (it.layout) {
        .flat_plain, .flat_inline => iu = @intCast(it.start),
        .chunk_based => {
            iu = o.chunk_bits;
            if (o.layout == .chunk_indexes) iu |= erofs.chunk.INDEXES;
        },
        // Its count of compressed blocks.
        .compressed_full, .compressed_compact => iu = @intCast(it.data_blocks),
        _ => unreachable,
    }
    if (it.kind == .char_device or it.kind == .block_device) iu = erofs.encodeDev(n.major, n.minor);
    put(u16, i, 0, fmt);
    put(u16, i, 2, icount);
    put(u16, i, 4, mode);
    put(u32, i, 16, iu);
    put(u32, i, 20, self + 1);
    const mtime = n.mtime orelse o.time;
    if (it.extended) {
        put(u64, i, 8, it.size);
        put(u32, i, 24, n.uid);
        put(u32, i, 28, n.gid);
        put(u64, i, 32, @bitCast(mtime));
        put(u32, i, 40, n.mtime_nsec);
        put(u32, i, 44, it.nlink);
    } else {
        put(u16, i, 6, @intCast(it.nlink));
        put(u32, i, 8, @intCast(it.size));
        put(u32, i, 12, @intCast(mtime - o.time));
        put(u16, i, 24, @intCast(n.uid));
        put(u16, i, 26, @intCast(n.gid));
    }
    // Extended attributes: the header (no filter, no shared ones), then
    // the entries.
    var x: usize = pos + inode_size;
    if (n.xattrs.len != 0) {
        x += 12;
        for (n.xattrs) |a| {
            out[x] = @intCast(a.name.len);
            out[x + 1] = a.index;
            put(u16, out, x + 2, @intCast(a.value.len));
            @memcpy(out[x + 4 ..][0..a.name.len], a.name);
            @memcpy(out[x + 4 + a.name.len ..][0..a.value.len], a.value);
            x += std.mem.alignForward(usize, 4 + a.name.len + a.value.len, 4);
        }
    }
    std.debug.assert(x == pos + inode_size + it.xattr_size);
    const data = try dataOf(arena, all, it, self, bs);
    switch (it.layout) {
        .flat_plain, .flat_inline => {
            const full: usize = @intCast(it.data_blocks * bs);
            const in_blocks = @min(full, data.len);
            if (in_blocks != 0) @memcpy(out[@intCast(it.start * bs)..][0..in_blocks], data[0..in_blocks]);
            if (it.layout == .flat_inline and data.len > full) @memcpy(out[x..][0 .. data.len - full], data[full..]);
        },
        .chunk_based => {
            const unit: usize = if (o.layout == .chunk_indexes) 8 else 4;
            var t = std.mem.alignForward(usize, x, unit);
            const chunk_size = @as(usize, bs) << o.chunk_bits;
            for (it.chunks, 0..) |c, k| {
                if (unit == 4) {
                    put(u32, out, t, c);
                } else {
                    put(u32, out, t + 4, c); // high 16 bits and device 0
                }
                t += unit;
                if (c != erofs.NULL_ADDR) {
                    const piece = data[k * chunk_size .. @min(data.len, (k + 1) * chunk_size)];
                    @memcpy(out[@as(usize, c) * bs ..][0..piece.len], piece);
                }
            }
        },
        .compressed_full, .compressed_compact => try writeCompressed(arena, out, it.z.?, std.mem.alignForward(usize, x, 8), it.node.data.len, bs),
        else => unreachable,
    }
}

/// Bytes after the superblock with big pclusters: LZ4's settings (a
/// 2-byte size, then 14 bytes: the longest distance, the most blocks a
/// pcluster has, ten reserved), which Linux reads.
const LZ4_CFGS_SIZE = 16;

/// Cut the regular file `data` into extents, compress them, and lay out
/// its indexes. `head` is the size of its inode and attributes.
fn compressFile(arena: std.mem.Allocator, data: []const u8, head: u64, form: Compress, o: Options) MakeError!*Zfile {
    const bs: usize = o.block_size;
    const pcluster = bs * o.pcluster_blocks;
    var list: std.ArrayList(Zextent) = .empty;
    const scratch = try arena.alloc(u8, pcluster);
    var pos: usize = 0;
    while (pos < data.len) {
        const rest = data[pos..];
        if (rest.len > bs) {
            // The longest piece whose block fits a pcluster (each byte
            // of a block stands for at most about 255), if that is more
            // than the pcluster holds as it is.
            const most = @min(rest.len, pcluster * 255, 4 << 20);
            if (lz4.fit(rest[0..most], pcluster, 1, scratch)) |f| {
                const blocks = std.math.divCeil(usize, f.size, bs) catch unreachable;
                if (f.taken > blocks * bs) {
                    try list.append(arena, .{ .la = pos, .len = f.taken, .plain = false, .bytes = try arena.dupe(u8, scratch[0..f.size]), .blocks = @intCast(blocks) });
                    pos += f.taken;
                    continue;
                }
            }
        }
        // Stored as it is: a block of it, or the last piece.
        const n = @min(rest.len, bs);
        try list.append(arena, .{ .la = pos, .len = n, .plain = true, .bytes = rest[0..n], .blocks = 1 });
        pos += n;
    }
    const zf = try arena.create(Zfile);
    const count = std.math.divCeil(u64, data.len, bs) catch unreachable;
    zf.* = .{
        .form = form,
        .extents = list.items,
        .count = count,
        .meta = indexBytes(form, count, head),
        .advise = if (form == .compact) erofs.z.advise.COMPACTED_2B else 0,
    };
    if (o.pcluster_blocks > 1) zf.advise |= erofs.z.advise.BIG_PCLUSTER_1 | @as(u16, if (form == .compact) erofs.z.advise.BIG_PCLUSTER_2 else 0);
    // The last extent inline, as LZ4 or as it is, if it is under a block
    // (compressed: its block too) and all of it fits the inode's block.
    if (o.ztailpacking) {
        const last = &zf.extents[zf.extents.len - 1];
        const fits = if (last.plain) last.len < bs else last.bytes.len < bs;
        if (fits and std.mem.alignForward(u64, head, 8) + zf.meta + last.bytes.len <= bs) {
            zf.tail = last.bytes;
            last.blocks = 0;
            zf.advise |= erofs.z.advise.INLINE_PCLUSTER;
        }
    }
    return zf;
}

/// The size of a compressed file's map header and indexes, for `count`
/// lclusters after an inode and attributes of `head` bytes (an inode's
/// place is a multiple of 32, which is what the packs are aligned to).
fn indexBytes(form: Compress, count: u64, head: u64) u64 {
    const header = std.mem.alignForward(u64, head, 8);
    if (form == .full) return erofs.z.HEADER_SIZE + 8 + count * erofs.z.INDEX_SIZE;
    const p = packing(header + erofs.z.HEADER_SIZE, count);
    return erofs.z.HEADER_SIZE + p.first4 * 4 + p.packs2 * 2 + std.mem.alignForward(u64, p.last4, 2) * 4;
}

/// How the compact indexes of `count` lclusters are packed when they
/// start `ebase` bytes into a 32-byte unit: 4-byte ones up to the next
/// multiple of 32, 2-byte ones in whole packs of 16, then 4-byte ones.
fn packing(ebase: u64, count: u64) struct { first4: u64, packs2: u64, last4: u64 } {
    const first4 = ((32 - ebase % 32) / 4) & 7;
    if (first4 >= count) return .{ .first4 = 0, .packs2 = 0, .last4 = count };
    const packs2 = (count - first4) / 16 * 16;
    return .{ .first4 = first4, .packs2 = packs2, .last4 = count - first4 - packs2 };
}

/// An lcluster's index before it is encoded.
const Lindex = struct {
    kind: u2,
    /// A HEAD's: where its extent starts, its first block.
    clusterofs: u16 = 0,
    blkaddr: u64 = 0,
    /// A HEAD's pcluster is real (not inline, not the end's).
    real: bool = false,
    /// A NONHEAD's: distance back to its HEAD and on to the next one;
    /// the pcluster's blocks if it is the first after a HEAD with big
    /// pclusters.
    d0: u64 = 0,
    d1: u64 = 0,
    cblks: u32 = 0,
};

/// Each lcluster's index: a HEAD where an extent starts, NONHEAD
/// elsewhere, and a PLAIN HEAD at the file's end when it ends inside an
/// lcluster no extent starts in.
fn lindexes(arena: std.mem.Allocator, zf: *const Zfile, size: u64, bs: u32, big: bool) MakeError![]Lindex {
    const list = try arena.alloc(Lindex, @intCast(zf.count));
    var have = try arena.alloc(bool, @intCast(zf.count));
    @memset(have, false);
    for (zf.extents) |e| {
        const h: usize = @intCast(e.la / bs);
        list[h] = .{
            .kind = if (e.plain) erofs.z.PLAIN else erofs.z.HEAD1,
            .clusterofs = @intCast(e.la % bs),
            .blkaddr = if (e.blocks != 0) e.pblk else 0,
            .real = e.blocks != 0,
        };
        have[h] = true;
        const end = e.la + e.len;
        var k: u64 = h + 1;
        while (k < zf.count and (k + 1) * bs <= end) : (k += 1) {
            list[@intCast(k)] = .{ .kind = erofs.z.NONHEAD, .d0 = k - h, .d1 = end / bs - k, .cblks = if (big and k == h + 1) @max(e.blocks, 1) else 0 };
            have[@intCast(k)] = true;
        }
    }
    const last: usize = @intCast(zf.count - 1);
    if (!have[last]) {
        list[last] = .{ .kind = erofs.z.PLAIN, .clusterofs = @intCast(size % bs) };
        have[last] = true;
    }
    for (have) |h| std.debug.assert(h);
    return list;
}

/// Write the map header, the indexes and an inline extent of `zf` at
/// `at`, and its pclusters into their blocks.
fn writeCompressed(arena: std.mem.Allocator, out: []u8, zf: *const Zfile, at: usize, size: usize, bs: u32) MakeError!void {
    const big = zf.advise & erofs.z.advise.BIG_PCLUSTER_1 != 0;
    const idx = try lindexes(arena, zf, size, bs, big);
    const hd = out[at..][0..erofs.z.HEADER_SIZE];
    @memset(hd, 0);
    put(u16, hd, erofs.z.h.idata_size, @intCast(zf.tail.len));
    put(u16, hd, erofs.z.h.advise, zf.advise);
    // LZ4 for both HEAD1 and HEAD2, and lclusters of a block.
    var t = at + erofs.z.HEADER_SIZE;
    switch (zf.form) {
        .full => {
            @memset(out[t..][0..8], 0);
            t += 8;
            for (idx) |l| {
                const e = out[t..][0..erofs.z.INDEX_SIZE];
                put(u16, e, 0, l.kind);
                if (l.kind == erofs.z.NONHEAD) {
                    put(u16, e, 2, 0);
                    const d0: u16 = if (l.cblks != 0) @intCast(l.cblks | erofs.z.D0_CBLKCNT) else @intCast(@min(l.d0, erofs.z.D0_CBLKCNT - 1));
                    put(u16, e, 4, d0);
                    put(u16, e, 6, @intCast(@min(l.d1, 0xFFFF)));
                } else {
                    put(u16, e, 2, l.clusterofs);
                    put(u32, e, 4, @intCast(l.blkaddr));
                }
                t += erofs.z.INDEX_SIZE;
            }
        },
        .compact => {
            const p = packing(t, idx.len);
            var i: usize = 0;
            while (i < idx.len) {
                const in_first = i < p.first4;
                const in2 = !in_first and i - p.first4 < p.packs2;
                const n: usize = if (in2) 16 else 2;
                const unit: usize = if (in2) 2 else 4;
                const pack = out[t..][0 .. n * unit];
                writePack(pack, idx[i..@min(idx.len, i + n)], n, @max(@as(u5, @intCast(std.math.log2_int(u32, bs))), 12), big);
                t += n * unit;
                i += n;
            }
        },
        .none => unreachable,
    }
    if (zf.tail.len != 0) @memcpy(out[t..][0..zf.tail.len], zf.tail);
    // The pclusters: LZ4 at the end of its blocks, behind zeros; a PLAIN
    // one at the start of its block.
    for (zf.extents) |e| {
        if (e.blocks == 0) continue;
        const p = out[@intCast(e.pblk * bs)..][0 .. @as(usize, e.blocks) * bs];
        @memset(p, 0);
        if (e.plain) @memcpy(p[0..e.bytes.len], e.bytes) else @memcpy(p[p.len - e.bytes.len ..], e.bytes);
    }
}

/// A pack of `n` compact indexes (`idx`, fewer at the file's end: the
/// rest is padding), each `lobits` of value and two of type from bit 0
/// on, the block number its HEADs count from in its last four bytes
/// (`erofs.zig`, `compactIndex`, reads it so).
fn writePack(pack: []u8, idx: []const Lindex, n: usize, lobits: u5, big: bool) void {
    @memset(pack, 0);
    const bits = (pack.len * 8 - 32) / n;
    var nblk_of: [16]u64 = undefined;
    // What the reader counts before each index: one a HEAD (with big
    // pclusters, a CBLKCNT's count for its HEAD instead).
    var nblk: u64 = if (big) 0 else 1;
    for (idx, 0..) |l, i| {
        nblk_of[i] = nblk;
        if (l.kind != erofs.z.NONHEAD) {
            const counted_by_next = big and i + 1 < idx.len and idx[i + 1].cblks != 0;
            if (!counted_by_next) nblk += 1;
        } else if (l.cblks != 0) {
            nblk += l.cblks;
        }
        const lo: u64 = if (l.kind != erofs.z.NONHEAD)
            l.clusterofs
        else if (l.cblks != 0)
            l.cblks | erofs.z.D0_CBLKCNT
        else if (i + 1 == n)
            @min(l.d1, erofs.z.D0_CBLKCNT - 1)
        else
            @min(l.d0, erofs.z.D0_CBLKCNT - 1);
        const v: u32 = (@as(u32, l.kind) << lobits) | @as(u32, @intCast(lo));
        const at = i * bits;
        const word = std.mem.readInt(u32, pack[at / 8 ..][0..4], .little) | (v << @intCast(at % 8));
        std.mem.writeInt(u32, pack[at / 8 ..][0..4], word, .little);
    }
    // The base: from the first HEAD with a pcluster of its own.
    var base: u64 = 0;
    for (idx, 0..) |l, i| {
        if (l.kind != erofs.z.NONHEAD and l.real) {
            base = l.blkaddr - nblk_of[i];
            break;
        }
    }
    for (idx, 0..) |l, i| {
        if (l.kind != erofs.z.NONHEAD and l.real) std.debug.assert(base + nblk_of[i] == l.blkaddr);
    }
    put(u32, pack, pack.len - 4, @intCast(base));
}

fn writeSuperblock(out: []u8, all: []const Item, total: u64, meta_blkaddr: u64, inode_count: u64, o: Options) void {
    const s = out[erofs.SUPER_OFFSET..][0..erofs.SB_SIZE];
    var incompat: u32 = 0;
    for (all) |it| {
        if (it.kind == .hardlink) continue;
        if (it.layout == .chunk_based) incompat |= erofs.incompat.CHUNKED_FILE;
        if (it.z) |zf| {
            incompat |= erofs.incompat.LZ4_0PADDING;
            if (zf.tail.len != 0) incompat |= erofs.incompat.ZTAILPACKING;
            if (o.pcluster_blocks > 1) incompat |= erofs.incompat.COMPR_CFGS;
        }
    }
    if (incompat & erofs.incompat.COMPR_CFGS != 0) {
        // The algorithms used (LZ4), and LZ4's settings after the
        // superblock: no longest distance of its own, the largest pcluster.
        put(u16, s, erofs.sb.compr, 1 << erofs.z.ALG_LZ4);
        const c = out[erofs.SUPER_OFFSET + erofs.SB_SIZE ..][0..LZ4_CFGS_SIZE];
        @memset(c, 0);
        put(u16, c, 0, LZ4_CFGS_SIZE - 2);
        put(u16, c, 4, @intCast(o.pcluster_blocks));
    }
    put(u32, s, erofs.sb.magic, erofs.MAGIC);
    put(u32, s, erofs.sb.feature_compat, erofs.compat.MTIME | @as(u32, if (o.checksum) erofs.compat.SB_CHKSUM else 0));
    s[erofs.sb.blkszbits] = @intCast(std.math.log2_int(u32, o.block_size));
    put(u16, s, erofs.sb.root_nid, @intCast(all[0].nid));
    put(u64, s, erofs.sb.inos, inode_count);
    put(u64, s, erofs.sb.epoch, @bitCast(o.time));
    put(u32, s, erofs.sb.blocks, @intCast(total));
    put(u32, s, erofs.sb.meta_blkaddr, @intCast(meta_blkaddr));
    if (o.label) |l| @memcpy(s[erofs.sb.volume_name..][0..l.len], l);
    put(u32, s, erofs.sb.feature_incompat, incompat);
    // A UUID from what is on the image, so that it is the same for the
    // same tree: of version 4's form.
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(out[erofs.SUPER_OFFSET + erofs.SB_SIZE ..]);
    h.update(s);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    @memcpy(s[erofs.sb.uuid..][0..16], digest[0..16]);
    s[erofs.sb.uuid + 6] = (s[erofs.sb.uuid + 6] & 0x0F) | 0x40;
    s[erofs.sb.uuid + 8] = (s[erofs.sb.uuid + 8] & 0x3F) | 0x80;
    if (o.checksum) setChecksum(out, o.block_size);
}

/// Put the superblock's checksum in (after any change to it): what
/// `erofs.Volume.open` checks.
pub fn setChecksum(image: []u8, block_size: u32) void {
    const s = image[erofs.SUPER_OFFSET..];
    const len = (if (block_size > erofs.SUPER_OFFSET) block_size - erofs.SUPER_OFFSET else block_size) - 8;
    put(u32, s, erofs.sb.checksum, erofs.crc32c(erofs.CHECKSUM_SEED, s[8..][0..len]));
}

/// The byte at `offset` of a generated file (`--pattern`): the same as
/// `tools/mkfat`'s, so that the tests check both with one function.
pub fn patternByte(offset: u64) u8 {
    const x = offset *% 0x9E37_79B1;
    return @truncate((x >> 24) ^ (offset >> 9));
}

/// The byte at `offset` of a generated text (`--text`): lines of 64
/// bytes, each its number in seven digits, a space, and words, so that
/// LZ4 finds matches near and far. The QEMU tests check compressed
/// files with it.
pub fn textByte(offset: u64) u8 {
    const words = "the quick brown fox jumps over the lazy dog; ";
    const line = offset / 64;
    const col = offset % 64;
    if (col == 63) return '\n';
    if (col == 7) return ' ';
    if (col < 7) {
        var d = line;
        for (0..6 - col) |_| d /= 10;
        return '0' + @as(u8, @intCast(d % 10));
    }
    return words[@intCast((col + line) % words.len)];
}

fn put(comptime T: type, b: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
}
