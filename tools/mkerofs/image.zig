//! What `tools/mkerofs` writes: an uncompressed EROFS image of a tree of
//! directories, files, symbolic links, devices, FIFOs and sockets, in
//! memory. Kept apart from `main.zig` (the command line and the host's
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
//! Nothing comes from the clock or chance: the time of everything is
//! `Options.time` (or a node's own), the UUID is worked out from the
//! image's bytes, so the same tree and options make the same bytes.

const std = @import("std");
const erofs = @import("erofs");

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
};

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
};

/// An entry of a directory, as its blocks list it.
const Entry = struct { name: []const u8, item: u32 };

/// Make the image of `tree` (the root directory's contents): its bytes,
/// a whole number of blocks, allocated with `gpa`.
pub fn make(gpa: std.mem.Allocator, tree: []const Node, o: Options) MakeError![]u8 {
    const bs = o.block_size;
    if (bs < erofs.MIN_BLOCK or bs > erofs.MAX_BLOCK or !std.math.isPowerOfTwo(bs)) return error.BadBlockSize;
    if (o.label) |l| if (l.len > 16) return error.BadValue;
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

    // 3. Inodes in the metadata area, from the block after the superblock.
    const meta_blkaddr: u64 = std.math.divCeil(u64, erofs.SUPER_OFFSET + erofs.SB_SIZE, bs) catch unreachable;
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
        switch (it.layout) {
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
        else => unreachable,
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
        else => unreachable,
    }
}

fn writeSuperblock(out: []u8, all: []const Item, total: u64, meta_blkaddr: u64, inode_count: u64, o: Options) void {
    const s = out[erofs.SUPER_OFFSET..][0..erofs.SB_SIZE];
    var chunked = false;
    for (all) |it| chunked = chunked or it.layout == .chunk_based;
    put(u32, s, erofs.sb.magic, erofs.MAGIC);
    put(u32, s, erofs.sb.feature_compat, erofs.compat.MTIME | @as(u32, if (o.checksum) erofs.compat.SB_CHKSUM else 0));
    s[erofs.sb.blkszbits] = @intCast(std.math.log2_int(u32, o.block_size));
    put(u16, s, erofs.sb.root_nid, @intCast(all[0].nid));
    put(u64, s, erofs.sb.inos, inode_count);
    put(u64, s, erofs.sb.epoch, @bitCast(o.time));
    put(u32, s, erofs.sb.blocks, @intCast(total));
    put(u32, s, erofs.sb.meta_blkaddr, @intCast(meta_blkaddr));
    if (o.label) |l| @memcpy(s[erofs.sb.volume_name..][0..l.len], l);
    put(u32, s, erofs.sb.feature_incompat, if (chunked) erofs.incompat.CHUNKED_FILE else 0);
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

fn put(comptime T: type, b: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
}
