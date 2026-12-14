//! FAT32: what is on a volume, checked as it is read, and changed in an
//! order that keeps a crash to the file being changed.
//!
//! For exchanging files with other systems (the EFI system partition, USB
//! sticks), not as the system's own filesystem (`docs/design-beyond-linux.md`,
//! decision 3). The reference is Microsoft's "FAT: General Overview of
//! On-Disk Format" (fatgen103), and where it leaves room, what Linux's
//! `vfat` driver and `mkfs.fat`/`fsck.fat` do.
//!
//! Everything read from the disk is untrusted. The boot sector is checked
//! field by field before anything else is read (`open`); every cluster
//! number is checked against the volume before it is followed; every walk
//! along a cluster chain is bounded (by the file's size, or by the largest
//! directory FAT allows) and watches for loops (Brent's method); a chain
//! that ends early, runs on past the file's size, or leads into a free, bad
//! or reserved cluster is a damaged file (`error.Damaged`). Nothing outside
//! the volume is ever asked of the disk: every sector number is compared
//! with the volume's size, which was compared with the disk's.
//!
//! What is kept between calls: one window of the FAT (up to 4 KiB, 1024
//! entries), one sector of data or directory, and where the last walk along
//! a chain got to. Enough that reading a file from start to end reads each
//! FAT sector once and each data sector once, however small the pieces it is
//! read in; nothing else. Every change goes through them, so they never go
//! stale (the kernel reads the disk through its page cache below this).
//!
//! **Large directories** (`INDEX_MIN_SLOTS` slots or more) have their names
//! hashed (`Index`): a lookup reads the one entry (and the long-name entries
//! before it) the hash gives, compared as a scan compares, instead of the
//! directory from its start; a name not there reads nothing. Made by the
//! first lookup in the directory, which reads it through; kept as entries
//! are written; up to `INDEXES` directories and `INDEX_BYTES` a volume,
//! from the caller's allocator (`index_alloc`), let go of when memory is
//! short (`index_room`).
//!
//! **Writing** (`startWriting`; the "Writing" part below). FAT has no
//! journal, so a crash can always cut a change short; what this keeps is
//! that it cuts short only the change it was in, by never letting a block
//! reach the medium before what it relies on. `Disk.flush` is the
//! barrier: everything written before it is on the medium when it
//! returns. The rules:
//!
//! 1. A directory entry that points at clusters is written only once the
//!    clusters' contents and their FAT entries are on the medium (a flush
//!    first, if anything was written since the last). So an entry never
//!    points at a free cluster or at data not yet there.
//! 2. Clusters are freed only once the entries that stopped pointing at
//!    them are on the medium. So a crash never leaves a freed cluster in
//!    a file, where a later allocation would give it to two. They
//!    wait for the next barrier anything makes (`freeChain`: up to
//!    `PENDING` chains, counted free meanwhile), not a flush each.
//! 3. A cluster a directory grows by is zeroed, and that is on the medium,
//!    before the FAT links it into the directory.
//! 4. A file's new size and first cluster are kept in memory (`File`) and
//!    written to its entry at `commitFile` (`fsync`, the kernel's
//!    committer, unmounting), by rule 1 after its data. A file's chain is
//!    therefore never shorter than its size on the medium; after a crash
//!    while it grew it may be longer (`fsck.fat` gives the old size back).
//! 5. A rename writes the new name (or the replaced file's entry) first,
//!    then a flush, then takes the old name away: a crash between leaves
//!    both names on the one file (`fsck.fat` reports them as sharing
//!    clusters), never neither. It is not atomic, and this is written down
//!    (`docs/persistence.md`).
//! 6. Both FATs are written alike (the second is a copy, unless the boot
//!    sector says only one is kept). The FAT's clean-unmount bit is
//!    cleared, and on the medium, before the first change, and set again
//!    after the last flush of a clean unmount, if it was set when the
//!    volume was opened. The FSInfo sector's free count is a hint, written
//!    when the volume is synced; a volume that was not cleanly unmounted
//!    has its free clusters counted instead.
//!
//! A failed write or flush makes the volume refuse every change after it,
//! and every `commitFile` and `sync` say `error.Io` (`failed`), until it
//! is opened again.
//!
//! The caller keeps one call at a time on a volume (the kernel's
//! `fatfs.zig` has a mutex around it): the buffers are the volume's.
//! No kernel dependencies, so it is tested on the host
//! (`tests/host/fat32_test.zig`), against images `tools/mkfat` makes and
//! ones Linux's `mkfs.fat` and `mcopy` make, with `fsck.fat` reading what
//! this writes, and with every crash state of its writes replayed.

const std = @import("std");

/// The largest logical sector this reads (the specification allows 512,
/// 1024, 2048 and 4096 bytes).
pub const MAX_SECTOR = 4096;
pub const MIN_SECTOR = 512;
/// Fewer clusters than this is FAT16 (or FAT12 below 4085), whatever the
/// boot sector calls itself: the cluster count is what decides.
pub const MIN_CLUSTERS = 65525;
/// The most clusters a FAT32 volume can have: the highest cluster number,
/// `MAX_CLUSTERS + 1`, is below the bad-cluster mark.
pub const MAX_CLUSTERS = 0x0FFF_FFF5;
/// A FAT32 entry is 28 bits; the high 4 are reserved and ignored on reading.
pub const ENTRY_MASK = 0x0FFF_FFFF;
/// The mark for a bad cluster, and the least end-of-chain mark (any of
/// 0x0FFFFFF8 ..= 0x0FFFFFFF ends a chain).
pub const BAD = 0x0FFF_FFF7;
pub const EOC = 0x0FFF_FFF8;
/// The end-of-chain mark written (what `mkfs.fat` and Linux write).
pub const END = 0x0FFF_FFFF;
/// FAT[1]'s bit that says the volume was cleanly unmounted (fatgen103,
/// "ClnShutBitMask"); the bit below it, "no I/O errors", is left alone.
pub const CLEAN_BIT = 0x0800_0000;
/// Numeric tails of made short names are looked for below this (`~1` to
/// `~16383`, more than Linux's `~999999` will ever be needed for).
pub const MAX_TAIL = 16384;
/// The most entries a directory may have (2 MiB of them): a directory's
/// chain is not followed further.
pub const MAX_DIR_ENTRIES = 65536;
/// The longest long name, in UTF-16 units; each is at most 3 bytes of UTF-8.
pub const MAX_LONG_NAME = 255;
pub const MAX_NAME_UTF8 = 3 * MAX_LONG_NAME;
/// Every directory entry is 32 bytes.
pub const ENTRY_SIZE = 32;

/// Directory entry attributes.
pub const ATTR = struct {
    pub const READ_ONLY = 0x01;
    pub const HIDDEN = 0x02;
    pub const SYSTEM = 0x04;
    pub const VOLUME_ID = 0x08;
    pub const DIRECTORY = 0x10;
    pub const ARCHIVE = 0x20;
    /// The four low bits together: a long-name entry.
    pub const LONG_NAME = 0x0F;
    pub const LONG_NAME_MASK = 0x3F;
};

/// Long-name entry: the last of a set (the first on the disk) has this in
/// its order byte.
pub const LAST_LONG_ENTRY = 0x40;

/// Where the fields of the boot sector are (byte offsets).
pub const bpb = struct {
    pub const jump = 0;
    pub const oem = 3;
    pub const bytes_per_sector = 11;
    pub const sectors_per_cluster = 13;
    pub const reserved = 14;
    pub const fats = 16;
    pub const root_entries = 17;
    pub const total16 = 19;
    pub const media = 21;
    pub const fat_size16 = 22;
    pub const hidden = 28;
    pub const total32 = 32;
    pub const fat_size32 = 36;
    pub const ext_flags = 40;
    pub const version = 42;
    pub const root_cluster = 44;
    pub const fsinfo = 48;
    pub const backup = 50;
    pub const boot_sig = 66;
    pub const volume_id = 67;
    pub const label = 71;
    pub const fs_type = 82;
    pub const signature = 510;
};

/// The FSInfo sector's fields and signatures.
pub const fsinfo = struct {
    pub const lead = 0;
    pub const struc = 484;
    pub const free = 488;
    pub const next = 492;
    pub const trail = 508;
    pub const LEAD_SIG = 0x4161_5252;
    pub const STRUC_SIG = 0x6141_7272;
    pub const TRAIL_SIG = 0xAA55_0000;
};

