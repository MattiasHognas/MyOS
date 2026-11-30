//! FAT32, read: what is on a volume, checked as it is read.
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
//! What is kept between calls (decision 3: no cache of the disk, the page
//! cache of 11.4 will be it): one window of the FAT (up to 4 KiB, 1024
//! entries), one sector of data or directory, and where the last walk along
//! a chain got to. Enough that reading a file from start to end reads each
//! FAT sector once and each data sector once, however small the pieces it is
//! read in (the kernel's `read` moves 256 bytes at a time); nothing else.
//! The volume is mounted read-only, so what these hold cannot go stale
//! through it.
//!
//! The caller keeps one call at a time on a volume (the kernel's
//! `fatfs.zig` has a mutex around it): the buffers are the volume's.
//! No kernel dependencies, so it is tested on the host
//! (`tests/host/fat32_test.zig`), against images `tools/mkfat` makes and
//! ones Linux's `mkfs.fat` and `mcopy` make.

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
};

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

    pub fn shortName(e: *const Entry) []const u8 {
        return e.short[0..e.short_len];
    }
};

/// Where the last walk along a cluster chain got to: the cluster at
/// position `index` of the chain that starts at `start`; and its search
/// for a loop (`Volume.step`).
const Hint = struct {
    start: u32 = 0,
    index: u32 = 0,
    cluster: u32 = 0,
    tortoise: u32 = 0,
    power: u32 = 1,
    steps: u32 = 0,
};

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

    hint: Hint = .{},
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
        v.hint = .{};
        v.fat_len = 0;
        v.sector_at = null;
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
    fn clusterAt(v: *Volume, start: u32, index: u32) Error!?u32 {
        if (!v.validCluster(start)) return error.Damaged;
        if (v.hint.start != start or v.hint.index > index) v.hint = .{ .start = start, .cluster = start, .tortoise = start };
        while (v.hint.index < index) {
            if (try v.step() == null) return null;
        }
        return v.hint.cluster;
    }

    /// Move the walk one cluster along its chain; null (and no move) at its
    /// end. Brent's method finds a loop as the chain is walked, across
    /// calls too: the walk keeps a cluster it has passed (`tortoise`) and
    /// moves it up to where it is after 1, 2, 4, 8... steps; a walk that
    /// comes back to it is going round.
    fn step(v: *Volume) Error!?u32 {
        const h = &v.hint;
        const n = (try v.nextCluster(h.cluster)) orelse return null;
        if (n == h.tortoise) return error.Damaged;
        h.cluster = n;
        h.index += 1;
        h.steps += 1;
        if (h.steps == h.power) {
            h.tortoise = n;
            h.power *|= 2;
            h.steps = 0;
        }
        return n;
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
                out.short_len = 0;
                return true;
            }
            if (dot != 0) continue;
            const short_len = shortName(e, &out.short) orelse continue; // not a name
            const short = out.short[0..short_len];
            const long_name = if (pieces.complete(e)) v.longName(pieces, name_buf) else null;
            const name = long_name orelse copyName(name_buf, short) orelse continue;
            v.fill(out, e, s, byte, name);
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
        while (try v.scan(dir, &cookie, &v.name_buf, .listing, out)) {
            if (std.ascii.eqlIgnoreCase(out.name, name) or std.ascii.eqlIgnoreCase(out.shortName(), name)) return;
        }
        return error.NotFound;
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
