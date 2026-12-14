//! The on-disk format of myfs, MyOS's own filesystem: every structure's
//! layout, how it is encoded and decoded, and the checks a decoder makes.
//! `docs/persistence.md` describes the format in words; this file is the
//! format, and where the two differ, this file is right and the document
//! is wrong.
//!
//! Everything is little-endian. Everything read from a device is
//! untrusted: a decoder checks each field it returns and gives
//! `error.Corrupt` for anything that is not exactly what an encoder
//! writes, so that the code above it can rely on what it gets (bounds,
//! sizes, ordering) without checking again.
//!
//! No dependencies but `std`.

const std = @import("std");

/// The filesystem's block: the unit of allocation, of every tree node and
/// of file data. Fixed in version 1; a device's own block size must divide
/// it.
pub const BLOCK: u32 = 4096;

/// The checksum of every block: CRC-32C (Castagnoli), reflected, initial
/// value and final XOR all ones, as iSCSI, ext4 and btrfs use it. `std`
/// computes it with the CPU's `crc32` instruction where the target has
/// SSE4.2 and with tables elsewhere; the results are the same.
pub fn crc(bytes: []const u8) u32 {
    return crc_fn(bytes);
}

/// `std`'s, which for a target without SSE4.2 (the kernel is built for
/// one: no vector registers in it) is a table and a step for every byte.
pub fn crcByTable(bytes: []const u8) u32 {
    return std.hash.crc.@"CRC-32/ISCSI".hash(bytes);
}

/// What computes the checksum. The kernel, built for a CPU without
/// SSE4.2, puts the `crc32` instruction here when the CPU it runs on has
/// it (`fs/myfsfs.zig`): every block read or written is checked with it,
/// and the table took 2 to 3 µs a block where the instruction takes a
/// tenth of one. Set once, before the first volume is opened.
pub var crc_fn: *const fn (bytes: []const u8) u32 = crcByTable;

/// What a damaged volume gives.
pub const Corrupt = error{Corrupt};

// Keys

/// What an item in the tree is. The number is part of the key, so items of
/// one inode sort in this order.
pub const Kind = enum(u8) {
    /// The inode itself (offset 0).
    inode = 1,
    /// A name in a directory (offset: `direntPos`).
    dirent = 2,
    /// A run of a file's data blocks (offset: the file block it starts at).
    extent = 3,
    /// A file on the orphan list: no name is left, but it was still open
    /// when its last one went (key: `ORPHAN_LIST_INO`, this kind, the
    /// orphan's inode number; no value). Freed when it is closed, or by
    /// the next read-write open after a crash. Under the read-only
    /// compatible feature `RO_COMPAT_ORPHANS`.
    orphan = 4,
    /// A symbolic link's target, where it is short enough to be kept in
    /// the tree (offset 0; the value is the target, `1` to
    /// `INLINE_LINK_MAX` bytes): it sorts after its inode, in the same
    /// leaf or the next, so the target is there once the inode was read.
    /// Under the incompatible feature `INCOMPAT_INLINE_LINKS`.
    link_target = 5,
    _,
};

/// A tree item's key: the inode it belongs to, what it is, and where.
pub const Key = struct {
    ino: u64,
    kind: u8,
    off: u64,

    pub const SIZE = 17;
    pub const min: Key = .{ .ino = 0, .kind = 0, .off = 0 };
    pub const max: Key = .{ .ino = std.math.maxInt(u64), .kind = 255, .off = std.math.maxInt(u64) };

    /// The tree's order of keys: by inode, then kind, then offset.
    pub fn order(a: Key, b: Key) std.math.Order {
        if (a.ino != b.ino) return std.math.order(a.ino, b.ino);
        if (a.kind != b.kind) return std.math.order(a.kind, b.kind);
        return std.math.order(a.off, b.off);
    }

    /// Whether `a` sorts before `b`.
    pub fn lt(a: Key, b: Key) bool {
        return a.order(b) == .lt;
    }

    /// Whether `a` and `b` are the same key.
    pub fn eql(a: Key, b: Key) bool {
        return a.order(b) == .eq;
    }

    /// The smallest key after `k`, or null after `max`.
    pub fn next(k: Key) ?Key {
        if (k.off != std.math.maxInt(u64)) return .{ .ino = k.ino, .kind = k.kind, .off = k.off + 1 };
        if (k.kind != 255) return .{ .ino = k.ino, .kind = k.kind + 1, .off = 0 };
        if (k.ino != std.math.maxInt(u64)) return .{ .ino = k.ino + 1, .kind = 0, .off = 0 };
        return null;
    }

    /// The key as it is stored: `SIZE` bytes, little-endian.
    pub fn encode(k: Key, out: *[SIZE]u8) void {
        std.mem.writeInt(u64, out[0..8], k.ino, .little);
        out[8] = k.kind;
        std.mem.writeInt(u64, out[9..17], k.off, .little);
    }

    /// The key `encode` stored.
    pub fn decode(in: *const [SIZE]u8) Key {
        return .{
            .ino = std.mem.readInt(u64, in[0..8], .little),
            .kind = in[8],
            .off = std.mem.readInt(u64, in[9..17], .little),
        };
    }
};

// Superblock