/// The disk under a volume: what it reads with. A block device of the
/// kernel's (`block/device.zig`) is one through a few lines of adapter;
/// this module does not import it, so that it stays one module with no
/// dependencies. `read` reads `count` blocks from `lba` into `buf`
/// (exactly their size); any failure is `error.Io`.
pub const Disk = struct {
    ctx: *const anyopaque,
    block_size: u32,
    blocks: u64,
    read: *const fn (ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void,
    /// Write `count` blocks at `lba` from `data`; null for a disk that
    /// cannot be written (`startWriting` refuses it).
    write: ?*const fn (ctx: *const anyopaque, lba: u64, count: u32, data: []const u8) error{Io}!void = null,
    /// When it returns, everything written before is on the medium (the
    /// barrier of the write order). Null: there is nothing to wait for.
    flush: ?*const fn (ctx: *const anyopaque) error{Io}!void = null,
};

/// Why a volume is not opened.
pub const OpenError = error{
    /// The device failed a read.
    Io,
    /// No FAT boot sector at all: no signature, or no jump instruction.
    NotFat,
    /// A FAT12 or FAT16 volume (by its cluster count): not read here.
    Fat12,
    Fat16,
    /// An exFAT volume: another format.
    ExFat,
    /// A boot sector that claims to be FAT but whose fields do not add up.
    BadBootSector,
    /// The volume is larger than the device it is on.
    DeviceTooSmall,
    /// A volume this reader does not handle: a FAT version other than 0,
    /// a logical sector smaller than the device's block, or a device block
    /// larger than 4096 bytes.
    Unsupported,
};

/// Why a file or directory cannot be read.
pub const Error = error{
    /// The device failed a read.
    Io,
    /// What is on the disk does not make sense: a cluster chain that ends
    /// early, runs on, loops, or leads into a free, bad or reserved cluster
    /// or off the volume; a directory that points nowhere.
    Damaged,
    NotFound,
    /// A part of the path that has to be a directory is a file.
    NotDirectory,
    /// A part of the path is longer than a name can be.
    NameTooLong,
    // What only a change can meet.
    /// Something has that name already.
    Exists,
    /// A directory that still holds something.
    NotEmpty,
    /// A directory where a file is needed.
    IsDirectory,
    /// The volume is full (or a directory has as many entries as FAT
    /// allows, or no short name is left for a long one).
    NoSpace,
    /// Larger than a FAT file can be (4 GiB less a byte).
    TooLarge,
    /// A name FAT cannot hold, or a directory moved into itself.
    Invalid,
    /// The volume is not being written (`startWriting`).
    ReadOnly,
};

/// The largest file FAT can hold.
pub const MAX_FILE: u64 = 0xFFFF_FFFF;

/// What an entry is.
pub const Kind = enum { file, directory };

/// A file or a directory, as its directory entry describes it.
pub const Entry = struct {
    kind: Kind,
    /// Its name: the long name if it has a good one that fits the buffer
    /// it was read into, else the short one. Valid until the next call.
    name: []const u8,
    /// Its short (8.3) name as text, which it can be found by too.
    short: [36]u8 = undefined,
    short_len: u8 = 0,
    first_cluster: u32,
    /// Bytes; 0 for a directory.
    size: u32,
    attributes: u8,
    /// Nanoseconds since 1970 (the times are taken as UTC, as Linux does
    /// by default): written, created, and the day it was last read.
    mtime: i64,
    ctime: i64,
    atime: i64,
    /// Where its short entry is on the volume, in 32-byte entries from the
    /// volume's start: different for every file, and the same each time
    /// (an inode number). 0 for the root directory, which has no entry.
    location: u64,
    /// The first cluster of the directory it is in (0 for the root
    /// directory itself), its short entry's place there (in entries), and
    /// how many long-name entries come right before it.
    dir: u32 = 0,
    slot: u32 = 0,
    long_slots: u8 = 0,

    /// The entry's short (8.3) name as text.
    pub fn shortName(e: *const Entry) []const u8 {
        return e.short[0..e.short_len];
    }
};

/// Where the last walk along a cluster chain got to: the cluster at
/// position `index` of the chain that starts at `start`; and its search
/// for a loop (`Volume.step`).
/// How many runs of chains are kept (`Volume.runs`): a file written in
/// one go is one run, so sixteen are that many files read at once, or
/// the pieces of a few that lie scattered.
const RUNS = 16;

/// Clusters one after another on the volume that are one after another
/// in a chain too: `len` of them (0: none), from position `index` of the
/// chain that starts at `start`, the first at `cluster`.
const Run = struct {
    start: u32 = 0,
    index: u32 = 0,
    cluster: u32 = 0,
    len: u32 = 0,
    used: u32 = 0,
};

const Hint = struct {
    start: u32 = 0,
    index: u32 = 0,
    cluster: u32 = 0,
    tortoise: u32 = 0,
    power: u32 = 1,
    steps: u32 = 0,
};

/// The most long-name entries one name has (20 of 13 units: 260, room for
/// `MAX_LONG_NAME`).
pub const MAX_LONG_ENTRIES = 20;

/// How many directories a volume keeps an index of at most, and the most
/// bytes their tables take together.
pub const INDEXES = 8;
pub const INDEX_BYTES = 1024 * 1024;
/// A directory of fewer slots than this is read through to find a name,
/// not indexed (two clusters of 4 KiB).
pub const INDEX_MIN_SLOTS = 256;
/// How many chains wait to be freed at most (`Volume.freeChain`).
pub const PENDING = 64;

/// An index of a large directory's names: where in the directory an entry
/// of a name may be, so that a lookup reads one entry (and the long-name
/// entries before it) instead of the whole directory, and a name that is
/// not there reads nothing.
///
/// A hash table with linear probing, a `u32` a name: the high bits of the
/// name's hash (`nameHash`, ASCII letters folded, as names are compared)
/// above the slot of its short entry plus one (0: empty). An entry is put
/// in by each of the names it is found by (its name and its short name,
/// once if they are the same). The index is a superset: every slot it
/// gives is read and compared as a scan compares (`Volume.entryNamed`),
/// so an entry removed (or a slot taken by another name since) is passed
/// over, and removals leave the index alone. What it must have is every
/// entry there is: it is made by reading the whole directory
/// (`Volume.buildIndex`), and every entry written after is put in
/// (`Volume.addEntries`); a directory freed takes its index along
/// (`forgetIndex`). Made for a directory of `INDEX_MIN_SLOTS` or more the
/// first time a name is looked for in it, with room for half as many
/// names again as it has slots; past three quarters full it is let go of
/// (and made again by the next lookup).
const Index = struct {
    const SLOT_BITS = 17;
    const SLOT_MASK = (1 << SLOT_BITS) - 1;

    /// The directory's first cluster.
    dir: u32 = 0,
    /// Empty: the place is free.
    table: []u32 = &.{},
    keys: u32 = 0,
    /// `Volume.index_clock` when it was last used.
    used: u32 = 0,

    comptime {
        std.debug.assert(MAX_DIR_ENTRIES < SLOT_MASK);
    }

    /// The entry at `slot` put in by `name` and `short`; false if the
    /// table is too full for it.
    fn add(ix: *Index, name: []const u8, short: []const u8, slot: u32) bool {
        if (!ix.put(nameHash(name), slot)) return false;
        return std.ascii.eqlIgnoreCase(name, short) or ix.put(nameHash(short), slot);
    }

    fn put(ix: *Index, h: u32, slot: u32) bool {
        const val = (h & ~@as(u32, SLOT_MASK)) | (slot + 1);
        const mask: u32 = @intCast(ix.table.len - 1);
        var i = h & mask;
        while (ix.table[i] != 0) : (i = (i + 1) & mask) {
            if (ix.table[i] == val) return true;
        }
        if ((ix.keys + 1) * 4 > ix.table.len * 3) return false;
        ix.table[i] = val;
        ix.keys += 1;
        return true;
    }
};

/// FNV-1a of `name` with its ASCII letters in lower case, folded to 32
/// bits: names that a lookup takes for the same hash the same.
fn nameHash(name: []const u8) u32 {
    var h: u64 = 0xcbf29ce484222325;
    for (name) |c| h = (h ^ std.ascii.toLower(c)) *% 0x100000001b3;
    return @truncate(h ^ (h >> 32));
}

/// A FAT32 volume, open. Large (its buffers are in it): made in place with
/// `open`, not copied.
pub const Volume = struct {
    disk: Disk,
    bytes_per_sector: u32,
    sectors_per_cluster: u32,
    cluster_bytes: u32,
    /// Device blocks in one logical sector.
    blocks_per_sector: u32,
    reserved: u32,
    fat_count: u32,
    fat_sectors: u32,
    /// The FAT that is read: the first, unless mirroring is off.
    active_fat: u32,
    root_cluster: u32,
    total_sectors: u32,
    /// The sector of cluster 2.
    data_start: u32,
    cluster_count: u32,
    volume_id: u32,
    label: [11]u8,
    /// The FSInfo sector's count of free clusters, if it has a believable one.
    free_hint: ?u32,
    /// Whether the backup boot sector says what the boot sector says (null:
    /// there is none to compare).
    backup_matches: ?bool,
    /// The FAT's second entry says the volume was not cleanly unmounted,
    /// or had I/O errors, last time.
    dirty: bool,
    /// Device reads made: for tests of what the buffers save.
    reads: u64 = 0,
    /// The name `scan` is looking for (`findInto`); null: every entry.
    scan_for: ?[]const u8 = null,
    /// The one slot `scan` gives (`entryNamed`): the entries before it are
    /// read only for the long name they may make for it; null: any.
    scan_only: ?u32 = null,
    /// Steps taken along cluster chains (`step`): for tests of what the
    /// runs kept save.
    walked: u64 = 0,

    // Indexes of large directories' names (`Index`).
    /// Where their tables come from; null: no directory is indexed. The
    /// caller sets it after `open`, and gives them back with `deinit`.
    index_alloc: ?std.mem.Allocator = null,
    /// Asked before every lookup that would use or make an index: false
    /// when memory is short, and then every index is let go of. Null:
    /// there is always room.
    index_room: ?*const fn () bool = null,
    /// The fewest slots a directory indexed has (`INDEX_MIN_SLOTS`; tests
    /// index small ones).
    index_min: u32 = INDEX_MIN_SLOTS,
    indexes: [INDEXES]Index = @splat(.{}),
    /// Bytes their tables take together (at most `INDEX_BYTES`), and the
    /// clock that says which was used last.
    index_bytes: usize = 0,
    index_clock: u32 = 0,
    /// Indexes made, and lookups answered by one: for tests.
    index_builds: u64 = 0,
    index_lookups: u64 = 0,
    /// Room for the names read while an index is made.
    index_name: [MAX_NAME_UTF8]u8 = undefined,

    hint: Hint = .{},
    /// Runs of clusters one after another in chains walked lately
    /// (`clusterAt`), and which of them the walk is in (`step` makes it
    /// longer); the clock that says which was used last.
    runs: [RUNS]Run = @splat(.{}),
    run_cur: ?usize = null,
    run_clock: u32 = 0,
    /// The FAT sectors in `fat_buf`: `fat_first ..< fat_first + fat_len`
    /// (sector numbers of the volume); `fat_len` 0 when it holds none.
    fat_first: u64 = 0,
    fat_len: u32 = 0,
    /// The sector in `sector_buf`, or null.
    sector_at: ?u64 = null,
    fat_buf: [MAX_SECTOR]u8 align(8) = undefined,
    sector_buf: [MAX_SECTOR]u8 align(8) = undefined,
    /// A long name as it is put together, in UTF-16 units.
    long: [20 * 13]u16 = undefined,
    /// Room for a name while a path is looked up.
    name_buf: [MAX_NAME_UTF8]u8 = undefined,

    // Writing (`startWriting`).
    /// Changes may be made.
    writable: bool = false,
    /// A write or flush failed: no more changes, every sync says `Io`.
    failed: bool = false,
    /// Every FAT is written (false: the boot sector says only the active
    /// one is kept).
    mirrored: bool = true,
    /// The FSInfo sector (0: none, or not a good one) and its hint of
    /// where to look for a free cluster.
    fsinfo_at: u32 = 0,
    next_free: u32 = 2,
    /// Free clusters, when known (from FSInfo on a clean volume, or
    /// counted); kept as clusters are taken and freed.
    free_count: ?u32 = null,
    /// The time of the changes being made, in nanoseconds since 1970
    /// (UTC): the caller sets it before each call.
    now: i64 = FAT_EPOCH,
    /// Written since the last flush: contents and FAT entries (`data`),
    /// directory entries (`entries`). Rule 1 waits for the first, rule 2
    /// for both.
    unflushed_data: bool = false,
    unflushed_entries: bool = false,
    /// The sectors of `fat_buf` changed and not yet written (bit i: the
    /// i-th sector of the window).
    fat_dirty: u8 = 0,
    /// Device writes and flushes made: for tests.
    writes: u64 = 0,
    flushes: u64 = 0,
    /// Barriers passed (`barrier`): everything written before the n-th
    /// is on the medium.
    barriers: u64 = 0,
    /// Chains whose entries are gone, to be freed once that is on the
    /// medium (rule 2, `freeChain`): their first clusters, and `barriers`
    /// when the last was added. Their clusters are counted free already.
    pending: [PENDING]struct { start: u32, count: u32 } = undefined,
    pending_n: u32 = 0,
    pending_at: u64 = 0,
    /// A name being made, in UTF-16 units; numeric tails taken (`~N`).
    units: [MAX_LONG_NAME]u16 = undefined,
    tails: [MAX_TAIL / 64]u64 = undefined,

    /// Open the volume on `disk`: read and check its boot sector, its
    /// FSInfo sector and its backup boot sector. `v` is filled in place.
    pub fn open(v: *Volume, disk: Disk) OpenError!void {
        // Field by field: a whole `Volume` built at once could be built on
        // the stack first, and it is larger than a kernel stack frame may be.
        v.disk = disk;
        v.bytes_per_sector = 0;
        v.sectors_per_cluster = 0;
        v.cluster_bytes = 0;
        v.blocks_per_sector = 0;
        v.reserved = 0;
        v.fat_count = 0;
        v.fat_sectors = 0;
        v.active_fat = 0;
        v.root_cluster = 0;
        v.total_sectors = 0;
        v.data_start = 0;
        v.cluster_count = 0;
        v.volume_id = 0;
        v.label = @splat(' ');
        v.free_hint = null;
        v.backup_matches = null;
        v.dirty = false;
        v.reads = 0;
        v.walked = 0;
        v.run_clock = 0;
        v.scan_for = null;
        v.scan_only = null;
        v.index_alloc = null;
        v.index_room = null;
        v.index_min = INDEX_MIN_SLOTS;
        v.indexes = @splat(.{});
        v.index_bytes = 0;
        v.index_clock = 0;
        v.index_builds = 0;
        v.index_lookups = 0;
        v.barriers = 0;
        v.pending_n = 0;
        v.pending_at = 0;
        v.forgetWalks();
        v.fat_len = 0;
        v.sector_at = null;
        v.writable = false;
        v.failed = false;
        v.mirrored = true;
        v.fsinfo_at = 0;
        v.next_free = 2;
        v.free_count = null;
        v.now = FAT_EPOCH;
        v.unflushed_data = false;
        v.unflushed_entries = false;
        v.fat_dirty = 0;
        v.writes = 0;
        v.flushes = 0;
        if (disk.block_size < MIN_SECTOR or disk.block_size > MAX_SECTOR or !std.math.isPowerOfTwo(disk.block_size)) return error.Unsupported;
        if (disk.blocks == 0) return error.NotFat;
        const b = v.sector_buf[0..disk.block_size];
        try v.readBlocks(0, 1, b);
        try v.parseBootSector(b);
        // From here on sectors are the volume's own size.
        v.free_hint = v.fsinfoSector();
        try v.compareBackup();
        // FAT[1]: bit 27 set when the volume was cleanly unmounted, bit 26
        // when it had no I/O errors (fatgen103, "FAT32 ... ClnShutBitMask").
        const second = v.fatEntry(1) catch |e| return switch (e) {
            error.Io => error.Io,
            else => error.BadBootSector,
        };
        v.dirty = second & 0x0800_0000 == 0 or second & 0x0400_0000 == 0;
    }

    fn readBlocks(v: *Volume, lba: u64, count: u32, buf: []u8) error{Io}!void {
        v.reads += 1;
        return v.disk.read(v.disk.ctx, lba, count, buf);
    }

    /// Check the boot sector's fields, and keep what they say. The order of
    /// the checks is fatgen103's: what kind of FAT it is comes from the
    /// count of clusters, not from the type string.
    fn parseBootSector(v: *Volume, b: []const u8) OpenError!void {
        if (get(u16, b, bpb.signature) != 0xAA55) return error.NotFat;
        if (std.mem.eql(u8, b[bpb.oem..][0..8], "EXFAT   ")) return error.ExFat;
        // A jump over the BPB: EB xx 90 or E9 xx xx.
        if (!((b[0] == 0xEB and b[2] == 0x90) or b[0] == 0xE9)) return error.NotFat;

        const bps: u32 = get(u16, b, bpb.bytes_per_sector);
        if (bps < MIN_SECTOR or bps > MAX_SECTOR or !std.math.isPowerOfTwo(bps)) return error.BadBootSector;
        const spc: u32 = b[bpb.sectors_per_cluster];
        if (spc == 0 or !std.math.isPowerOfTwo(spc)) return error.BadBootSector;
        const reserved: u32 = get(u16, b, bpb.reserved);
        if (reserved == 0) return error.BadBootSector;
        const fats: u32 = b[bpb.fats];
        if (fats == 0) return error.BadBootSector;
        const media = b[bpb.media];
        if (media != 0xF0 and media < 0xF8) return error.BadBootSector;
        const root_entries: u32 = get(u16, b, bpb.root_entries);
        const fat16: u32 = get(u16, b, bpb.fat_size16);
        const fat_size: u32 = if (fat16 != 0) fat16 else get(u32, b, bpb.fat_size32);
        if (fat_size == 0) return error.BadBootSector;
        const tot16: u32 = get(u16, b, bpb.total16);
        const total: u32 = if (tot16 != 0) tot16 else get(u32, b, bpb.total32);
        if (total == 0) return error.BadBootSector;

        // fatgen103, "FAT Type Determination".
        const root_sectors: u64 = (@as(u64, root_entries) * ENTRY_SIZE + bps - 1) / bps;
        const meta: u64 = @as(u64, reserved) + @as(u64, fats) * fat_size + root_sectors;
        if (meta >= total) return error.BadBootSector;
        const clusters: u64 = (total - meta) / spc;
        if (clusters < 4085) return error.Fat12;
        if (clusters < MIN_CLUSTERS) return error.Fat16;

        // FAT32 from here: no fixed root directory, sizes in the 32-bit fields.
        if (root_entries != 0 or fat16 != 0) return error.BadBootSector;
        if (clusters > MAX_CLUSTERS) return error.BadBootSector;
        // The FAT has an entry for every cluster, and the two reserved ones.
        if (@as(u64, fat_size) * bps / 4 < clusters + 2) return error.BadBootSector;
        if (get(u16, b, bpb.version) != 0) return error.Unsupported;
        const flags = get(u16, b, bpb.ext_flags);
        // Bit 7: only one FAT is kept up to date, the one in bits 0-3.
        const active: u32 = if (flags & 0x80 != 0) flags & 0x0F else 0;
        if (active >= fats) return error.BadBootSector;
        const root_c = get(u32, b, bpb.root_cluster);
        if (root_c < 2 or root_c > clusters + 1) return error.BadBootSector;
        // The volume is on the device, in whole device blocks.
        if (bps < v.disk.block_size) return error.Unsupported;
        const per = bps / v.disk.block_size;
        const blocks_needed = @as(u64, total) * per;
        if (blocks_needed > v.disk.blocks) return error.DeviceTooSmall;

        v.bytes_per_sector = bps;
        v.sectors_per_cluster = spc;
        v.cluster_bytes = bps * spc;
        v.blocks_per_sector = per;
        v.reserved = reserved;
        v.fat_count = fats;
        v.fat_sectors = fat_size;
        v.active_fat = active;
        v.mirrored = flags & 0x80 == 0;
        v.root_cluster = root_c;
        v.total_sectors = total;
        v.data_start = @intCast(meta); // below `total`
        v.cluster_count = @intCast(clusters);
        if (b[bpb.boot_sig] == 0x29) {
            v.volume_id = get(u32, b, bpb.volume_id);
            @memcpy(&v.label, b[bpb.label..][0..11]);
        }
    }

    /// The free-cluster count of the FSInfo sector, if it is there, has its
    /// three signatures and a count that can be true. A missing or damaged
    /// FSInfo is no reason not to read the volume (Linux ignores it too):
    /// it is only a hint. The boot sector is still in the sector buffer.
    fn fsinfoSector(v: *Volume) ?u32 {
        const at: u32 = get(u16, &v.sector_buf, bpb.fsinfo);
        if (at == 0 or at >= v.reserved) return null;
        const s = v.sector(at) catch return null;
        if (get(u32, s, fsinfo.lead) != fsinfo.LEAD_SIG or get(u32, s, fsinfo.struc) != fsinfo.STRUC_SIG or get(u32, s, fsinfo.trail) != fsinfo.TRAIL_SIG) return null;
        v.fsinfo_at = at;
        const next = get(u32, s, fsinfo.next);
        if (v.validCluster(next)) v.next_free = next;
        const free = get(u32, s, fsinfo.free);
        return if (free <= v.cluster_count) free else null;
    }

    /// Compare the backup boot sector (normally sector 6) with the boot
    /// sector, as `fsck.fat` does: its BPB, the first 90 bytes. A
    /// difference is told (`backup_matches`), not refused.
    fn compareBackup(v: *Volume) OpenError!void {
        var boot: [90]u8 = undefined;
        const s0 = v.sector(0) catch |e| return if (e == error.Io) error.Io else error.BadBootSector;
        @memcpy(&boot, s0[0..90]);
        const at: u32 = get(u16, &boot, bpb.backup);
        const info: u32 = get(u16, &boot, bpb.fsinfo);
        if (at == 0 or at >= v.reserved or at == info) return;
        const s = v.sector(at) catch |e| return if (e == error.Io) error.Io else error.BadBootSector;
        v.backup_matches = std.mem.eql(u8, s[0..90], &boot);
    }

    /// Read volume sector `n` into `buf` (its size). Never past the volume.
    fn readSector(v: *Volume, n: u64, count: u32, buf: []u8) Error!void {
        const end = std.math.add(u64, n, count) catch return error.Damaged;
        if (count == 0 or end > v.total_sectors) return error.Damaged;
        std.debug.assert(buf.len == @as(usize, count) * v.bytes_per_sector);
        v.readBlocks(n * v.blocks_per_sector, count * v.blocks_per_sector, buf) catch return error.Io;
    }

    /// Volume sector `n`, through the sector buffer.
    fn sector(v: *Volume, n: u64) Error![]const u8 {
        const buf = v.sector_buf[0..v.bytes_per_sector];
        if (v.sector_at != n) {
            v.sector_at = null;
            try v.readSector(n, 1, buf);
            v.sector_at = n;
        }
        return buf;
    }

    /// Whether `c` is a cluster of the volume's data area.
    pub fn validCluster(v: *const Volume, c: u32) bool {
        return c >= 2 and c <= v.cluster_count + 1;
    }

    /// The first sector of cluster `c` (valid).
    fn clusterSector(v: *const Volume, c: u32) u64 {
        return v.data_start + @as(u64, c - 2) * v.sectors_per_cluster;
    }

    /// The FAT's entry for cluster `c` (at most `cluster_count + 1`), with
    /// its high 4 bits cleared. The FAT is read through a window of up to
    /// 4 KiB, so a walk along a chain reads each FAT sector once.
    pub fn fatEntry(v: *Volume, c: u32) Error!u32 {
        if (c > v.cluster_count + 1) return error.Damaged;
        const byte: u64 = @as(u64, c) * 4;
        const fat_start: u64 = v.reserved + @as(u64, v.active_fat) * v.fat_sectors;
        const rel = byte / v.bytes_per_sector; // below `fat_sectors`: checked when opened
        const s = fat_start + rel;
        if (v.fat_len == 0 or s < v.fat_first or s >= v.fat_first + v.fat_len) {
            try v.writeFatWindow();
            const per_window: u32 = MAX_SECTOR / v.bytes_per_sector;
            const first_rel = rel - rel % per_window;
            const len: u32 = @intCast(@min(per_window, v.fat_sectors - first_rel));
            v.fat_len = 0;
            try v.readSector(fat_start + first_rel, len, v.fat_buf[0 .. len * v.bytes_per_sector]);
            v.fat_first = fat_start + first_rel;
            v.fat_len = len;
        }
        const at: usize = @intCast((s - v.fat_first) * v.bytes_per_sector + byte % v.bytes_per_sector);
        return get(u32, &v.fat_buf, at) & ENTRY_MASK;
    }

    /// The cluster after `c` in its chain, or null if `c` is the last.
    /// A free (0), reserved (1), bad or out-of-range mark is damage.
    pub fn nextCluster(v: *Volume, c: u32) Error!?u32 {
        const n = try v.fatEntry(c);
        if (n >= EOC) return null;
        if (!v.validCluster(n)) return error.Damaged;
        return n;
    }

    /// The cluster at position `index` of the chain from `start`, or null
    /// if the chain ends before it. At most `index` steps, fewer from where
    /// the last walk along the same chain got to (a file read from start to
    /// end, or a directory listed, is walked once).
    ///
    /// And from the runs kept of chains walked before (`runs`, as Linux's
    /// `fat_cache`): a position in a run is there at once, and one past
    /// every run kept is walked to from the end of the nearest below it.
    /// One place in one chain was kept before: a read before it, or of
    /// another file in between, walked from the file's first cluster
    /// again (a random read of a large file half its chain on average).
    fn clusterAt(v: *Volume, start: u32, index: u32) Error!?u32 {
        if (!v.validCluster(start)) return error.Damaged;
        if (v.hint.start == start and v.hint.index == index) return v.hint.cluster;
        // The nearest place known at or below `index`: the walk's own, a
        // run's cluster (or its last, if the run ends below), else the
        // chain's first.
        var from: Hint = if (v.hint.start == start and v.hint.index < index) v.hint else .{ .start = start, .cluster = start, .tortoise = start };
        var from_run: ?usize = if (v.hint.start == start and v.hint.index < index) v.run_cur else null;
        var fresh = from.index == 0 and from.cluster == start;
        for (&v.runs, 0..) |*r, i| {
            if (r.len == 0 or r.start != start or r.index > index) continue;
            const at = @min(index, r.index + r.len - 1);
            if (at < from.index or (at == from.index and !fresh)) continue;
            const c = r.cluster + (at - r.index);
            from = .{ .start = start, .index = at, .cluster = c, .tortoise = c };
            from_run = i;
            fresh = false;
        }
        v.hint = from;
        v.run_cur = from_run;
        if (from_run) |i| v.touchRun(i) else v.newRun();
        while (v.hint.index < index) {
            if (try v.step() == null) return null;
        }
        return v.hint.cluster;
    }

    /// Nothing known of any chain any more: one was cut or freed, and its
    /// clusters may be another's next.
    fn forgetWalks(v: *Volume) void {
        v.hint = .{};
        v.runs = @splat(.{});
        v.run_cur = null;
    }

    fn touchRun(v: *Volume, i: usize) void {
        v.run_clock +%= 1;
        v.runs[i].used = v.run_clock;
    }

    /// A run of one cluster where the walk is, in the place of the run
    /// used longest ago: the walk makes it longer (`step`).
    fn newRun(v: *Volume) void {
        var oldest: usize = 0;
        for (v.runs, 0..) |r, i| {
            if (r.len == 0) {
                oldest = i;
                break;
            }
            // (The clock wraps after four thousand million walks; a run
            // then looks newer than it is until it is used again.)
            if (v.run_clock -% r.used > v.run_clock -% v.runs[oldest].used) oldest = i;
        }
        v.runs[oldest] = .{ .start = v.hint.start, .index = v.hint.index, .cluster = v.hint.cluster, .len = 1 };
        v.run_cur = oldest;
        v.touchRun(oldest);
    }

    /// Move the walk one cluster along its chain; null (and no move) at its
    /// end. Brent's method finds a loop as the chain is walked, across
    /// calls too: the walk keeps a cluster it has passed (`tortoise`) and
    /// moves it up to where it is after 1, 2, 4, 8... steps; a walk that
    /// comes back to it is going round.
    fn step(v: *Volume) Error!?u32 {
        const h = &v.hint;
        v.walked += 1;
        const n = (try v.nextCluster(h.cluster)) orelse return null;
        if (n == h.tortoise) return error.Damaged;
        const was = h.cluster;
        h.cluster = n;
        h.index += 1;
        h.steps += 1;
        if (h.steps == h.power) {
            h.tortoise = n;
            h.power *|= 2;
            h.steps = 0;
        }
        // The run the walk is in grows by a cluster that follows the last
        // one; a cluster elsewhere begins a run of its own.
        const grows = if (v.run_cur) |i| blk: {
            const r = &v.runs[i];
            break :blk r.start == h.start and r.index + r.len == h.index and n == was + 1 and r.cluster + r.len == n;
        } else false;
        if (grows) v.runs[v.run_cur.?].len += 1 else v.newRun();
        return n;
    }

    /// Where the walk along a chain is (`clusterAt`, `step`): for a caller
    /// that walks ahead of a reader (`pieceOf`) and puts the walk back
    /// where the reader left it, so the reader goes on from there and does
    /// not walk its chain from the start again.
    pub const Walk = struct { hint: Hint, run_cur: ?usize };

    /// Where the walk is now, for `walkBack` to put it back.
    pub fn walkNow(v: *const Volume) Walk {
        return .{ .hint = v.hint, .run_cur = v.run_cur };
    }

    /// (The run the walk was in may have been given to another meanwhile:
    /// `step` looks at it before it adds to it.)
    pub fn walkBack(v: *Volume, w: Walk) void {
        v.hint = w.hint;
        v.run_cur = w.run_cur;
    }

    /// A piece of a chain on the volume: `clusters` clusters from the one
    /// whose first sector is `sector`.
    pub const Piece = struct { sector: u64, clusters: u32 };

    /// Where the clusters at positions `index` and after of the chain from
    /// `start` lie, as far as they follow one another on the volume and at
    /// most `max` of them. Null if the chain ends before `index`. For a
    /// caller that reads a file ahead: the sectors to have ready, wherever
    /// the chain goes. The walk is left at the end of the piece, so the
    /// next piece is asked for at no cost.
    pub fn pieceOf(v: *Volume, start: u32, index: u32, max: u32) Error!?Piece {
        if (max == 0) return null;
        const first = (try v.clusterAt(start, index)) orelse return null;
        var last = first;
        var n: u32 = 1;
        while (n < max) : (n += 1) {
            const next = (try v.step()) orelse break;
            if (next != last + 1) break;
            last = next;
        }
        return .{ .sector = v.clusterSector(first), .clusters = n };
    }

    /// Read up to `buf.len` bytes at `offset` of the file of `size` bytes
    /// whose chain starts at `start`. Returns the bytes read: 0 at or past
    /// the end. `error.Damaged` if the chain is not as long as the size
    /// says: shorter (found when the read gets there), or longer (found
    /// when a read reaches the end of the file).
    pub fn read(v: *Volume, start: u32, size: u32, offset: u64, buf: []u8) Error!usize {
        if (offset >= size or buf.len == 0) return 0;
        const want: usize = @intCast(@min(buf.len, size - offset));
        const cb = v.cluster_bytes;
        // Every cluster of the file, and no more, is on the volume.
        const clusters = (@as(u64, size) + cb - 1) / cb;
        if (start == 0 or clusters > v.cluster_count) return error.Damaged;
        var pos = offset;
        var c = (try v.clusterAt(start, @intCast(pos / cb))) orelse return error.Damaged;
        var done: usize = 0;
        const bps = v.bytes_per_sector;
        while (true) {
            // The part of this cluster that is wanted.
            const in_cluster: u32 = @intCast(pos % cb);
            const n: usize = @min(want - done, cb - in_cluster);
            const first = v.clusterSector(c);
            var at: u32 = in_cluster;
            const end: u32 = in_cluster + @as(u32, @intCast(n));
            while (at < end) {
                const s = first + at / bps;
                const in_sector = at % bps;
                const out = buf[done..];
                if (in_sector == 0 and end - at >= bps) {
                    // Whole sectors straight into the buffer.
                    const whole: u32 = (end - at) / bps;
                    try v.readSector(s, whole, out[0 .. whole * bps]);
                    done += whole * bps;
                    at += whole * bps;
                } else {
                    const data = try v.sector(s);
                    const k = @min(end - at, bps - in_sector);
                    @memcpy(out[0..k], data[in_sector..][0..k]);
                    done += k;
                    at += k;
                }
            }
            pos += n;
            if (done == want) break;
            // The walk is at `c`: `clusterAt` left it there, or the last step.
            c = (try v.step()) orelse return error.Damaged; // shorter than its size
        }
        // At the end of the file, its chain ends too.
        if (pos == size and try v.nextCluster(c) != null) return error.Damaged;
        return done;
    }

    // What follows fills entries through pointers rather than returning
    // them: in a kernel built for debugging each layer that returned one
    // would keep copies of it in its stack frame, and a path walk is many
    // layers deep under a system call.

    /// The root directory, as an entry, into `out`.
    pub fn rootInto(v: *const Volume, out: *Entry) void {
        out.kind = .directory;
        out.name = "/";
        out.short_len = 0;
        out.first_cluster = v.root_cluster;
        out.size = 0;
        out.attributes = ATTR.DIRECTORY;
        out.mtime = FAT_EPOCH;
        out.ctime = FAT_EPOCH;
        out.atime = FAT_EPOCH;
        out.location = 0;
        out.dir = 0;
        out.slot = 0;
        out.long_slots = 0;
    }

    /// The next entry of the directory whose chain starts at `dir`, from
    /// the place `cookie` stands for (0: the start), with its name in
    /// `name_buf`; null at the end. `cookie` is moved past it: it is the
    /// number of the next 32-byte entry to look at, below
    /// `MAX_DIR_ENTRIES`. Free entries, volume labels, "." and "..", and
    /// entries that make no sense are skipped; a long name that is
    /// damaged, cut off or not this entry's (its checksum) is passed over
    /// for the short name.
    pub fn nextEntry(v: *Volume, dir: u32, cookie: *u64, name_buf: []u8) Error!?Entry {
        var e: Entry = undefined;
        return if (try v.scan(dir, cookie, name_buf, .listing, &e)) e else null;
    }

    /// `nextEntry` into `out`: false at the end.
    pub fn nextEntryInto(v: *Volume, dir: u32, cookie: *u64, name_buf: []u8, out: *Entry) Error!bool {
        return v.scan(dir, cookie, name_buf, .listing, out);
    }

    const Want = enum { listing, dotdot };

    fn scan(v: *Volume, dir: u32, cookie: *u64, name_buf: []u8, want: Want, out: *Entry) Error!bool {
        const per_cluster = v.cluster_bytes / ENTRY_SIZE;
        var long: LongState = .{};
        while (cookie.* < MAX_DIR_ENTRIES) {
            const slot: u32 = @intCast(cookie.*);
            if (v.scan_only) |only| if (slot > only) return false;
            const c = (try v.clusterAt(dir, slot / per_cluster)) orelse {
                cookie.* = MAX_DIR_ENTRIES;
                return false;
            };
            const byte = (slot % per_cluster) * ENTRY_SIZE;
            const s = v.clusterSector(c) + byte / v.bytes_per_sector;
            const data = try v.sector(s);
            const e = data[byte % v.bytes_per_sector ..][0..ENTRY_SIZE];
            cookie.* += 1;
            if (e[0] == 0) {
                // The end: nothing used follows (fatgen103).
                cookie.* = MAX_DIR_ENTRIES;
                return false;
            }
            if (e[0] == 0xE5) {
                long = .{};
                continue;
            }
            const attr = e[11];
            if (attr & ATTR.LONG_NAME_MASK == ATTR.LONG_NAME) {
                long.add(v, e);
                continue;
            }
            const pieces = long;
            long = .{};
            if (attr & ATTR.VOLUME_ID != 0) continue; // the label, or nonsense
            const dot = isDot(e);
            if (want == .dotdot) {
                if (dot != 2) continue;
                v.fill(out, e, s, byte, "..");
                out.dir = dir;
                out.slot = slot;
                out.long_slots = 0;
                out.short_len = 0;
                return true;
            }
            if (dot != 0) continue;
            if (v.scan_only) |only| if (slot != only) continue;
            const short_len = shortName(e, &out.short) orelse continue; // not a name
            const short = out.short[0..short_len];
            const long_name = if (pieces.complete(e)) v.longName(pieces, name_buf) else null;
            const name = long_name orelse copyName(name_buf, short) orelse continue;
            // Looked for by name (`findInto`): an entry that is not the one
            // is passed over before the rest of it is made out (its three
            // times were a fifth of a lookup in a large directory).
            if (v.scan_for) |wanted| {
                if (!std.ascii.eqlIgnoreCase(name, wanted) and !std.ascii.eqlIgnoreCase(short, wanted)) continue;
            }
            v.fill(out, e, s, byte, name);
            out.dir = dir;
            out.slot = slot;
            out.long_slots = if (pieces.complete(e)) pieces.count else 0;
            out.short_len = @intCast(short_len);
            return true;
        }
        return false;
    }

    fn fill(v: *const Volume, out: *Entry, e: *const [32]u8, sector_n: u64, byte: u32, name: []const u8) void {
        const attr = e[11];
        const dir = attr & ATTR.DIRECTORY != 0;
        out.kind = if (dir) .directory else .file;
        out.name = name;
        out.first_cluster = (@as(u32, get(u16, e, 20)) << 16) | get(u16, e, 26);
        out.size = if (dir) 0 else get(u32, e, 28);
        out.attributes = attr;
        out.mtime = fatTime(get(u16, e, 24), get(u16, e, 22), 0) orelse FAT_EPOCH;
        out.ctime = fatTime(get(u16, e, 16), get(u16, e, 14), e[13]) orelse out.mtime;
        out.atime = fatTime(get(u16, e, 18), 0, 0) orelse out.mtime;
        out.location = (sector_n * v.bytes_per_sector + byte % v.bytes_per_sector) / ENTRY_SIZE;
    }

    /// The long name `pieces` put together, as UTF-8 in `buf`; null if it
    /// is not a name (empty, too long, an unpaired surrogate, a slash or a
    /// control character, "." or "..") or does not fit `buf`.
    fn longName(v: *const Volume, pieces: LongState, buf: []u8) ?[]const u8 {
        const units = v.long[0 .. @as(usize, pieces.count) * 13];
        const len = std.mem.indexOfScalar(u16, units, 0) orelse units.len;
        if (len == 0 or len > MAX_LONG_NAME) return null;
        var out: usize = 0;
        var i: usize = 0;
        while (i < len) : (i += 1) {
            var cp: u21 = units[i];
            if (cp >= 0xD800 and cp <= 0xDBFF) {
                if (i + 1 >= len or units[i + 1] < 0xDC00 or units[i + 1] > 0xDFFF) return null;
                cp = 0x10000 + ((cp - 0xD800) << 10) + (units[i + 1] - 0xDC00);
                i += 1;
            } else if (cp >= 0xDC00 and cp <= 0xDFFF) return null;
            if (cp < 0x20 or cp == '/' or cp == 0x7F) return null;
            const n = std.unicode.utf8CodepointSequenceLength(cp) catch return null;
            if (out + n > buf.len) return null;
            _ = std.unicode.utf8Encode(cp, buf[out..][0..n]) catch return null;
            out += n;
        }
        const name = buf[0..out];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
        return name;
    }

    /// Find `name` in the directory whose chain starts at `dir`: by its
    /// long name or its short one, letters compared without regard to
    /// case, as FAT does. ".." is the directory's parent.
    fn findInto(v: *Volume, dir: u32, name: []const u8, out: *Entry) Error!void {
        if (name.len > MAX_NAME_UTF8) return error.NameTooLong;
        var cookie: u64 = 0;
        if (std.mem.eql(u8, name, "..")) {
            if (dir == v.root_cluster) return v.rootInto(out);
            if (!try v.scan(dir, &cookie, &v.name_buf, .dotdot, out)) return error.Damaged;
            // A parent of cluster 0 is the root directory.
            if (out.first_cluster == 0) return v.rootInto(out);
            out.kind = .directory;
            return;
        }
        if (v.index_room) |room| if (!room()) v.dropIndexes();
        if (v.indexOf(dir)) |ix| return v.findIndexed(ix, dir, name, out);
        if (try v.newIndex(dir)) |ix| return v.buildIndex(ix, dir, name, out);
        v.scan_for = name;
        defer v.scan_for = null;
        // (The first entry `scan` gives is one of that name, long or short.)
        if (try v.scan(dir, &cookie, &v.name_buf, .listing, out)) return;
        return error.NotFound;
    }

    // Indexes of large directories' names

    fn indexOf(v: *Volume, dir: u32) ?*Index {
        for (&v.indexes) |*ix| if (ix.dir == dir and ix.table.len != 0) return ix;
        return null;
    }

    fn dropIndex(v: *Volume, ix: *Index) void {
        if (ix.table.len != 0) {
            v.index_alloc.?.free(ix.table);
            v.index_bytes -= ix.table.len * @sizeOf(u32);
        }
        ix.* = .{};
    }

    /// Every index let go of: when memory is short, and before the volume
    /// is let go of or opened again.
    pub fn dropIndexes(v: *Volume) void {
        for (&v.indexes) |*ix| v.dropIndex(ix);
    }

    /// What the volume holds beyond itself (its indexes), given back.
    pub fn deinit(v: *Volume) void {
        v.dropIndexes();
    }

    /// The index of directory `dir` let go of, if it has one: its
    /// clusters are freed, and may be another directory's next.
    fn forgetIndex(v: *Volume, dir: u32) void {
        if (v.indexOf(dir)) |ix| v.dropIndex(ix);
    }

    /// A new, empty index for directory `dir`, if it is large enough to
    /// be worth one and there is room (the least lately used let go of to
    /// make it); null if not.
    fn newIndex(v: *Volume, dir: u32) Error!?*Index {
        const alloc = v.index_alloc orelse return null;
        if (v.index_room) |room| if (!room()) return null;
        const per_cluster = v.cluster_bytes / ENTRY_SIZE;
        const slots = (try v.dirClusters(dir)) * per_cluster;
        if (slots < v.index_min) return null;
        const cap = std.math.ceilPowerOfTwo(u32, @max(16, slots + slots / 2)) catch return null;
        const bytes = @as(usize, cap) * @sizeOf(u32);
        if (bytes > INDEX_BYTES) return null;
        var place: ?*Index = null;
        while (true) {
            var oldest: ?*Index = null;
            for (&v.indexes) |*ix| {
                if (ix.table.len == 0) {
                    place = place orelse ix;
                    continue;
                }
                if (oldest == null or v.index_clock -% ix.used > v.index_clock -% oldest.?.used) oldest = ix;
            }
            if (place != null and v.index_bytes + bytes <= INDEX_BYTES) break;
            v.dropIndex(oldest orelse return null);
        }
        const table = alloc.alloc(u32, cap) catch return null;
        @memset(table, 0);
        const ix = place.?;
        ix.* = .{ .dir = dir, .table = table };
        v.index_bytes += bytes;
        v.index_clock +%= 1;
        ix.used = v.index_clock;
        return ix;
    }

    /// Find `name` in directory `dir` (as `findInto`) by reading all of it,
    /// every name put in the index `ix` on the way.
    fn buildIndex(v: *Volume, ix: *Index, dir: u32, name: []const u8, out: *Entry) Error!void {
        v.index_builds += 1;
        var cookie: u64 = 0;
        var found = false;
        var e: Entry = undefined;
        while (v.scan(dir, &cookie, &v.index_name, .listing, &e) catch |err| {
            v.dropIndex(ix);
            return err;
        }) {
            const short = e.shortName();
            // (Cannot fail: a directory has no more names than slots, and
            // the table has room for half as many again.)
            if (!ix.add(e.name, short, e.slot)) {
                v.dropIndex(ix);
                return error.Damaged;
            }
            if (found or !(std.ascii.eqlIgnoreCase(e.name, name) or std.ascii.eqlIgnoreCase(short, name))) continue;
            found = true;
            out.* = e;
            @memcpy(v.name_buf[0..e.name.len], e.name);
            out.name = v.name_buf[0..e.name.len];
        }
        if (!found) return error.NotFound;
    }

    /// Find `name` in directory `dir` (as `findInto`) by its index `ix`:
    /// each slot the index has for the name's hash read and compared as a
    /// scan would; the first in the directory that has the name is the
    /// one, as for a scan.
    fn findIndexed(v: *Volume, ix: *Index, dir: u32, name: []const u8, out: *Entry) Error!void {
        v.index_lookups += 1;
        v.index_clock +%= 1;
        ix.used = v.index_clock;
        const h = nameHash(name);
        const mask: u32 = @intCast(ix.table.len - 1);
        var i = h & mask;
        var best: ?u32 = null;
        // Whether `out` holds the best: a slot read and not the name
        // leaves its short name and the name buffer changed.
        var holds = false;
        var probes: usize = 0;
        while (probes < ix.table.len) : (probes += 1) {
            const val = ix.table[i];
            if (val == 0) break;
            i = (i + 1) & mask;
            if (val >> Index.SLOT_BITS != h >> Index.SLOT_BITS) continue;
            const slot = (val & Index.SLOT_MASK) - 1;
            if (best) |b| if (slot >= b) continue;
            if (try v.entryNamed(dir, slot, name, out)) {
                best = slot;
                holds = true;
            } else holds = false;
        }
        const b = best orelse return error.NotFound;
        if (!holds and !try v.entryNamed(dir, b, name, out)) return error.NotFound;
    }

    /// Whether the entry at slot `slot` of directory `dir` is a file or a
    /// directory found by `name`, into `out` if it is: read as a scan
    /// reads it: from as far back as a long name for it can begin, if
    /// the entry before it is a long name's; else from itself (a scan
    /// would come to it with no long name begun).
    fn entryNamed(v: *Volume, dir: u32, slot: u32, name: []const u8, out: *Entry) Error!bool {
        var cookie: u64 = slot;
        if (slot > 0) {
            var at: u64 = slot - 1;
            const prev = (try v.nextSlot(dir, &at)) orelse return false;
            // Past the end: a scan never gets there.
            if (prev[0] == 0) return false;
            if (prev[0] != 0xE5 and prev[11] & ATTR.LONG_NAME_MASK == ATTR.LONG_NAME) cookie = slot -| MAX_LONG_ENTRIES;
        }
        v.scan_for = name;
        v.scan_only = slot;
        defer {
            v.scan_for = null;
            v.scan_only = null;
        }
        return v.scan(dir, &cookie, &v.name_buf, .listing, out);
    }

    /// A new entry with `name` (and its short name `short`) at `slot` of
    /// directory `dir`, put in the directory's index if it has one; the
    /// index is let go of if it is full.
    fn indexAdd(v: *Volume, dir: u32, name: []const u8, short: []const u8, slot: u32) void {
        const ix = v.indexOf(dir) orelse return;
        if (!ix.add(name, short, slot)) v.dropIndex(ix);
    }

    /// The file or directory at `path` ("/" is the root; parts separated by
    /// slashes; "." and empty parts skipped), found in each directory by
    /// its long name or its short one, letters compared without regard to
    /// case, as FAT does; ".." is a directory's parent. Its name is in the
    /// volume's own buffer, valid until the next call.
    pub fn lookup(v: *Volume, path: []const u8) Error!Entry {
        var e: Entry = undefined;
        try v.lookupInto(path, &e);
        return e;
    }

    /// `lookup` into `out`.
    pub fn lookupInto(v: *Volume, path: []const u8, out: *Entry) Error!void {
        v.rootInto(out);
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (part.len > MAX_NAME_UTF8) return error.NameTooLong;
            if (out.kind != .directory) return error.NotDirectory;
            if (!v.validCluster(out.first_cluster)) return error.Damaged;
            try v.findInto(out.first_cluster, part, out);
        }
        if (out.kind == .directory and !v.validCluster(out.first_cluster)) return error.Damaged;
    }

    /// The file or directory `name` (one part of a path, not "." or
    /// "..") in the directory whose chain starts at `dir`, into `out`, as
    /// `lookupInto` finds each part: by its directory, with no path
    /// walked to it.
    pub fn findIn(v: *Volume, dir: u32, name: []const u8, out: *Entry) Error!void {
        if (name.len > MAX_NAME_UTF8) return error.NameTooLong;
        if (!v.validCluster(dir)) return error.Damaged;
        try v.findInto(dir, name, out);
        if (out.kind == .directory and !v.validCluster(out.first_cluster)) return error.Damaged;
    }

    // Writing (the rules are at the top of the file)

    /// Begin changing the volume: the clean-unmount bit cleared, and that
    /// on the medium, before anything else is written (rule 6).
    /// `error.ReadOnly` for a disk that cannot be written.
    pub fn startWriting(v: *Volume) Error!void {
        if (v.disk.write == null) return error.ReadOnly;
        if (v.writable) return;
        v.writable = true;
        // Kept from here on as clusters come and go; counted when first
        // asked for if the hint cannot be believed.
        v.free_count = if (v.dirty) null else v.free_hint;
        if (!v.dirty) {
            const second = try v.fatEntry(1);
            try v.setFat(1, second & ~@as(u32, CLEAN_BIT));
            try v.barrier();
        }
    }

    /// Stop changing the volume (a clean unmount): everything on the
    /// medium, the FSInfo hint written, and the clean-unmount bit set again
    /// if it was set when the volume was opened (rule 6). The caller has
    /// committed its files (`commitFile`) first.
    pub fn finish(v: *Volume) Error!void {
        if (!v.writable) return;
        try v.sync();
        if (!v.dirty) {
            const second = try v.fatEntry(1);
            try v.setFat(1, second | CLEAN_BIT);
            try v.barrier();
        }
        v.writable = false;
    }

    /// Everything written so far on the medium, with the FSInfo sector's
    /// hint brought up to date; `error.Io` if this, or any write since the
    /// volume was opened, failed. Files' entries are `commitFile`'s.
    pub fn sync(v: *Volume) Error!void {
        if (v.failed) return error.Io;
        if (!v.writable) return;
        try v.settleFrees();
        try v.writeFsInfo();
        try v.barrier();
    }

    fn mayWrite(v: *const Volume) Error!void {
        if (!v.writable) return error.ReadOnly;
        if (v.failed) return error.Io;
    }

    /// Something written (or in the FAT window) that a directory entry
    /// pointing at clusters must wait for (rule 1).
    fn dataPending(v: *const Volume) bool {
        return v.unflushed_data or v.fat_dirty != 0;
    }

    const Class = enum { data, entries };

    /// Write `count` volume sectors from sector `n`. Never past the volume.
    fn writeSectors(v: *Volume, n: u64, count: u32, data: []const u8, class: Class) Error!void {
        if (v.failed) return error.Io;
        const end = std.math.add(u64, n, count) catch return error.Damaged;
        if (count == 0 or end > v.total_sectors) return error.Damaged;
        std.debug.assert(data.len == @as(usize, count) * v.bytes_per_sector);
        const w = v.disk.write orelse return error.ReadOnly;
        switch (class) {
            .data => v.unflushed_data = true,
            .entries => v.unflushed_entries = true,
        }
        v.writes += 1;
        if (v.sector_at) |at| {
            if (at >= n and at < end and @intFromPtr(data.ptr) != @intFromPtr(&v.sector_buf)) v.sector_at = null;
        }
        w(v.disk.ctx, n * v.blocks_per_sector, count * v.blocks_per_sector, data) catch {
            v.failed = true;
            v.sector_at = null;
            return error.Io;
        };
    }

    /// The barrier: the FAT window's changes written, then the disk
    /// flushed if anything was written since the last flush.
    pub fn barrier(v: *Volume) Error!void {
        try v.writeFatWindow();
        if (!v.unflushed_data and !v.unflushed_entries) {
            v.barriers += 1;
            return;
        }
        if (v.failed) return error.Io;
        if (v.disk.flush) |f| {
            v.flushes += 1;
            f(v.disk.ctx) catch {
                v.failed = true;
                return error.Io;
            };
        }
        v.unflushed_data = false;
        v.unflushed_entries = false;
        v.barriers += 1;
    }

    /// The changed sectors of the FAT window, written to every FAT kept.
    fn writeFatWindow(v: *Volume) Error!void {
        if (v.fat_dirty == 0) return;
        const active_start: u64 = v.reserved + @as(u64, v.active_fat) * v.fat_sectors;
        const rel = v.fat_first - active_start;
        const bps = v.bytes_per_sector;
        var i: u32 = 0;
        while (i < v.fat_len) : (i += 1) {
            if (v.fat_dirty & (@as(u8, 1) << @intCast(i)) == 0) continue;
            const data = v.fat_buf[i * bps ..][0..bps];
            var f: u32 = 0;
            while (f < v.fat_count) : (f += 1) {
                if (!v.mirrored and f != v.active_fat) continue;
                try v.writeSectors(v.reserved + @as(u64, f) * v.fat_sectors + rel + i, 1, data, .data);
            }
        }
        v.fat_dirty = 0;
    }

    /// Set the FAT's entry for cluster `c` to `value`, keeping its high 4
    /// bits (fatgen103: they are reserved). Written by the next barrier or
    /// when the window moves.
    fn setFat(v: *Volume, c: u32, value: u32) Error!void {
        _ = try v.fatEntry(c); // the window holds it now
        const byte: u64 = @as(u64, c) * 4;
        const fat_start: u64 = v.reserved + @as(u64, v.active_fat) * v.fat_sectors;
        const s = fat_start + byte / v.bytes_per_sector;
        const i: u32 = @intCast(s - v.fat_first);
        const at: usize = @intCast(@as(u64, i) * v.bytes_per_sector + byte % v.bytes_per_sector);
        const old = get(u32, &v.fat_buf, at);
        put(u32, &v.fat_buf, at, (old & ~@as(u32, ENTRY_MASK)) | (value & ENTRY_MASK));
        v.fat_dirty |= @as(u8, 1) << @intCast(i);
    }

    /// The FSInfo sector's free count (0xFFFFFFFF: not known) and where to
    /// look for a free cluster: a hint (rule 6).
    fn writeFsInfo(v: *Volume) Error!void {
        if (v.fsinfo_at == 0) return;
        _ = try v.sector(v.fsinfo_at);
        const buf = v.sector_buf[0..v.bytes_per_sector];
        put(u32, buf, fsinfo.free, v.free_count orelse 0xFFFF_FFFF);
        put(u32, buf, fsinfo.next, v.next_free);
        try v.writeSectors(v.fsinfo_at, 1, buf, .entries);
    }

    /// The volume's free clusters: the FSInfo hint of a cleanly unmounted
    /// volume, or else counted (once; then kept up to date).
    pub fn freeClusters(v: *Volume) Error!u32 {
        if (v.free_count) |n| return n;
        if (!v.dirty) if (v.free_hint) |n| {
            v.free_count = n;
            return n;
        };
        // (Counted from the FAT: those waiting to be freed freed first.)
        try v.settleFrees();
        var n: u32 = 0;
        var c: u32 = 2;
        while (c <= v.cluster_count + 1) : (c += 1) {
            if (try v.fatEntry(c) == 0) n += 1;
        }
        v.free_count = n;
        return n;
    }

    /// A free cluster, taken and marked as the end of a chain: looked for
    /// from the hint on, once round the volume.
    fn takeCluster(v: *Volume) Error!u32 {
        if (try v.takeFree()) |c| return c;
        // Those waiting to be freed are the last left: freed now.
        if (v.pending_n != 0) {
            try v.settleFrees();
            if (try v.takeFree()) |c| return c;
        }
        if (v.free_count) |*n| n.* = 0;
        return error.NoSpace;
    }

    fn takeFree(v: *Volume) Error!?u32 {
        const top = v.cluster_count + 1;
        var c: u32 = if (v.validCluster(v.next_free)) v.next_free else 2;
        var left = v.cluster_count;
        while (left > 0) : (left -= 1) {
            if (try v.fatEntry(c) == 0) {
                try v.setFat(c, END);
                v.next_free = if (c == top) 2 else c + 1;
                if (v.free_count) |*n| n.* -|= 1;
                return c;
            }
            c = if (c == top) 2 else c + 1;
        }
        return null;
    }

    const Chain = struct { first: u32 = 0, last: u32 = 0, count: u32 = 0 };

    /// A new chain of up to `want` clusters (fewer when the volume is full),
    /// that nothing points at yet.
    fn takeChain(v: *Volume, want: u32) Error!Chain {
        var ch: Chain = .{};
        while (ch.count < want) {
            const c = v.takeCluster() catch |e| {
                if (e == error.NoSpace) break;
                return e;
            };
            if (ch.last != 0) try v.setFat(ch.last, c) else ch.first = c;
            ch.last = c;
            ch.count += 1;
        }
        return ch;
    }

    /// Free the chain from `start` now: for clusters that nothing on the
    /// medium points at. A damaged chain is freed as far as it is sound.
    /// How many were freed; the free count is kept unless `counted` (the
    /// caller counted them already).
    fn freeChainNow(v: *Volume, start: u32, counted: bool) Error!u32 {
        v.forgetIndex(start);
        var c = start;
        var left: u64 = v.cluster_count;
        var freed: u32 = 0;
        while (left > 0 and v.validCluster(c)) : (left -= 1) {
            const n = try v.fatEntry(c);
            if (n == 0) break; // free already: a damaged chain ends here
            try v.setFat(c, 0);
            freed += 1;
            if (!counted) if (v.free_count) |*f| {
                f.* +|= 1;
            };
            if (c < v.next_free) v.next_free = c;
            if (n >= EOC) break;
            c = n;
        }
        v.forgetWalks();
        return freed;
    }

    /// How many clusters the chain from `start` has, as `freeChainNow`
    /// would free them.
    fn chainLength(v: *Volume, start: u32) Error!u32 {
        var c = start;
        var left: u64 = v.cluster_count;
        var n: u32 = 0;
        while (left > 0 and v.validCluster(c)) : (left -= 1) {
            const next = try v.fatEntry(c);
            if (next == 0) break;
            n += 1;
            if (next >= EOC) break;
            c = next;
        }
        return n;
    }

    /// Free the chain from `start` (0: none), once whatever stopped
    /// pointing at it is on the medium (rule 2): a file removed, at once
    /// or once it is closed; a file a rename replaced. Its clusters count
    /// as free from now on, but they wait (`pending`) for the next barrier
    /// that anything else makes, so that removing many files is not a
    /// flush each: they are freed by the next call here after it, by
    /// `sync`, when `PENDING` wait, or when no other free cluster is left
    /// (`takeCluster`).
    pub fn freeChain(v: *Volume, start: u32) Error!void {
        try v.mayWrite();
        if (start == 0) return;
        if (v.pending_n != 0 and v.barriers > v.pending_at) try v.freePending();
        if (v.pending_n == PENDING) try v.settleFrees();
        const n = try v.chainLength(start);
        if (v.free_count) |*f| f.* +|= n;
        v.pending[v.pending_n] = .{ .start = start, .count = n };
        v.pending_n += 1;
        v.pending_at = v.barriers;
    }

    /// The chains waiting, freed: a barrier has passed since the last was
    /// added. The free count is set right if a damaged chain freed fewer
    /// than were counted.
    fn freePending(v: *Volume) Error!void {
        while (v.pending_n != 0) {
            const p = v.pending[v.pending_n - 1];
            const freed = try v.freeChainNow(p.start, true);
            v.pending_n -= 1;
            if (freed != p.count) if (v.free_count) |*f| {
                f.* = f.* -| p.count +| freed;
            };
        }
    }

    /// A barrier, and the chains waiting freed.
    fn settleFrees(v: *Volume) Error!void {
        if (v.pending_n == 0) return;
        try v.barrier();
        try v.freePending();
    }

    /// How many clusters `f`'s size takes (at least one if it has a first
    /// cluster); `error.Damaged` if that cannot be.
    fn clustersOf(v: *const Volume, f: *const File) Error!u32 {
        if (f.first_cluster == 0) return if (f.size == 0) 0 else error.Damaged;
        if (!v.validCluster(f.first_cluster)) return error.Damaged;
        const n: u32 = @intCast(@max(1, (@as(u64, f.size) + v.cluster_bytes - 1) / v.cluster_bytes));
        return if (n > v.cluster_count) error.Damaged else n;
    }

    /// Write `data` at `offset` of the file `f`, the gap between its end
    /// and `offset` (if any) zeros, clusters added as needed; returns the
    /// bytes written, fewer than asked when the volume fills up
    /// (`error.NoSpace` if none). `f` is changed in memory and is `stale`
    /// until `commitFile` (rule 4).
    pub fn writeFile(v: *Volume, f: *File, offset: u64, data: []const u8) Error!usize {
        try v.mayWrite();
        if (data.len == 0) return 0;
        if (offset >= MAX_FILE) return error.TooLarge;
        const len: u32 = @intCast(@min(data.len, MAX_FILE - offset));
        if (offset > f.size) {
            const gap: u32 = @intCast(offset - f.size);
            if (try v.fillFile(f, f.size, gap, null) != gap) return error.NoSpace;
        }
        const n = try v.fillFile(f, @intCast(offset), len, data[0..len]);
        return if (n == 0) error.NoSpace else n;
    }

    /// Write `len` bytes of `data` (zeros if null) at `offset`, at most the
    /// file's size, adding clusters as needed; how many were written.
    fn fillFile(v: *Volume, f: *File, offset: u32, len: u32, data: ?[]const u8) Error!u32 {
        const cb = v.cluster_bytes;
        const have = try v.clustersOf(f);
        const end: u64 = @as(u64, offset) + len;
        const need: u32 = @intCast((end + cb - 1) / cb);
        var room: u64 = end;
        if (need > have) {
            const last: u32 = if (have == 0) 0 else (try v.clusterAt(f.first_cluster, have - 1)) orelse return error.Damaged;
            // A chain longer than its size is not grown.
            if (last != 0 and try v.nextCluster(last) != null) return error.Damaged;
            const got = try v.takeChain(need - have);
            if (got.count != 0) {
                if (last != 0) try v.setFat(last, got.first) else f.first_cluster = got.first;
            }
            if (got.count < need - have) room = @as(u64, have + got.count) * cb;
        }
        if (room <= offset) return 0;
        const n: u32 = @intCast(@min(end, room) - offset);
        try v.putBytes(f, offset, n, data);
        f.size = @max(f.size, offset + n);
        f.mtime = v.now;
        f.attributes |= ATTR.ARCHIVE;
        f.stale = true;
        return n;
    }

    /// The bytes of `f` from `offset` (its clusters are there): whole
    /// sectors straight from `data`, others through the sector buffer. A
    /// sector wholly past the file's end has nothing in it to keep, and is
    /// not read first: what is not written of it is zeros.
    fn putBytes(v: *Volume, f: *const File, offset: u32, n: u32, data: ?[]const u8) Error!void {
        const cb = v.cluster_bytes;
        const bps = v.bytes_per_sector;
        var pos: u32 = offset;
        var done: u32 = 0;
        while (done < n) {
            const c = (try v.clusterAt(f.first_cluster, pos / cb)) orelse return error.Damaged;
            const in: u32 = pos % cb;
            const base: u64 = pos - in; // the cluster's place in the file
            const k: u32 = @min(n - done, cb - in);
            const first = v.clusterSector(c);
            var at = in;
            const stop = in + k;
            while (at < stop) {
                const s = first + at / bps;
                const in_sector = at % bps;
                if (in_sector == 0 and stop - at >= bps) {
                    var whole: u32 = (stop - at) / bps;
                    const src = if (data) |d| d[done..][0 .. whole * bps] else blk: {
                        whole = @min(whole, MAX_SECTOR / bps);
                        break :blk zero_sector[0 .. whole * bps];
                    };
                    try v.writeSectors(s, whole, src, .data);
                    done += whole * bps;
                    at += whole * bps;
                } else {
                    const piece = @min(stop - at, bps - in_sector);
                    const buf = v.sector_buf[0..bps];
                    if (base + at - in_sector >= f.size) {
                        v.sector_at = null;
                        @memset(buf, 0);
                        v.sector_at = s;
                    } else _ = try v.sector(s);
                    if (data) |d| @memcpy(buf[in_sector..][0..piece], d[done..][0..piece]) else @memset(buf[in_sector..][0..piece], 0);
                    try v.writeSectors(s, 1, buf, .data);
                    done += piece;
                    at += piece;
                }
            }
            pos += k;
        }
    }

    /// Make `f` `size` bytes: longer with zeros, or shorter, its clusters
    /// past the new size freed once the new size is on the medium (rule 2).
    pub fn truncateFile(v: *Volume, f: *File, size: u64) Error!void {
        try v.mayWrite();
        if (size > MAX_FILE) return error.TooLarge;
        if (size > f.size) {
            const gap: u32 = @intCast(size - f.size);
            if (try v.fillFile(f, f.size, gap, null) != gap) return error.NoSpace;
            return;
        }
        const cb = v.cluster_bytes;
        const have = try v.clustersOf(f);
        const keep: u32 = @intCast((size + cb - 1) / cb);
        f.mtime = v.now;
        f.attributes |= ATTR.ARCHIVE;
        f.stale = true;
        if (keep >= have) {
            f.size = @intCast(size);
            return;
        }
        var last: u32 = 0;
        var tail: u32 = f.first_cluster;
        if (keep != 0) {
            last = (try v.clusterAt(f.first_cluster, keep - 1)) orelse return error.Damaged;
            tail = (try v.nextCluster(last)) orelse return error.Damaged;
        }
        f.size = @intCast(size);
        if (keep == 0) f.first_cluster = 0;
        // The entry with the new size and chain, on the medium, before the
        // clusters go.
        try v.commitFile(f);
        try v.barrier();
        if (last != 0) try v.setFat(last, END);
        _ = try v.freeChainNow(tail, false);
    }

    /// Write `f`'s entry, if it is behind (rule 4), after its data (rule
    /// 1). The entry is on the medium at the next barrier (`sync`).
    pub fn commitFile(v: *Volume, f: *File) Error!void {
        if (!f.stale) return;
        try v.mayWrite();
        if (f.location != 0) {
            if (v.dataPending()) try v.barrier();
            const s = (f.location * ENTRY_SIZE) / v.bytes_per_sector;
            const off: usize = @intCast((f.location * ENTRY_SIZE) % v.bytes_per_sector);
            if (s < v.data_start) return error.Damaged;
            _ = try v.sector(s);
            const e = v.sector_buf[off..][0..ENTRY_SIZE];
            const dir = e[11] & ATTR.DIRECTORY;
            e[11] = dir | (f.attributes & (ATTR.READ_ONLY | ATTR.HIDDEN | ATTR.SYSTEM | ATTR.ARCHIVE));
            putCluster(e, f.first_cluster);
            put(u32, e, 28, if (dir != 0) 0 else f.size);
            const m = stamp(f.mtime);
            put(u16, e, 22, m.time);
            put(u16, e, 24, m.date);
            put(u16, e, 18, stamp(f.atime).date);
            try v.writeSectors(s, 1, v.sector_buf[0..v.bytes_per_sector], .entries);
        }
        f.stale = false;
    }

    // Names and directories.

    /// The next slot of directory `dir` from `cookie` (moved past it), as
    /// its bytes in the sector buffer; null past the directory's clusters.
    fn nextSlot(v: *Volume, dir: u32, cookie: *u64) Error!?*[ENTRY_SIZE]u8 {
        if (cookie.* >= MAX_DIR_ENTRIES) return null;
        const per_cluster = v.cluster_bytes / ENTRY_SIZE;
        const slot: u32 = @intCast(cookie.*);
        const c = (try v.clusterAt(dir, slot / per_cluster)) orelse return null;
        const byte = (slot % per_cluster) * ENTRY_SIZE;
        _ = try v.sector(v.clusterSector(c) + byte / v.bytes_per_sector);
        cookie.* += 1;
        return v.sector_buf[byte % v.bytes_per_sector ..][0..ENTRY_SIZE];
    }

    /// Put the 32 bytes `e` in slot `slot` of directory `dir`; returns the
    /// slot's place on the volume (`Entry.location`).
    fn putSlot(v: *Volume, dir: u32, slot: u32, e: *const [ENTRY_SIZE]u8) Error!u64 {
        const per_cluster = v.cluster_bytes / ENTRY_SIZE;
        const c = (try v.clusterAt(dir, slot / per_cluster)) orelse return error.Damaged;
        const byte = (slot % per_cluster) * ENTRY_SIZE;
        const s = v.clusterSector(c) + byte / v.bytes_per_sector;
        const off = byte % v.bytes_per_sector;
        _ = try v.sector(s);
        @memcpy(v.sector_buf[off..][0..ENTRY_SIZE], e);
        try v.writeSectors(s, 1, v.sector_buf[0..v.bytes_per_sector], .entries);
        return (s * v.bytes_per_sector + off) / ENTRY_SIZE;
    }

    /// The 32 bytes of the entry at `location` (`Entry.location`).
    fn entryAt(v: *Volume, location: u64, out: *[ENTRY_SIZE]u8) Error!void {
        const s = (location * ENTRY_SIZE) / v.bytes_per_sector;
        if (location == 0 or s < v.data_start) return error.Damaged;
        const data = try v.sector(s);
        @memcpy(out, data[@intCast((location * ENTRY_SIZE) % v.bytes_per_sector)..][0..ENTRY_SIZE]);
    }

    /// The file or directory whose short entry is at `location` (as a
    /// lookup gave it, `Entry.location`), read again without a walk:
    /// `error.NotFound` if the entry there is free, removed, a long name's
    /// or the label. Its name is not read (`out.name` is empty), nor where
    /// it is in its directory (`dir`, `slot`, `long_slots`).
    pub fn entryInto(v: *Volume, location: u64, out: *Entry) Error!void {
        var e: [ENTRY_SIZE]u8 = undefined;
        try v.entryAt(location, &e);
        const attr = e[11];
        if (e[0] == 0 or e[0] == 0xE5 or attr & ATTR.LONG_NAME_MASK == ATTR.LONG_NAME or attr & ATTR.VOLUME_ID != 0 or isDot(&e) != 0) return error.NotFound;
        const bytes = location * ENTRY_SIZE;
        v.fill(out, &e, bytes / v.bytes_per_sector, @intCast(bytes % v.bytes_per_sector), "");
        out.dir = 0;
        out.slot = 0;
        out.long_slots = 0;
        out.short_len = 0;
    }

    fn putEntryAt(v: *Volume, location: u64, e: *const [ENTRY_SIZE]u8) Error!void {
        const s = (location * ENTRY_SIZE) / v.bytes_per_sector;
        if (location == 0 or s < v.data_start) return error.Damaged;
        _ = try v.sector(s);
        @memcpy(v.sector_buf[@intCast((location * ENTRY_SIZE) % v.bytes_per_sector)..][0..ENTRY_SIZE], e);
        try v.writeSectors(s, 1, v.sector_buf[0..v.bytes_per_sector], .entries);
    }

    /// How many clusters directory `dir` has.
    fn dirClusters(v: *Volume, dir: u32) Error!u32 {
        const most = MAX_DIR_ENTRIES / (v.cluster_bytes / ENTRY_SIZE) + 1;
        var n: u32 = 1;
        while (n <= most) : (n += 1) {
            if (try v.clusterAt(dir, n) == null) return n;
        }
        return error.Damaged;
    }

    /// The zeroed cluster `c`'s sectors, written.
    fn zeroCluster(v: *Volume, c: u32) Error!void {
        const per: u32 = MAX_SECTOR / v.bytes_per_sector;
        var s: u32 = 0;
        while (s < v.sectors_per_cluster) {
            const k = @min(per, v.sectors_per_cluster - s);
            try v.writeSectors(v.clusterSector(c) + s, k, zero_sector[0 .. k * v.bytes_per_sector], .data);
            s += k;
        }
    }

    const Room = struct { first: u32, end_at: ?u32 };

    /// The first run of `n` free slots in directory `dir`, the directory
    /// grown by zeroed clusters if it has none (rule 3); and where its end
    /// marker was, if the run reaches it.
    fn roomFor(v: *Volume, dir: u32, n: u32) Error!Room {
        const per_cluster = v.cluster_bytes / ENTRY_SIZE;
        var cookie: u64 = 0;
        var start: u32 = 0;
        var run: u32 = 0;
        var end_at: ?u32 = null;
        while (true) {
            const at: u32 = @intCast(cookie);
            const e = (try v.nextSlot(dir, &cookie)) orelse break;
            if (e[0] == 0) {
                // The end: every slot after it is free.
                if (run == 0) start = at;
                end_at = at;
                const total = (try v.dirClusters(dir)) * per_cluster;
                run += total - at;
                break;
            }
            if (e[0] == 0xE5) {
                if (run == 0) start = at;
                run += 1;
                if (run >= n) return .{ .first = start, .end_at = null };
            } else run = 0;
        }
        if (run >= n) return .{ .first = start, .end_at = end_at };
        const clusters = try v.dirClusters(dir);
        const total = clusters * per_cluster;
        if (run == 0) start = total;
        const more = (n - run + per_cluster - 1) / per_cluster;
        if (@as(u64, total) + @as(u64, more) * per_cluster > MAX_DIR_ENTRIES) return error.NoSpace;
        const last = (try v.clusterAt(dir, clusters - 1)) orelse return error.Damaged;
        const got = try v.takeChain(more);
        if (got.count < more) {
            if (got.first != 0) _ = try v.freeChainNow(got.first, false);
            return error.NoSpace;
        }
        var c = got.first;
        var i: u32 = 0;
        while (i < got.count) : (i += 1) {
            try v.zeroCluster(c);
            c = (try v.nextCluster(c)) orelse break;
        }
        // Zeros on the medium before the directory reaches them (rule 3).
        try v.barrier();
        try v.setFat(last, got.first);
        return .{ .first = start, .end_at = end_at orelse total };
    }

    /// The short name and case bits for `name` in directory `dir` (a plain
    /// 8.3 name is its own; another gets a basis and the first numeric
    /// tail not taken, as fatgen103 says), and how many long-name entries
    /// it needs; its UTF-16 form is in `units`.
    const Naming = struct { short: [11]u8, case: u8, longs: u8, units: u8 };

    fn nameFor(v: *Volume, dir: u32, name: []const u8) Error!Naming {
        const units = try checkNewName(name, &v.units);
        if (plainShort(name)) |s| return .{ .short = s.name, .case = s.case, .longs = 0, .units = units };
        const basis = basisName(name);
        const basis_len = std.mem.trimEnd(u8, basis[0..8], " ").len;
        @memset(&v.tails, 0);
        var cookie: u64 = 0;
        while (try v.nextSlot(dir, &cookie)) |e| {
            if (e[0] == 0) break;
            if (e[0] == 0xE5 or e[11] & ATTR.VOLUME_ID != 0) continue;
            if (!std.mem.eql(u8, e[8..11], basis[8..11])) continue;
            const base = std.mem.trimEnd(u8, e[0..8], " ");
            const tilde = std.mem.lastIndexOfScalar(u8, base, '~') orelse continue;
            const digits = base[tilde + 1 ..];
            if (digits.len == 0 or digits[0] == '0') continue;
            const num = std.fmt.parseInt(u32, digits, 10) catch continue;
            if (tilde != @min(basis_len, 7 - digits.len) or !std.mem.eql(u8, base[0..tilde], basis[0..tilde])) continue;
            if (num < MAX_TAIL) v.tails[num / 64] |= @as(u64, 1) << @intCast(num % 64);
        }
        var num: u32 = 1;
        while (num < MAX_TAIL) : (num += 1) {
            if (v.tails[num / 64] & (@as(u64, 1) << @intCast(num % 64)) != 0) continue;
            var tail_buf: [8]u8 = undefined;
            const tail = std.fmt.bufPrint(&tail_buf, "~{d}", .{num}) catch unreachable;
            var short = basis;
            const keep = @min(basis_len, 8 - tail.len);
            @memset(short[keep..8], ' ');
            @memcpy(short[keep..][0..tail.len], tail);
            return .{ .short = short, .case = 0, .longs = @intCast((@as(u32, units) + 12) / 13), .units = units };
        }
        return error.NoSpace;
    }

    /// Write the entries of `name` in directory `dir`: its long-name
    /// entries, if it needs them, then its short entry `short` (whose name
    /// and case bits are set here); where they went into `out`.
    fn addEntries(v: *Volume, dir: u32, name: []const u8, short: *[ENTRY_SIZE]u8, out: *Entry) Error!void {
        const nm = try v.nameFor(dir, name);
        @memcpy(short[0..11], &nm.short);
        short[12] = nm.case;
        const n: u32 = @as(u32, nm.longs) + 1;
        const room = try v.roomFor(dir, n);
        // An entry that points at clusters waits for them (rule 1).
        if (entryCluster(short) != 0 and v.dataPending()) try v.barrier();
        const sum = checksum(short[0..11]);
        var long: [ENTRY_SIZE]u8 = undefined;
        var k: u32 = 0;
        while (k < nm.longs) : (k += 1) {
            longEntry(&long, nm.longs - k, k == 0, sum, v.units[0..nm.units]);
            _ = try v.putSlot(dir, room.first + k, &long);
        }
        const location = try v.putSlot(dir, room.first + nm.longs, short);
        // The end marker moved past the new entries: the slot after them
        // is the end now.
        if (room.end_at) |end| if (room.first + n > end) {
            var cookie: u64 = room.first + n;
            if (try v.nextSlot(dir, &cookie)) |next| if (next[0] != 0) {
                const zero: [ENTRY_SIZE]u8 = @splat(0);
                _ = try v.putSlot(dir, room.first + n, &zero);
            };
        };
        const is_dir = short[11] & ATTR.DIRECTORY != 0;
        out.kind = if (is_dir) .directory else .file;
        out.name = name;
        out.short_len = @intCast(shortName(short, &out.short) orelse 0);
        out.first_cluster = entryCluster(short);
        out.size = if (is_dir) 0 else get(u32, short, 28);
        out.attributes = short[11];
        out.mtime = fatTime(get(u16, short, 24), get(u16, short, 22), 0) orelse FAT_EPOCH;
        out.ctime = fatTime(get(u16, short, 16), get(u16, short, 14), short[13]) orelse out.mtime;
        out.atime = fatTime(get(u16, short, 18), 0, 0) orelse out.mtime;
        out.location = location;
        out.dir = dir;
        out.slot = room.first + nm.longs;
        out.long_slots = nm.longs;
        v.indexAdd(dir, name, out.shortName(), out.slot);
    }

    /// A short entry for something new, made now: its times, its
    /// attributes; no name, no cluster.
    fn newEntry(v: *const Volume, e: *[ENTRY_SIZE]u8, attributes: u8) void {
        @memset(e, 0);
        e[11] = attributes;
        const st = stamp(v.now);
        e[13] = st.hundredths;
        put(u16, e, 14, st.time);
        put(u16, e, 16, st.date);
        put(u16, e, 18, st.date);
        put(u16, e, 22, st.time);
        put(u16, e, 24, st.date);
    }

    /// Make an empty file or directory called `name` in the directory
    /// `parent`, its entry into `out`. `error.Exists` if anything in it is
    /// found by that name (long or short, as a lookup finds it).
    pub fn create(v: *Volume, parent: *const Entry, name: []const u8, kind: Kind, out: *Entry) Error!void {
        try v.mayWrite();
        if (parent.kind != .directory) return error.NotDirectory;
        const dir = parent.first_cluster;
        if (!v.validCluster(dir)) return error.Damaged;
        _ = try checkNewName(name, &v.units);
        if (v.findInto(dir, name, out)) |_| return error.Exists else |e| if (e != error.NotFound) return e;
        var short: [ENTRY_SIZE]u8 = undefined;
        v.newEntry(&short, if (kind == .directory) ATTR.DIRECTORY else ATTR.ARCHIVE);
        if (kind == .directory) {
            const c = try v.takeCluster();
            errdefer _ = v.freeChainNow(c, false) catch 0;
            // "." and "..", then zeros; ".." of a directory in the root is 0.
            try v.zeroCluster(c);
            _ = try v.sector(v.clusterSector(c));
            const buf = v.sector_buf[0..v.bytes_per_sector];
            const dot = buf[0..ENTRY_SIZE];
            @memcpy(dot, &short);
            @memcpy(dot[0..11], ".          ");
            putCluster(dot, c);
            const dotdot = buf[ENTRY_SIZE..][0..ENTRY_SIZE];
            @memcpy(dotdot, &short);
            @memcpy(dotdot[0..11], "..         ");
            putCluster(dotdot, if (dir == v.root_cluster) 0 else dir);
            try v.writeSectors(v.clusterSector(c), 1, buf, .data);
            putCluster(&short, c);
        }
        try v.addEntries(dir, name, &short, out);
    }

    /// Mark the entries of `e` (its long-name entries and its short one)
    /// free.
    fn removeEntries(v: *Volume, e: *const Entry) Error!void {
        if (e.location == 0 or !v.validCluster(e.dir) or e.slot < e.long_slots) return error.Invalid;
        var slot = e.slot - e.long_slots;
        while (slot <= e.slot) : (slot += 1) {
            var cookie: u64 = slot;
            const raw = (try v.nextSlot(e.dir, &cookie)) orelse return error.Damaged;
            var copy = raw.*;
            copy[0] = 0xE5;
            _ = try v.putSlot(e.dir, slot, &copy);
        }
    }

    /// Remove the file `e` (as `lookup` found it): its entries, and then
    /// its clusters (rule 2), unless `free` is false (it is open: the
    /// caller frees its clusters with `freeChain` when it is closed).
    pub fn removeFile(v: *Volume, e: *const Entry, free: bool) Error!void {
        try v.mayWrite();
        if (e.kind == .directory) return error.IsDirectory;
        try v.removeEntries(e);
        if (free) try v.freeChain(e.first_cluster);
    }

    /// Whether directory `dir` holds nothing but "." and "..".
    pub fn isEmpty(v: *Volume, dir: u32) Error!bool {
        var cookie: u64 = 0;
        var e: Entry = undefined;
        return !try v.scan(dir, &cookie, &v.name_buf, .listing, &e);
    }

    /// Remove the empty directory `e`.
    pub fn removeDir(v: *Volume, e: *const Entry) Error!void {
        try v.mayWrite();
        if (e.kind != .directory) return error.NotDirectory;
        if (e.location == 0) return error.Invalid; // the root
        if (!try v.isEmpty(e.first_cluster)) return error.NotEmpty;
        v.forgetIndex(e.first_cluster);
        try v.removeEntries(e);
        try v.freeChain(e.first_cluster);
    }

    /// `error.Invalid` if directory `dir` is the directory `moved` or
    /// inside it (a rename would make a loop).
    fn notInside(v: *Volume, moved: u32, dir: u32) Error!void {
        var c = dir;
        var depth: u32 = 0;
        var e: Entry = undefined;
        while (depth < MAX_DIR_ENTRIES) : (depth += 1) {
            if (c == moved) return error.Invalid;
            if (c == v.root_cluster) return;
            try v.findInto(c, "..", &e);
            c = e.first_cluster;
        }
        return error.Damaged;
    }

    /// What a rename did: where the renamed entry is now, and the file it
    /// replaced (its first cluster, for `freeChain` once it is closed, and
    /// where its entry was; 0: none).
    pub const Renamed = struct { location: u64 = 0, replaced_first: u32 = 0, replaced_location: u64 = 0 };

    /// Give `src` (as `lookup` found it; a file the caller holds committed
    /// first) the name `name` in directory `to`, replacing what has that
    /// name there, as POSIX's rename does: a file by a file, an empty
    /// directory by a directory. Rule 5: the new entry first, a barrier,
    /// then the old one taken away. The replaced file's clusters are the
    /// caller's to free (`Renamed`).
    pub fn rename(v: *Volume, src: *const Entry, to: *const Entry, name: []const u8, out: *Renamed) Error!void {
        try v.mayWrite();
        if (src.location == 0) return error.Invalid;
        if (to.kind != .directory) return error.NotDirectory;
        const dir = to.first_cluster;
        if (!v.validCluster(dir)) return error.Damaged;
        _ = try checkNewName(name, &v.units);
        if (src.kind == .directory) try v.notInside(src.first_cluster, dir);
        var short: [ENTRY_SIZE]u8 = undefined;
        try v.entryAt(src.location, &short);
        var t: Entry = undefined;
        const found = if (v.findInto(dir, name, &t)) true else |e| if (e == error.NotFound) false else return e;
        out.* = .{};
        if (found and t.location != src.location) {
            if (src.kind == .directory and t.kind != .directory) return error.NotDirectory;
            if (src.kind != .directory and t.kind == .directory) return error.IsDirectory;
            if (t.kind == .directory and !try v.isEmpty(t.first_cluster)) return error.NotEmpty;
            // The replaced file's entry, its name kept, takes on the
            // renamed one's cluster, size, attributes and times.
            var te: [ENTRY_SIZE]u8 = undefined;
            try v.entryAt(t.location, &te);
            te[11] = short[11];
            @memcpy(te[13..], short[13..]);
            if (entryCluster(&te) != 0 and v.dataPending()) try v.barrier();
            try v.putEntryAt(t.location, &te);
            out.* = .{ .location = t.location, .replaced_first = t.first_cluster, .replaced_location = t.location };
        } else {
            if (found and std.mem.eql(u8, t.name, name)) {
                out.location = src.location; // the same name: nothing to do
                return;
            }
            var made: Entry = undefined;
            try v.addEntries(dir, name, &short, &made);
            out.location = made.location;
        }
        try v.barrier();
        try v.removeEntries(src);
        if (src.kind == .directory and src.dir != dir) {
            // Its ".." names its new parent (0 for the root).
            const at = v.clusterSector(src.first_cluster);
            _ = try v.sector(at);
            const dotdot = v.sector_buf[ENTRY_SIZE..][0..ENTRY_SIZE];
            if (isDot(dotdot) == 2) {
                putCluster(dotdot, if (dir == v.root_cluster) 0 else dir);
                try v.writeSectors(at, 1, v.sector_buf[0..v.bytes_per_sector], .entries);
            }
        }
    }

    /// The directory a path's last part is in (into `out`), and that part:
    /// for making, removing and renaming. `error.Invalid` for the root.
    pub fn parentOf(v: *Volume, path: []const u8, out: *Entry) Error![]const u8 {
        const trimmed = std.mem.trimEnd(u8, path, "/");
        const cut = std.mem.lastIndexOfScalar(u8, trimmed, '/');
        const name = if (cut) |c| trimmed[c + 1 ..] else trimmed;
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.Invalid;
        try v.lookupInto(if (cut) |c| trimmed[0..c] else "", out);
        if (out.kind != .directory) return error.NotDirectory;
        return name;
    }
};

