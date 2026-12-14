//! Checking a myfs volume whole, read-only: what `tools/fsck-myfs` runs,
//! and the host tests after every commit and every crash they make.
//!
//! It checks every structure and every rule of the format, and goes on
//! after damage to find more: both superblocks; the free-space map of the
//! newest (every index and bitmap checksum, nothing marked past the end,
//! the fixed blocks marked); every tree node (checksum against its
//! parent's pointer, header, level, key order and range, layout); every
//! item (each kind decoded and checked); every block reached exactly once
//! and the map marking exactly the blocks reached; inodes (numbers, count,
//! link counts against the entries naming them, directories named once
//! and reachable from the root, their parents, sizes and link counts);
//! entries (their hash, their targets' existence and type, no name twice;
//! a whiteout naming no inode, and only under its feature, as an opaque
//! directory is);
//! extents (ordered, not overlapping, within the size, the inode's block
//! count, each data block's checksum, zeroes past the end of the last);
//! links (a target in a block or in the tree, never both or neither, and
//! one in the tree only under its feature).
//! Each kind of damage is a `Problem` with a message of its own.
//!
//! Memory: a bit per block of the volume twice, and a little per inode.

const std = @import("std");
const block = @import("block");
const format = @import("format.zig");
const space = @import("space.zig");
const volume = @import("volume.zig");

const BLOCK = format.BLOCK;
const Key = format.Key;
const Kind = format.Kind;

/// A kind of damage `check` finds; `message` says it in words.
pub const Problem = enum {
    no_superblock,
    superblocks_disagree,
    index_checksum,
    index_header,
    bitmap_checksum,
    bitmap_past_end,
    fixed_block_free,
    used_count,
    node_out_of_range,
    node_unreadable,
    node_checksum,
    node_header,
    node_layout,
    node_empty,
    key_order,
    key_range,
    block_twice,
    marked_unused,
    unmarked_used,
    item_kind,
    item_without_inode,
    inode_bad,
    inode_number,
    inode_count,
    root_bad,
    dirent_bad,
    dirent_in_non_directory,
    dirent_target_missing,
    dirent_type,
    name_twice,
    link_count,
    directory_named_twice,
    directory_parent,
    directory_unreachable,
    directory_nlink,
    directory_size,
    extent_bad,
    extent_in_non_data,
    extent_overlap,
    extent_past_size,
    inode_blocks,
    data_unreadable,
    data_checksum,
    data_past_end,
    symlink_target,
    orphan_bad,
    orphan_missing,
    orphan_feature,
    whiteout_feature,
    link_target_bad,
    link_target_feature,

    /// What the damage is, in words.
    pub fn message(p: Problem) []const u8 {
        return switch (p) {
            .no_superblock => "no valid superblock",
            .superblocks_disagree => "the two superblocks describe different volumes",
            .index_checksum => "a free-space index block does not match its checksum in the superblock",
            .index_header => "a free-space index block has a bad header",
            .bitmap_checksum => "a free-space bitmap block does not match its checksum",
            .bitmap_past_end => "the free-space map marks blocks past the end of the volume",
            .fixed_block_free => "the free-space map does not mark a superblock or map block used",
            .used_count => "the superblock's count of used blocks is not the map's",
            .node_out_of_range => "a tree pointer is outside the volume's blocks",
            .node_unreadable => "a tree node cannot be read",
            .node_checksum => "a tree node does not match its checksum in its parent",
            .node_header => "a tree node has a bad header (magic, level, block, generation, count)",
            .node_layout => "a tree node's items are not laid out as the format has them",
            .node_empty => "a tree node other than the root is empty, or a root has one child",
            .key_order => "keys in a tree node are not in order",
            .key_range => "a key is outside the range its parent gives the node",
            .block_twice => "a block is used twice",
            .marked_unused => "the free-space map marks a block nothing uses",
            .unmarked_used => "a used block is not marked in the free-space map",
            .item_kind => "an item of an unknown kind",
            .item_without_inode => "an item belongs to an inode that does not exist",
            .inode_bad => "an inode's fields are not valid",
            .inode_number => "an inode number is not below the superblock's next one",
            .inode_count => "the superblock's count of inodes is wrong",
            .root_bad => "the root directory is missing or not a directory",
            .dirent_bad => "a directory entry is not valid (name, hash, type)",
            .dirent_in_non_directory => "a directory entry belongs to something that is not a directory",
            .dirent_target_missing => "a directory entry names an inode that does not exist",
            .dirent_type => "a directory entry's type is not its inode's",
            .name_twice => "a name is in a directory twice",
            .link_count => "a file's link count is not the number of entries naming it",
            .directory_named_twice => "a directory is named by more than one entry, or the root by any",
            .directory_parent => "a directory's parent is not the directory naming it",
            .directory_unreachable => "a directory cannot be reached from the root",
            .directory_nlink => "a directory's link count is not 2 and its subdirectories",
            .directory_size => "a directory's size is not its number of entries",
            .extent_bad => "an extent is not valid",
            .extent_in_non_data => "an extent belongs to an inode without data",
            .extent_overlap => "extents of a file overlap",
            .extent_past_size => "an extent holds blocks past the file's size",
            .inode_blocks => "a file's block count is not what its extents hold",
            .data_unreadable => "a data block cannot be read",
            .data_checksum => "a data block does not match its checksum in its extent",
            .data_past_end => "bytes past the end of a file in its last block are not zero",
            .symlink_target => "a symbolic link's target holds a NUL",
            .orphan_bad => "an orphan list entry names no file, or one that has names",
            .orphan_missing => "a file with no names is not on the orphan list (its blocks would never be freed)",
            .orphan_feature => "the volume has an orphan list but not the feature flag for one",
            .whiteout_feature => "the volume has a whiteout or an opaque directory but not the feature flag for them",
            .link_target_bad => "a link's target kept in the tree is not valid (not a link's, not its size, too long, a NUL, or blocks beside it)",
            .link_target_feature => "the volume has a link's target in the tree but not the feature flag for it",
        };
    }
};