pub const MAGIC = "MyOS-fs\x00".*;
pub const VERSION: u32 = 1;

/// Feature flags this code knows, by kind: a bit set in `incompat` that is
/// not known here makes the volume one this code must not open; in
/// `ro_compat`, one it may only read; in `compat`, one it may ignore. The
/// kinds are ext4's (and btrfs's, and APFS's).
pub const KNOWN_COMPAT: u64 = 0;
pub const KNOWN_RO_COMPAT: u64 = RO_COMPAT_ORPHANS;
pub const KNOWN_INCOMPAT: u64 = INCOMPAT_WHITEOUTS | INCOMPAT_INLINE_LINKS;

/// The volume may have an orphan list (items of kind `orphan`): files whose
/// last name went while they were open. Code that does not know it may
/// read the volume (an orphan is an inode nothing names), but must not
/// write it: it would neither free orphans nor keep the list right. Set on
/// every volume made, and on an older one when its first orphan is listed.
pub const RO_COMPAT_ORPHANS: u64 = 1 << 0;

/// The volume may have whiteouts (directory entries of type `DT_WHT` that
/// name no inode) and opaque directories (`INODE_OPAQUE`): what a layer
/// laid over others keeps of a name taken away, or of a directory made
/// where one was removed. Code that does not know it must not open the
/// volume at all: it would take a whiteout for damage, and show names the
/// layer hides. Set when the first whiteout or opaque flag is written, so
/// a volume that never has one still opens where the feature is unknown.
pub const INCOMPAT_WHITEOUTS: u64 = 1 << 0;

/// The volume may have links whose targets are kept in the tree (items of
/// kind `link_target`), with no block of their own. Code that does not
/// know it would find such a link without its data and an item of a kind
/// it takes for damage, so it must not open the volume. Set when the
/// first such link is made, so a volume that never has one still opens
/// where the feature is unknown; a volume without it is read and written
/// as before, and the links it has in blocks stay there.
pub const INCOMPAT_INLINE_LINKS: u64 = 1 << 1;

/// Bits of the free-space map in one of its blocks.
pub const BITS_PER_BITMAP: u64 = BLOCK * 8;
/// Checksums of bitmap blocks in one index block (after its header).
pub const INDEX_HEADER = 24;
pub const PER_INDEX: u32 = (BLOCK - INDEX_HEADER) / 4;
/// Checksums of index blocks in the superblock: from `SB_INDEX_AT`, room
/// for `SB_INDEX_ROOM` of them, of which version 1 uses at most
/// `MAX_INDEX` (so that a superblock decoded is small enough to keep on a
/// kernel stack); the rest must be zero, for a later version.
pub const SB_INDEX_AT = 256;
pub const SB_CSUM_AT = BLOCK - 4;
pub const SB_INDEX_ROOM: u32 = (SB_CSUM_AT - SB_INDEX_AT) / 4;
pub const MAX_INDEX: u32 = 64;
/// Most blocks a volume can have in version 1: what 64 index blocks
/// describe (about 8 TiB).
pub const MAX_BLOCKS: u64 = @as(u64, MAX_INDEX) * PER_INDEX * BITS_PER_BITMAP;
/// Fewest: the superblocks, both maps and a little room.
pub const MIN_BLOCKS: u64 = 16;

/// The blocks the two superblocks are in.
pub const SB_BLOCK = [2]u64{ 0, 1 };

/// Deepest tree: a root of level `MAX_LEVEL` has `MAX_LEVEL + 1` levels.
pub const MAX_LEVEL: u8 = 7;

/// The fixed layout of a volume of `blocks` blocks: the superblocks in
/// blocks 0 and 1, then the two free-space maps (each `index_blocks`
/// index blocks, then `bitmap_blocks` bitmap blocks), then the blocks the
/// map hands out.
pub const Layout = struct {
    blocks: u64,
    bitmap_blocks: u32,
    index_blocks: u32,

    /// The layout of a volume of `blocks` blocks; `error.BadSize` outside
    /// `MIN_BLOCKS` to `MAX_BLOCKS`.
    pub fn of(blocks: u64) error{BadSize}!Layout {
        if (blocks < MIN_BLOCKS or blocks > MAX_BLOCKS) return error.BadSize;
        const bm = std.math.divCeil(u64, blocks, BITS_PER_BITMAP) catch unreachable;
        const ix = std.math.divCeil(u64, bm, PER_INDEX) catch unreachable;
        const l: Layout = .{ .blocks = blocks, .bitmap_blocks = @intCast(bm), .index_blocks = @intCast(ix) };
        if (l.dataStart() + 2 > blocks) return error.BadSize;
        return l;
    }

    /// Blocks in one map.
    pub fn regionBlocks(l: Layout) u64 {
        return @as(u64, l.index_blocks) + l.bitmap_blocks;
    }

    /// The first block of map `r` (0 or 1).
    pub fn regionStart(l: Layout, r: u1) u64 {
        return 2 + @as(u64, r) * l.regionBlocks();
    }

    /// Block number of index block `i` of free-space map `r`.
    pub fn indexBlock(l: Layout, r: u1, i: u32) u64 {
        return l.regionStart(r) + i;
    }

    /// Block number of bitmap block `i` of free-space map `r`.
    pub fn bitmapBlock(l: Layout, r: u1, i: u32) u64 {
        return l.regionStart(r) + l.index_blocks + i;
    }

    /// The first block the map hands out; those below are the fixed ones.
    pub fn dataStart(l: Layout) u64 {
        return 2 + 2 * l.regionBlocks();
    }
};