/// A set of long-name entries as it is read: the entries come last piece
/// first, each numbered one less than the one before it, down to 1, all
/// with the checksum of the short entry that follows them.
const LongState = struct {
    /// How many pieces the set has (0: none being read), the number of the
    /// piece read last, and the checksum they all carry.
    count: u8 = 0,
    expect: u8 = 0,
    sum: u8 = 0,

    fn add(s: *LongState, v: *Volume, e: *const [32]u8) void {
        const order = e[0];
        const n = order & 0x1F;
        // The type byte and the cluster field of a long entry are 0.
        const sound = e[12] == 0 and get(u16, e, 26) == 0 and n >= 1 and n <= 20 and order & 0xA0 == 0;
        if (!sound) {
            s.* = .{};
            return;
        }
        if (order & LAST_LONG_ENTRY != 0) {
            s.* = .{ .count = n, .expect = n, .sum = e[13] };
        } else if (s.count == 0 or n + 1 != s.expect or e[13] != s.sum) {
            // Orphaned, out of order, or of another set.
            s.* = .{};
            return;
        } else {
            s.expect = n;
        }
        const at = (@as(usize, n) - 1) * 13;
        for (0..5) |i| v.long[at + i] = get(u16, e, 1 + 2 * i);
        for (0..6) |i| v.long[at + 5 + i] = get(u16, e, 14 + 2 * i);
        for (0..2) |i| v.long[at + 11 + i] = get(u16, e, 28 + 2 * i);
    }

    /// Whether the set is whole and belongs to the short entry `e`.
    fn complete(s: LongState, e: *const [32]u8) bool {
        return s.count != 0 and s.expect == 1 and s.sum == checksum(e[0..11]);
    }
};