const N = @typeInfo(Problem).@"enum".field_names.len;

/// What a check found: how often each kind of damage, the first case of
/// each in detail, and what the volume holds.
pub const Report = struct {
    counts: [N]u32 = @splat(0),
    /// The first case of each kind, said in more detail.
    detail: [N][120]u8 = undefined,
    detail_len: [N]u8 = @splat(0),
    /// Which superblock was used, and whether the other is valid.
    slot: ?u1 = null,
    generation: u64 = 0,
    other_valid: bool = false,
    inodes: u64 = 0,
    used_blocks: u64 = 0,
    blocks: u64 = 0,
    nodes: u64 = 0,
    /// Files on the orphan list: open when their last name went, or made
    /// with no name (not damage: the next read-write open frees them).
    orphans: u64 = 0,
    /// Whiteouts, and opaque directories.
    whiteouts: u64 = 0,
    opaque_dirs: u64 = 0,
    /// Links whose targets are kept in the tree.
    tree_links: u64 = 0,
    /// The volume was not checked: its newest superblock is of a version,
    /// block size or incompatible feature this code does not know (a
    /// newer MyOS wrote it), and this is what. Not damage, and not clean.
    refused: ?format.Superblock.Refusal = null,

    /// Whether nothing was found, and the volume was checked.
    pub fn ok(r: *const Report) bool {
        if (r.refused != null) return false;
        for (r.counts) |c| if (c != 0) return false;
        return true;
    }

    /// How often damage `p` was found.
    pub fn count(r: *const Report, p: Problem) u32 {
        return r.counts[@backingInt(p)];
    }

    /// The first case of damage `p`, in detail.
    pub fn first(r: *const Report, p: Problem) []const u8 {
        const i = @backingInt(p);
        return r.detail[i][0..r.detail_len[i]];
    }

    fn add(r: *Report, p: Problem, comptime fmt: []const u8, args: anytype) void {
        const i = @backingInt(p);
        if (r.counts[i] == 0) {
            const s = std.fmt.bufPrint(&r.detail[i], fmt, args) catch r.detail[i][0..];
            r.detail_len[i] = @intCast(s.len);
        }
        r.counts[i] +|= 1;
    }
};

