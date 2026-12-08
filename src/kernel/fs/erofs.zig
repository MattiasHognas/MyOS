//! EROFS, read: the read-only image format that is to hold the system
//! (`docs/design-beyond-linux.md`, decision 3: the system image on two
//! partitions, A and B), checked as it is read.
//!
//! The reference is the format's own header, `fs/erofs/erofs_fs.h` of the
//! Linux tree (MIT licensed), and `Documentation/filesystems/erofs.rst`;
//! where they leave room, what Linux's reader does. An image is a
//! superblock at byte 1024, inodes in 32-byte slots from the block
//! `meta_blkaddr` (an inode's number, its nid, is its slot), and data in
//! whole blocks. An inode is 32 bytes (compact) or 64 (extended), followed
//! by its extended attributes, which are skipped here (their size moves
//! what follows), and then by what its data layout keeps there: the last
//! piece of its data (flat-inline, "tail packing"), or the table of its
//! chunks (chunk-based). A directory's data is blocks of 12-byte entries
//! followed by their names, sorted, so that a name is found by binary
//! search, first among the blocks and then in one.
//!
//! Read here: compact and extended inodes; the layouts flat-plain,
//! flat-inline and chunk-based (a block map or chunk indexes, holes as
//! zeros), and the compressed layouts with LZ4 (below); regular files,
//! directories, symbolic links, devices, FIFOs and sockets; modes,
//! owners, groups, times, link counts and device numbers. Refused: images
//! on several devices, the 48-bit layout and compressed metadata, and of
//! compressed files other algorithms than LZ4, fragments (a file's tail,
//! or all of it, in the packed inode), the extent records of
//! `compressed_full` and logical clusters larger than a block
//! (`error.Unsupported`: the inode is there, its data is not read); a
//! compressed directory; and incompatible features this reader does not
//! know (`error.UnknownFeature`).
//!
//! Compressed files (`compressed_full` and `compressed_compact`). EROFS
//! compresses to a fixed size: a file's data is cut into extents of any
//! length, each compressed into a physical cluster (pcluster) of whole
//! blocks, one block unless the image has big pclusters. An extent starts
//! anywhere; its place is found through the logical clusters (lclusters),
//! one a block of the file, each with an index: HEAD (an extent starts in
//! it, at `clusterofs`, and its pcluster is at `blkaddr`; HEAD1 and HEAD2
//! say which of two algorithms, PLAIN that it is stored uncompressed),
//! or NONHEAD (none starts in it; `delta0` lclusters back is the one its
//! extent started in, or nearer one to look at again). With big pclusters
//! the first NONHEAD after a HEAD holds the pcluster's size in blocks
//! instead (`CBLKCNT`). The indexes follow the inode, its attributes and
//! an 8-byte map header (at the next multiple of 8): 8 bytes each with 8
//! more before them (`compressed_full`), or packed (`compressed_compact`):
//! two to 8 bytes, or 16 to 32 bytes, each 16 or 14 bits of type and
//! `clusterofs` or delta, the pack's first block number in its last four
//! bytes, a HEAD's block counted on from it. With "ztailpacking" the last
//! extent's pcluster is inline after the indexes; and an LZ4 pcluster has
//! its zero padding in front (`LZ4_0PADDING`), so that it ends at the
//! pcluster's end. Where the format's documentation leaves room, this
//! reads as Linux's reader and erofs-utils' do.
//!
//! A read of a compressed file finds the extent of each byte it wants
//! (`mapAt`: the lcluster's index, and back to its HEAD), and decodes the
//! extent from its start up to the last byte wanted, no further (LZ4,
//! `lz4.zig`, through a 64 KiB window: a pcluster that decodes to
//! megabytes is never held whole). The stream is kept, so the next read
//! of the same extent goes on where the last stopped, as a file's pages
//! are filled one after another; a read before the window's start
//! decodes again from the extent's start. A PLAIN extent is copied. An
//! LZ4 stream that does not make sense, an index or pcluster off the
//! volume, a delta leading nowhere, a block count of 0: `error.Damaged`.
//! LZ4 has no checksum: a damaged byte that leaves a stream that decodes
//! gives other bytes, on Linux as here.
//!
//! Everything read from the disk is untrusted. The superblock is checked
//! before anything else is read, with its checksum where it says it has
//! one; every inode number, block number and byte position is checked
//! against the volume (whose size was checked against the device) with
//! checked arithmetic before it is read; every directory block's entries
//! and names are checked before they are used; every loop is bounded by a
//! size that was checked. Nothing is ever asked of the device outside the
//! volume. A path walk only goes down as far as the path is long, so a
//! directory that names an ancestor of its own cannot make it go round.
//!
//! What is kept between calls: one block (up to 4 KiB) of the volume, the
//! last one read through it (the disk's cache is not this file's: in the
//! kernel the blocks come from the page cache, `erofsfs.zig`), and the
//! LZ4 stream decoded last with its 64 KiB window. Whole blocks of a
//! file's data go straight into the caller's buffer.
//!
//! The caller keeps one call at a time on a volume (the kernel's
//! `erofsfs.zig` has a mutex around it). No kernel dependencies, so it is
//! tested on the host (`tests/host/erofs_test.zig`), against images that
//! `tools/mkerofs` makes, and Linux's `mkfs.erofs` and composefs's
//! `mkcomposefs` where the host has them.

const std = @import("std");
/// The LZ4 decoder compressed files are read with (here so that tests
/// reach it through this module).
pub const lz4 = @import("lz4.zig");

/// Where the superblock starts on the volume.
pub const SUPER_OFFSET = 1024;
pub const MAGIC: u32 = 0xE0F5_E1E2;
/// The smallest and largest blocks read: 512 bytes to a page, as Linux.
pub const MIN_BLOCK = 512;
pub const MAX_BLOCK = 4096;
/// An inode's slot: the unit of inode numbers.
pub const SLOT = 32;
pub const COMPACT_SIZE = 32;
pub const EXTENDED_SIZE = 64;
pub const DIRENT_SIZE = 12;
pub const NAME_MAX = 255;
/// The longest symbolic link (Linux's `PATH_MAX`, less its terminator).
pub const MAX_LINK = 4095;
/// A block address that is no block: a hole.
pub const NULL_ADDR: u32 = 0xFFFF_FFFF;
/// The superblock's size without extension slots, and the size of one.
pub const SB_SIZE = 128;
pub const SB_EXTSLOT = 16;
/// The seed of the superblock's checksum: CRC-32C's initial value run
/// over the magic and a checksum of zero, which the sum leaves out.
pub const CHECKSUM_SEED: u32 = 0x5045_B54A;

/// Where the superblock's fields are, from its start.
pub const sb = struct {
    pub const magic = 0;
    pub const checksum = 4;
    pub const feature_compat = 8;
    pub const blkszbits = 12;
    pub const extslots = 13;
    pub const root_nid = 14;
    pub const inos = 16;
    pub const epoch = 24;
    pub const fixed_nsec = 32;
    pub const blocks = 36;
    pub const meta_blkaddr = 40;
    pub const xattr_blkaddr = 44;
    pub const uuid = 48;
    pub const volume_name = 64;
    pub const feature_incompat = 80;
    pub const compr = 84;
    pub const extra_devices = 86;
    pub const devt_slotoff = 88;
    pub const dirblkbits = 90;
    pub const build_time = 108;
};

/// Features an image may have that a reader may ignore.
pub const compat = struct {
    pub const SB_CHKSUM: u32 = 0x01;
    /// Compact inodes have a time of their own (from the superblock's
    /// epoch); without it they all have the epoch.
    pub const MTIME: u32 = 0x02;
    pub const XATTR_FILTER: u32 = 0x04;
    pub const SHARED_EA_IN_METABOX: u32 = 0x08;
    pub const PLAIN_XATTR_PFX: u32 = 0x10;
    pub const ISHARE_XATTRS: u32 = 0x20;
};