/// The checksum of an 11-byte short name that its long-name entries carry
/// (fatgen103, "ChkSum").
pub fn checksum(name: *const [11]u8) u8 {
    var sum: u8 = 0;
    for (name) |c| sum = ((sum & 1) << 7) +% (sum >> 1) +% c;
    return sum;
}

/// 1 for a "." entry, 2 for "..", else 0.
fn isDot(e: *const [32]u8) u8 {
    if (std.mem.eql(u8, e[0..11], ".          ")) return 1;
    if (std.mem.eql(u8, e[0..11], "..         ")) return 2;
    return 0;
}

/// The short name of entry `e` as text in `out`: the base and the
/// extension with their padding taken off and a dot between them, lower
/// case where the entry's case bits say so (Windows NT's, which Linux
/// reads too), a first byte of 0x05 read as 0xE5, and bytes above 127 as
/// code page 437 (Linux's default). Null if it is no name: empty, or a
/// control character or a slash in it.
pub fn shortName(e: *const [32]u8, out: *[36]u8) ?usize {
    const case = e[12];
    var len: usize = 0;
    const base_end = std.mem.trimEnd(u8, e[0..8], " ").len;
    const ext_end = std.mem.trimEnd(u8, e[8..11], " ").len;
    if (base_end == 0) return null;
    for (e[0..base_end], 0..) |raw, i| {
        const c = if (i == 0 and raw == 0x05) 0xE5 else raw;
        len += putShortChar(out[len..], c, case & 0x08 != 0) orelse return null;
    }
    if (ext_end != 0) {
        out[len] = '.';
        len += 1;
        for (e[8..][0..ext_end]) |c| len += putShortChar(out[len..], c, case & 0x10 != 0) orelse return null;
    }
    return len;
}