/// The pointer to a tree node: where it is, its checksum, and the level
/// it must have.
pub const Ptr = struct {
    block: u64,
    csum: u32,
};

/// A superblock as it is decoded: the volume's version and features, its
/// size, the generation of the commit it names, and where that commit's
/// tree and free-space map are. `F` gives each field's offset.
pub const Superblock = struct {
    version: u32 = VERSION,
    compat: u64 = 0,
    ro_compat: u64 = 0,
    incompat: u64 = 0,
    layout: Layout,
    /// The commit that wrote it; the newer of the two valid ones is the
    /// volume.
    generation: u64,
    /// Which of the two it is (it must be in block `SB_BLOCK[slot]`), and
    /// so which of the two free-space maps is the one of this commit.
    slot: u1,
    root: Ptr,
    root_level: u8,
    /// The next inode number to give out; every inode's is below it.
    next_ino: u64,
    /// Inodes in the tree.
    inodes: u64,
    /// Blocks marked in the free-space map (fixed ones included).
    used_blocks: u64,
    uuid: [16]u8,
    /// The key of the hash of names in directories (`direntHash`).
    hash_key: [16]u8,
    /// The checksums of this slot's index blocks.
    index_csums: [MAX_INDEX]u32,

    const F = struct {
        pub const magic = 0;
        pub const version = 8;
        pub const block_size = 12;
        pub const compat = 16;
        pub const ro_compat = 24;
        pub const incompat = 32;
        pub const blocks = 40;
        pub const generation = 48;
        pub const slot = 56;
        pub const root_level = 60;
        pub const root_block = 64;
        pub const root_csum = 72;
        pub const bitmap_blocks = 76;
        pub const index_blocks = 80;
        pub const next_ino = 88;
        pub const inodes = 96;
        pub const used_blocks = 104;
        pub const uuid = 112;
        pub const hash_key = 128;
        pub const reserved_end = SB_INDEX_AT;
    };
    pub const fields = F;

    /// The superblock as block 0 or 1 holds it, its own checksum included.
    pub fn encode(sb: *const Superblock, out: *[BLOCK]u8) void {
        @memset(out, 0);
        @memcpy(out[F.magic..][0..8], &MAGIC);
        put(u32, out, F.version, sb.version);
        put(u32, out, F.block_size, BLOCK);
        put(u64, out, F.compat, sb.compat);
        put(u64, out, F.ro_compat, sb.ro_compat);
        put(u64, out, F.incompat, sb.incompat);
        put(u64, out, F.blocks, sb.layout.blocks);
        put(u64, out, F.generation, sb.generation);
        put(u32, out, F.slot, sb.slot);
        out[F.root_level] = sb.root_level;
        put(u64, out, F.root_block, sb.root.block);
        put(u32, out, F.root_csum, sb.root.csum);
        put(u32, out, F.bitmap_blocks, sb.layout.bitmap_blocks);
        put(u32, out, F.index_blocks, sb.layout.index_blocks);
        put(u64, out, F.next_ino, sb.next_ino);
        put(u64, out, F.inodes, sb.inodes);
        put(u64, out, F.used_blocks, sb.used_blocks);
        @memcpy(out[F.uuid..][0..16], &sb.uuid);
        @memcpy(out[F.hash_key..][0..16], &sb.hash_key);
        for (sb.index_csums[0..sb.layout.index_blocks], 0..) |c, i| put(u32, out, SB_INDEX_AT + 4 * i, c);
        put(u32, out, SB_CSUM_AT, crc(out[0..SB_CSUM_AT]));
    }

    /// Whether this code may open a superblock with the version, block
    /// size and incompatible features of `in` (its checksum aside).
    fn opensHere(in: *const [BLOCK]u8) bool {
        return get(u32, in, F.version) == VERSION and get(u32, in, F.block_size) == BLOCK and
            get(u64, in, F.incompat) & ~KNOWN_INCOMPAT == 0;
    }

    /// What in a superblock keeps this code from opening it.
    pub const Refusal = struct {
        generation: u64,
        version: u32,
        block_size: u32,
        /// The incompatible features in it that this code does not know.
        unknown_incompat: u64,

        /// The refusal in words, into `buf` (cut short if it is short).
        pub fn describe(r: Refusal, buf: []u8) []const u8 {
            return std.fmt.bufPrint(buf, "superblock of generation {d}: version {d} (known: {d}), block size {d}, incompatible features 0x{x} not known here", .{ r.generation, r.version, VERSION, r.block_size, r.unknown_incompat }) catch buf;
        }
    };

    /// Of the superblock in `in`, if it is one of myfs with a right
    /// checksum that this code may not open (`error.Unsupported` from
    /// `decode`): what keeps it from opening. Its generation is read
    /// where version 1 has it.
    pub fn refusalOf(in: *const [BLOCK]u8) ?Refusal {
        if (!std.mem.eql(u8, in[F.magic..][0..8], &MAGIC)) return null;
        if (get(u32, in, SB_CSUM_AT) != crc(in[0..SB_CSUM_AT]) or opensHere(in)) return null;
        return .{
            .generation = get(u64, in, F.generation),
            .version = get(u32, in, F.version),
            .block_size = get(u32, in, F.block_size),
            .unknown_incompat = get(u64, in, F.incompat) & ~KNOWN_INCOMPAT,
        };
    }

    pub const DecodeError = error{
        /// Not a superblock of this filesystem at all.
        NotMyfs,
        /// One, but damaged or torn.
        Corrupt,
        /// A version or an incompatible feature this code does not know.
        Unsupported,
    };

    /// Decode the superblock read from block `SB_BLOCK[slot]`, checking
    /// its checksum and every field. `device_blocks`: the volume must fit.
    pub fn decode(in: *const [BLOCK]u8, slot: u1, device_blocks: u64) DecodeError!Superblock {
        var sb: Superblock = undefined;
        try decodeInto(in, slot, device_blocks, &sb);
        return sb;
    }

    /// `decode` into `out` (left as it was on an error): no copy of a
    /// superblock in the caller's frame, which matters on a kernel stack.
    pub fn decodeInto(in: *const [BLOCK]u8, slot: u1, device_blocks: u64, out: *Superblock) DecodeError!void {
        if (!std.mem.eql(u8, in[F.magic..][0..8], &MAGIC)) return error.NotMyfs;
        if (get(u32, in, SB_CSUM_AT) != crc(in[0..SB_CSUM_AT])) return error.Corrupt;
        if (!opensHere(in)) return error.Unsupported;
        const version = get(u32, in, F.version);
        const incompat = get(u64, in, F.incompat);
        const blocks = get(u64, in, F.blocks);
        if (blocks > device_blocks) return error.Corrupt;
        const layout = Layout.of(blocks) catch return error.Corrupt;
        if (get(u32, in, F.bitmap_blocks) != layout.bitmap_blocks or get(u32, in, F.index_blocks) != layout.index_blocks)
            return error.Corrupt;
        if (get(u32, in, F.slot) != slot) return error.Corrupt;
        const gen = get(u64, in, F.generation);
        // Generation `g` is written to slot `g % 2`: a superblock found in
        // the other slot was misdirected.
        if (gen == 0 or gen % 2 != slot) return error.Corrupt;
        const level = in[F.root_level];
        if (level > MAX_LEVEL) return error.Corrupt;
        for (in[F.root_level + 1 .. F.root_block]) |b| if (b != 0) return error.Corrupt;
        const root_block = get(u64, in, F.root_block);
        if (root_block < layout.dataStart() or root_block >= blocks) return error.Corrupt;
        const next_ino = get(u64, in, F.next_ino);
        const inodes = get(u64, in, F.inodes);
        const used = get(u64, in, F.used_blocks);
        if (next_ino <= ROOT_INO or next_ino > MAX_INO + 1 or inodes == 0 or inodes >= next_ino) return error.Corrupt;
        if (used < layout.dataStart() + 1 or used > blocks) return error.Corrupt;
        // What is not used must be zero, so that a later version can use it.
        for (in[F.index_blocks + 4 .. F.next_ino]) |b| if (b != 0) return error.Corrupt;
        for (in[F.hash_key + 16 .. F.reserved_end]) |b| if (b != 0) return error.Corrupt;
        for (in[SB_INDEX_AT + 4 * @as(usize, layout.index_blocks) .. SB_CSUM_AT]) |b| if (b != 0) return error.Corrupt;
        out.* = .{
            .version = version,
            .compat = get(u64, in, F.compat),
            .ro_compat = get(u64, in, F.ro_compat),
            .incompat = incompat,
            .layout = layout,
            .generation = gen,
            .slot = slot,
            .root = .{ .block = root_block, .csum = get(u32, in, F.root_csum) },
            .root_level = level,
            .next_ino = next_ino,
            .inodes = inodes,
            .used_blocks = used,
            .uuid = in[F.uuid..][0..16].*,
            .hash_key = in[F.hash_key..][0..16].*,
            .index_csums = @splat(0),
        };
        for (0..layout.index_blocks) |i| out.index_csums[i] = get(u32, in, SB_INDEX_AT + 4 * i);
    }
};