const Info = struct {
    type: format.FileType,
    nlink: u32,
    size: u64,
    parent: u64,
    /// Entries naming it, and for a directory: its own entries, and the
    /// directories among them.
    refs: u32 = 0,
    entries: u64 = 0,
    subdirs: u64 = 0,
};

const Ref = struct { dir: u64, child: u64, type: format.FileType };

const Checker = struct {
    gpa: std.mem.Allocator,
    dev: *const block.Device,
    per: u32,
    r: *Report,
    sb: format.Superblock,
    /// Blocks found in use, and the map's marks.
    seen: []u8,
    marked: []u8,
    inodes: std.AutoHashMapUnmanaged(u64, Info) = .empty,
    refs: std.ArrayList(Ref) = .empty,
    /// The inodes the orphan list names.
    orphans: std.ArrayList(u64) = .empty,
    /// One block for each level of the tree being walked, and one for data.
    bufs: [format.MAX_LEVEL + 1]*[BLOCK]u8,
    data: *[BLOCK]u8,
    /// The inode whose items are being read, and what its extents gave.
    cur: ?u64 = null,
    cur_info: ?Info = null,
    cur_blocks: u64 = 0,
    cur_end: u64 = 0,
    cur_stored_blocks: u64 = 0,
    /// It has an item of a link's target.
    cur_target: bool = false,
    /// Names of the directory whose entries are being read, by hash slot
    /// (to find a name twice).
    names: std.ArrayList([]u8) = .empty,
    names_base: u64 = std.math.maxInt(u64),
    names_dir: u64 = 0,

    fn read(c: *Checker, b: u64, buf: *[BLOCK]u8) bool {
        c.dev.read(b * c.per, c.per, buf) catch return false;
        return true;
    }

    fn markSeen(c: *Checker, b: u64, what: []const u8) void {
        if (space.testBit(c.seen, b)) {
            c.r.add(.block_twice, "block {d} ({s})", .{ b, what });
            return;
        }
        space.setBit(c.seen, b);
    }

    // The free-space map

    fn checkMap(c: *Checker) void {
        const l = c.sb.layout;
        const slot = c.sb.slot;
        const csums = c.gpa.alloc(u32, l.bitmap_blocks) catch {
            c.r.add(.bitmap_checksum, "no memory to check the map", .{});
            return;
        };
        defer c.gpa.free(csums);
        @memset(csums, 0);
        const buf = c.data;
        var i: u32 = 0;
        while (i < l.index_blocks) : (i += 1) {
            const b = l.indexBlock(slot, i);
            if (!c.read(b, buf)) {
                c.r.add(.index_checksum, "index block {d} cannot be read", .{b});
                continue;
            }
            if (format.crc(buf) != c.sb.index_csums[i]) {
                c.r.add(.index_checksum, "index block {d}", .{b});
                continue;
            }
            const first_bm = i * format.PER_INDEX;
            const n = @min(format.PER_INDEX, l.bitmap_blocks - first_bm);
            format.checkIndexHeader(buf, slot, i, n, c.sb.generation) catch c.r.add(.index_header, "index block {d}", .{b});
            for (0..n) |j| csums[first_bm + j] = format.get(u32, buf, format.INDEX_HEADER + 4 * j);
        }
        i = 0;
        while (i < l.bitmap_blocks) : (i += 1) {
            const b = l.bitmapBlock(slot, i);
            const dst = c.marked[@as(usize, i) * BLOCK ..][0..BLOCK];
            if (!c.read(b, dst) or format.crc(dst) != csums[i]) {
                c.r.add(.bitmap_checksum, "bitmap block {d}", .{b});
                @memset(dst, 0);
            }
        }
        var b = l.blocks;
        while (b < @as(u64, l.bitmap_blocks) * format.BITS_PER_BITMAP) : (b += 1) {
            if (space.testBit(c.marked, b)) {
                c.r.add(.bitmap_past_end, "block {d}", .{b});
                break;
            }
        }
        var used: u64 = 0;
        for (c.marked) |byte| used += @popCount(byte);
        if (used != c.sb.used_blocks) c.r.add(.used_count, "superblock says {d}, map marks {d}", .{ c.sb.used_blocks, used });
        c.r.used_blocks = used;
        b = 0;
        while (b < l.dataStart()) : (b += 1) {
            if (!space.testBit(c.marked, b)) c.r.add(.fixed_block_free, "block {d}", .{b});
            space.setBit(c.seen, b);
        }
    }

    // The tree

    /// Check the node `ptr` points to, which must have level `level` and
    /// keys in `[lo, hi)`, and everything below it. Recursion as deep as
    /// the tree, which is at most `MAX_LEVEL + 1`.
    fn walk(c: *Checker, ptr: format.Ptr, level: u8, lo: Key, hi: ?Key, is_root: bool) void {
        const l = c.sb.layout;
        if (ptr.block < l.dataStart() or ptr.block >= l.blocks) {
            c.r.add(.node_out_of_range, "block {d}", .{ptr.block});
            return;
        }
        c.markSeen(ptr.block, "tree node");
        c.r.nodes += 1;
        const b = c.bufs[level];
        if (!c.read(ptr.block, b)) {
            c.r.add(.node_unreadable, "block {d}", .{ptr.block});
            return;
        }
        if (format.crc(b) != ptr.csum) {
            c.r.add(.node_checksum, "block {d}", .{ptr.block});
            return;
        }
        const h = format.NodeHeader.decode(b, ptr.block, level, c.sb.generation) catch {
            c.r.add(.node_header, "block {d}", .{ptr.block});
            return;
        };
        const count: usize = h.count;
        if ((count == 0 and !is_root) or (level > 0 and (count == 0 or (is_root and count < 2)))) {
            c.r.add(.node_empty, "block {d}", .{ptr.block});
            if (count == 0) return;
        }
        var prev: ?Key = null;
        if (level == 0) {
            const headers_end = format.NODE_HEADER + count * format.ITEM_SIZE;
            var end: usize = BLOCK;
            for (0..count) |i| {
                const at = format.NODE_HEADER + i * format.ITEM_SIZE;
                const key = Key.decode(b[at..][0..Key.SIZE]);
                const voff: usize = format.get(u16, b, at + Key.SIZE);
                const vsize: usize = format.get(u16, b, at + Key.SIZE + 2);
                if (voff + vsize != end or voff < headers_end) {
                    c.r.add(.node_layout, "block {d}, item {d}", .{ ptr.block, i });
                    return;
                }
                end = voff;
                if (!c.keyOk(key, prev, lo, hi, ptr.block)) return;
                prev = key;
                c.item(key, b[voff..][0..vsize]);
            }
        } else {
            for (0..count) |i| {
                const at = format.NODE_HEADER + i * format.CHILD_SIZE;
                const key = Key.decode(b[at..][0..Key.SIZE]);
                if (!c.keyOk(key, prev, lo, hi, ptr.block)) return;
                prev = key;
            }
            for (0..count) |i| {
                const at = format.NODE_HEADER + i * format.CHILD_SIZE;
                const key = Key.decode(b[at..][0..Key.SIZE]);
                const next_hi: ?Key = if (i + 1 < count) Key.decode(b[at + format.CHILD_SIZE ..][0..Key.SIZE]) else hi;
                const child: format.Ptr = .{ .block = format.get(u64, b, at + Key.SIZE), .csum = format.get(u32, b, at + Key.SIZE + 8) };
                c.walk(child, level - 1, key, next_hi, false);
            }
        }
    }

    fn keyOk(c: *Checker, key: Key, prev: ?Key, lo: Key, hi: ?Key, at: u64) bool {
        if (prev) |p| if (!p.lt(key)) {
            c.r.add(.key_order, "block {d}", .{at});
            return false;
        };
        if (key.lt(lo) or (hi != null and !key.lt(hi.?))) {
            c.r.add(.key_range, "block {d}, key {d}/{d}/{d}", .{ at, key.ino, key.kind, key.off });
            return false;
        }
        return true;
    }

    // Items, in key order: an inode's own item, then its entries, then
    // its extents, then a link's target.

    fn item(c: *Checker, key: Key, value: []const u8) void {
        if (key.ino == format.ORPHAN_LIST_INO) return c.orphanItem(key, value);
        if (c.cur == null or c.cur.? != key.ino) c.endInode();
        switch (key.kind) {
            @backingInt(Kind.inode) => c.inodeItem(key, value),
            @backingInt(Kind.dirent) => c.direntItem(key, value),
            @backingInt(Kind.extent) => c.extentItem(key, value),
            @backingInt(Kind.link_target) => c.targetItem(key, value),
            else => c.r.add(.item_kind, "key {d}/{d}/{d}", .{ key.ino, key.kind, key.off }),
        }
    }

    /// An item of the orphan list (inode number 0, before every inode).
    fn orphanItem(c: *Checker, key: Key, value: []const u8) void {
        if (key.kind != @backingInt(Kind.orphan) or value.len != 0 or key.off == 0 or key.off > format.MAX_INO) {
            c.r.add(.item_kind, "key {d}/{d}/{d}", .{ key.ino, key.kind, key.off });
            return;
        }
        if (c.sb.ro_compat & format.RO_COMPAT_ORPHANS == 0) c.r.add(.orphan_feature, "inode {d}", .{key.off});
        c.orphans.append(c.gpa, key.off) catch {};
        c.r.orphans += 1;
    }

    fn inodeItem(c: *Checker, key: Key, value: []const u8) void {
        c.cur = key.ino;
        if (key.off != 0) {
            c.r.add(.inode_bad, "inode {d}: offset {d}", .{ key.ino, key.off });
            return;
        }
        const i = format.Inode.decode(value) catch {
            c.r.add(.inode_bad, "inode {d}", .{key.ino});
            return;
        };
        if (key.ino == 0 or key.ino >= c.sb.next_ino) c.r.add(.inode_number, "inode {d}", .{key.ino});
        if (key.ino == format.ROOT_INO and (i.fileType() != .directory or i.parent != format.ROOT_INO))
            c.r.add(.root_bad, "inode 1", .{});
        if (i.isOpaque()) {
            c.r.opaque_dirs += 1;
            if (c.sb.incompat & format.INCOMPAT_WHITEOUTS == 0) c.r.add(.whiteout_feature, "opaque directory {d}", .{key.ino});
        }
        const info: Info = .{ .type = i.fileType(), .nlink = i.nlink, .size = i.size, .parent = i.parent };
        c.cur_info = info;
        c.cur_blocks = 0;
        c.cur_end = 0;
        c.cur_stored_blocks = i.blocks;
        c.cur_target = false;
        c.r.inodes += 1;
    }

    /// A link's target kept in the tree: its link's only data.
    fn targetItem(c: *Checker, key: Key, value: []const u8) void {
        const info = c.curInode(key) orelse return;
        c.cur_target = true;
        c.r.tree_links += 1;
        if (c.sb.incompat & format.INCOMPAT_INLINE_LINKS == 0) c.r.add(.link_target_feature, "link {d}", .{key.ino});
        if (info.type != .symlink or key.off != 0) {
            c.r.add(.link_target_bad, "key {d}/{d}/{d}", .{ key.ino, key.kind, key.off });
            return;
        }
        if (value.len != info.size or value.len > format.INLINE_LINK_MAX) {
            c.r.add(.link_target_bad, "link {d}: {d} bytes, its size {d}", .{ key.ino, value.len, info.size });
        } else if (c.cur_stored_blocks != 0 or c.cur_blocks != 0) {
            c.r.add(.link_target_bad, "link {d}: blocks beside it", .{key.ino});
        }
        if (std.mem.indexOfScalar(u8, value, 0) != null) c.r.add(.symlink_target, "inode {d}", .{key.ino});
    }

    fn direntItem(c: *Checker, key: Key, value: []const u8) void {
        const info = c.curInode(key) orelse return;
        if (info.type != .directory) {
            c.r.add(.dirent_in_non_directory, "inode {d}", .{key.ino});
            return;
        }
        const d = format.Dirent.decode(value, &c.sb.hash_key, key.off) catch {
            c.r.add(.dirent_bad, "directory {d}, position {d}", .{ key.ino, key.off });
            return;
        };
        // A whiteout is an entry (the directory's size counts it), but
        // names no inode.
        c.cur_info.?.entries += 1;
        if (d.whiteout) {
            c.r.whiteouts += 1;
            if (c.sb.incompat & format.INCOMPAT_WHITEOUTS == 0) c.r.add(.whiteout_feature, "directory {d}: {s}", .{ key.ino, d.name });
        } else if (d.type == .directory) c.cur_info.?.subdirs += 1;
        // Names with the same hash are next to each other: compare within
        // a hash's slots.
        const base = key.off & ~(format.POS_SLOTS - 1);
        if (base != c.names_base or key.ino != c.names_dir) {
            c.clearNames(base);
            c.names_dir = key.ino;
        }
        for (c.names.items) |n| if (std.mem.eql(u8, n, d.name)) {
            c.r.add(.name_twice, "directory {d}: {s}", .{ key.ino, d.name });
        };
        if (c.gpa.dupe(u8, d.name)) |copy| {
            c.names.append(c.gpa, copy) catch c.gpa.free(copy);
        } else |_| {}
        if (!d.whiteout) c.refs.append(c.gpa, .{ .dir = key.ino, .child = d.ino, .type = d.type }) catch {};
    }

    fn clearNames(c: *Checker, base: u64) void {
        for (c.names.items) |n| c.gpa.free(n);
        c.names.clearRetainingCapacity();
        c.names_base = base;
    }

    fn extentItem(c: *Checker, key: Key, value: []const u8) void {
        const info = c.curInode(key) orelse return;
        if (!info.type.hasData()) {
            c.r.add(.extent_in_non_data, "inode {d}", .{key.ino});
            return;
        }
        var e: format.Extent = undefined;
        format.Extent.decode(value, key.off, c.sb.layout.dataStart(), c.sb.layout.blocks, &e) catch {
            c.r.add(.extent_bad, "inode {d}, file block {d}", .{ key.ino, key.off });
            return;
        };
        if (key.off < c.cur_end) c.r.add(.extent_overlap, "inode {d}, file block {d}", .{ key.ino, key.off });
        const fend = key.off + e.count;
        c.cur_end = fend;
        c.cur_blocks += e.count;
        const last = format.blocksFor(info.size);
        if (fend > last) c.r.add(.extent_past_size, "inode {d}, file block {d}", .{ key.ino, key.off });
        for (0..e.count) |k| {
            const b = e.start + k;
            c.markSeen(b, "data");
            if (!c.read(b, c.data)) {
                c.r.add(.data_unreadable, "block {d}", .{b});
                continue;
            }
            if (format.crc(c.data) != e.csums[k]) {
                c.r.add(.data_checksum, "inode {d}, block {d}", .{ key.ino, b });
                continue;
            }
            const fb = key.off + k;
            if (fb + 1 == last and info.size % BLOCK != 0) {
                const tail: usize = @intCast(info.size % BLOCK);
                if (!std.mem.allEqual(u8, c.data[tail..], 0)) c.r.add(.data_past_end, "inode {d}", .{key.ino});
            }
            if (info.type == .symlink) {
                const n: usize = @intCast(@min(BLOCK, info.size - fb * BLOCK));
                if (std.mem.indexOfScalar(u8, c.data[0..n], 0) != null) c.r.add(.symlink_target, "inode {d}", .{key.ino});
            }
        }
    }

    fn curInode(c: *Checker, key: Key) ?Info {
        if (c.cur == null or c.cur.? != key.ino or c.cur_info == null) {
            c.r.add(.item_without_inode, "key {d}/{d}/{d}", .{ key.ino, key.kind, key.off });
            c.cur = key.ino;
            c.cur_info = null;
            return null;
        }
        return c.cur_info.?;
    }

    /// The items of the inode being read are all read.
    fn endInode(c: *Checker) void {
        const ino = c.cur orelse return;
        const info = c.cur_info orelse {
            c.cur = null;
            return;
        };
        if (info.type.hasData()) {
            if (c.cur_blocks != c.cur_stored_blocks) c.r.add(.inode_blocks, "inode {d}: {d}, extents hold {d}", .{ ino, c.cur_stored_blocks, c.cur_blocks });
            // A link's target is in the tree or in its blocks, all of it.
            if (info.type == .symlink and !c.cur_target and c.cur_blocks != format.blocksFor(info.size))
                c.r.add(.inode_blocks, "link {d}: its target is not all there", .{ino});
        }
        c.inodes.put(c.gpa, ino, info) catch {};
        c.cur = null;
        c.cur_info = null;
    }

    // Across inodes

    fn crossCheck(c: *Checker) void {
        if (!c.inodes.contains(format.ROOT_INO)) c.r.add(.root_bad, "no inode 1", .{});
        if (c.r.inodes != c.sb.inodes) c.r.add(.inode_count, "superblock says {d}, the tree has {d}", .{ c.sb.inodes, c.r.inodes });
        for (c.refs.items) |ref| {
            const t = c.inodes.getPtr(ref.child) orelse {
                c.r.add(.dirent_target_missing, "directory {d} names inode {d}", .{ ref.dir, ref.child });
                continue;
            };
            if (t.type != ref.type) c.r.add(.dirent_type, "directory {d}, inode {d}", .{ ref.dir, ref.child });
            t.refs +|= 1;
            if (t.type == .directory and t.parent != ref.dir) c.r.add(.directory_parent, "directory {d}", .{ref.child});
        }
        for (c.orphans.items) |ino| {
            const i = c.inodes.get(ino) orelse {
                c.r.add(.orphan_bad, "inode {d} is not there", .{ino});
                continue;
            };
            if (i.type == .directory or i.nlink != 0) c.r.add(.orphan_bad, "inode {d}", .{ino});
        }
        var it = c.inodes.iterator();
        while (it.next()) |e| {
            const ino = e.key_ptr.*;
            const i = e.value_ptr.*;
            if (i.type == .directory) {
                const want: u32 = if (ino == format.ROOT_INO) 0 else 1;
                if (i.refs != want) c.r.add(.directory_named_twice, "directory {d}: {d} entries", .{ ino, i.refs });
                if (@as(u64, i.nlink) != 2 + i.subdirs) c.r.add(.directory_nlink, "directory {d}", .{ino});
                if (i.size != i.entries) c.r.add(.directory_size, "directory {d}: {d}, {d} entries", .{ ino, i.size, i.entries });
                if (!c.reachesRoot(ino)) c.r.add(.directory_unreachable, "directory {d}", .{ino});
            } else if (i.refs != i.nlink) {
                c.r.add(.link_count, "inode {d}: {d}, named {d} times", .{ ino, i.nlink, i.refs });
            } else if (i.nlink == 0 and std.mem.indexOfScalar(u64, c.orphans.items, ino) == null) {
                c.r.add(.orphan_missing, "inode {d}", .{ino});
            }
        }
    }

    /// Whether following parents from directory `ino` gets to the root,
    /// in no more steps than there are inodes.
    fn reachesRoot(c: *Checker, ino: u64) bool {
        var at = ino;
        var steps: usize = 0;
        while (steps <= c.inodes.count()) : (steps += 1) {
            if (at == format.ROOT_INO) return true;
            const i = c.inodes.get(at) orelse return false;
            if (i.type != .directory) return false;
            at = i.parent;
        }
        return false;
    }

    fn compareMap(c: *Checker) void {
        const l = c.sb.layout;
        var b: u64 = 0;
        while (b < l.blocks) : (b += 1) {
            const s = space.testBit(c.seen, b);
            const m = space.testBit(c.marked, b);
            if (s and !m) c.r.add(.unmarked_used, "block {d}", .{b});
            if (m and !s) c.r.add(.marked_unused, "block {d}", .{b});
        }
    }
};