fn putShortChar(out: []u8, c: u8, lower: bool) ?usize {
    if (c < 0x20 or c == '/' or c == 0x7F) return null;
    if (c < 0x80) {
        out[0] = if (lower) std.ascii.toLower(c) else c;
        return 1;
    }
    return std.unicode.utf8Encode(cp437[c - 0x80], out[0..3]) catch null;
}

fn copyName(buf: []u8, name: []const u8) ?[]const u8 {
    if (name.len > buf.len) return null;
    @memcpy(buf[0..name.len], name);
    return buf[0..name.len];
}

/// 1980-01-01 00:00, the earliest time FAT can say: for times that are
/// not valid, in nanoseconds.
pub const FAT_EPOCH: i64 = 315_532_800 * std.time.ns_per_s;

/// A FAT date and time (and hundredths of a second, 0-199) as nanoseconds
/// since 1970, or null if they are not a date and time.
pub fn fatTime(date: u16, time: u16, hundredths: u8) ?i64 {
    const day: u32 = date & 0x1F;
    const month: u32 = (date >> 5) & 0x0F;
    const year: u32 = 1980 + @as(u32, date >> 9);
    const secs2: u32 = time & 0x1F;
    const minute: u32 = (time >> 5) & 0x3F;
    const hour: u32 = time >> 11;
    if (day == 0 or day > daysIn(year, month) or month == 0 or month > 12) return null;
    if (secs2 > 29 or minute > 59 or hour > 23 or hundredths > 199) return null;
    const days = daysSinceEpoch(year, month, day);
    const s: i64 = @as(i64, days) * 86400 + hour * 3600 + minute * 60 + secs2 * 2 + hundredths / 100;
    return s * std.time.ns_per_s + @as(i64, hundredths % 100) * 10 * std.time.ns_per_ms;
}