// The free-space map's index blocks. A bitmap block is bits alone: bit
// `i % 8` of byte `i / 8` of bitmap block `n` is block `n * BITS_PER_BITMAP + i`,
// set when the block is used. Its checksum is in its index block.

pub const INDEX_MAGIC: u32 = 0x5844_4e49; // "INDX"

/// The header of an index block of a free-space map: which of the two
/// maps, which block of it, and the commit that wrote it.
pub const IndexHeader = struct {
    region: u1,
    number: u32,
    generation: u64,
};

/// Write `h` at the start of an index block.
pub fn encodeIndexHeader(h: IndexHeader, out: *[BLOCK]u8) void {
    put(u32, out, 0, INDEX_MAGIC);
    put(u32, out, 4, h.region);
    put(u32, out, 8, h.number);
    put(u32, out, 12, 0);
    put(u64, out, 16, h.generation);
}

/// Check an index block's header against where it was read from. The
/// generation is not checked: an index block is rewritten only when a
/// bitmap block it covers changes.
pub fn checkIndexHeader(in: *const [BLOCK]u8, region: u1, number: u32, count: u32, gen: u64) Corrupt!void {
    if (get(u32, in, 0) != INDEX_MAGIC or get(u32, in, 4) != region or get(u32, in, 8) != number or get(u32, in, 12) != 0)
        return error.Corrupt;
    if (get(u64, in, 16) > gen) return error.Corrupt;
    // Past the checksums it holds, zero.
    for (in[INDEX_HEADER + 4 * @as(usize, count) ..]) |b| if (b != 0) return error.Corrupt;
}