/// Features a reader must know to read the image at all.
pub const incompat = struct {
    /// An LZ4 pcluster's zero padding is in front of its data.
    pub const LZ4_0PADDING: u32 = 0x01;
    /// The superblock's `compr` is a map of the algorithms the image uses
    /// (with their settings after the superblock), not LZ4's longest
    /// distance; also big pclusters.
    pub const COMPR_CFGS: u32 = 0x02;
    pub const CHUNKED_FILE: u32 = 0x04;
    /// Extra devices (none are read: `extra_devices` must be 0); also the
    /// second compression head.
    pub const DEVICE_TABLE: u32 = 0x08;
    pub const ZTAILPACKING: u32 = 0x10;
    /// Fragments (refused file by file), or deduplicated extents.
    pub const FRAGMENTS: u32 = 0x20;
    pub const XATTR_PREFIXES: u32 = 0x40;
    pub const BIT48: u32 = 0x80;
    pub const METABOX: u32 = 0x100;
    /// Every feature the format defines today.
    pub const ALL: u32 = (METABOX << 1) - 1;
    /// What is refused although known: the 48-bit layout and metadata in
    /// a (compressed) inode of its own.
    pub const REFUSED: u32 = BIT48 | METABOX;
};

/// An inode's data layout (bits 1-3 of `i_format`).
pub const Layout = enum(u3) {
    flat_plain = 0,
    compressed_full = 1,
    flat_inline = 2,
    compressed_compact = 3,
    chunk_based = 4,
    _,
};

/// Bits of `i_format`.
pub const format = struct {
    pub const EXTENDED: u16 = 0x01;
    pub const LAYOUT_SHIFT = 1;
    /// A compact inode of what is not a directory has one name, and its
    /// link-count field is the high bits of its first block; for a
    /// directory, "." is not among its entries.
    pub const NLINK_1: u16 = 0x10;
    pub const ALL: u16 = 0x1F;
};

/// The chunk format of a chunk-based inode (its `i_u`).
pub const chunk = struct {
    pub const BITS_MASK: u16 = 0x1F;
    /// Chunk indexes of 8 bytes, not a map of 4-byte block addresses.
    pub const INDEXES: u16 = 0x20;
    pub const BIT48: u16 = 0x40;
    pub const ALL: u16 = 0x7F;
};

/// Compressed files: the map header, the lcluster indexes.
pub const z = struct {
    /// The map header: 8 bytes at the first multiple of 8 after the inode
    /// and its attributes. Byte 0: the fragment's offset (4 bytes), or
    /// at byte 2 the inline pcluster's size; then `h_advise`, the
    /// algorithms of HEAD1 (low four bits) and HEAD2, and the lcluster
    /// size as bits above the block's (bit 7: the whole file is a
    /// fragment).
    pub const HEADER_SIZE = 8;
    pub const h = struct {
        pub const idata_size = 2;
        pub const advise = 4;
        pub const algorithms = 6;
        pub const clusterbits = 7;
    };
    pub const FRAGMENT_INODE: u8 = 0x80;
    /// `h_advise`'s bits.
    pub const advise = struct {
        /// `compressed_compact`: packs of 16 indexes in 32 bytes between
        /// packs of two in 8.
        pub const COMPACTED_2B: u16 = 0x01;
        /// `compressed_full`: extent records instead of indexes.
        pub const EXTENTS: u16 = 0x01;
        /// Big pclusters, for HEAD1 and for HEAD2 and PLAIN.
        pub const BIG_PCLUSTER_1: u16 = 0x02;
        pub const BIG_PCLUSTER_2: u16 = 0x04;
        /// The last extent's pcluster inline after the indexes.
        pub const INLINE_PCLUSTER: u16 = 0x08;
        /// A PLAIN pcluster's bytes turned round to start at the extent's
        /// place in its block.
        pub const INTERLACED_PCLUSTER: u16 = 0x10;
        pub const FRAGMENT_PCLUSTER: u16 = 0x20;
    };
    /// An lcluster's type (an index's low two bits).
    pub const PLAIN: u2 = 0;
    pub const HEAD1: u2 = 1;
    pub const NONHEAD: u2 = 2;
    pub const HEAD2: u2 = 3;
    /// A full index's advise: a HEAD whose extent is part of what its
    /// pcluster decodes to.
    pub const PARTIAL_REF: u16 = 1 << 15;
    /// In a NONHEAD's delta0: the pcluster's size in blocks.
    pub const D0_CBLKCNT: u16 = 1 << 11;
    pub const INDEX_SIZE = 8;
    pub const ALG_LZ4: u4 = 0;
    /// The largest pcluster and extent Linux reads.
    pub const PCLUSTER_MAX: u64 = 1 << 20;
    pub const DECODED_MAX: u64 = 12 << 20;
};

/// Directory entries' file types (Linux's `FT_*`).
pub const ft = struct {
    pub const UNKNOWN = 0;
    pub const REG = 1;
    pub const DIR = 2;
    pub const CHRDEV = 3;
    pub const BLKDEV = 4;
    pub const FIFO = 5;
    pub const SOCK = 6;
    pub const SYMLINK = 7;
};

/// The file-type bits of a mode.
pub const S = struct {
    pub const IFMT: u16 = 0o170000;
    pub const IFSOCK: u16 = 0o140000;
    pub const IFLNK: u16 = 0o120000;
    pub const IFREG: u16 = 0o100000;
    pub const IFBLK: u16 = 0o060000;
    pub const IFDIR: u16 = 0o040000;
    pub const IFCHR: u16 = 0o020000;
    pub const IFIFO: u16 = 0o010000;
};