fn daysIn(year: u32, month: u32) u32 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) 29 else 28,
        else => 0,
    };
}

/// Days from 1970-01-01 to `year`-`month`-`day` (the civil calendar).
pub fn daysSinceEpoch(year: u32, month: u32, day: u32) u32 {
    const y = if (month <= 2) year - 1 else year;
    const era = y / 400;
    const yoe = y - era * 400;
    const mp = (month + 9) % 12;
    const doy = (153 * mp + 2) / 5 + day - 1;
    const doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + doe - 719468;
}

/// Seconds since 1970 as a FAT date and time (UTC), clamped to what FAT
/// can say (1980 to 2107). For `tools/mkfat`.
pub fn toFatTime(seconds: i64) struct { date: u16, time: u16 } {
    const lo: i64 = 315_532_800; // 1980-01-01
    const hi: i64 = 4_354_819_199; // 2107-12-31 23:59:59
    const s: u64 = @intCast(std.math.clamp(seconds, lo, hi));
    const days = s / 86400;
    const rem = s % 86400;
    // Civil date from days (the inverse of `daysSinceEpoch`).
    const z = days + 719468;
    const era = z / 146097;
    const doe = z - era * 146097;
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @intFromBool(m <= 2);
    const date: u16 = @intCast(((y - 1980) << 9) | (m << 5) | d);
    const time: u16 = @intCast(((rem / 3600) << 11) | (((rem / 60) % 60) << 5) | ((rem % 60) / 2));
    return .{ .date = date, .time = time };
}