// Tree nodes

pub const NODE_MAGIC: u32 = 0x444e_594d; // "MYND"
pub const NODE_HEADER = 32;
/// A leaf's item header: the key, then where its value is and its size.
pub const ITEM_SIZE = Key.SIZE + 4;
/// An internal node's entry: the key, the child's block and checksum.
pub const CHILD_SIZE = Key.SIZE + 12;
/// Room in a node for items or children.
pub const NODE_ROOM = BLOCK - NODE_HEADER;
pub const MAX_CHILDREN = NODE_ROOM / CHILD_SIZE;

/// The header of a tree node: its level (0: a leaf), how many items or
/// children it holds, the commit that wrote it, and its own block number
/// (so that a node read from the wrong place is caught).
pub const NodeHeader = struct {
    level: u8,
    count: u16,
    generation: u64,
    block: u64,

    const F = struct {
        const magic = 0;
        const level = 4;
        const pad = 5;
        const count = 6;
        const generation = 8;
        const block = 16;
        const reserved = 24;
    };

    /// Write `h` at the start of a node block.
    pub fn encode(h: NodeHeader, out: *[BLOCK]u8) void {
        put(u32, out, F.magic, NODE_MAGIC);
        out[F.level] = h.level;
        out[F.pad] = 0;
        put(u16, out, F.count, h.count);
        put(u64, out, F.generation, h.generation);
        put(u64, out, F.block, h.block);
        put(u64, out, F.reserved, 0);
    }

    /// The header of the node read from `block`, which its parent says has
    /// level `level` and is from no later than `gen`.
    pub fn decode(in: *const [BLOCK]u8, block: u64, level: u8, gen: u64) Corrupt!NodeHeader {
        if (get(u32, in, F.magic) != NODE_MAGIC) return error.Corrupt;
        if (in[F.level] != level or in[F.pad] != 0 or get(u64, in, F.reserved) != 0) return error.Corrupt;
        if (get(u64, in, F.block) != block) return error.Corrupt;
        const g = get(u64, in, F.generation);
        if (g == 0 or g > gen) return error.Corrupt;
        const count = get(u16, in, F.count);
        const room: usize = if (level == 0) NODE_ROOM / ITEM_SIZE else MAX_CHILDREN;
        if (count > room) return error.Corrupt;
        return .{ .level = level, .count = count, .generation = g, .block = block };
    }
};

// Items

/// The root directory's inode number. 0 is never an inode.
pub const ROOT_INO: u64 = 1;
/// Largest inode number (keys of later kinds could use the rest).
pub const MAX_INO: u64 = (1 << 63) - 1;
/// The key's inode number of the orphan list's items: 0, never an inode,
/// so the list sorts before everything else and is found in one search.
pub const ORPHAN_LIST_INO: u64 = 0;

/// File types, with Linux's (and every Unix's) `S_IFMT` values, which the
/// mode holds as it is.
pub const S_IFMT: u32 = 0o170000;
pub const S_IFSOCK: u32 = 0o140000;
pub const S_IFLNK: u32 = 0o120000;
pub const S_IFREG: u32 = 0o100000;
pub const S_IFBLK: u32 = 0o060000;
pub const S_IFDIR: u32 = 0o040000;
pub const S_IFCHR: u32 = 0o020000;
pub const S_IFIFO: u32 = 0o010000;
/// Permission bits, set-id and sticky.
pub const PERM_MASK: u32 = 0o7777;

/// What an inode is, as its mode's `S_IFMT` bits say.
pub const FileType = enum {
    file,
    directory,
    symlink,
    fifo,
    char_device,
    block_device,
    socket,

    /// The type a mode's `S_IFMT` bits name; null for none of them.
    pub fn ofMode(mode: u32) ?FileType {
        return switch (mode & S_IFMT) {
            S_IFREG => .file,
            S_IFDIR => .directory,
            S_IFLNK => .symlink,
            S_IFIFO => .fifo,
            S_IFCHR => .char_device,
            S_IFBLK => .block_device,
            S_IFSOCK => .socket,
            else => null,
        };
    }

    /// The `S_IFMT` bits of type `t`.
    pub fn modeBits(t: FileType) u32 {
        return switch (t) {
            .file => S_IFREG,
            .directory => S_IFDIR,
            .symlink => S_IFLNK,
            .fifo => S_IFIFO,
            .char_device => S_IFCHR,
            .block_device => S_IFBLK,
            .socket => S_IFSOCK,
        };
    }

    /// `d_type`, as `getdents64` reports it; also what a directory entry
    /// stores.
    pub fn dtype(t: FileType) u8 {
        return switch (t) {
            .fifo => 1,
            .char_device => 2,
            .directory => 4,
            .block_device => 6,
            .file => 8,
            .symlink => 10,
            .socket => 12,
        };
    }

    /// The type a directory entry's `d_type` byte names; null for none.
    pub fn ofDtype(d: u8) ?FileType {
        return switch (d) {
            1 => .fifo,
            2 => .char_device,
            4 => .directory,
            6 => .block_device,
            8 => .file,
            10 => .symlink,
            12 => .socket,
            else => null,
        };
    }

    /// Whether it has data blocks (a file, or a link's target).
    pub fn hasData(t: FileType) bool {
        return t == .file or t == .symlink;
    }
};