/// Check the volume on `dev` and say what is wrong in `r`. Errors only
/// for what keeps the check from being made (memory); damage, and a
/// device that fails, are in the report.
pub fn check(gpa: std.mem.Allocator, dev: *const block.Device, r: *Report) error{OutOfMemory}!void {
    r.* = .{};
    const buf = try gpa.create([BLOCK]u8);
    defer gpa.destroy(buf);
    const sb = volume.Volume.newestSuperblock(dev, buf) catch |e| {
        if (e == error.Unsupported) r.refused = volume.Volume.refusal(dev, buf);
        if (r.refused == null) r.add(.no_superblock, "{s}", .{@errorName(e)});
        return;
    };
    const per = BLOCK / dev.block_size;
    r.slot = sb.slot;
    r.generation = sb.generation;
    r.blocks = sb.layout.blocks;
    // The other superblock: valid or not (a crash while it was written
    // leaves it torn, which is not damage), but if valid, of this volume
    // and older.
    checkOther(dev, per, &sb, buf, r);

    const bytes: usize = @intCast(@as(u64, sb.layout.bitmap_blocks) * BLOCK);
    const seen = try gpa.alloc(u8, bytes);
    defer gpa.free(seen);
    const marked = try gpa.alloc(u8, bytes);
    defer gpa.free(marked);
    @memset(seen, 0);
    @memset(marked, 0);
    var bufs: [format.MAX_LEVEL + 1]*[BLOCK]u8 = undefined;
    var made: usize = 0;
    defer for (bufs[0..made]) |b| gpa.destroy(b);
    while (made < bufs.len) : (made += 1) bufs[made] = try gpa.create([BLOCK]u8);

    // On the heap: with its superblock and buffers it is large for a
    // kernel stack.
    const c = try gpa.create(Checker);
    defer gpa.destroy(c);
    c.* = .{
        .gpa = gpa,
        .dev = dev,
        .per = per,
        .r = r,
        .sb = sb,
        .seen = seen,
        .marked = marked,
        .bufs = bufs,
        .data = buf,
    };
    defer {
        c.clearNames(0);
        c.names.deinit(gpa);
        c.inodes.deinit(gpa);
        c.refs.deinit(gpa);
        c.orphans.deinit(gpa);
    }
    c.checkMap();
    c.walk(sb.root, sb.root_level, Key.min, null, true);
    c.endInode();
    c.crossCheck();
    c.compareMap();
}

/// The superblock not used: valid or not (a crash while it was written
/// leaves it torn, which is not damage), but if valid, of this volume and
/// older. Its own function, so that its copy of a superblock is not in
/// `check`'s frame.
noinline fn checkOther(dev: *const block.Device, per: u32, sb: *const format.Superblock, buf: *[BLOCK]u8, r: *Report) void {
    const other: u1 = 1 - sb.slot;
    dev.read(format.SB_BLOCK[other] * per, per, buf) catch return;
    const o = format.Superblock.decode(buf, other, dev.blocks / per) catch return;
    r.other_valid = true;
    if (!std.mem.eql(u8, &o.uuid, &sb.uuid) or !std.mem.eql(u8, &o.hash_key, &sb.hash_key) or
        o.layout.blocks != sb.layout.blocks or o.generation >= sb.generation)
        r.add(.superblocks_disagree, "generations {d} and {d}", .{ sb.generation, o.generation });
}