/// The upper half of code page 437, as Unicode.
pub const cp437 = [128]u21{
    0x00C7, 0x00FC, 0x00E9, 0x00E2, 0x00E4, 0x00E0, 0x00E5, 0x00E7, 0x00EA, 0x00EB, 0x00E8, 0x00EF, 0x00EE, 0x00EC, 0x00C4, 0x00C5,
    0x00C9, 0x00E6, 0x00C6, 0x00F4, 0x00F6, 0x00F2, 0x00FB, 0x00F9, 0x00FF, 0x00D6, 0x00DC, 0x00A2, 0x00A3, 0x00A5, 0x20A7, 0x0192,
    0x00E1, 0x00ED, 0x00F3, 0x00FA, 0x00F1, 0x00D1, 0x00AA, 0x00BA, 0x00BF, 0x2310, 0x00AC, 0x00BD, 0x00BC, 0x00A1, 0x00AB, 0x00BB,
    0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556, 0x2555, 0x2563, 0x2551, 0x2557, 0x255D, 0x255C, 0x255B, 0x2510,
    0x2514, 0x2534, 0x252C, 0x251C, 0x2500, 0x253C, 0x255E, 0x255F, 0x255A, 0x2554, 0x2569, 0x2566, 0x2560, 0x2550, 0x256C, 0x2567,
    0x2568, 0x2564, 0x2565, 0x2559, 0x2558, 0x2552, 0x2553, 0x256B, 0x256A, 0x2518, 0x250C, 0x2588, 0x2584, 0x258C, 0x2590, 0x2580,
    0x03B1, 0x00DF, 0x0393, 0x03C0, 0x03A3, 0x03C3, 0x00B5, 0x03C4, 0x03A6, 0x0398, 0x03A9, 0x03B4, 0x221E, 0x03C6, 0x03B5, 0x2229,
    0x2261, 0x00B1, 0x2265, 0x2264, 0x2320, 0x2321, 0x00F7, 0x2248, 0x00B0, 0x2219, 0x00B7, 0x221A, 0x207F, 0x00B2, 0x25A0, 0x00A0,
};

fn get(comptime T: type, b: []const u8, at: usize) T {
    return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

fn put(comptime T: type, b: []u8, at: usize, v: T) void {
    std.mem.writeInt(T, b[at..][0..@sizeOf(T)], v, .little);
}

const zero_sector: [MAX_SECTOR]u8 = @splat(0);

// What writing needs besides the volume

/// A file being written: what its entry says, kept in memory while it
/// changes (rule 4), and where its entry is. The caller keeps one per file
/// (two would each think they had the file's clusters).
pub const File = struct {
    first_cluster: u32,
    size: u32,
    attributes: u8,
    /// Nanoseconds since 1970, as in `Entry`.
    mtime: i64,
    ctime: i64,
    atime: i64,
    /// Its short entry (`Entry.location`); 0 once its name is gone (it was
    /// removed while open: its clusters are freed when it is let go).
    location: u64,
    /// Its entry on the volume says less than this does.
    stale: bool = false,

    /// What `e` says of its file.
    pub fn of(e: *const Entry) File {
        return .{ .first_cluster = e.first_cluster, .size = e.size, .attributes = e.attributes, .mtime = e.mtime, .ctime = e.ctime, .atime = e.atime, .location = e.location };
    }
};

/// A time in nanoseconds since 1970 as FAT keeps it: a date, a time to
/// two seconds, and hundredths of a second for the odd second and below.
pub fn stamp(ns: i64) struct { date: u16, time: u16, hundredths: u8 } {
    const secs = @divFloor(ns, std.time.ns_per_s);
    const ft = toFatTime(secs);
    const below: u64 = @intCast(@mod(ns, std.time.ns_per_s));
    const odd: u8 = if (secs >= 315_532_800 and @mod(secs, 2) == 1) 100 else 0;
    return .{ .date = ft.date, .time = ft.time, .hundredths = odd + @as(u8, @intCast(below / (10 * std.time.ns_per_ms))) };
}

fn putCluster(e: []u8, c: u32) void {
    put(u16, e, 20, @intCast(c >> 16));
    put(u16, e, 26, @truncate(c));
}

fn entryCluster(e: *const [ENTRY_SIZE]u8) u32 {
    return (@as(u32, get(u16, e, 20)) << 16) | get(u16, e, 26);
}

/// Long-name entry number `seq` (1-based; `last`: the highest, which comes
/// first on the disk) of the name `units`, for the short name of checksum
/// `sum`: 13 units each, a 0 after the name if there is room, then 0xFFFF.
fn longEntry(e: *[ENTRY_SIZE]u8, seq: u32, last: bool, sum: u8, units: []const u16) void {
    @memset(e, 0);
    e[0] = @intCast(seq | @as(u32, if (last) LAST_LONG_ENTRY else 0));
    e[11] = ATTR.LONG_NAME;
    e[13] = sum;
    const offsets = [13]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
    for (offsets, 0..) |off, j| {
        const u = (seq - 1) * 13 + j;
        const value: u16 = if (u < units.len) units[u] else if (u == units.len) 0 else 0xFFFF;
        put(u16, e, off, value);
    }
}

/// Check a name for something new, and put it in UTF-16 into `out`;
/// returns how many units it is. Refused as Windows and Linux's `vfat`
/// refuse them (`error.Invalid`): empty, "." or "..", a control character
/// or one of `"*/:<>?\|`, a dot or a space at its end, not UTF-8; longer
/// than 255 units is `error.NameTooLong`.
pub fn checkNewName(name: []const u8, out: *[MAX_LONG_NAME]u16) Error!u8 {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.Invalid;
    if (name.len > MAX_NAME_UTF8) return error.NameTooLong;
    const tail = name[name.len - 1];
    if (tail == '.' or tail == ' ') return error.Invalid;
    for (name) |c| {
        if (c < 0x20 or c == 0x7F or std.mem.indexOfScalar(u8, "\"*/:<>?\\|", c) != null) return error.Invalid;
    }
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(name) catch return error.Invalid).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            if (n + 2 > out.len) return error.NameTooLong;
            const x = cp - 0x10000;
            out[n] = @intCast(0xD800 + (x >> 10));
            out[n + 1] = @intCast(0xDC00 + (x & 0x3FF));
            n += 2;
        } else {
            if (n + 1 > out.len) return error.NameTooLong;
            out[n] = @intCast(cp);
            n += 1;
        }
    }
    return @intCast(n);
}

