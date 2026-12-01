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
//! zeros); regular files, directories, symbolic links, devices, FIFOs and
//! sockets; modes, owners, groups, times, link counts and device numbers.
//! Refused: the compressed layouts (`error.Compressed`: an image for MyOS
//! is made without compression), images on several devices, the 48-bit
//! layout and compressed metadata (`error.Unsupported`), and incompatible
//! features this reader does not know (`error.UnknownFeature`).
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
//! kernel the blocks come from the page cache, `erofsfs.zig`). Whole blocks of a file's data go straight
//! into the caller's buffer.
//!
//! The caller keeps one call at a time on a volume (the kernel's
//! `erofsfs.zig` has a mutex around it). No kernel dependencies, so it is
//! tested on the host (`tests/host/erofs_test.zig`), against images that
//! `tools/mkerofs` makes, and Linux's `mkfs.erofs` and composefs's
//! `mkcomposefs` where the host has them.

const std = @import("std");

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
    /// Both only about compressed data, which is refused inode by inode.
    pub const LZ4_0PADDING: u32 = 0x01;
    pub const COMPR_CFGS: u32 = 0x02;
    pub const CHUNKED_FILE: u32 = 0x04;
    /// Extra devices (none are read: `extra_devices` must be 0); also the
    /// second compression head.
    pub const DEVICE_TABLE: u32 = 0x08;
    pub const ZTAILPACKING: u32 = 0x10;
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
    /// names are out of order or out of place.
    Damaged,
    /// Data in a compressed layout.
    Compressed,
    /// An inode format or chunk format this reader does not know.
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
            error.Compressed, error.Unsupported => error.Unsupported,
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
            .flat_plain, .flat_inline, .chunk_based => {},
            .compressed_full, .compressed_compact => return error.Compressed,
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