/// The disk under a volume: what it reads with, as for FAT32
/// (`fat32.Disk`). `read` reads `count` blocks from `lba` into `buf`
/// (exactly their size); any failure is `error.Io`.
pub const Disk = struct {
    ctx: *const anyopaque,
    block_size: u32,
    blocks: u64,
    read: *const fn (ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void,
};

/// Why a volume is not opened.
pub const OpenError = error{
    /// The device failed a read.
    Io,
    /// No EROFS superblock: no magic, or a device too small for one.
    NotErofs,
    /// A superblock whose fields do not make sense, or whose root is no
    /// directory.
    BadSuperblock,
    /// The superblock says it has a checksum, and it is not that.
    BadChecksum,
    /// An incompatible feature the format did not have when this was
    /// written: the image cannot be read without knowing it.
    UnknownFeature,
    /// Known, but not read here: blocks of another size than 512 to 4096
    /// bytes or smaller than the device's, directory blocks of their own
    /// size, extra devices, the 48-bit layout, compressed metadata.
    Unsupported,
    /// The volume is larger than the device it is on.
    DeviceTooSmall,
};

/// Why a file or directory cannot be read.
pub const Error = error{
    /// The device failed a read.
    Io,
    /// What is on the disk does not make sense: an inode or block off the
    /// volume, a field out of range, a directory block whose entries or
    /// names are out of order or out of place, a compressed file's
    /// indexes or data that do not.
    Damaged,
    /// An inode format or chunk format this reader does not know, or a
    /// compressed file in a form it does not read.
    Unsupported,
    NotFound,
    /// A part of the path that has to be a directory is not one.
    NotDirectory,
    /// A name longer than a name can be, or than the caller's buffer.
    NameTooLong,
};

/// What an inode is.
pub const Kind = enum { file, directory, symlink, char_device, block_device, fifo, socket };

/// An inode, read and checked.
pub const Inode = struct {
    nid: u64,
    kind: Kind,
    /// Its whole mode: the type and the permission bits.
    mode: u16,
    uid: u32,
    gid: u32,
    nlink: u32,
    size: u64,
    /// Nanoseconds since 1970: the one time EROFS keeps (Linux gives it as
    /// the access and change time too).
    mtime: i64,
    /// A device's number as the inode keeps it (Linux's `new_encode_dev`).
    rdev: u32,
    layout: Layout,
    extended: bool,
    /// The first block of its data (flat layouts), or `NO_BLOCK`.
    start: u64,
    /// Where on the volume what follows the inode and its extended
    /// attributes starts: its inline tail, or its table of chunks.
    data_at: u64,
    /// Chunk-based: a chunk is `1 << chunk_bits` bytes; each entry of its
    /// table `chunk_unit` bytes (4: a block map; 8: chunk indexes).
    chunk_bits: u6,
    chunk_unit: u8,

    pub const NO_BLOCK = std.math.maxInt(u64);

    /// A device's major number.
    pub fn major(i: *const Inode) u32 {
        return (i.rdev & 0xFFF00) >> 8;
    }

    /// A device's minor number.
    pub fn minor(i: *const Inode) u32 {
        return (i.rdev & 0xFF) | ((i.rdev >> 12) & 0xFFF00);
    }

    /// The permission bits (with set-user-ID, set-group-ID and sticky).
    pub fn permissions(i: *const Inode) u16 {
        return i.mode & 0o7777;
    }
};

/// A directory entry as a listing gives it.
pub const DirEntry = struct {
    /// In the caller's buffer.
    name: []const u8,
    nid: u64,
    /// One of `ft`.
    file_type: u8,
};

/// Where a block of a file's data is.
const Place = union(enum) {
    /// No block: zeros.
    hole,
    /// A whole block of the volume.
    block: u64,
    /// The inline tail, at this byte of the volume.
    tail: u64,
};

/// The most blocks read straight into a caller's buffer in one request.
const MAX_RUN: u64 = 256;

/// What a compressed file's map header says.
const ZFile = struct {
    /// Where the map header is on the volume.
    header: u64,
    advise: u16,
    /// The algorithms of HEAD1 and HEAD2 lclusters.
    algorithms: [2]u4,
    /// The inline pcluster's size, or 0.
    idata: u16,
    /// Lclusters (blocks) of the file.
    count: u64,
    /// With an inline pcluster: its extent's HEAD, and where it is.
    tail_lcn: ?u64,
    tail_at: u64,
};

/// An lcluster's index, read.
const Lcluster = struct {
    lcn: u64,
    kind: u2,
    /// Where an extent starts in it (a NONHEAD: the block size).
    clusterofs: u32,
    /// A HEAD's pcluster's first block.
    pblk: u64 = 0,
    /// A NONHEAD's distance back.
    delta0: u64 = 0,
    /// A NONHEAD's `CBLKCNT`, or 0.
    cblks: u64 = 0,
    /// Where on the volume the next index (or pack) starts.
    next_index: u64,
};

const Found = struct { head: Lcluster, end: u64, next_index: u64 };

/// An extent of a compressed file: bytes `la` to `end` of the file (as
/// far as is known: its end may be further), from the pcluster of `plen`
/// bytes at byte `pa` of the volume.
const Extent = struct {
    la: u64,
    end: u64,
    pa: u64,
    plen: u64,
    form: enum { lz4, shifted, interlaced },
};

/// A pack of compact indexes.
const Pack = struct {
    bytes: []const u8,
    lobits: u5,
    /// Bits each index takes.
    bits: u32,

    fn entry(p: Pack, i: u32) struct { lo: u16, kind: u2 } {
        const bit = i * p.bits;
        // Four bytes from the index's first: inside the pack for every
        // index (the block number takes the last four).
        const word = get(u32, p.bytes, bit / 8) >> @intCast(bit % 8);
        return .{ .lo = @truncate(word & ((@as(u32, 1) << p.lobits) - 1)), .kind = @truncate(word >> p.lobits) };
    }
};

/// A pcluster's LZ4 data, for the decoder (`lz4.Stream`): read from the
/// volume a block at a time, through its buffer.
const Pcluster = struct {
    v: *Volume,
    start: u64,
    len: u64,

    pub fn at(p: *const Pcluster, pos: u64) lz4.Error![]const u8 {
        if (pos >= p.len) return &.{};
        const abs = p.start + pos;
        const n: u32 = @intCast(@min(p.len - pos, p.v.block_size - (abs & (p.v.block_size - 1))));
        return p.v.bytesAt(abs, n) catch |e| switch (e) {
            error.Io => error.Io,
            else => error.Damaged,
        };
    }
};

/// The LZ4 stream a volume decoded last: of which extent, where its data
/// starts after the padding, and how far it went.
const Decoding = struct {
    valid: bool = false,
    nid: u64 = 0,
    la: u64 = 0,
    pa: u64 = 0,
    plen: u64 = 0,
    start: u64 = 0,
    len: u64 = 0,
    stream: lz4.Stream = .{},
};

/// An EROFS volume, open. Large (its block buffer is in it): made in
/// place with `open`, not copied.
pub const Volume = struct {
    disk: Disk,
    block_size: u32,
    block_bits: u6,
    /// Device blocks in one block of the volume.
    per_block: u32,
    /// Blocks of the volume; its size in bytes is `bytes`.
    blocks: u64,
    bytes: u64,
    meta_blkaddr: u64,
    root_nid: u64,
    /// Seconds and nanoseconds compact inodes' times count from.
    epoch: i64,
    fixed_nsec: u32,
    feature_compat: u32,
    feature_incompat: u32,
    /// How many inodes the image says it has.
    inos: u64,
    uuid: [16]u8,
    name: [16]u8,
    /// Whether the superblock's checksum was there and checked.
    checksummed: bool,
    /// Device reads made: for tests of what the buffer saves.
    reads: u64 = 0,

    /// The block of the volume in `buf`, or null.
    buf_at: ?u64 = null,
    buf: [MAX_BLOCK]u8 align(8) = undefined,
    /// The LZ4 stream decoded last, and the last 64 KiB it produced.
    zs: Decoding = .{},
    window: [lz4.WINDOW]u8 align(8) = undefined,

    /// Open the volume on `disk`: read and check its superblock and its
    /// root directory's inode. `v` is filled in place.
    pub fn open(v: *Volume, disk: Disk) OpenError!void {
        v.disk = disk;
        v.block_size = 0;
        v.block_bits = 0;
        v.per_block = 0;
        v.blocks = 0;
        v.bytes = 0;
        v.meta_blkaddr = 0;
        v.root_nid = 0;
        v.epoch = 0;
        v.fixed_nsec = 0;
        v.feature_compat = 0;
        v.feature_incompat = 0;
        v.inos = 0;
        v.uuid = @splat(0);
        v.name = @splat(0);
        v.checksummed = false;
        v.reads = 0;
        v.buf_at = null;
        v.zs = .{};
        if (disk.block_size < MIN_BLOCK or disk.block_size > MAX_BLOCK or !std.math.isPowerOfTwo(disk.block_size)) return error.Unsupported;
        // The first 4 KiB, or what the device has of them: the superblock
        // and what its checksum covers are in them, for any block size.
        const dev_bytes = std.math.mul(u64, disk.blocks, disk.block_size) catch std.math.maxInt(u64);
        const head: u32 = @intCast(@min(MAX_BLOCK, dev_bytes / disk.block_size * disk.block_size));
        if (head < SUPER_OFFSET + SB_SIZE) return error.NotErofs;
        try v.readBlocks(0, head / disk.block_size, v.buf[0..head]);
        try v.parseSuperblock(v.buf[0..head], dev_bytes);
        // The root: a directory, or nothing can be read.
        var top: Inode = undefined;
        v.inode(v.root_nid, &top) catch |e| return switch (e) {
            error.Io => error.Io,
            error.Unsupported => error.Unsupported,
            else => error.BadSuperblock,
        };
        if (top.kind != .directory) return error.BadSuperblock;
    }

    fn readBlocks(v: *Volume, lba: u64, count: u32, buf: []u8) error{Io}!void {
        v.reads += 1;
        return v.disk.read(v.disk.ctx, lba, count, buf);
    }

    /// Check the superblock's fields, in the order Linux does, and keep
    /// what they say. `head` is the start of the device.
    fn parseSuperblock(v: *Volume, head: []const u8, dev_bytes: u64) OpenError!void {
        const s = head[SUPER_OFFSET..];
        if (get(u32, s, sb.magic) != MAGIC) return error.NotErofs;
        const bits = s[sb.blkszbits];
        if (bits < 9 or bits > 12) return error.Unsupported;
        const bs: u32 = @as(u32, 1) << @intCast(bits);
        if (bs < v.disk.block_size) return error.Unsupported;
        if (s[sb.dirblkbits] != 0) return error.Unsupported;
        const fcompat = get(u32, s, sb.feature_compat);
        if (fcompat & compat.SB_CHKSUM != 0) {
            // CRC-32C (no final inversion) of the superblock's block from
            // the superblock on, the magic and the checksum left out (the
            // seed stands for them): Linux's `erofs_superblock_csum_verify`.
            const len = (if (bs > SUPER_OFFSET) bs - SUPER_OFFSET else bs) - 8;
            if (SUPER_OFFSET + 8 + len > head.len) return error.BadChecksum;
            if (crc32c(CHECKSUM_SEED, s[8..][0..len]) != get(u32, s, sb.checksum)) return error.BadChecksum;
            v.checksummed = true;
        }
        const fincompat = get(u32, s, sb.feature_incompat);
        if (fincompat & ~incompat.ALL != 0) return error.UnknownFeature;
        if (fincompat & incompat.REFUSED != 0) return error.Unsupported;
        if (SB_SIZE + @as(u32, s[sb.extslots]) * SB_EXTSLOT > MAX_BLOCK - SUPER_OFFSET) return error.BadSuperblock;
        if (get(u16, s, sb.extra_devices) != 0) return error.Unsupported;
        const blocks: u64 = get(u32, s, sb.blocks);
        const meta: u64 = get(u32, s, sb.meta_blkaddr);
        // The superblock is in the first blocks, and the inodes after it.
        if (blocks == 0 or meta >= blocks or (SUPER_OFFSET + SB_SIZE) > blocks * bs) return error.BadSuperblock;
        const nsec = get(u32, s, sb.fixed_nsec);
        if (nsec >= std.time.ns_per_s) return error.BadSuperblock;
        if (blocks * bs > dev_bytes) return error.DeviceTooSmall;

        v.block_size = bs;
        v.block_bits = @intCast(bits);
        v.per_block = bs / v.disk.block_size;
        v.blocks = blocks;
        v.bytes = blocks * bs; // below 2^44
        v.meta_blkaddr = meta;
        v.root_nid = get(u16, s, sb.root_nid);
        v.epoch = @bitCast(get(u64, s, sb.epoch));
        v.fixed_nsec = nsec;
        v.feature_compat = fcompat;
        v.feature_incompat = fincompat;
        v.inos = get(u64, s, sb.inos);
        @memcpy(&v.uuid, s[sb.uuid..][0..16]);
        @memcpy(&v.name, s[sb.volume_name..][0..16]);
    }

    /// The volume's name, as text (up to its first zero byte).
    pub fn label(v: *const Volume) []const u8 {
        return v.name[0 .. std.mem.indexOfScalar(u8, &v.name, 0) orelse v.name.len];
    }

    /// Block `n` of the volume, through the buffer.
    fn block(v: *Volume, n: u64) Error![]const u8 {
        if (n >= v.blocks) return error.Damaged;
        const buf = v.buf[0..v.block_size];
        if (v.buf_at != n) {
            v.buf_at = null;
            v.readBlocks(n * v.per_block, v.per_block, buf) catch return error.Io;
            v.buf_at = n;
        }
        return buf;
    }

    /// `len` bytes at byte `pos` of the volume, all in one block.
    fn bytesAt(v: *Volume, pos: u64, len: u32) Error![]const u8 {
        const end = std.math.add(u64, pos, len) catch return error.Damaged;
        if (end > v.bytes) return error.Damaged;
        const in: u32 = @intCast(pos & (v.block_size - 1));
        if (in + len > v.block_size) return error.Damaged;
        const b = try v.block(pos >> v.block_bits);
        return b[in..][0..len];
    }

    /// Where the inode `nid` starts on the volume.
    fn inodeAt(v: *const Volume, nid: u64) Error!u64 {
        const slot = std.math.mul(u64, nid, SLOT) catch return error.Damaged;
        const pos = std.math.add(u64, v.meta_blkaddr << v.block_bits, slot) catch return error.Damaged;
        if (pos >= v.bytes) return error.Damaged;
        return pos;
    }

    /// Read and check the inode `nid` into `out`.
    pub fn inode(v: *Volume, nid: u64, out: *Inode) Error!void {
        const pos = try v.inodeAt(nid);
        var raw: [EXTENDED_SIZE]u8 = undefined;
        // A compact inode never crosses a block (slots are 32 bytes); an
        // extended one may, and then its second half is in the next block.
        @memcpy(raw[0..COMPACT_SIZE], try v.bytesAt(pos, COMPACT_SIZE));
        const fmt = get(u16, &raw, 0);
        if (fmt & ~format.ALL != 0) return error.Unsupported;
        const extended = fmt & format.EXTENDED != 0;
        if (extended) @memcpy(raw[COMPACT_SIZE..], try v.bytesAt(pos + COMPACT_SIZE, EXTENDED_SIZE - COMPACT_SIZE));
        const layout: Layout = @fromBackingInt(@intCast(@as(u3, @truncate(fmt >> format.LAYOUT_SHIFT))));
        switch (layout) {
            .flat_plain, .flat_inline, .chunk_based, .compressed_full, .compressed_compact => {},
            _ => return error.Unsupported,
        }
        const mode = get(u16, &raw, 4);
        const kind: Kind = switch (mode & S.IFMT) {
            S.IFREG => .file,
            S.IFDIR => .directory,
            S.IFLNK => .symlink,
            S.IFCHR => .char_device,
            S.IFBLK => .block_device,
            S.IFIFO => .fifo,
            S.IFSOCK => .socket,
            else => return error.Damaged,
        };
        const icount: u32 = get(u16, &raw, 2);
        const xattr_size: u32 = if (icount == 0) 0 else 12 + 4 * (icount - 1);
        const nb: u64 = get(u16, &raw, 6);
        const iu = get(u32, &raw, 16);
        // Which bits of the first block's number are kept: 32, or 48 where
        // the inode has the high 16 (they are then part of the number).
        var addr_mask: u64 = (1 << 48) - 1;
        out.nid = nid;
        out.kind = kind;
        out.mode = mode;
        out.layout = layout;
        out.extended = extended;
        if (extended) {
            out.size = get(u64, &raw, 8);
            out.uid = get(u32, &raw, 24);
            out.gid = get(u32, &raw, 28);
            out.mtime = nanos(@bitCast(get(u64, &raw, 32)), get(u32, &raw, 40)) orelse return error.Damaged;
            out.nlink = get(u32, &raw, 44);
            out.start = iu | (nb << 32);
        } else {
            out.size = get(u32, &raw, 8);
            out.uid = get(u16, &raw, 24);
            out.gid = get(u16, &raw, 26);
            const own: i64 = if (v.feature_compat & compat.MTIME != 0) get(u32, &raw, 12) else 0;
            out.mtime = nanos(v.epoch +| own, v.fixed_nsec) orelse return error.Damaged;
            if (kind != .directory and fmt & format.NLINK_1 != 0) {
                out.nlink = 1;
                out.start = iu | (nb << 32);
            } else {
                out.nlink = @intCast(nb);
                out.start = iu;
                addr_mask = (1 << 32) - 1;
            }
        }
        out.rdev = if (kind == .char_device or kind == .block_device) iu else 0;
        const inode_size: u32 = if (extended) EXTENDED_SIZE else COMPACT_SIZE;
        out.data_at = pos + inode_size + xattr_size; // below 2^45: no overflow
        if (out.data_at > v.bytes) return error.Damaged;
        out.chunk_bits = 0;
        out.chunk_unit = 0;
        switch (kind) {
            .file, .directory, .symlink => try v.checkData(out, pos, iu, addr_mask),
            else => {
                // No data: nothing of it is looked at.
                out.size = 0;
                out.start = Inode.NO_BLOCK;
            },
        }
    }

    /// Check where an inode's data is, as far as it can be checked before
    /// it is read: every block a flat layout names is on the volume, the
    /// inline tail is in the inode's block, a directory is no larger than the
    /// volume, a symbolic link no longer than a path.
    fn checkData(v: *Volume, out: *Inode, pos: u64, iu: u32, addr_mask: u64) Error!void {
        const bs = v.block_size;
        if (out.kind == .directory and out.size > v.bytes) return error.Damaged;
        if (out.kind == .symlink and (out.size == 0 or out.size > MAX_LINK)) return error.Damaged;
        const nblocks = std.math.divCeil(u64, out.size, bs) catch unreachable;
        switch (out.layout) {
            .flat_plain => {
                if (out.start & addr_mask == addr_mask) {
                    out.start = Inode.NO_BLOCK; // all a hole
                } else {
                    const end = std.math.add(u64, out.start, nblocks) catch return error.Damaged;
                    if (end > v.blocks) return error.Damaged;
                }
            },
            .flat_inline => {
                if (nblocks == 0) {
                    out.start = Inode.NO_BLOCK;
                    return;
                }
                const full = nblocks - 1;
                if (full == 0) {
                    out.start = Inode.NO_BLOCK;
                } else {
                    const end = std.math.add(u64, out.start, full) catch return error.Damaged;
                    if (end > v.blocks) return error.Damaged;
                }
                // The tail follows the inode and its attributes, all in the
                // block the inode is in (as `mkfs.erofs` puts them; Linux
                // only asks that the tail not cross a block).
                const tail = out.size - full * bs;
                if (out.data_at + tail > v.bytes) return error.Damaged;
                if ((out.data_at + tail - 1) >> v.block_bits != pos >> v.block_bits) return error.Damaged;
            },
            .chunk_based => {
                const cf: u16 = @truncate(iu);
                if (cf & ~chunk.ALL != 0 or cf & chunk.BIT48 != 0) return error.Unsupported;
                const bits = @as(u32, v.block_bits) + (cf & chunk.BITS_MASK);
                if (bits > 48) return error.Damaged;
                out.chunk_bits = @intCast(bits);
                out.chunk_unit = if (cf & chunk.INDEXES != 0) 8 else 4;
                out.start = Inode.NO_BLOCK;
            },
            .compressed_full, .compressed_compact => {
                // (`i_u` is its count of compressed blocks, which nothing
                // needs.) Its map is checked as it is read, so that what is
                // wrong with it is an error of the read, not of the
                // lookup. A directory's blocks are read in place: never
                // compressed here.
                if (out.kind == .directory) return error.Unsupported;
                out.start = Inode.NO_BLOCK;
            },
            else => unreachable,
        }
    }

    /// Where block `k` of the data of `ino` is (`k` below its block count).
    fn place(v: *Volume, ino: *const Inode, k: u64) Error!Place {
        switch (ino.layout) {
            .flat_plain => return if (ino.start == Inode.NO_BLOCK) .hole else .{ .block = ino.start + k },
            .flat_inline => {
                const full = (std.math.divCeil(u64, ino.size, v.block_size) catch unreachable) - 1;
                return if (k < full) .{ .block = ino.start + k } else .{ .tail = ino.data_at };
            },
            .chunk_based => {
                const per_chunk_bits: u6 = ino.chunk_bits - v.block_bits;
                const nr = k >> per_chunk_bits;
                // The table starts after the inode, aligned to its entries.
                const table = std.mem.alignForward(u64, ino.data_at, ino.chunk_unit);
                const off = std.math.mul(u64, nr, ino.chunk_unit) catch return error.Damaged;
                const at = std.math.add(u64, table, off) catch return error.Damaged;
                const e = try v.bytesAt(at, ino.chunk_unit);
                // A map entry is the block; an index has it at byte 4 (its
                // high 16 bits, the 48-bit format, are refused).
                const addr = if (ino.chunk_unit == 4) get(u32, e, 0) else get(u32, e, 4);
                if (addr == NULL_ADDR) return .hole;
                const b = @as(u64, addr) + (k & ((@as(u64, 1) << per_chunk_bits) - 1));
                if (b >= v.blocks) return error.Damaged;
                return .{ .block = b };
            },
            else => unreachable,
        }
    }

    /// The block of the volume that is block `k` of the data of `ino`, if
    /// that can be said without reading anything and the block is a
    /// whole one of its own: a flat inode's, and not its tail packed
    /// after the inode. Null for a hole, a tail, a chunked file (its table
    /// has to be read) and past the end: `read` does those. Touches
    /// nothing of the volume's that changes, so it needs no lock: for a
    /// caller that then reads the block itself.
    pub fn plainBlock(v: *const Volume, ino: *const Inode, k: u64) ?u64 {
        if (ino.size == 0 or k > (ino.size - 1) >> v.block_bits) return null;
        const b = switch (ino.layout) {
            .flat_plain => if (ino.start == Inode.NO_BLOCK) return null else ino.start + k,
            .flat_inline => blk: {
                const full = (std.math.divCeil(u64, ino.size, v.block_size) catch unreachable) - 1;
                if (k >= full) return null;
                break :blk ino.start + k;
            },
            else => return null,
        };
        return if (b < v.blocks) b else null;
    }

    /// Read up to `buf.len` bytes at `offset` of the data of `ino` (a
    /// file, a symbolic link's target, a directory's blocks). Returns the
    /// bytes read: 0 at or past the end.
    pub fn read(v: *Volume, ino: *const Inode, offset: u64, buf: []u8) Error!usize {
        if (offset >= ino.size or buf.len == 0) return 0;
        const want: usize = @intCast(@min(buf.len, ino.size - offset));
        if (ino.layout == .compressed_full or ino.layout == .compressed_compact) {
            try v.readCompressed(ino, offset, buf[0..want]);
            return want;
        }
        return v.readStored(ino, offset, buf, want);
    }

    /// `read` of a file that is not compressed: `want` bytes. On its own:
    /// what it keeps is not in the frame a compressed file is read under,
    /// whose way to a block of the volume is the longest there is.
    fn readStored(v: *Volume, ino: *const Inode, offset: u64, buf: []u8, want: usize) Error!usize {
        const bs = v.block_size;
        // Whole blocks one after another on the volume, read at once.
        var run_first: u64 = 0;
        var run_len: u64 = 0;
        var run_out: usize = 0;
        var done: usize = 0;
        var pos = offset;
        while (done < want) {
            const k = pos >> v.block_bits;
            const in: usize = @intCast(pos & (bs - 1));
            const n: usize = @min(want - done, bs - in);
            const p = try v.place(ino, k);
            if (p == .block and in == 0 and n == bs) {
                if (run_len != 0 and p.block == run_first + run_len and run_len < MAX_RUN) {
                    run_len += 1;
                } else {
                    try v.flushRun(run_first, run_len, buf[run_out..]);
                    run_first = p.block;
                    run_len = 1;
                    run_out = done;
                }
            } else {
                try v.flushRun(run_first, run_len, buf[run_out..]);
                run_len = 0;
                try v.copyPart(p, in, buf[done..][0..n]);
            }
            done += n;
            pos += n;
        }
        try v.flushRun(run_first, run_len, buf[run_out..]);
        return done;
    }

    /// The part of a block `read` wants that is not a whole block, from
    /// byte `in` of it. A function of its own, so that its temporaries are
    /// not in `read`'s frame while the disk is read for a whole run.
    noinline fn copyPart(v: *Volume, p: Place, in: usize, out: []u8) Error!void {
        switch (p) {
            .hole => @memset(out, 0),
            .block => |b| @memcpy(out, (try v.block(b))[in..][0..out.len]),
            // Checked when the inode was read: in one block.
            .tail => |t| @memcpy(out, try v.bytesAt(t + in, @intCast(out.len))),
        }
    }

    fn flushRun(v: *Volume, first: u64, len: u64, out: []u8) Error!void {
        if (len == 0) return;
        const bytes: usize = @intCast(len * v.block_size);
        // On the volume: each block of it was checked by `place`.
        v.readBlocks(first * v.per_block, @intCast(len * v.per_block), out[0..bytes]) catch return error.Io;
    }

    /// The symbolic link `ino`'s target, copied into `buf` as far as it
    /// fits; its whole length is returned.
    pub fn readLink(v: *Volume, ino: *const Inode, buf: []u8) Error!usize {
        if (ino.kind != .symlink) return error.Damaged;
        const n = @min(buf.len, ino.size);
        if (try v.read(ino, 0, buf[0..@intCast(n)]) != n) return error.Damaged;
        // A target has no zero byte in it.
        if (std.mem.indexOfScalar(u8, buf[0..@intCast(n)], 0) != null) return error.Damaged;
        return @intCast(ino.size);
    }

    // -----------------------------------------------------------------
    // Compressed files

    /// The bytes `out` wants of the compressed file `ino`, from `offset`
    /// (all of them inside the file): extent by extent.
    noinline fn readCompressed(v: *Volume, ino: *const Inode, offset: u64, out: []u8) Error!void {
        var zf: ZFile = undefined;
        try v.zHeader(ino, &zf);
        const stop = offset + out.len;
        var pos = offset;
        while (pos < stop) {
            var e: Extent = undefined;
            try v.mapAt(ino, &zf, pos, &e);
            const to = @min(stop, e.end);
            const dst = out[@intCast(pos - offset)..@intCast(to - offset)];
            const rel = pos - e.la;
            switch (e.form) {
                .shifted => try v.copyVolume(e.pa + rel, dst),
                .interlaced => {
                    // Byte j of the extent at (its place in its block + j)
                    // modulo the block, of a pcluster of one block at most.
                    if (e.plen > v.block_size) return error.Damaged;
                    var j = rel;
                    var at: usize = 0;
                    while (at < dst.len) {
                        const in = ((e.la & (v.block_size - 1)) + j) & (v.block_size - 1);
                        const n: usize = @intCast(@min(dst.len - at, v.block_size - in));
                        if (in + n > e.plen) return error.Damaged;
                        try v.copyVolume(e.pa + in, dst[at..][0..n]);
                        at += n;
                        j += n;
                    }
                },
                .lz4 => try v.decodeLz4(ino, &e, rel, dst),
            }
            pos = to;
        }
    }

    /// `out.len` bytes of the volume from byte `at` (checked to be on it).
    fn copyVolume(v: *Volume, at: u64, out: []u8) Error!void {
        var done: usize = 0;
        while (done < out.len) {
            const pos = at + done;
            const n: u32 = @intCast(@min(out.len - done, v.block_size - (pos & (v.block_size - 1))));
            @memcpy(out[done..][0..n], try v.bytesAt(pos, n));
            done += n;
        }
    }

    /// Read and check the map header of the compressed file `ino`, and
    /// where its inline pcluster is if it has one.
    noinline fn zHeader(v: *Volume, ino: *const Inode, out: *ZFile) Error!void {
        // (`data_at` is on the volume, below 2^45.)
        const at = std.mem.alignForward(u64, ino.data_at, 8);
        const hd = try v.bytesAt(at, z.HEADER_SIZE);
        const cbits = hd[z.h.clusterbits];
        // The whole file a fragment; extent records; lclusters larger
        // than a block (`mkfs.erofs` makes none); a fragment as the tail.
        if (cbits & z.FRAGMENT_INODE != 0) return error.Unsupported;
        const adv = get(u16, hd, z.h.advise);
        if (ino.layout == .compressed_full and adv & z.advise.EXTENTS != 0) return error.Unsupported;
        if (cbits & 0x0F != 0) return error.Unsupported;
        if (adv & z.advise.FRAGMENT_PCLUSTER != 0) return error.Unsupported;
        const big1 = adv & z.advise.BIG_PCLUSTER_1 != 0;
        const big2 = adv & z.advise.BIG_PCLUSTER_2 != 0;
        if (ino.layout == .compressed_compact and big1 != big2) return error.Damaged;
        out.* = .{
            .header = at,
            .advise = adv,
            .algorithms = .{ @truncate(hd[z.h.algorithms] & 0x0F), @truncate(hd[z.h.algorithms] >> 4) },
            .idata = if (adv & z.advise.INLINE_PCLUSTER != 0) get(u16, hd, z.h.idata_size) else 0,
            .count = std.math.divCeil(u64, ino.size, v.block_size) catch unreachable,
            .tail_lcn = null,
            .tail_at = 0,
        };
        if (out.idata != 0 and ino.size != 0) {
            // The inline pcluster is the last extent's: the one the file's
            // last byte is in, and it is right after the index of that
            // byte's lcluster (after its pack).
            var last: Found = undefined;
            try v.zHead(ino, out, ino.size - 1, &last);
            out.tail_lcn = last.head.lcn;
            out.tail_at = last.next_index;
        }
    }

    /// The extent byte `pos` of the compressed file `ino` is in.
    noinline fn mapAt(v: *Volume, ino: *const Inode, zf: *const ZFile, pos: u64, e: *Extent) Error!void {
        const bs = v.block_size;
        var found: Found = undefined;
        try v.zHead(ino, zf, pos, &found);
        const hd = &found.head;
        const la = (hd.lcn << v.block_bits) | hd.clusterofs;
        if (la > pos or found.end <= pos) return error.Damaged;
        e.* = .{ .la = la, .end = found.end, .pa = 0, .plen = 0, .form = .lz4 };
        const inline_tail = if (zf.tail_lcn) |t| t == hd.lcn else false;
        if (inline_tail) {
            e.pa = zf.tail_at;
            e.plen = zf.idata;
            if ((e.pa & (bs - 1)) + e.plen > bs) return error.Damaged;
        } else {
            const blocks = try v.pclusterBlocks(ino, zf, hd);
            e.pa = std.math.mul(u64, hd.pblk, bs) catch return error.Damaged;
            e.plen = blocks * bs; // below 2^24 blocks: no overflow
            if (e.plen > z.PCLUSTER_MAX) return error.Damaged;
        }
        const pend = std.math.add(u64, e.pa, e.plen) catch return error.Damaged;
        if (pend > v.bytes) return error.Damaged;
        switch (hd.kind) {
            z.PLAIN => {
                e.form = if (zf.advise & z.advise.INTERLACED_PCLUSTER != 0) .interlaced else .shifted;
                // Stored as it is: no more of it than its pcluster holds.
                if (e.end - e.la > e.plen) return error.Damaged;
            },
            z.HEAD1, z.HEAD2 => {
                const alg = zf.algorithms[if (hd.kind == z.HEAD1) 0 else 1];
                if (alg != z.ALG_LZ4) return error.Unsupported;
                e.form = .lz4;
            },
            else => unreachable,
        }
        if (e.end - e.la > z.DECODED_MAX) return error.Unsupported;
    }

    /// The HEAD lcluster of the extent byte `pos` is in, where what is
    /// known of that extent ends (the end of `pos`'s lcluster, or where
    /// the next extent starts in it), and where the index after `pos`'s
    /// lcluster's (its pack's) is.
    fn zHead(v: *Volume, ino: *const Inode, zf: *const ZFile, pos: u64, out: *Found) Error!void {
        const l = &out.head;
        const bits = v.block_bits;
        const lcn = pos >> bits;
        const endoff = pos & (v.block_size - 1);
        try v.lcluster(ino, zf, lcn, l);
        out.next_index = l.next_index;
        // (Without overflow for any size: the last lcluster ends at the
        // file's end.)
        var end: u64 = if (lcn + 1 >= zf.count) ino.size else (lcn + 1) << bits;
        var back: u64 = undefined;
        if (l.kind != z.NONHEAD) {
            if (endoff >= l.clusterofs) {
                out.end = end;
                return;
            }
            // Before the extent that starts here: the one before it, which
            // ends here.
            if (lcn == 0) return error.Damaged;
            end = (lcn << bits) | l.clusterofs;
            back = 1;
        } else {
            back = l.delta0;
        }
        // Back to the HEAD: each step goes back at least one lcluster.
        var at = lcn;
        while (true) {
            if (back == 0 or back > at) return error.Damaged;
            at -= back;
            try v.lcluster(ino, zf, at, l);
            if (l.kind != z.NONHEAD) {
                out.end = end;
                return;
            }
            back = l.delta0;
        }
    }

    /// How many blocks the pcluster of the extent whose HEAD is `hd` has:
    /// one, or with big pclusters what the next lcluster's `CBLKCNT` says
    /// if it is a NONHEAD.
    fn pclusterBlocks(v: *Volume, ino: *const Inode, zf: *const ZFile, hd: *const Lcluster) Error!u64 {
        const big = zf.advise & (if (hd.kind == z.HEAD1) z.advise.BIG_PCLUSTER_1 else z.advise.BIG_PCLUSTER_2) != 0;
        if (!big or hd.lcn + 1 >= zf.count) return 1;
        var next: Lcluster = undefined;
        try v.lcluster(ino, zf, hd.lcn + 1, &next);
        if (next.kind != z.NONHEAD) return 1;
        // A NONHEAD right after a HEAD has to hold the count.
        if (next.cblks == 0) return error.Damaged;
        return next.cblks;
    }

    /// The index of lcluster `lcn` of the compressed file `ino`.
    /// (Into `l`, as what it calls and what calls it: an index carried
    /// back by value through error unions was a copy or two in each
    /// frame of a chain that a block of the volume is read under.)
    fn lcluster(v: *Volume, ino: *const Inode, zf: *const ZFile, lcn: u64, l: *Lcluster) Error!void {
        if (lcn >= zf.count) return error.Damaged;
        if (ino.layout == .compressed_full) try v.fullIndex(zf, lcn, l) else try v.compactIndex(zf, lcn, l);
        if (l.kind != z.NONHEAD and l.clusterofs >= v.block_size) return error.Damaged;
    }

    /// A `compressed_full` index: 8 bytes, after the map header and 8
    /// bytes more.
    fn fullIndex(v: *Volume, zf: *const ZFile, lcn: u64, l: *Lcluster) Error!void {
        // (`lcn` is below the file's block count, so below 2^55.)
        const at = zf.header + z.HEADER_SIZE + 8 + lcn * z.INDEX_SIZE;
        const e = try v.bytesAt(at, z.INDEX_SIZE);
        const adv = get(u16, e, 0);
        l.* = .{ .lcn = lcn, .kind = @truncate(adv), .clusterofs = 0, .next_index = at + z.INDEX_SIZE };
        if (l.kind == z.NONHEAD) {
            l.clusterofs = v.block_size;
            const d0 = get(u16, e, 4);
            if (d0 & z.D0_CBLKCNT != 0) {
                if (zf.advise & (z.advise.BIG_PCLUSTER_1 | z.advise.BIG_PCLUSTER_2) == 0) return error.Damaged;
                l.cblks = d0 & ~z.D0_CBLKCNT;
                l.delta0 = 1;
            } else {
                l.delta0 = d0;
            }
        } else {
            l.clusterofs = get(u16, e, 2);
            l.pblk = get(u32, e, 4);
        }
    }

    /// A `compressed_compact` index, out of its pack: after the map
    /// header, 4-byte indexes in packs of two (8 bytes) up to the first
    /// multiple of 32 bytes, then (with `COMPACTED_2B`) 2-byte ones in
    /// packs of 16 (32 bytes) as far as whole packs go, then 4-byte ones
    /// again. A pack is its indexes, each `lobits` of `clusterofs` or
    /// delta and two of type, one after another from bit 0, then the
    /// block number its HEADs count from. Its last index, if a NONHEAD,
    /// keeps its delta1 instead of its delta0 (which is the one before
    /// it's plus one).
    fn compactIndex(v: *Volume, zf: *const ZFile, lcn: u64, l: *Lcluster) Error!void {
        const ebase = zf.header + z.HEADER_SIZE;
        const first4: u64 = ((32 - ebase % 32) / 4) & 7;
        const packs2: u64 = if (zf.advise & z.advise.COMPACTED_2B != 0 and first4 < zf.count) (zf.count - first4) / 16 * 16 else 0;
        var pos = ebase;
        var unit: u64 = 4;
        var i = lcn;
        if (i >= first4) {
            pos += first4 * 4;
            i -= first4;
            if (i < packs2) {
                unit = 2;
            } else {
                pos += packs2 * 2;
                i -= packs2;
            }
        }
        pos += i * unit;
        const count: u32 = if (unit == 4) 2 else 16;
        const pack_size: u32 = count * @as(u32, @intCast(unit));
        // Packs are aligned to their size: never across a block.
        const pack_at = pos - pos % pack_size;
        const pack = try v.bytesAt(pack_at, pack_size);
        const p: Pack = .{
            .bytes = pack,
            .lobits = @intCast(@max(v.block_bits, 12)), // CBLKCNT's bit is bit 11
            .bits = (pack_size * 8 - 32) / count,
        };
        const idx: u32 = @intCast((pos - pack_at) / unit);
        const me = p.entry(idx);
        l.* = .{ .lcn = lcn, .kind = me.kind, .clusterofs = 0, .next_index = pack_at + pack_size };
        const big = zf.advise & z.advise.BIG_PCLUSTER_1 != 0;
        if (me.kind == z.NONHEAD) {
            l.clusterofs = v.block_size;
            if (me.lo & z.D0_CBLKCNT != 0) {
                if (!big) return error.Damaged;
                l.cblks = me.lo & ~z.D0_CBLKCNT;
                l.delta0 = 1;
            } else if (idx + 1 != count) {
                l.delta0 = me.lo;
            } else {
                const prev = p.entry(idx - 1);
                l.delta0 = if (prev.kind != z.NONHEAD) 1 else if (prev.lo & z.D0_CBLKCNT != 0) 2 else @as(u64, prev.lo) + 1;
            }
            return;
        }
        l.clusterofs = me.lo;
        // The HEAD's block: the pack's, counted on by the pclusters of
        // the HEADs before it in the pack.
        var nblk: u64 = if (big) 0 else 1;
        var j: i64 = idx;
        while (j > 0) {
            j -= 1;
            const e = p.entry(@intCast(j));
            if (!big) {
                if (e.kind == z.NONHEAD) j -= e.lo;
                if (j >= 0) nblk += 1;
            } else if (e.kind == z.NONHEAD) {
                if (e.lo & z.D0_CBLKCNT != 0) {
                    j -= 1;
                    nblk += e.lo & ~z.D0_CBLKCNT;
                } else {
                    // Big pclusters: a delta of 1 is always a CBLKCNT.
                    if (e.lo <= 1) return error.Damaged;
                    j -= e.lo - 2;
                }
            } else {
                nblk += 1;
            }
        }
        l.pblk = @as(u64, get(u32, pack, pack_size - 4)) + nblk;
    }

    /// Bytes `rel` on of the LZ4 extent `e` of `ino` into `out`: from the
    /// stream kept if it is this extent's and has not gone past `rel` by
    /// more than its window, else decoded again from the extent's start.
    noinline fn decodeLz4(v: *Volume, ino: *const Inode, e: *const Extent, rel: u64, out: []u8) Error!void {
        const d = &v.zs;
        const same = d.valid and d.nid == ino.nid and d.la == e.la and d.pa == e.pa and d.plen == e.plen;
        if (!same or rel + lz4.WINDOW < d.stream.out) {
            d.valid = false;
            var start = e.pa;
            var len = e.plen;
            // The padding in front of the data (Linux skips it only with
            // the feature; a stream never starts with a zero byte).
            if (v.feature_incompat & incompat.LZ4_0PADDING != 0) {
                while (len > 0) {
                    const n: u32 = @intCast(@min(len, v.block_size - (start & (v.block_size - 1))));
                    const piece = try v.bytesAt(start, n);
                    const nz = std.mem.indexOfNone(u8, piece, &.{0}) orelse n;
                    start += nz;
                    len -= nz;
                    if (nz < n) break;
                }
                if (len == 0) return error.Damaged;
            }
            d.* = .{ .nid = ino.nid, .la = e.la, .pa = e.pa, .plen = e.plen, .start = start, .len = len };
        }
        d.valid = false; // until this read is through
        const src: Pcluster = .{ .v = v, .start = d.start, .len = d.len };
        const want = rel + out.len;
        var done = rel;
        while (done < want) {
            if (d.stream.out > done) {
                const n: usize = @intCast(@min(want, d.stream.out) - done);
                lz4.copyOut(&v.window, done, out[@intCast(done - rel)..][0..n]);
                done += n;
                continue;
            }
            // The stream ends before the extent does.
            if (d.stream.phase == .end) return error.Damaged;
            try d.stream.run(&src, &v.window, @min(want, d.stream.out + lz4.WINDOW / 2));
        }
        d.valid = true;
    }

    /// The root directory's inode, into `out`.
    pub fn root(v: *Volume, out: *Inode) Error!void {
        return v.inode(v.root_nid, out);
    }

    /// Directory block `k` of `dir`, checked as far as its header goes.
    fn dirBlock(v: *Volume, dir: *const Inode, k: u64) Error!DirBlock {
        const bs = v.block_size;
        const at = k << v.block_bits;
        const size: u32 = @intCast(@min(bs, dir.size - at));
        const data: []const u8 = switch (try v.place(dir, k)) {
            .hole => return error.Damaged, // no entries: never a directory's
            .block => |b| (try v.block(b))[0..size],
            .tail => |t| try v.bytesAt(t, size),
        };
        if (size < DIRENT_SIZE) return error.Damaged;
        // The first name's offset is also where the entries end.
        const first = get(u16, data, 8);
        if (first == 0 or first % DIRENT_SIZE != 0 or first >= size) return error.Damaged;
        return .{ .data = data, .count = first / DIRENT_SIZE };
    }

    /// The next entry of the directory `dir` from the place `cookie`
    /// stands for (0: the start) into `out`, its name in `name_buf`; false
    /// at the end. "." and ".." are left out. `cookie` is a byte position
    /// in the directory's data: of the next entry to look at. Every entry
    /// given is checked: its name in place, in order after the one before
    /// it in its block, and of the length a name may have.
    pub fn nextEntry(v: *Volume, dir: *const Inode, cookie: *u64, name_buf: []u8, out: *DirEntry) Error!bool {
        if (dir.kind != .directory) return error.NotDirectory;
        const bs = v.block_size;
        while (cookie.* < dir.size) {
            const k = cookie.* >> v.block_bits;
            const blk = try v.dirBlock(dir, k);
            const i: u32 = @intCast((cookie.* & (bs - 1)) / DIRENT_SIZE);
            if (i >= blk.count) {
                cookie.* = (k + 1) << v.block_bits;
                continue;
            }
            cookie.* = if (i + 1 < blk.count) cookie.* - (cookie.* & (bs - 1)) + (i + 1) * DIRENT_SIZE else (k + 1) << v.block_bits;
            const name = try blk.name(i);
            if (i > 0 and std.mem.order(u8, try blk.name(i - 1), name) != .lt) return error.Damaged;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (name.len > name_buf.len) return error.NameTooLong;
            @memcpy(name_buf[0..name.len], name);
            out.name = name_buf[0..name.len];
            out.nid = try blk.nid(i);
            out.file_type = try blk.fileType(i);
            return true;
        }
        return false;
    }

    /// Find `name` in the directory `dir` and read its inode into `out`
    /// (which may be `dir`): by binary search among the directory's
    /// blocks, by their first names, then among the entries of the block
    /// it must be in, as the format means it to be found. "." and ".."
    /// are entries like the others.
    pub fn find(v: *Volume, dir: *const Inode, name: []const u8, out: *Inode) Error!void {
        const nid = try v.findNid(dir, name);
        return v.inode(nid, out);
    }

    /// `find`, but only the inode number: so that the inode is read in a
    /// frame of its own, not on top of the search's.
    pub noinline fn findNid(v: *Volume, dir: *const Inode, name: []const u8) Error!u64 {
        if (dir.kind != .directory) return error.NotDirectory;
        if (name.len > NAME_MAX) return error.NameTooLong;
        if (name.len == 0) return error.NotFound;
        const nblocks = std.math.divCeil(u64, dir.size, v.block_size) catch unreachable;
        var lo: u64 = 0;
        var hi: u64 = nblocks;
        var candidate: ?u64 = null;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const blk = try v.dirBlock(dir, mid);
            switch (std.mem.order(u8, name, try blk.name(0))) {
                .eq => return blk.nid(0),
                .lt => hi = mid,
                .gt => {
                    candidate = mid;
                    lo = mid + 1;
                },
            }
        }
        const blk = try v.dirBlock(dir, candidate orelse return error.NotFound);
        // Entry 0 is less than the name; the rest by binary search.
        var a: u32 = 1;
        var b: u32 = blk.count;
        while (a < b) {
            const mid = a + (b - a) / 2;
            switch (std.mem.order(u8, name, try blk.name(mid))) {
                .eq => return blk.nid(mid),
                .lt => b = mid,
                .gt => a = mid + 1,
            }
        }
        return error.NotFound;
    }

    /// The inode at `path` ("/" is the root; parts separated by slashes;
    /// "." and empty parts skipped; ".." is the entry of that name),
    /// into `out`. Symbolic links are not followed: one in the middle of
    /// the path is `error.NotDirectory`.
    pub fn lookupInto(v: *Volume, path: []const u8, out: *Inode) Error!void {
        try v.inode(v.root_nid, out);
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (part.len > NAME_MAX) return error.NameTooLong;
            if (out.kind != .directory) return error.NotDirectory;
            try v.find(out, part, out);
        }
    }
};