/// A time: seconds since 1970 (negative before) and nanoseconds.
pub const Time = struct {
    sec: i64 = 0,
    nsec: u32 = 0,

    /// Whether two times are the same to the nanosecond.
    pub fn eql(a: Time, b: Time) bool {
        return a.sec == b.sec and a.nsec == b.nsec;
    }
};

/// Most names a file can have (ext4's `EXT4_LINK_MAX`).
pub const LINK_MAX: u32 = 65000;
/// Most bytes a file can hold: Linux's `MAX_LFS_FILESIZE` on 64 bits.
pub const MAX_FILE_SIZE: u64 = std.math.maxInt(i64);
/// Longest name in a directory.
pub const NAME_MAX = 255;
/// Longest target of a symbolic link (Linux's `PATH_MAX` less the NUL).
pub const SYMLINK_MAX = 4095;
/// Longest target kept in the tree, in an item of kind `link_target`; a
/// longer one is the link's data, in a block. As long as the longest
/// name: the item is then no larger than the largest directory entry, so
/// a leaf holds no fewer items than it could before. (ext4 keeps a target
/// of up to 59 bytes in the inode, XFS and btrfs what fits in theirs.)
pub const INLINE_LINK_MAX = 255;

/// An inode flag: the directory is opaque, so that a layer below the one
/// it is in is not looked into under it (a directory made where one of a
/// lower layer was removed). Only on a directory; under
/// `INCOMPAT_WHITEOUTS`.
pub const INODE_OPAQUE: u32 = 1 << 0;
/// The inode flags this code knows; any other bit is damage.
pub const KNOWN_INODE_FLAGS: u32 = INODE_OPAQUE;

/// An inode as it is stored in the tree's inode item: mode, owner,
/// links, size, times and flags.
pub const Inode = struct {
    mode: u32,
    uid: u32 = 0,
    gid: u32 = 0,
    nlink: u32,
    size: u64 = 0,
    /// Data blocks the file holds: the sum of its extents' lengths. 0 for
    /// a symbolic link whose target is in the tree (`Kind.link_target`).
    blocks: u64 = 0,
    atime: Time = .{},
    mtime: Time = .{},
    ctime: Time = .{},
    /// When it was made (`statx`'s `stx_btime`).
    btime: Time = .{},
    /// A device's number, for character and block devices.
    rdev: u64 = 0,
    /// A directory's parent (the root's is itself); 0 for others.
    parent: u64 = 0,
    flags: u32 = 0,

    pub const SIZE = 104;

    /// What the inode is (its mode was checked when it was made or read).
    pub fn fileType(i: Inode) FileType {
        return FileType.ofMode(i.mode).?; // checked when decoded or made
    }

    /// Whether it is an opaque directory (`INODE_OPAQUE`).
    pub fn isOpaque(i: *const Inode) bool {
        return i.flags & INODE_OPAQUE != 0;
    }

    /// The inode as its item holds it: `SIZE` bytes.
    pub fn encode(i: Inode, out: *[SIZE]u8) void {
        put(u32, out, 0, i.mode);
        put(u32, out, 4, i.uid);
        put(u32, out, 8, i.gid);
        put(u32, out, 12, i.nlink);
        put(u64, out, 16, i.size);
        put(u64, out, 24, i.blocks);
        inline for (.{ "atime", "mtime", "ctime", "btime" }, 0..) |f, n| {
            put(i64, out, 32 + 8 * n, @field(i, f).sec);
            put(u32, out, 64 + 4 * n, @field(i, f).nsec);
        }
        put(u64, out, 80, i.rdev);
        put(u64, out, 88, i.parent);
        put(u32, out, 96, i.flags);
        put(u32, out, 100, 0);
    }

    /// Decode an inode item's value, checking what can be checked of one
    /// inode alone.
    pub fn decode(in: []const u8) Corrupt!Inode {
        var i: Inode = undefined;
        try decodeInto(in, &i);
        return i;
    }

    /// `decode` into `out` (left as it was if it fails): no inode copied
    /// through the caller's frame.
    pub fn decodeInto(in: []const u8, out: *Inode) Corrupt!void {
        if (in.len != SIZE) return error.Corrupt;
        var i: Inode = .{
            .mode = get(u32, in, 0),
            .uid = get(u32, in, 4),
            .gid = get(u32, in, 8),
            .nlink = get(u32, in, 12),
            .size = get(u64, in, 16),
            .blocks = get(u64, in, 24),
            .rdev = get(u64, in, 80),
            .parent = get(u64, in, 88),
            .flags = get(u32, in, 96),
        };
        inline for (.{ "atime", "mtime", "ctime", "btime" }, 0..) |f, n| {
            @field(i, f) = .{ .sec = get(i64, in, 32 + 8 * n), .nsec = get(u32, in, 64 + 4 * n) };
            if (@field(i, f).nsec >= std.time.ns_per_s) return error.Corrupt;
        }
        if (get(u32, in, 100) != 0 or i.flags & ~KNOWN_INODE_FLAGS != 0) return error.Corrupt;
        if (i.mode & ~(S_IFMT | PERM_MASK) != 0) return error.Corrupt;
        const t = FileType.ofMode(i.mode) orelse return error.Corrupt;
        // Opaque: a directory's flag alone.
        if (i.flags & INODE_OPAQUE != 0 and t != .directory) return error.Corrupt;
        // No names: only a file on the orphan list (a directory never is).
        if (i.nlink == 0 and t == .directory) return error.Corrupt;
        if (i.size > MAX_FILE_SIZE) return error.Corrupt;
        switch (t) {
            .directory => if (i.parent == 0 or i.blocks != 0 or i.rdev != 0 or i.nlink < 2) return error.Corrupt,
            .file => if (i.parent != 0 or i.rdev != 0 or i.nlink > LINK_MAX) return error.Corrupt,
            .symlink => if (i.parent != 0 or i.rdev != 0 or i.size == 0 or i.size > SYMLINK_MAX or i.nlink > LINK_MAX)
                return error.Corrupt,
            .char_device, .block_device => if (i.parent != 0 or i.size != 0 or i.blocks != 0 or i.nlink > LINK_MAX)
                return error.Corrupt,
            .fifo, .socket => if (i.parent != 0 or i.size != 0 or i.blocks != 0 or i.rdev != 0 or i.nlink > LINK_MAX)
                return error.Corrupt,
        }
        if (t.hasData()) {
            // Never more blocks than the size covers.
            if (i.blocks > blocksFor(i.size)) return error.Corrupt;
        }
        out.* = i;
    }
};