/// Characters a short name may have besides letters and digits.
const short_extra = "$%'-_@~`!(){}^#&";

fn shortChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, short_extra, c) != null;
}

/// `name` as an 8.3 name if it is one: a base of 1 to 8 characters and an
/// extension of up to 3, of the characters short names have, each part all
/// in upper case or all in lower case (Windows NT's case bits). The same
/// rule as `tools/mkfat`.
pub fn plainShort(name: []const u8) ?struct { name: [11]u8, case: u8 } {
    const dot = std.mem.indexOfScalar(u8, name, '.');
    const base = name[0 .. dot orelse name.len];
    const ext = if (dot) |d| name[d + 1 ..] else "";
    if (base.len == 0 or base.len > 8 or ext.len > 3 or (dot != null and ext.len == 0)) return null;
    if (std.mem.indexOfScalar(u8, ext, '.') != null) return null;
    var out: [11]u8 = @splat(' ');
    var case: u8 = 0;
    for ([_][]const u8{ base, ext }, [_]u8{ 0x08, 0x10 }, [_]usize{ 0, 8 }) |part, bit, at| {
        var upper = false;
        var lower = false;
        for (part, 0..) |c, k| {
            if (!shortChar(c)) return null;
            upper = upper or std.ascii.isUpper(c);
            lower = lower or std.ascii.isLower(c);
            out[at + k] = std.ascii.toUpper(c);
        }
        if (upper and lower) return null;
        if (lower) case |= bit;
    }
    return .{ .name = out, .case = case };
}

/// The basis of a made short name (fatgen103, "Basis-Name Generation"):
/// upper case, characters a short name cannot have as '_', spaces and
/// leading dots dropped, the base from before the last dot and the
/// extension from after it. The same rule as `tools/mkfat`.
pub fn basisName(name: []const u8) [11]u8 {
    var out: [11]u8 = @splat(' ');
    var start: usize = 0;
    while (start < name.len and name[start] == '.') start += 1;
    const trimmed = name[start..];
    const last_dot = std.mem.lastIndexOfScalar(u8, trimmed, '.');
    const base = trimmed[0 .. last_dot orelse trimmed.len];
    const ext = if (last_dot) |d| trimmed[d + 1 ..] else "";
    var n: usize = 0;
    var view = std.unicode.Utf8View.initUnchecked(base).iterator();
    while (view.nextCodepointSlice()) |cs| {
        if (n == 8) break;
        if (cs.len == 1 and (cs[0] == ' ' or cs[0] == '.')) continue;
        out[n] = if (cs.len == 1 and shortChar(cs[0])) std.ascii.toUpper(cs[0]) else '_';
        n += 1;
    }
    if (n == 0) out[0] = '_';
    n = 0;
    view = std.unicode.Utf8View.initUnchecked(ext).iterator();
    while (view.nextCodepointSlice()) |cs| {
        if (n == 3) break;
        if (cs.len == 1 and cs[0] == ' ') continue;
        out[8 + n] = if (cs.len == 1 and shortChar(cs[0])) std.ascii.toUpper(cs[0]) else '_';
        n += 1;
    }
    return out;
}

/// What `format` makes.
pub const FormatOptions = struct {
    /// Bytes in a logical sector (512 to 4096, at least the disk's block).
    sector_size: u32 = 512,
    /// Bytes in a cluster; 0: as `mkfs.fat` chooses for the size.
    cluster_size: u32 = 0,
    /// The volume label, padded with spaces.
    label: [11]u8 = "NO NAME    ".*,
    volume_id: u32 = 0,
    /// The disk is zeros already: zero sectors are not written.
    zeroed: bool = false,
};

pub const FormatError = error{ Io, ReadOnly, BadGeometry, TooSmall, TooLarge };

/// Make an empty FAT32 volume on all of `disk`, as `mkfs.fat` lays one
/// out: 32 reserved sectors (the boot sector, FSInfo, their backups at 6
/// and 7), two FATs, the root directory in cluster 2; cleanly unmounted.
/// `scratch` is a sector's room.
pub fn format(disk: Disk, o: FormatOptions, scratch: *[MAX_SECTOR]u8) FormatError!void {
    const w = disk.write orelse return error.ReadOnly;
    const ss = o.sector_size;
    if (ss < MIN_SECTOR or ss > MAX_SECTOR or !std.math.isPowerOfTwo(ss) or ss < disk.block_size) return error.BadGeometry;
    const bytes = disk.blocks * disk.block_size;
    const total64 = bytes / ss;
    if (total64 > std.math.maxInt(u32)) return error.TooLarge;
    const total: u32 = @intCast(total64);
    var cb = o.cluster_size;
    if (cb == 0) {
        const mib = bytes >> 20;
        cb = if (mib < 260) 512 else if (mib < 8192) 4096 else if (mib < 16384) 8192 else if (mib < 32768) 16384 else 32768;
        cb = @max(cb, ss);
    }
    if (cb < ss or !std.math.isPowerOfTwo(cb) or cb / ss > 128) return error.BadGeometry;
    const spc = cb / ss;
    const reserved: u32 = 32;
    var fat_sectors: u64 = 1;
    var clusters: u64 = 0;
    for (0..64) |_| {
        const meta = reserved + 2 * fat_sectors;
        if (meta >= total) return error.TooSmall;
        clusters = (total - meta) / spc;
        const need = ((clusters + 2) * 4 + ss - 1) / ss;
        if (need <= fat_sectors) break;
        fat_sectors = need;
    }
    if (clusters < MIN_CLUSTERS) return error.TooSmall;
    if (clusters > MAX_CLUSTERS) return error.TooLarge;
    const per: u32 = ss / disk.block_size;
    const Writer = struct {
        disk: Disk,
        w: *const fn (ctx: *const anyopaque, lba: u64, count: u32, data: []const u8) error{Io}!void,
        per: u32,
        fn sector(x: @This(), n: u64, data: []const u8) error{Io}!void {
            return x.w(x.disk.ctx, n * x.per, x.per, data);
        }
    };
    const out: Writer = .{ .disk = disk, .w = w, .per = per };
    const b = scratch[0..ss];
    // The boot sector, and its backup.
    @memset(b, 0);
    b[0] = 0xEB;
    b[1] = 0x58;
    b[2] = 0x90;
    @memcpy(b[3..11], "MSWIN4.1");
    put(u16, b, bpb.bytes_per_sector, @intCast(ss));
    b[bpb.sectors_per_cluster] = @intCast(spc);
    put(u16, b, bpb.reserved, @intCast(reserved));
    b[bpb.fats] = 2;
    b[bpb.media] = 0xF8;
    put(u16, b, 24, 32);
    put(u16, b, 26, 64);
    put(u32, b, bpb.total32, total);
    put(u32, b, bpb.fat_size32, @intCast(fat_sectors));
    put(u32, b, bpb.root_cluster, 2);
    put(u16, b, bpb.fsinfo, 1);
    put(u16, b, bpb.backup, 6);
    b[64] = 0x80;
    b[bpb.boot_sig] = 0x29;
    put(u32, b, bpb.volume_id, o.volume_id);
    @memcpy(b[bpb.label..][0..11], &o.label);
    @memcpy(b[bpb.fs_type..][0..8], "FAT32   ");
    b[90] = 0xCD; // `int 0x18`: this volume cannot start a machine
    b[91] = 0x18;
    put(u16, b, bpb.signature, 0xAA55);
    try out.sector(0, b);
    try out.sector(6, b);
    // FSInfo: all but the root directory's cluster free, from cluster 3.
    @memset(b, 0);
    put(u32, b, fsinfo.lead, fsinfo.LEAD_SIG);
    put(u32, b, fsinfo.struc, fsinfo.STRUC_SIG);
    put(u32, b, fsinfo.free, @intCast(clusters - 1));
    put(u32, b, fsinfo.next, 3);
    put(u32, b, fsinfo.trail, fsinfo.TRAIL_SIG);
    try out.sector(1, b);
    try out.sector(7, b);
    // The rest of the reserved sectors, the FATs and the root directory:
    // zeros but for the FATs' first entries.
    @memset(b, 0);
    const root_first = reserved + 2 * fat_sectors;
    if (!o.zeroed) {
        for (2..reserved) |n| if (n != 6 and n != 7) try out.sector(n, b);
        for (1..fat_sectors) |n| {
            try out.sector(reserved + n, b);
            try out.sector(reserved + fat_sectors + n, b);
        }
    }
    for (1..spc) |n| try out.sector(root_first + n, b);
    // A label is in the root directory too (fsck.fat looks for it there).
    if (!std.mem.eql(u8, &o.label, "NO NAME    ")) {
        @memcpy(b[0..11], &o.label);
        b[11] = ATTR.VOLUME_ID;
    }
    try out.sector(root_first, b);
    @memset(b[0..ENTRY_SIZE], 0);
    put(u32, b, 0, 0x0FFF_FFF8);
    put(u32, b, 4, 0x0FFF_FFFF); // cleanly unmounted, no errors
    put(u32, b, 8, END); // the root directory
    try out.sector(reserved, b);
    try out.sector(reserved + fat_sectors, b);
    if (disk.flush) |f| try f(disk.ctx);
}

// Owners and modes

/// Who owns what is on a volume, and its permission bits, as Linux's
/// `vfat` shows them (FAT keeps neither): the owner and group the mount
/// gives (`uid=`, `gid=`), and every file's bits `0777` without the
/// write bits where it has the read-only attribute, every directory's
/// `0777` (its read-only attribute means nothing: no `rodir`), without
/// the bits of the mount's masks (`fmask=` for files, `dmask=` for
/// directories, `umask=` both) (mount(8), "Mount options for fat";
/// Linux's `fat_make_mode`). By default user 0's, and the masks the
/// mounter's umask (Linux's `current_umask()` when the volume is
/// mounted).
pub const Owners = struct {
    uid: u32 = 0,
    gid: u32 = 0,
    fmask: u16 = 0o022,
    dmask: u16 = 0o022,

    /// The mount's options `text` (`mount(2)`'s data: comma-separated, as
    /// `mount -o` gives them), over `defaults` for what they do not give
    /// (Linux's: the mounter's real user and group, its umask for both
    /// masks: `defaultsFor`); `error.Invalid` (`EINVAL`) for an option Linux's
    /// `vfat` does not know, a value that is not a number (decimal for the
    /// IDs, octal for the masks), or the ID -1. Linux's other options are
    /// taken and change nothing here (`utf8`, `iocharset=`,
    /// `shortname=`, ...: the names are always kept as Linux's `utf8`
    /// keeps them).
    pub fn parse(text: []const u8, defaults: Owners) error{Invalid}!Owners {
        var o = defaults;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |option| {
            if (option.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, option, '=');
            const key = if (eq) |i| option[0..i] else option;
            const value = if (eq) |i| option[i + 1 ..] else "";
            if (std.mem.eql(u8, key, "uid")) {
                o.uid = try id(value, eq != null);
            } else if (std.mem.eql(u8, key, "gid")) {
                o.gid = try id(value, eq != null);
            } else if (std.mem.eql(u8, key, "umask")) {
                o.fmask = try mask(value, eq != null);
                o.dmask = o.fmask;
            } else if (std.mem.eql(u8, key, "fmask")) {
                o.fmask = try mask(value, eq != null);
            } else if (std.mem.eql(u8, key, "dmask")) {
                o.dmask = try mask(value, eq != null);
            } else if (!known(key)) return error.Invalid;
        }
        return o;
    }

    /// What a mount without options has: owned by `uid` and `gid`, both
    /// masks `umask` (Linux's `fat_parse_param` defaults:
    /// `current_uid()`, `current_gid()`, `current_umask()`).
    pub fn defaultsFor(uid: u32, gid: u32, umask: u16) Owners {
        return .{ .uid = uid, .gid = gid, .fmask = umask & 0o777, .dmask = umask & 0o777 };
    }

    fn id(value: []const u8, given: bool) error{Invalid}!u32 {
        if (!given) return error.Invalid;
        const n = std.fmt.parseInt(u32, value, 10) catch return error.Invalid;
        return if (n == 0xFFFF_FFFF) error.Invalid else n;
    }

    fn mask(value: []const u8, given: bool) error{Invalid}!u16 {
        if (!given) return error.Invalid;
        const n = std.fmt.parseInt(u32, value, 8) catch return error.Invalid;
        return @intCast(n & 0o777);
    }

    /// Linux's other `vfat` options (`fs/fat/inode.c`, `fat_param_spec`
    /// and `vfat_param_spec`), taken and not acted on.
    fn known(key: []const u8) bool {
        const names = [_][]const u8{
            "allow_utime", "check",    "codepage",  "debug",         "discard",     "dos1xfloppy",
            "errors",      "flush",    "iocharset", "nfs",           "nonumtail",   "quiet",
            "rodir",       "showexec", "shortname", "sys_immutable", "time_offset", "tz",
            "uni_xlate",   "usefree",  "utf8",      "posix",         "numtail",     "nocase",
        };
        for (names) |n| if (std.mem.eql(u8, key, n)) return true;
        return false;
    }

    /// The permission bits of an entry with `attributes`.
    pub fn modeOf(o: Owners, attributes: u8) u16 {
        if (attributes & ATTR.DIRECTORY != 0) return 0o777 & ~o.dmask;
        const all: u16 = if (attributes & ATTR.READ_ONLY != 0) 0o555 else 0o777;
        return all & ~o.fmask;
    }

    /// The attributes a `chmod` to `mode` gives an entry of `attributes`:
    /// the read and execute bits must be those shown, and the write bits
    /// all those the mask leaves (the read-only attribute cleared) or, for
    /// a file, none (set); a mask that leaves no write bit changes
    /// nothing. Anything else is `error.NotPermitted` (Linux's
    /// `fat_sanitize_mode_change`, which leaves the mode as it was then;
    /// MyOS says `EPERM`).
    pub fn attributesFor(o: Owners, attributes: u8, mode: u16) error{NotPermitted}!u8 {
        const dir = attributes & ATTR.DIRECTORY != 0;
        const m = if (dir) o.dmask else o.fmask;
        const perm = mode & 0o777 & ~m;
        if (perm & 0o555 != 0o555 & ~m) return error.NotPermitted;
        const writes: u16 = 0o222 & ~m;
        if (writes == 0) return attributes;
        if (perm & 0o222 == writes) return attributes & ~@as(u8, ATTR.READ_ONLY);
        if (perm & 0o222 != 0 or dir) return error.NotPermitted;
        return attributes | ATTR.READ_ONLY;
    }

    /// Whether a `chown` to `uid` and `gid` (null: as it is) changes
    /// nothing: the only owner and group there are are the mount's
    /// (Linux's `fat_setattr`: `EPERM` otherwise).
    pub fn ownerKept(o: Owners, uid: ?u32, gid: ?u32) bool {
        return (uid orelse o.uid) == o.uid and (gid orelse o.gid) == o.gid;
    }
};