/// A directory block whose header was checked: `count` entries, then
/// their names.
const DirBlock = struct {
    data: []const u8,
    count: u32,

    /// The name of entry `i`: from its offset to the next entry's, or for
    /// the last to the block's end or a zero byte before it. Not empty,
    /// at most `NAME_MAX` bytes, after the entries, with no slash or zero
    /// byte in it.
    fn name(b: DirBlock, i: u32) Error![]const u8 {
        const start: usize = get(u16, b.data, i * DIRENT_SIZE + 8);
        if (start < b.count * DIRENT_SIZE or start >= b.data.len) return error.Damaged;
        const end: usize = if (i + 1 < b.count)
            get(u16, b.data, (i + 1) * DIRENT_SIZE + 8)
        else
            std.mem.indexOfScalarPos(u8, b.data, start, 0) orelse b.data.len;
        if (end <= start or end > b.data.len or end - start > NAME_MAX) return error.Damaged;
        const n = b.data[start..end];
        if (std.mem.indexOfAny(u8, n, "/\x00") != null) return error.Damaged;
        return n;
    }

    fn nid(b: DirBlock, i: u32) Error!u64 {
        const n = get(u64, b.data, i * DIRENT_SIZE);
        // The top bit says the inode is in the metabox, which is refused.
        if (n >> 63 != 0) return error.Damaged;
        return n;
    }

    fn fileType(b: DirBlock, i: u32) Error!u8 {
        const t = b.data[i * DIRENT_SIZE + 10];
        if (t > ft.SYMLINK) return error.Damaged;
        return t;
    }
};

/// Seconds and nanoseconds as nanoseconds since 1970, or null if they do
/// not fit or the nanoseconds are not below a second.
fn nanos(seconds: i64, nsec: u32) ?i64 {
    if (nsec >= std.time.ns_per_s) return null;
    const s = std.math.mul(i64, seconds, std.time.ns_per_s) catch return null;
    return std.math.add(i64, s, nsec) catch null;
}

/// CRC-32C, reflected, from the state `seed`, without the final
/// inversion: Linux's `crc32c(seed, ...)`.
pub fn crc32c(seed: u32, bytes: []const u8) u32 {
    var crc = seed;
    for (bytes) |b| crc = crc_table[(crc ^ b) & 0xFF] ^ (crc >> 8);
    return crc;
}

const crc_table: [256]u32 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*e, i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0x82F6_3B78 else c >> 1;
        e.* = c;
    }
    break :blk t;
};

/// The device number Linux's `new_encode_dev` makes of `major` and `minor`,
/// as an inode keeps it.
pub fn encodeDev(major: u32, minor: u32) u32 {
    return (minor & 0xFF) | ((major & 0xFFF) << 8) | ((minor & ~@as(u32, 0xFF)) << 12);
}

fn get(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}