/// File blocks needed for `size` bytes.
pub fn blocksFor(size: u64) u64 {
    return size / BLOCK + @intFromBool(size % BLOCK != 0);
}

/// A name a directory may hold: 1 to 255 bytes, no slash or NUL, not "."
/// or "..". Any other bytes are allowed, as on Linux.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_MAX) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}

/// A directory entry's position within its directory: the top 47 bits of
/// a keyed hash of its name, then 15 bits that tell apart names with the
/// same 47 bits (the first one free when it was made). Below 2^62, so it
/// can be a `readdir` cookie as it is.
pub const POS_BITS = 15;
pub const POS_SLOTS: u64 = 1 << POS_BITS;

/// SipHash-2-4 of `name` under the volume's `key`. Keyed so that whoever
/// chooses names cannot choose ones that collide (bcachefs's default for
/// the same reason); the 47 bits kept make collisions rare even so.
pub fn direntHash(key: *const [16]u8, name: []const u8) u64 {
    return (sipHash24(key, name) >> 17) << POS_BITS;
}

/// SipHash-2-4 with a 64-bit result (Aumasson and Bernstein), the same
/// as `std.crypto.auth.siphash.SipHash64(2, 4)` (a host test compares
/// them), written out with four words of state: the standard library's
/// takes kilobytes of a kernel stack in a Debug build, and a lookup of a
/// name runs deep under a system call.
pub fn sipHash24(key: *const [16]u8, msg: []const u8) u64 {
    const k0 = std.mem.readInt(u64, key[0..8], .little);
    const k1 = std.mem.readInt(u64, key[8..16], .little);
    var s: [4]u64 = .{ k0 ^ 0x736f6d6570736575, k1 ^ 0x646f72616e646f6d, k0 ^ 0x6c7967656e657261, k1 ^ 0x7465646279746573 };
    var at: usize = 0;
    while (at + 8 <= msg.len) : (at += 8) sipCompress(&s, std.mem.readInt(u64, msg[at..][0..8], .little));
    var last: u64 = @as(u64, @truncate(msg.len)) << 56;
    for (msg[at..], 0..) |b, i| last |= @as(u64, b) << @intCast(8 * i);
    sipCompress(&s, last);
    s[2] ^= 0xff;
    for (0..4) |_| sipRound(&s);
    return s[0] ^ s[1] ^ s[2] ^ s[3];
}

fn sipCompress(s: *[4]u64, m: u64) void {
    s[3] ^= m;
    sipRound(s);
    sipRound(s);
    s[0] ^= m;
}

fn sipRound(s: *[4]u64) void {
    s[0] +%= s[1];
    s[1] = std.math.rotl(u64, s[1], 13) ^ s[0];
    s[0] = std.math.rotl(u64, s[0], 32);
    s[2] +%= s[3];
    s[3] = std.math.rotl(u64, s[3], 16) ^ s[2];
    s[0] +%= s[3];
    s[3] = std.math.rotl(u64, s[3], 21) ^ s[0];
    s[2] +%= s[1];
    s[1] = std.math.rotl(u64, s[1], 17) ^ s[2];
    s[2] = std.math.rotl(u64, s[2], 32);
}

/// The `d_type` of a whiteout (BSD's and Linux's `DT_WHT`): an entry that
/// names no inode, under `INCOMPAT_WHITEOUTS`.
pub const DT_WHT: u8 = 14;

/// A directory entry: the inode it names, its type and its name; or a
/// whiteout, which names no inode (`ino` 0) and is stored with the type
/// `DT_WHT`. Decoded, a whiteout's `type` is what it shows as where
/// whiteouts mean nothing (myfs mounted alone): a character device, as
/// Linux shows overlayfs's whiteouts (device 0/0) in an upper directory.
pub const Dirent = struct {
    ino: u64,
    type: FileType,
    /// Within the value it was decoded from.
    name: []const u8,
    whiteout: bool = false,

    pub const HEADER = 10;
    /// What a whiteout shows as.
    pub const WHITEOUT_TYPE: FileType = .char_device;

    /// The bytes an entry with a name of `name_len` bytes takes.
    pub fn size(name_len: usize) usize {
        return HEADER + name_len;
    }

    /// The entry as its item holds it: `size(name.len)` bytes of `out`.
    pub fn encode(d: Dirent, out: []u8) void {
        put(u64, out, 0, if (d.whiteout) 0 else d.ino);
        out[8] = if (d.whiteout) DT_WHT else d.type.dtype();
        out[9] = @intCast(d.name.len);
        @memcpy(out[HEADER..][0..d.name.len], d.name);
    }

    /// Decode the value of the entry at position `pos`, checking that the
    /// name is valid and that its hash under `key` is the position's. A
    /// whiteout must name inode 0 (whether the volume may have one at all
    /// is the superblock's, checked by `check`).
    pub fn decode(in: []const u8, key: *const [16]u8, pos: u64) Corrupt!Dirent {
        if (in.len < HEADER) return error.Corrupt;
        const len = in[9];
        if (in.len != HEADER + @as(usize, len)) return error.Corrupt;
        const whiteout = in[8] == DT_WHT;
        const d: Dirent = .{
            .ino = get(u64, in, 0),
            .type = if (whiteout) WHITEOUT_TYPE else FileType.ofDtype(in[8]) orelse return error.Corrupt,
            .name = in[HEADER..],
            .whiteout = whiteout,
        };
        if (!validName(d.name)) return error.Corrupt;
        if (whiteout) {
            if (d.ino != 0) return error.Corrupt;
        } else if (d.ino <= ROOT_INO or d.ino > MAX_INO) return error.Corrupt;
        if (pos >> 62 != 0 or pos & ~(POS_SLOTS - 1) != direntHash(key, d.name)) return error.Corrupt;
        return d;
    }
};

/// Most blocks one extent covers (256 KiB), which keeps its value, with a
/// checksum for each block, to a size that leaves several in a leaf.
pub const MAX_EXTENT: u32 = 64;

/// A run of a file's blocks, contiguous in the file and on the disk, with
/// each block's checksum: the parent of a data block is the extent that
/// points to it.
pub const Extent = struct {
    /// The first disk block.
    start: u64,
    count: u32,
    flags: u32 = 0,
    csums: [MAX_EXTENT]u32 = undefined,

    pub const HEADER = 16;

    /// The bytes an extent of `count` blocks takes (a checksum per block).
    pub fn size(count: u32) usize {
        return HEADER + 4 * @as(usize, count);
    }

    /// The extent as its item holds it: `size(count)` bytes of `out`.
    pub fn encode(e: *const Extent, out: []u8) void {
        put(u64, out, 0, e.start);
        put(u32, out, 8, e.count);
        put(u32, out, 12, e.flags);
        for (e.csums[0..e.count], 0..) |c, i| put(u32, out, HEADER + 4 * i, c);
    }

    /// Decode an extent's value, which must start at file block `fblock`
    /// and lie on the volume's handed-out blocks (`data_start ..
    /// blocks`).
    pub fn decode(in: []const u8, fblock: u64, data_start: u64, blocks: u64, out: *Extent) Corrupt!void {
        if (in.len < HEADER) return error.Corrupt;
        const count = get(u32, in, 8);
        if (count == 0 or count > MAX_EXTENT or in.len != size(count)) return error.Corrupt;
        const start = get(u64, in, 0);
        const end = std.math.add(u64, start, count) catch return error.Corrupt;
        if (start < data_start or end > blocks) return error.Corrupt;
        const fend = std.math.add(u64, fblock, count) catch return error.Corrupt;
        if (fend > blocksFor(MAX_FILE_SIZE)) return error.Corrupt;
        if (get(u32, in, 12) != 0) return error.Corrupt;
        out.start = start;
        out.count = count;
        out.flags = 0;
        for (0..count) |i| out.csums[i] = get(u32, in, HEADER + 4 * i);
    }
};

/// Write `v` little-endian at offset `at` of `b`.
pub fn put(comptime T: type, b: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
}

/// Read a little-endian `T` at offset `at` of `b`.
pub fn get(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}
