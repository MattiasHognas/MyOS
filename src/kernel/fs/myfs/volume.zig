//! A myfs volume, opened: the operations a filesystem needs (look up,
//! list, make, remove, rename, link, read, write, truncate, metadata), all
//! changing a transaction in memory, and `commit`, which makes the
//! transaction the volume's state on the medium, whole.
//!
//! The commit of generation `g`:
//!   1. write every dirty tree node, children before parents, to blocks
//!      the newest commit on the medium does not use;
//!   2. bring free-space map `g % 2` up to date;
//!   3. flush;
//!   4. write superblock `g % 2`, which holds the new root and its
//!      checksum, the map's index checksums and its own checksum;
//!   5. flush.
//! Steps 4 and 5 are one write with Force Unit Access where the device
//! has it (`Device.writeFua`): on the medium when it returns, as the
//! write and the flush would leave it.
//! File data was written to new blocks as it came (before 3). Until step
//! 4 is on the medium the newest valid superblock is that of `g - 1`, and
//! nothing it reaches was written over; after it, `g`'s.
//!
//! Opening reads both superblocks and takes the valid one with the higher
//! generation: that is all recovery is. A newer one with a right checksum
//! that this code may not open (a version, block size or incompatible
//! feature it does not know) refuses the volume instead
//! (`newestSuperblockInto`). A commit that sets an incompatible feature
//! for the first time is followed at once by a second one, so that both
//! superblocks have it and code that does not know the feature finds no
//! superblock it may open (`behind`).
//!
//! An operation first checks everything that can make it fail (names,
//! what exists, and room for the worst case of blocks it can need, so that
//! `NoSpace` comes before anything changes), then changes the
//! transaction. If something still fails while it changes it (the device,
//! damage found on the way, memory), the transaction is no longer known
//! to be whole: the volume refuses everything after that with
//! `error.Failed`, and opening it again gives the last commit. So a
//! failure never reaches the medium, and an error from a commit sticks.
//!
//! A commit may also be made in two halves with changes let in between
//! (`commitBegin`, `commitFlush`, `commitEnd`): once the tree and the map
//! are written, the changes after are the next transaction's, and only
//! the flush and the superblock are left of this one.
//!
//! Nothing here locks: the caller lets one thread in at a time, or, once
//! it said so (`shareReaders`), any number of calls that only read at
//! once, and a commit beside them, but never a change beside anything
//! but `commitFlush` (`docs/locking.md`, "The locks of a myfs volume").
//! Times are `now`, which the caller sets.

const std = @import("std");
const block = @import("block");
const format = @import("format.zig");
const tree_mod = @import("tree.zig");
const space_mod = @import("space.zig");

const BLOCK = format.BLOCK;
const Key = format.Key;
const Kind = format.Kind;
const Inode = format.Inode;
const FileType = format.FileType;
const Time = format.Time;
const Extent = format.Extent;
const Tree = tree_mod.Tree;
const Space = space_mod.Space;

pub const Error = error{
    /// The volume is damaged: something read is not what the format allows.
    Corrupt,
    /// The device failed.
    Io,
    /// No room for what was asked (nothing was changed).
    NoSpace,
    OutOfMemory,
    NotFound,
    Exists,
    NotDirectory,
    IsDirectory,
    NotEmpty,
    /// A name of more than 255 bytes, or a link's target of more than 4095.
    NameTooLong,
    /// A name with a slash or a NUL, empty, "." or "..".
    InvalidName,
    TooManyLinks,
    /// Past the largest file.
    TooLarge,
    /// What cannot be done at all: a directory moved below itself, the
    /// root removed, a hard link to a directory, a file of the wrong type.
    Invalid,
    /// Opened read-only.
    ReadOnly,
    /// An earlier operation or commit failed after it began changing the
    /// transaction: open the volume again.
    Failed,
};

pub const OpenError = error{
    /// Neither superblock is one of myfs.
    NotMyfs,
    /// Both are damaged, or what the newest one reaches first is.
    Corrupt,
    /// A version or a feature this code does not know.
    Unsupported,
    /// A device whose blocks are not a divisor of the filesystem's block.
    BadDevice,
    /// Too small for a volume, or too large.
    BadSize,
    Io,
    NoSpace,
    OutOfMemory,
    ReadOnly,
};

/// How `open` opens a volume: read-only, or read-write (which frees what
/// the orphan list holds).
pub const OpenOptions = struct {
    read_only: bool = false,
    /// Leave the files a crash left on the orphan list where they are:
    /// the caller frees them itself once the volume is open (`nextOrphan`
    /// and `releaseOrphan`, one at a time), from where it chooses. The
    /// kernel does: freeing one goes deep (its blocks dropped, nodes of
    /// the tree merged and read), and a volume is opened deep in a mount.
    keep_orphans: bool = false,
};

/// What `format` makes a new volume with.
pub const FormatOptions = struct {
    /// The volume's identity, and the key of the hash of names: random for
    /// a volume made by the kernel, given (or made from the command line)
    /// by `mkfs`, so that the same command makes the same bytes.
    uuid: [16]u8,
    hash_key: [16]u8,
    /// The root directory's permission bits, owner and times.
    root_mode: u32 = 0o755,
    uid: u32 = 0,
    gid: u32 = 0,
    time: Time = .{},
    /// Blocks of the device to use (from block 0); null: all of it.
    blocks: ?u64 = null,
};

/// A name looked up: the inode it names and its type. A whiteout
/// (`whiteout`) names no inode (`ino` 0) and has the type it shows as,
/// a character device (`format.Dirent.WHITEOUT_TYPE`); a call given inode
/// 0 finds nothing there.
pub const Entry = struct {
    ino: u64,
    type: FileType,
    whiteout: bool = false,
};

/// A directory entry listed (a whiteout as in `Entry`).
pub const DirEntry = struct {
    /// In the buffer given.
    name: []const u8,
    ino: u64,
    type: FileType,
    whiteout: bool = false,
    /// The cookie past it (`readDirEach`'s; `readDir` moves its own).
    after: u64 = 0,
};

/// A name in a directory, for the operations that take two
/// (`linkUnnamed`'s whiteout).
pub const At = struct { dir: u64, name: []const u8 };

/// What `setAttr` changes; null fields stay.
pub const Attr = struct {
    mode: ?u32 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    atime: ?Time = null,
    mtime: ?Time = null,
    /// `chown`'s clearing, in the same change as `uid` and `gid`: the
    /// set-user-ID bit, and the set-group-ID bit with the group's execute
    /// bit, of what is not a directory (Linux's `chown_common`).
    clear_setid: bool = false,
};

/// Who tells the volume which files are open: a file whose last name goes
/// while it is open is put on the orphan list instead of being removed
/// (`releaseOrphan` removes it when it is closed). Null: no file is ever
/// open (the tools, most tests).
pub const KeepOpen = struct {
    ctx: *anyopaque,
    is_open: *const fn (ctx: *anyopaque, ino: u64) bool,
};

/// The volume's size and what is free (`statfs`).
pub const Stats = struct {
    blocks: u64,
    /// Blocks not used by the tree being built.
    free: u64,
    inodes: u64,
    generation: u64,
};

/// Where an extent of a file was found, kept by a reader of the file's
/// blocks one after another (`readBlockOfFile`): while the tree does not
/// change (`Tree.changes`), the next block of the same extent is read
/// without a walk of the tree.
pub const ExtentHint = struct {
    loc: Volume.Located = undefined,
    /// Of which inode (0: none).
    ino: u64 = 0,
    changes: u64 = 0,
};

/// The inodes changed since the last commit, as bits of a hash of their
/// numbers: a fixed 512 bytes however much changes, so an inode whose
/// bit another set is taken for changed too (one more commit than
/// needed, never one less). Emptied by a commit.
pub const Touched = struct {
    pub const BITS = 4096;
    words: [BITS / 64]u64 = @splat(0),

    fn bitOf(ino: u64) u12 {
        return @truncate((ino *% 0x9E37_79B9_7F4A_7C15) >> 52);
    }

    pub fn add(t: *Touched, ino: u64) void {
        const b = bitOf(ino);
        t.words[b / 64] |= @as(u64, 1) << @intCast(b % 64);
    }

    pub fn has(t: *const Touched, ino: u64) bool {
        const b = bitOf(ino);
        return t.words[b / 64] & (@as(u64, 1) << @intCast(b % 64)) != 0;
    }

    /// Whether `a` and `b` share a bit (for tests).
    pub fn sameBit(a: u64, b: u64) bool {
        return bitOf(a) == bitOf(b);
    }
};

/// Who is told of every inode written (`inode`: the new one) or removed
/// (`inode` null), as the change is made, by its caller's thread.
pub const InodeHook = struct {
    ctx: *anyopaque,
    changed: *const fn (ctx: *anyopaque, ino: u64, inode: ?*const Inode) void,
};

/// Blocks kept back from every operation that does not remove anything,
/// so that removing still has room to copy the nodes it changes on a full
/// volume: 1/64 of it, at least 16 blocks, at most 8192 (32 MiB). Below
/// the 5% ext4 keeps for root by default.
fn slackOf(blocks: u64) u64 {
    return std.math.clamp(blocks / 64, 16, 8192);
}

/// An open myfs volume: its last commit, the changes since (in memory
/// until the next `commit`), and the device they go to.
pub const Volume = struct {
    gpa: std.mem.Allocator,
    dev: block.Device,
    /// Device blocks in one of the filesystem's.
    per_block: u32,
    sb: format.Superblock,
    tree: Tree,
    space: Space,
    read_only: bool,
    failed: bool = false,
    /// Something changed since the last commit.
    changed: bool = false,
    next_ino: u64,
    inodes: u64,
    slack: u64,
    /// The time stamped on what is changed; the caller keeps it current.
    now: Time = .{},
    /// Files the caller has open (see `KeepOpen`).
    keep_open: ?KeepOpen = null,
    /// Data blocks written since the last commit.
    written: u64 = 0,
    /// The inodes changed since the last commit (`changedSince`).
    touched: Touched = .{},
    /// A commit is between `commitBegin` and `commitEnd`; changes are let
    /// in meanwhile (`flight_open`); the inodes it has (`flight_touched`,
    /// what `touched` was at its begin); the superblock it writes.
    flying: bool = false,
    flight_open: bool = false,
    flight_touched: Touched = .{},
    flight_sb: format.Superblock = undefined,
    /// The incompatible features of the newest superblock on the medium.
    landed_incompat: u64 = 0,
    /// The last commit set an incompatible feature that the superblock
    /// before it (the one the next commit writes over) does not have: the
    /// next commit is to be made at once (`commit` makes it).
    behind: bool = false,
    sb_buf: *[BLOCK]u8,
    buf: *[BLOCK]u8,
    buf2: *[BLOCK]u8,
    /// The extent `readFileBlock` found last, for a caller that gives
    /// none of its own (one thread in at a time).
    hint: ExtentHint = .{},
    /// Readers run in parallel (the kernel's: `docs/locking.md`,
    /// "The locks of a myfs volume"): a call that only reads changes nothing
    /// shared but the tree's nodes it reads in (`Tree.shared`), and old
    /// nodes are let go of only by a change, or by `trim` when the caller
    /// sees `wantsTrim`. Off: any call may let them go, as one thread in
    /// at a time allows.
    shared_readers: bool = false,
    /// Told of every inode written or removed (the kernel's inode cache).
    inode_hook: ?InodeHook = null,
    /// What a file's block is read from when its reader says it was read
    /// ahead (`readBlockOfFile`'s `quiet`): the same blocks, by a way the
    /// device's look for sequences does not see. Null: `dev`.
    quiet_dev: ?block.Device = null,
    /// A short link's target goes into the tree (`symlink`). Off: every
    /// target goes to a block, as on a volume made before the feature
    /// (the tests make such a volume so).
    links_in_tree: bool = true,

    // Making, opening, closing

    fn perBlock(dev: *const block.Device) OpenError!u32 {
        if (!dev.valid() or dev.block_size > BLOCK or BLOCK % dev.block_size != 0) return error.BadDevice;
        return BLOCK / dev.block_size;
    }

    fn deviceBlocks(dev: *const block.Device, per: u32) u64 {
        return dev.blocks / per;
    }

    fn store(v: *Volume) tree_mod.Store {
        return .{
            .ctx = v,
            .read = storeRead,
            .write = storeWrite,
            .alloc = storeAlloc,
            .free = storeFree,
            .first = v.sb.layout.dataStart(),
            .end = v.sb.layout.blocks,
        };
    }

    fn io(v: *Volume) space_mod.Io {
        return .{ .ctx = v, .read = storeRead, .write = storeWrite };
    }

    fn storeRead(ctx: *anyopaque, b: u64, buf: *[BLOCK]u8) tree_mod.Error!void {
        const v: *Volume = @ptrCast(@alignCast(ctx));
        return v.readBlock(b, buf);
    }

    fn storeWrite(ctx: *anyopaque, b: u64, buf: *const [BLOCK]u8) tree_mod.Error!void {
        const v: *Volume = @ptrCast(@alignCast(ctx));
        return v.writeBlock(b, buf);
    }

    fn storeAlloc(ctx: *anyopaque) tree_mod.Error!u64 {
        const v: *Volume = @ptrCast(@alignCast(ctx));
        return v.space.allocBlock();
    }

    fn storeFree(ctx: *anyopaque, b: u64) tree_mod.Error!void {
        const v: *Volume = @ptrCast(@alignCast(ctx));
        return v.space.freeBlock(b);
    }

    inline fn readBlock(v: *Volume, b: u64, buf: *[BLOCK]u8) error{ Io, Corrupt }!void {
        if (b >= v.sb.layout.blocks) return error.Corrupt;
        v.dev.read(b * v.per_block, v.per_block, buf) catch return error.Io;
    }

    fn writeBlock(v: *Volume, b: u64, buf: *const [BLOCK]u8) error{ Io, Corrupt }!void {
        if (b >= v.sb.layout.blocks) return error.Corrupt;
        v.dev.write(b * v.per_block, v.per_block, buf) catch return error.Io;
    }

    fn allocBuffers(gpa: std.mem.Allocator) error{OutOfMemory}![3]*[BLOCK]u8 {
        const a = try gpa.create([BLOCK]u8);
        errdefer gpa.destroy(a);
        const b = try gpa.create([BLOCK]u8);
        errdefer gpa.destroy(b);
        return .{ a, b, try gpa.create([BLOCK]u8) };
    }

    /// Make a new volume on `dev`: an empty root directory, committed as
    /// generation 1 in superblock 1, and superblock 0 cleared (so that a
    /// volume that was there before is not found again). Returns it open.
    pub fn make(gpa: std.mem.Allocator, dev: *const block.Device, opts: FormatOptions) OpenError!*Volume {
        const per = try perBlock(dev);
        const avail = deviceBlocks(dev, per);
        const blocks = opts.blocks orelse avail;
        if (blocks > avail) return error.BadSize;
        const layout = try format.Layout.of(blocks);
        if (dev.ops.write == null) return error.ReadOnly;

        const v = try gpa.create(Volume);
        errdefer gpa.destroy(v);
        const bufs = try allocBuffers(gpa);
        errdefer for (bufs) |b| gpa.destroy(b);
        v.* = .{
            .gpa = gpa,
            .dev = dev.*,
            .per_block = per,
            .sb = .{
                .ro_compat = format.RO_COMPAT_ORPHANS,
                .layout = layout,
                .generation = 0,
                .slot = 0,
                .root = .{ .block = 0, .csum = 0 },
                .root_level = 0,
                .next_ino = format.ROOT_INO + 1,
                .inodes = 1,
                .used_blocks = 0,
                .uuid = opts.uuid,
                .hash_key = opts.hash_key,
                .index_csums = @splat(0),
            },
            .tree = undefined,
            .space = undefined,
            .read_only = false,
            .next_ino = format.ROOT_INO + 1,
            .inodes = 1,
            .slack = slackOf(blocks),
            .now = opts.time,
            .buf = bufs[0],
            .buf2 = bufs[1],
            .sb_buf = bufs[2],
        };
        try v.space.initEmpty(gpa, layout);
        errdefer v.space.deinit();
        v.tree = try Tree.initEmpty(gpa, v.store());
        errdefer v.tree.deinit();
        const root: Inode = .{
            .mode = format.S_IFDIR | (opts.root_mode & format.PERM_MASK),
            .uid = opts.uid,
            .gid = opts.gid,
            .nlink = 2,
            .atime = opts.time,
            .mtime = opts.time,
            .ctime = opts.time,
            .btime = opts.time,
            .parent = format.ROOT_INO,
        };
        v.putInode(format.ROOT_INO, &root) catch |e| return openErr(e);
        @memset(v.buf, 0);
        v.writeBlock(format.SB_BLOCK[0], v.buf) catch |e| return openErr(e);
        v.changed = true;
        v.commit() catch |e| return openErr(e);
        return v;
    }

    fn openErr(e: Error) OpenError {
        return switch (e) {
            error.Io => error.Io,
            error.OutOfMemory => error.OutOfMemory,
            error.NoSpace => error.NoSpace,
            error.ReadOnly => error.ReadOnly,
            else => error.Corrupt,
        };
    }

    /// The valid superblock with the higher generation, read from `dev`.
    pub fn newestSuperblock(dev: *const block.Device, buf: *[BLOCK]u8) OpenError!format.Superblock {
        var sb: format.Superblock = undefined;
        try newestSuperblockInto(dev, buf, &sb);
        return sb;
    }

    /// `newestSuperblock` into `out`: no superblock is copied in this
    /// frame (a kernel stack has little room). A superblock with a
    /// generation no higher than one already found is not decoded at all.
    ///
    /// One with a right checksum that this code may not open (a version,
    /// block size or incompatible feature it does not know) refuses the
    /// volume (`error.Unsupported`) if it is newer than the valid one:
    /// that commit is the volume's state, and opening the one before it
    /// would write over blocks the newer one uses. One older than the
    /// valid one is passed over, as a damaged one is. `refusal` says
    /// what in it this code does not know.
    pub noinline fn newestSuperblockInto(dev: *const block.Device, buf: *[BLOCK]u8, out: *format.Superblock) OpenError!void {
        const per = try perBlock(dev);
        const avail = deviceBlocks(dev, per);
        if (avail < 2) return error.BadSize;
        var found = false;
        var why: OpenError = error.NotMyfs;
        // The highest generation of one that may not be opened here.
        var refused: u64 = 0;
        for (format.SB_BLOCK, 0..) |at, slot| {
            dev.read(at * per, per, buf) catch return error.Io;
            const gen = format.get(u64, buf, format.Superblock.fields.generation);
            if (found and gen <= out.generation) continue;
            // `out` is changed only if this one is valid.
            format.Superblock.decodeInto(buf, @intCast(slot), avail, out) catch |e| {
                // The most telling reason, if neither is good.
                why = switch (e) {
                    error.Unsupported => error.Unsupported,
                    error.Corrupt => if (why == error.Unsupported) why else error.Corrupt,
                    error.NotMyfs => why,
                };
                if (e == error.Unsupported) refused = @max(refused, gen);
                continue;
            };
            found = true;
        }
        if (!found) return why;
        if (refused > out.generation) return error.Unsupported;
    }

    /// Why `newestSuperblock` gave `error.Unsupported` for the volume on
    /// `dev`: what this code does not know in its newest superblock with
    /// a right checksum that it may not open. Null if there is none (an
    /// unknown read-only feature refuses a volume only for writing, in
    /// `open`).
    pub noinline fn refusal(dev: *const block.Device, buf: *[BLOCK]u8) ?format.Superblock.Refusal {
        const per = perBlock(dev) catch return null;
        var newest: ?format.Superblock.Refusal = null;
        for (format.SB_BLOCK) |at| {
            dev.read(at * per, per, buf) catch continue;
            const r = format.Superblock.refusalOf(buf) orelse continue;
            if (newest == null or r.generation > newest.?.generation) newest = r;
        }
        return newest;
    }

    /// Open the volume on `dev` at its newest commit.
    pub fn open(gpa: std.mem.Allocator, dev: *const block.Device, opts: OpenOptions) OpenError!*Volume {
        const per = try perBlock(dev);
        const bufs = try allocBuffers(gpa);
        errdefer for (bufs) |b| gpa.destroy(b);
        // The volume first, and the superblock read into it, so that no
        // copy of either is in this frame.
        const v = try gpa.create(Volume);
        errdefer gpa.destroy(v);
        try newestSuperblockInto(dev, bufs[0], &v.sb);
        const read_only = opts.read_only or dev.ops.write == null;
        if (!read_only and v.sb.ro_compat & ~format.KNOWN_RO_COMPAT != 0) return error.Unsupported;
        v.gpa = gpa;
        v.dev = dev.*;
        v.per_block = per;
        v.read_only = read_only;
        v.failed = false;
        v.changed = false;
        v.next_ino = v.sb.next_ino;
        v.inodes = v.sb.inodes;
        v.slack = slackOf(v.sb.layout.blocks);
        v.now = .{};
        v.keep_open = null;
        v.written = 0;
        v.hint = .{};
        v.shared_readers = false;
        v.inode_hook = null;
        v.quiet_dev = null;
        v.links_in_tree = true;
        v.buf = bufs[0];
        v.buf2 = bufs[1];
        v.sb_buf = bufs[2];
        v.flying = false;
        v.flight_open = false;
        v.touched = .{};
        v.flight_touched = .{};
        // The next commit writes over the older superblock and leaves
        // this one: both have its features then.
        v.landed_incompat = v.sb.incompat;
        v.behind = false;
        try v.openInner(gpa, opts.keep_orphans);
        return v;
    }

    /// The root directory must be there and be one.
    noinline fn checkRoot(v: *Volume) OpenError!void {
        var root: Inode = undefined;
        v.getInode(format.ROOT_INO, &root) catch |e| return openErr(e);
        if (root.fileType() != .directory or root.parent != format.ROOT_INO) return error.Corrupt;
    }

    /// The rest of `open`, once `v` holds its superblock.
    noinline fn openInner(v: *Volume, gpa: std.mem.Allocator, keep_orphans: bool) OpenError!void {
        v.space.load(gpa, &v.sb, v.io(), v.buf) catch |e| return switch (e) {
            error.Io => error.Io,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Corrupt,
        };
        errdefer v.space.deinit();
        v.tree = Tree.init(gpa, v.store(), v.sb.root, v.sb.root_level, v.sb.generation) catch return error.OutOfMemory;
        errdefer v.tree.deinit();
        try v.checkRoot();
        // Recovery: files left on the orphan list by a crash (open when their
        // last name went) are freed, and that is committed (unless the
        // caller does it: `OpenOptions.keep_orphans`).
        if (!v.read_only and !keep_orphans) {
            const freed = v.reclaimOrphans() catch |e| return openErr(e);
            if (freed != 0) v.commit() catch |e| return openErr(e);
        }
    }

    /// Let go of the volume. What was not committed is lost.
    pub fn close(v: *Volume) void {
        const gpa = v.gpa;
        v.tree.deinit();
        v.space.deinit();
        gpa.destroy(v.buf);
        gpa.destroy(v.buf2);
        gpa.destroy(v.sb_buf);
        gpa.destroy(v);
    }

    /// The generation of the last commit.
    pub fn generation(v: *const Volume) u64 {
        return v.sb.generation;
    }

    /// The generation of the next commit to begin: everything changed so
    /// far is in it or in one before it. Asked with no change being made
    /// and no `commitBegin` running (the caller's lock keeps them out); a
    /// commit in flight that lets changes in has the generation before.
    pub fn nextGeneration(v: *const Volume) u64 {
        return v.sb.generation + 1 + @intFromBool(v.lettingIn());
    }

    /// Whether anything changed since the last commit.
    pub fn isChanged(v: *const Volume) bool {
        return v.changed;
    }

    /// Whether inode `ino` may have changed since the last commit: its
    /// item, its data's extents, its names in it if a directory, or its
    /// place on the orphan list. False means that the last commit on the
    /// medium has the inode as it is now, so an `fsync` of it has nothing
    /// to commit (what changed of other inodes is theirs). May say true
    /// of an inode that did not change (`Touched`), never false of one
    /// that did.
    pub fn changedSince(v: *const Volume, ino: u64) bool {
        return v.failed or v.touched.has(ino) or (v.flying and v.flight_open and v.flight_touched.has(ino));
    }

    /// Whether an operation or a commit failed after it began changing
    /// the transaction: everything is refused (`error.Failed`) until the
    /// volume is opened again.
    pub fn isFailed(v: *const Volume) bool {
        return @atomicLoad(bool, &v.failed, .acquire);
    }

    /// Blocks the next commit has to write at least: the dirty tree nodes
    /// and the data blocks written since the last one.
    pub fn pending(v: *const Volume) u64 {
        return v.tree.dirty + v.written;
    }

    /// Blocks that writes could still take now: those free, less what the
    /// dirty tree nodes need at the commit, the worst case of one more
    /// write of a block (its tree items and the block) and the slack kept
    /// for removing. A caller that keeps writes back to make later (the
    /// kernel's cache of a file's pages) keeps room for them below this.
    pub fn room(v: *const Volume) u64 {
        if (v.failed or v.read_only) return 0;
        const need = @as(u64, v.tree.dirty) + v.tree.worstCase(5) + 1 + v.slack;
        return v.space.free_now -| need;
    }

    /// The volume's size and what is free, with the changes not yet committed.
    pub fn stats(v: *const Volume) Stats {
        return .{
            .blocks = v.sb.layout.blocks,
            .free = v.sb.layout.blocks - v.space.used,
            .inodes = v.inodes,
            .generation = v.sb.generation,
        };
    }

    // Commit

    /// Make everything done since the last commit the volume's state on
    /// the medium (see the top of the file). Nothing to do if nothing
    /// changed. A failure leaves the medium at the last commit and the
    /// volume `Failed`.
    /// A commit that sets an incompatible feature for the first time is
    /// followed by a second (`behind`).
    pub fn commit(v: *Volume) Error!void {
        while (try v.commitBegin(false)) {
            const flushed = v.commitFlush();
            v.commitEnd();
            try flushed;
            if (!v.behind) return;
        }
    }

    /// The last commit set an incompatible feature for the first time,
    /// and the superblock before it does not have it: the caller of
    /// `commitBegin` commits again at once (as `commit` does), so that
    /// code that does not know the feature, which would take that older
    /// superblock, finds none it may open.
    pub fn isBehind(v: *const Volume) bool {
        return v.behind;
    }

    /// The first half of a commit (steps 1 and 2, see the top of the
    /// file), with no other call in but readers: the dirty tree nodes and
    /// the free-space map written, and the superblock made. False if
    /// nothing changed (nothing to commit); else `commitFlush` and
    /// `commitEnd` are to follow, and nothing else commits until they
    /// have.
    ///
    /// With `let_in`, changes may be made between this and `commitEnd`
    /// (while `commitFlush` waits for the device): they are the next
    /// transaction's. The nodes written stay in memory, clean, and a
    /// change copies them again, as any after a commit; the blocks this
    /// commit uses are not handed out until it is on the medium
    /// (`Space.pin`); the inodes it has stay changed (`changedSince`)
    /// until then, and those changed after it are the next commit's.
    /// Without it (or without the memory to keep the map's blocks),
    /// nothing may change until `commitEnd`; `lettingIn` says which.
    pub fn commitBegin(v: *Volume, let_in: bool) Error!bool {
        std.debug.assert(!v.flying);
        if (v.failed) return error.Failed;
        if (v.read_only) return error.ReadOnly;
        if (!v.changed) return false;
        v.commitWrite(let_in) catch |e| {
            @atomicStore(bool, &v.failed, true, .release);
            return e;
        };
        return true;
    }

    fn commitWrite(v: *Volume, let_in: bool) Error!void {
        const gen = v.sb.generation + 1;
        const slot: u1 = @intCast(gen % 2);
        try v.tree.writeDirty(gen);
        const csums = try v.space.writeRegion(slot, v.io(), v.buf);
        const sb = &v.flight_sb;
        sb.* = v.sb;
        sb.generation = gen;
        sb.slot = slot;
        sb.root = v.tree.root.ptr;
        sb.root_level = v.tree.root_level;
        sb.next_ino = v.next_ino;
        sb.inodes = v.inodes;
        sb.used_blocks = v.space.used;
        @memcpy(sb.index_csums[0..csums.len], csums);
        sb.encode(v.sb_buf);
        // The tree in memory is what this commit wrote: a node of it read
        // again from the device (after `trim`) has its generation.
        v.tree.committed(gen);
        v.flying = true;
        v.flight_open = let_in and if (v.space.pin()) true else |_| false;
        if (!v.flight_open) return;
        // The next transaction begins.
        v.flight_touched = v.touched;
        v.touched = .{};
        v.changed = false;
        v.written = 0;
    }

    /// Whether changes may be made now, between `commitBegin` and
    /// `commitEnd` (see `commitBegin`).
    pub fn lettingIn(v: *const Volume) bool {
        return v.flying and v.flight_open;
    }

    /// The second half of a commit begun (steps 3 to 5): the flush, and
    /// the superblock written. Touches nothing of the volume's but its
    /// device, the superblock `commitBegin` made, and `failed`: a change
    /// may be made meanwhile if `lettingIn`. A failure leaves the medium
    /// at the last commit and the volume `Failed`.
    pub fn commitFlush(v: *Volume) Error!void {
        std.debug.assert(v.flying);
        v.flushSuperblock() catch |e| {
            @atomicStore(bool, &v.failed, true, .release);
            return e;
        };
    }

    fn flushSuperblock(v: *Volume) Error!void {
        v.dev.flush() catch return error.Io;
        // Steps 4 and 5 in one where the device can: the superblock
        // written with Force Unit Access, on the medium when the write
        // returns (`Device.writeFua`; else a write and a flush, as
        // before). It is the only write of this commit after the flush
        // above (a change let in meanwhile writes only blocks no commit
        // uses), so it is all that the second flush had to put on the
        // medium.
        v.dev.writeFua(format.SB_BLOCK[v.flight_sb.slot] * v.per_block, v.per_block, v.sb_buf) catch return error.Io;
    }

    /// The commit begun is over (with no other call in but readers):
    /// if `commitFlush` got it to the medium, it is the volume's last
    /// commit now; if not, the volume has failed, and this only ends it.
    pub fn commitEnd(v: *Volume) void {
        std.debug.assert(v.flying);
        v.flying = false;
        if (v.isFailed()) {
            if (v.flight_open) v.space.unpinCopies();
            return;
        }
        const sb = &v.flight_sb;
        // Field by field: readers may be reading the rest meanwhile, and
        // a change let in may have set a feature (it is in `v.sb` for the
        // next commit, not in this one's).
        v.sb.generation = sb.generation;
        v.sb.slot = sb.slot;
        v.sb.root = sb.root;
        v.sb.root_level = sb.root_level;
        v.sb.next_ino = sb.next_ino;
        v.sb.inodes = sb.inodes;
        v.sb.used_blocks = sb.used_blocks;
        v.sb.index_csums = sb.index_csums;
        v.behind = sb.incompat & ~v.landed_incompat != 0;
        v.landed_incompat = sb.incompat;
        if (v.flight_open) {
            v.space.landed(sb.slot);
            v.flight_touched = .{};
        } else {
            v.space.committed(sb.slot);
            v.changed = false;
            v.written = 0;
            v.touched = .{};
        }
        // Nothing may have changed since: the second commit is made all
        // the same.
        if (v.behind) v.changed = true;
    }

    // Guards

    fn readable(v: *Volume) Error!void {
        if (v.isFailed()) return error.Failed;
        if (!v.shared_readers) v.tree.trim();
    }

    fn writable(v: *Volume) Error!void {
        if (v.isFailed()) return error.Failed;
        v.tree.trim();
        if (v.read_only) return error.ReadOnly;
    }

    /// With `shared_readers`: the tree has more nodes in memory than it
    /// keeps, and `trim` (with no reader in) would let some go.
    pub fn wantsTrim(v: *const Volume) bool {
        return v.tree.wantsTrim();
    }

    /// Let go of old nodes now (`Tree.trim`): with no other call in.
    pub fn trim(v: *Volume) void {
        v.tree.trim();
    }

    /// Readers in parallel from now on (`shared_readers`).
    pub fn shareReaders(v: *Volume) void {
        v.shared_readers = true;
        v.tree.shared = true;
    }

    /// Room for changing `items` tree items and `extra` more blocks (data,
    /// or what removing a range of items costs) in the worst case, beyond
    /// what the dirty nodes already need at the
    /// commit; `removing`: the operation frees space, and may use the
    /// slack.
    fn reserve(v: *Volume, items: usize, extra: u64, removing: bool) Error!void {
        const need = @as(u64, v.tree.dirty) + v.tree.worstCase(items) + extra + (if (removing) 0 else v.slack);
        if (v.space.free_now < need) return error.NoSpace;
    }

    /// The operation began changing the transaction and then failed.
    fn fail(v: *Volume, e: Error) Error {
        @atomicStore(bool, &v.failed, true, .release);
        return e;
    }

    // Items

    fn inodeKey(ino: u64) Key {
        return .{ .ino = ino, .kind = @backingInt(Kind.inode), .off = 0 };
    }

    /// Inode `ino` into `out`. Inodes go by pointer throughout: copies of
    /// them, and of error unions holding them, made the frames of the
    /// operations too large for a kernel stack.
    noinline fn getInode(v: *Volume, ino: u64, out: *Inode) Error!void {
        if (ino == 0 or ino > format.MAX_INO) return error.NotFound;
        const val = (try v.tree.get(inodeKey(ino))) orelse return error.NotFound;
        try Inode.decodeInto(val, out);
    }

    noinline fn putInode(v: *Volume, ino: u64, i: *const Inode) Error!void {
        var b: [Inode.SIZE]u8 = undefined;
        i.encode(&b);
        v.touched.add(ino);
        try v.tree.put(inodeKey(ino), &b);
        v.changed = true;
        if (v.inode_hook) |h| h.changed(h.ctx, ino, i);
    }

    /// Remove inode `ino`'s item.
    noinline fn deleteInode(v: *Volume, ino: u64) Error!void {
        if (v.inode_hook) |h| h.changed(h.ctx, ino, null);
        try v.deleteItem(inodeKey(ino));
    }

    noinline fn dirInode(v: *Volume, dir: u64, out: *Inode) Error!void {
        // 0: what a whiteout names, which shows as a device.
        if (dir == 0) return error.NotDirectory;
        try v.getInode(dir, out);
        if (out.fileType() != .directory) return error.NotDirectory;
    }

    /// `dir` must be a directory.
    noinline fn mustBeDir(v: *Volume, dir: u64) Error!void {
        var i: Inode = undefined;
        try v.dirInode(dir, &i);
    }

    fn checkName(name: []const u8) Error!void {
        if (name.len > format.NAME_MAX) return error.NameTooLong;
        if (!format.validName(name)) return error.InvalidName;
    }

    const Found = struct { pos: u64, ino: u64, type: FileType, whiteout: bool = false };

    /// The entry `name` of directory `dir`, by walking the positions its
    /// hash allows (at most `POS_SLOTS` entries, in practice one).
    ///
    /// (Its frame is on the stack while the tree is read, deep under a
    /// path walk: what is done with an item found is in `entryIn`.)
    noinline fn findEntry(v: *Volume, dir: u64, name: []const u8) Error!?Found {
        var out: Found = undefined;
        return if (try v.findEntryInto(dir, name, &out)) out else null;
    }

    /// `findEntry` into `out`: whether there is one. What a lookup uses
    /// (`lookup`): the answer is not carried back through an optional in
    /// an error union, a copy in each frame on the way.
    noinline fn findEntryInto(v: *Volume, dir: u64, name: []const u8, out: *Found) Error!bool {
        const base = format.direntHash(&v.sb.hash_key, name);
        var key: Key = .{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = base };
        var f: tree_mod.Found = undefined;
        while (true) {
            if (!try v.tree.findInto(&key, &f)) return false;
            switch (try v.entryIn(&f, dir, base, name, &key, out)) {
                .found => return true,
                .absent => return false,
                .next => {},
            }
        }
    }

    /// For `findEntry`: the item `f` looked at as the entry `name` of
    /// `dir`, whose hash is `base`: it is (put in `out`), there is none,
    /// or the next is to be looked at (`key` set to it).
    noinline fn entryIn(v: *Volume, f: *const tree_mod.Found, dir: u64, base: u64, name: []const u8, key: *Key, out: *Found) Error!enum { found, absent, next } {
        if (f.key.ino != dir or f.key.kind != @backingInt(Kind.dirent) or f.key.off >= base + format.POS_SLOTS) return .absent;
        const d = try format.Dirent.decode(f.value, &v.sb.hash_key, f.key.off);
        if (std.mem.eql(u8, d.name, name)) {
            out.* = .{ .pos = f.key.off, .ino = d.ino, .type = d.type, .whiteout = d.whiteout };
            return .found;
        }
        key.* = f.key.next() orelse return .absent;
        return .next;
    }

    /// Whether directory `dir` holds nothing but whiteouts (or nothing).
    noinline fn onlyWhiteouts(v: *Volume, dir: u64, size: u64) Error!bool {
        if (size == 0) return true;
        var key: Key = .{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = 0 };
        while (true) {
            const f = (try v.tree.findGE(key)) orelse return true;
            if (f.key.ino != dir or f.key.kind != @backingInt(Kind.dirent)) return true;
            const d = try format.Dirent.decode(f.value, &v.sb.hash_key, f.key.off);
            if (!d.whiteout) return false;
            key = f.key.next() orelse return true;
        }
    }

    /// The keys of directory `dir`'s inode and entries, for what removing
    /// them costs (`Tree.removalCost`).
    fn dirKeys(dir: u64) [2]Key {
        return .{ inodeKey(dir), .{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = std.math.maxInt(u64) } };
    }

    /// The first free position for `name` in `dir`.
    noinline fn freePos(v: *Volume, dir: u64, name: []const u8) Error!u64 {
        const base = format.direntHash(&v.sb.hash_key, name);
        var want = base;
        while (want < base + format.POS_SLOTS) {
            const f = (try v.tree.findGE(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = want })) orelse return want;
            if (f.key.ino != dir or f.key.kind != @backingInt(Kind.dirent) or f.key.off != want) return want;
            want += 1;
        }
        return error.NoSpace;
    }

    noinline fn putEntry(v: *Volume, dir: u64, pos: u64, ino: u64, t: FileType, name: []const u8) Error!void {
        var b: [format.Dirent.HEADER + format.NAME_MAX]u8 = undefined;
        const d: format.Dirent = .{ .ino = ino, .type = t, .name = name };
        d.encode(&b);
        v.touched.add(dir);
        try v.tree.put(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = pos }, b[0..format.Dirent.size(name.len)]);
        v.changed = true;
    }

    /// A whiteout `name` at position `pos` of `dir` (in place of what is
    /// there, if anything), and the feature for it.
    noinline fn putWhiteout(v: *Volume, dir: u64, pos: u64, name: []const u8) Error!void {
        var b: [format.Dirent.HEADER + format.NAME_MAX]u8 = undefined;
        const d: format.Dirent = .{ .ino = 0, .type = format.Dirent.WHITEOUT_TYPE, .name = name, .whiteout = true };
        d.encode(&b);
        v.sb.incompat |= format.INCOMPAT_WHITEOUTS;
        v.touched.add(dir);
        try v.tree.put(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = pos }, b[0..format.Dirent.size(name.len)]);
        v.changed = true;
    }

    /// The entry `f` (as found) put at `pos` of `dir` under `name`.
    fn putFound(v: *Volume, dir: u64, pos: u64, f: Found, name: []const u8) Error!void {
        if (f.whiteout) return v.putWhiteout(dir, pos, name);
        return v.putEntry(dir, pos, f.ino, f.type, name);
    }

    noinline fn deleteItem(v: *Volume, key: Key) Error!void {
        v.touched.add(key.ino);
        if (key.kind == @backingInt(Kind.orphan)) v.touched.add(key.off);
        if (!try v.tree.delete(key)) return error.Corrupt;
        v.changed = true;
    }

    // Looking up and listing

    /// Inode `ino`; `error.NotFound` if there is none.
    pub fn stat(v: *Volume, ino: u64) Error!Inode {
        var i: Inode = undefined;
        try v.statInto(ino, &i);
        return i;
    }

    /// `stat` into `out`, without a copy in the caller's frame.
    pub fn statInto(v: *Volume, ino: u64, out: *Inode) Error!void {
        try v.readable();
        return v.getInode(ino, out);
    }

    /// What `name` in directory `dir` names, or null.
    pub fn lookup(v: *Volume, dir: u64, name: []const u8) Error!?Entry {
        try v.readable();
        try v.mustBeDir(dir);
        try checkName(name);
        var f: Found = undefined;
        if (!try v.findEntryInto(dir, name, &f)) return null;
        return .{ .ino = f.ino, .type = f.type, .whiteout = f.whiteout };
    }

    /// The entry of directory `dir` after the place `cookie` stands for
    /// (0: the first), with its name copied into `name_buf`; null at the
    /// end. `cookie` moves past the entry and stays below 2^62. Entries
    /// come in the order of their positions (their names' hashes): an
    /// entry made or removed meanwhile does not move the others.
    pub fn readDir(v: *Volume, dir: u64, cookie: *u64, name_buf: *[format.NAME_MAX]u8) Error!?DirEntry {
        try v.readable();
        try v.mustBeDir(dir);
        if (cookie.* >> 62 != 0) return null;
        const f = (try v.tree.findGE(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = cookie.* })) orelse return null;
        if (f.key.ino != dir or f.key.kind != @backingInt(Kind.dirent)) return null;
        const d = try format.Dirent.decode(f.value, &v.sb.hash_key, f.key.off);
        @memcpy(name_buf[0..d.name.len], d.name);
        cookie.* = f.key.off + 1;
        return .{ .name = name_buf[0..d.name.len], .ino = d.ino, .type = d.type, .whiteout = d.whiteout };
    }

    /// The entries `readDir` gives from `cookie` on, each handed to
    /// `sink.entry(e)` (a pointer to something with that function; the
    /// name is the tree's, good while it runs) until it says no more
    /// (false: that entry is not taken, and `cookie` stays before it) or
    /// the directory ends; `cookie` is moved past each entry taken, as
    /// `readDir` moves it. One walk down the tree a leaf of entries, where
    /// `readDir` walks down once an entry.
    pub fn readDirEach(v: *Volume, dir: u64, cookie: *u64, sink: anytype) Error!void {
        try v.readable();
        try v.mustBeDir(dir);
        if (cookie.* >> 62 != 0) return;
        const Each = struct {
            v: *Volume,
            dir: u64,
            cookie: *u64,
            sink: @TypeOf(sink),

            fn one(c: *const @This(), f: *const tree_mod.Found) Error!bool {
                if (f.key.ino != c.dir or f.key.kind != @backingInt(Kind.dirent)) return false;
                const d = try format.Dirent.decode(f.value, &c.v.sb.hash_key, f.key.off);
                const e: DirEntry = .{ .name = d.name, .ino = d.ino, .type = d.type, .whiteout = d.whiteout, .after = f.key.off + 1 };
                if (!c.sink.entry(&e)) return false;
                c.cookie.* = f.key.off + 1;
                return true;
            }
        };
        const each: Each = .{ .v = v, .dir = dir, .cookie = cookie, .sink = sink };
        try v.tree.scan(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = cookie.* }, &each, Each.one);
    }

    /// The target of the symbolic link `ino`, copied into `buf` as far as
    /// it fits; its whole length is returned.
    ///
    /// (A target kept in the tree is read by a function of its own: this
    /// frame is under the tree read cold for the inode, deep below a
    /// walk.)
    pub fn readlink(v: *Volume, ino: u64, buf: []u8) Error!usize {
        try v.readable();
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        if (i.fileType() != .symlink) return error.Invalid;
        const n: usize = @intCast(i.size);
        if (linkInTree(&i)) return v.linkFromTree(ino, n, buf);
        _ = try v.readData(ino, &i, 0, buf[0..@min(buf.len, n)]);
        return n;
    }

    /// For `readlink`: the target of `n` bytes kept beside the link's
    /// inode in the tree (nothing more is read where the inode's leaf
    /// was).
    fn linkFromTree(v: *Volume, ino: u64, n: usize, buf: []u8) Error!usize {
        const key = linkKey(ino);
        var f: tree_mod.Found = undefined;
        if (!try v.tree.findInto(&key, &f)) return error.Corrupt;
        if (!f.key.eql(key) or f.value.len != n) return error.Corrupt;
        const part = @min(buf.len, n);
        @memcpy(buf[0..part], f.value[0..part]);
        return n;
    }

    /// The key of the item that holds link `ino`'s target, where it is
    /// kept in the tree.
    fn linkKey(ino: u64) Key {
        return .{ .ino = ino, .kind = @backingInt(Kind.link_target), .off = 0 };
    }

    /// Whether the link `i` has its target in the tree (an item of kind
    /// `link_target`) and not in a block: a link holds no blocks only
    /// then, since a target is never empty.
    fn linkInTree(i: *const Inode) bool {
        return i.fileType() == .symlink and i.blocks == 0;
    }

    /// The inode `path` names (absolute, normalized, within the volume:
    /// "/" is the root), walking directories; links are not followed. 0
    /// for a whiteout, which shows as a device: `NotDirectory` under it.
    pub fn resolve(v: *Volume, path: []const u8) Error!u64 {
        if (path.len == 0 or path[0] != '/') return error.NotFound;
        var ino = format.ROOT_INO;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |part| {
            const e = (try v.lookup(ino, part)) orelse return error.NotFound;
            ino = e.ino;
        }
        return ino;
    }

    /// The directory a path is in and its last part.
    pub fn parentOf(v: *Volume, path: []const u8) Error!struct { dir: u64, name: []const u8 } {
        const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.NotFound;
        const name = path[cut + 1 ..];
        const dir = try v.resolve(if (cut == 0) "/" else path[0..cut]);
        return .{ .dir = dir, .name = name };
    }

    // Making

    /// What a new inode is made with.
    pub const New = struct {
        type: FileType = .file,
        /// Permission bits.
        mode: u32 = 0o644,
        uid: u32 = 0,
        gid: u32 = 0,
        /// For a device.
        rdev: u64 = 0,
    };

    /// Checks for adding `name` to `dir`, which must not have it, or have
    /// a whiteout there (which the new name replaces): the whiteout's
    /// position, if so.
    noinline fn checkNew(v: *Volume, dir: u64, name: []const u8, d: *Inode) Error!?u64 {
        try v.writable();
        try v.dirInode(dir, d);
        try checkName(name);
        const e = (try v.findEntry(dir, name)) orelse return null;
        if (!e.whiteout) return error.Exists;
        return e.pos;
    }

    /// Where a new name goes: a whiteout's place (`over`), or the first
    /// free position for it.
    fn newPos(v: *Volume, dir: u64, name: []const u8, over: ?u64) Error!u64 {
        return over orelse v.freePos(dir, name);
    }

    /// Make a file of any type but a directory or a link (`New.type`) named
    /// `name` in `dir`; its inode number is returned.
    pub fn create(v: *Volume, dir: u64, name: []const u8, new: New) Error!u64 {
        if (new.type == .directory or new.type == .symlink) return error.Invalid;
        var d: Inode = undefined;
        const over = try v.checkNew(dir, name, &d);
        if (v.next_ino > format.MAX_INO) return error.NoSpace;
        try v.reserve(3, 0, false);
        const pos = try v.newPos(dir, name, over);
        const ino = v.next_ino;
        // (The new inode made once, in place, and handed on by pointer:
        // each copy of one is in this frame, which is on the stack while
        // the tree is changed and read.)
        var node: Inode = undefined;
        v.newInodeInto(&node, new.type, new.mode, new.uid, new.gid);
        if (new.type == .char_device or new.type == .block_device) node.rdev = new.rdev;
        v.addNew(dir, &d, pos, over != null, ino, &node, name) catch |e| return v.fail(e);
        return ino;
    }

    fn newInode(v: *Volume, t: FileType, mode: u32, uid: u32, gid: u32) Inode {
        var i: Inode = undefined;
        v.newInodeInto(&i, t, mode, uid, gid);
        return i;
    }

    /// `newInode`, made where `out` is.
    fn newInodeInto(v: *Volume, out: *Inode, t: FileType, mode: u32, uid: u32, gid: u32) void {
        out.* = .{
            .mode = t.modeBits() | (mode & format.PERM_MASK),
            .uid = uid,
            .gid = gid,
            .nlink = 1,
            .atime = v.now,
            .mtime = v.now,
            .ctime = v.now,
            .btime = v.now,
        };
    }

    /// Put a new inode and its entry in `dir`, and count it in `dir`
    /// unless it takes a whiteout's place (`over`).
    fn addNew(v: *Volume, dir: u64, d: *Inode, pos: u64, over: bool, ino: u64, i: *const Inode, name: []const u8) Error!void {
        v.next_ino += 1;
        v.inodes += 1;
        if (i.isOpaque()) v.sb.incompat |= format.INCOMPAT_WHITEOUTS;
        try v.putInode(ino, i);
        try v.putEntry(dir, pos, ino, i.fileType(), name);
        if (!over) d.size += 1;
        d.mtime = v.now;
        d.ctime = v.now;
        try v.putInode(dir, d);
    }

    /// Make directory `name` in `dir` (over a whiteout there, if there is
    /// one); its inode number.
    pub fn mkdir(v: *Volume, dir: u64, name: []const u8, mode: u32, uid: u32, gid: u32) Error!u64 {
        return v.mkdirFlags(dir, name, mode, uid, gid, 0);
    }

    /// Make directory `name` in `dir` opaque (`format.INODE_OPAQUE`): where
    /// a layer below has a directory of that name, its entries are not seen
    /// under this one. Over a whiteout there (the directory removed) or
    /// where nothing is, in one operation; `Exists` over anything else.
    pub fn mkdirOpaque(v: *Volume, dir: u64, name: []const u8, mode: u32, uid: u32, gid: u32) Error!u64 {
        return v.mkdirFlags(dir, name, mode, uid, gid, format.INODE_OPAQUE);
    }

    fn mkdirFlags(v: *Volume, dir: u64, name: []const u8, mode: u32, uid: u32, gid: u32, flags: u32) Error!u64 {
        var d: Inode = undefined;
        const over = try v.checkNew(dir, name, &d);
        if (d.nlink == std.math.maxInt(u32)) return error.TooManyLinks;
        if (v.next_ino > format.MAX_INO) return error.NoSpace;
        try v.reserve(3, 0, false);
        const pos = try v.newPos(dir, name, over);
        const ino = v.next_ino;
        var i = v.newInode(.directory, mode, uid, gid);
        i.nlink = 2;
        i.parent = dir;
        i.flags = flags;
        d.nlink += 1;
        v.addNew(dir, &d, pos, over != null, ino, &i, name) catch |e| return v.fail(e);
        return ino;
    }

    /// A symbolic link `name` in `dir` to `target`, stored as given (it
    /// may name nothing). A target of up to `INLINE_LINK_MAX` bytes is
    /// kept in the tree, after the link's inode (and the volume has the
    /// feature for it from then on); a longer one is the link's data, in
    /// a block.
    pub fn symlink(v: *Volume, dir: u64, name: []const u8, target: []const u8, uid: u32, gid: u32) Error!u64 {
        if (target.len > format.SYMLINK_MAX) return error.NameTooLong;
        if (target.len == 0 or std.mem.indexOfScalar(u8, target, 0) != null) return error.InvalidName;
        var d: Inode = undefined;
        const over = try v.checkNew(dir, name, &d);
        if (v.next_ino > format.MAX_INO) return error.NoSpace;
        if (v.links_in_tree and target.len <= format.INLINE_LINK_MAX) {
            try v.reserve(4, 0, false);
            const pos = try v.newPos(dir, name, over);
            const ino = v.next_ino;
            var i = v.newInode(.symlink, 0o777, uid, gid);
            i.size = target.len;
            v.addNew(dir, &d, pos, over != null, ino, &i, name) catch |e| return v.fail(e);
            v.putLinkTarget(ino, target) catch |e| return v.fail(e);
            return ino;
        }
        const nblocks = format.blocksFor(target.len);
        try v.reserve(3 + 4 * nblocks, nblocks, false);
        const pos = try v.newPos(dir, name, over);
        const ino = v.next_ino;
        var i = v.newInode(.symlink, 0o777, uid, gid);
        v.addNew(dir, &d, pos, over != null, ino, &i, name) catch |e| return v.fail(e);
        var off: u64 = 0;
        while (off < target.len) {
            const n = @min(target.len - off, BLOCK);
            v.writeBlockOf(ino, &i, off / BLOCK, 0, target[off..][0..n]) catch |e| return v.fail(e);
            off += n;
        }
        i.size = target.len;
        v.putInode(ino, &i) catch |e| return v.fail(e);
        return ino;
    }

    /// The target of link `ino` put into the tree, and the feature for it.
    noinline fn putLinkTarget(v: *Volume, ino: u64, target: []const u8) Error!void {
        v.sb.incompat |= format.INCOMPAT_INLINE_LINKS;
        v.touched.add(ino);
        try v.tree.put(linkKey(ino), target);
        v.changed = true;
    }

    /// A second name `name` in `dir` for `ino`, which is not a directory
    /// (over a whiteout there, if there is one).
    pub fn link(v: *Volume, ino: u64, dir: u64, name: []const u8) Error!void {
        var d: Inode = undefined;
        const over = try v.checkNew(dir, name, &d);
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        if (i.fileType() == .directory) return error.Invalid;
        // A file with no name is linked by `linkUnnamed`, which takes it
        // off the orphan list.
        if (i.nlink == 0) return error.Invalid;
        if (i.nlink >= format.LINK_MAX) return error.TooManyLinks;
        try v.reserve(3, 0, false);
        const pos = try v.newPos(dir, name, over);
        i.nlink += 1;
        i.ctime = v.now;
        if (over == null) d.size += 1;
        d.mtime = v.now;
        d.ctime = v.now;
        v.linkInner(ino, &i, dir, &d, pos, name) catch |e| return v.fail(e);
    }

    fn linkInner(v: *Volume, ino: u64, i: *const Inode, dir: u64, d: *const Inode, pos: u64, name: []const u8) Error!void {
        try v.putInode(ino, i);
        try v.putEntry(dir, pos, ino, i.fileType(), name);
        try v.putInode(dir, d);
    }

    // Removing

    /// Blocks removing the last name of a file can cost beyond its inode:
    /// its extents', or the item of a link's target (`Tree.removalCost`).
    noinline fn removalBlocks(v: *Volume, ino: u64, i: *const Inode) Error!u64 {
        if (!i.fileType().hasData() or i.nlink > 1) return 0;
        if (linkInTree(i)) return v.tree.removalCost(linkKey(ino), linkKey(ino));
        return v.tree.removalCost(extentKey(ino, 0), extentKey(ino, std.math.maxInt(u64)));
    }

    /// Remove the name `name` (not a directory) from `dir`; the file goes
    /// with its last name.
    pub fn unlink(v: *Volume, dir: u64, name: []const u8) Error!void {
        try v.writable();
        var d: Inode = undefined;
        try v.dirInode(dir, &d);
        try checkName(name);
        const e = (try v.findEntry(dir, name)) orelse return error.NotFound;
        if (e.type == .directory) return error.IsDirectory;
        var i: Inode = undefined;
        // A whiteout is only its entry.
        if (!e.whiteout) try v.getInode(e.ino, &i);
        try v.reserve(4, if (e.whiteout) 0 else try v.removalBlocks(e.ino, &i), true);
        v.unlinkInner(dir, &d, e, &i) catch |err| return v.fail(err);
    }

    fn unlinkInner(v: *Volume, dir: u64, d: *Inode, e: Found, i: *Inode) Error!void {
        try v.deleteItem(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = e.pos });
        d.size -= 1;
        d.mtime = v.now;
        d.ctime = v.now;
        try v.putInode(dir, d);
        if (!e.whiteout and try v.dropLink(e.ino, i)) try v.removeInode(e.ino, i);
    }

    /// One name less for `ino`. True if it was the last and the file is
    /// not open: the caller removes it (`removeInode`), from its own
    /// frame, since freeing a file's blocks goes deep (nodes of the tree
    /// are merged, their neighbours read) and this has returned by then.
    fn dropLink(v: *Volume, ino: u64, i: *Inode) Error!bool {
        if (i.nlink > 1) {
            i.nlink -= 1;
            i.ctime = v.now;
            try v.putInode(ino, i);
            return false;
        }
        if (v.keep_open) |k| {
            if (k.is_open(k.ctx, ino)) {
                // Still open: nameless, on the orphan list, until it is
                // closed (`releaseOrphan`) or the volume next opened.
                i.nlink = 0;
                i.ctime = v.now;
                try v.putInode(ino, i);
                v.sb.ro_compat |= format.RO_COMPAT_ORPHANS;
                v.touched.add(ino);
                try v.tree.put(orphanKey(ino), &.{});
                return false;
            }
        }
        return true;
    }

    /// Remove the inode `ino` (`i`) and its data.
    fn removeInode(v: *Volume, ino: u64, i: *Inode) Error!void {
        if (linkInTree(i)) {
            try v.deleteItem(linkKey(ino));
        } else if (i.fileType().hasData()) try v.dropBlocksFrom(ino, i, 0);
        try v.deleteInode(ino);
        v.inodes -= 1;
    }

    fn orphanKey(ino: u64) Key {
        return .{ .ino = format.ORPHAN_LIST_INO, .kind = @backingInt(Kind.orphan), .off = ino };
    }

    /// Whether `ino` is on the orphan list: no name, kept while open.
    pub fn isOrphan(v: *Volume, ino: u64) Error!bool {
        try v.readable();
        return (try v.tree.get(orphanKey(ino))) != null;
    }

    /// The orphan `ino` is closed for the last time: it and its data go,
    /// and it leaves the orphan list.
    pub fn releaseOrphan(v: *Volume, ino: u64) Error!void {
        try v.writable();
        if (!try v.isOrphan(ino)) return error.Invalid;
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        if (i.nlink != 0 or i.fileType() == .directory) return error.Corrupt;
        try v.reserve(2, try v.removalBlocks(ino, &i), true);
        v.releaseInner(ino, &i) catch |e| return v.fail(e);
    }

    fn releaseInner(v: *Volume, ino: u64, i: *Inode) Error!void {
        try v.deleteItem(orphanKey(ino));
        try v.removeInode(ino, i);
    }

    /// The first file on the orphan list whose inode number is above
    /// `after` (0: the first of all), or null: for a caller that frees
    /// what a crash left there itself, one at a time (`releaseOrphan`;
    /// `OpenOptions.keep_orphans`).
    pub fn nextOrphan(v: *Volume, after: u64) Error!?u64 {
        try v.readable();
        if (after == std.math.maxInt(u64)) return null;
        const f = (try v.tree.findGE(orphanKey(after + 1))) orelse return null;
        if (f.key.ino != format.ORPHAN_LIST_INO or f.key.kind != @backingInt(Kind.orphan)) return null;
        return f.key.off;
    }

    /// Free every file on the orphan list (what a crash left there: none
    /// of them can be open now); returns how many. Not committed.
    pub fn reclaimOrphans(v: *Volume) Error!usize {
        var n: usize = 0;
        while (true) {
            try v.readable();
            const f = (try v.tree.findGE(orphanKey(0))) orelse return n;
            if (f.key.ino != format.ORPHAN_LIST_INO or f.key.kind != @backingInt(Kind.orphan)) return n;
            try v.releaseOrphan(f.key.off);
            n += 1;
        }
    }

    /// Remove the empty directory `name` from `dir`.
    pub fn rmdir(v: *Volume, dir: u64, name: []const u8) Error!void {
        try v.writable();
        var d: Inode = undefined;
        try v.dirInode(dir, &d);
        try checkName(name);
        const e = (try v.findEntry(dir, name)) orelse return error.NotFound;
        if (e.type != .directory) return error.NotDirectory;
        var i: Inode = undefined;
        try v.getInode(e.ino, &i);
        if (i.fileType() != .directory or i.parent != dir) return error.Corrupt;
        if (i.size != 0) return error.NotEmpty;
        try v.reserve(4, 0, true);
        v.rmdirInner(dir, &d, e) catch |err| return v.fail(err);
    }

    fn rmdirInner(v: *Volume, dir: u64, d: *Inode, e: Found) Error!void {
        try v.deleteItem(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = e.pos });
        try v.deleteInode(e.ino);
        v.inodes -= 1;
        d.size -= 1;
        d.nlink -= 1;
        d.mtime = v.now;
        d.ctime = v.now;
        try v.putInode(dir, d);
    }

    // For a layer laid over others: whiteouts, opaque directories
    // (`mkdirOpaque`), and files made with no name and linked later. Each
    // call is one operation, so whole or not there after a crash
    // (`docs/persistence.md`, "Whiteouts, opaque directories and files with no name").

    /// What is at a name a whiteout is to be put at, and where it goes.
    const Cover = struct {
        /// What is there now (null: nothing).
        e: ?Found,
        /// The position of the whiteout.
        pos: u64,
        /// Blocks removing what is there can cost.
        extra: u64 = 0,
    };

    /// Checks for a whiteout at `name` of `dir` in place of what is there:
    /// nothing, a whiteout (nothing changes), one name of anything but a
    /// directory, or a directory that holds nothing but whiteouts (they go
    /// with it). `keep`: a directory that must not be the one replaced (a
    /// name is linked into it in the same operation).
    noinline fn checkCover(v: *Volume, dir: u64, name: []const u8, keep: u64) Error!Cover {
        try v.mustBeDir(dir);
        try checkName(name);
        const e = (try v.findEntry(dir, name)) orelse return .{ .e = null, .pos = try v.freePos(dir, name) };
        if (e.whiteout) return .{ .e = e, .pos = e.pos };
        var i: Inode = undefined;
        try v.getInode(e.ino, &i);
        if (e.type == .directory) {
            if (i.fileType() != .directory or i.parent != dir) return error.Corrupt;
            if (e.ino == keep) return error.Invalid;
            if (!try v.onlyWhiteouts(e.ino, i.size)) return error.NotEmpty;
            const k = dirKeys(e.ino);
            return .{ .e = e, .pos = e.pos, .extra = try v.tree.removalCost(k[0], k[1]) };
        }
        return .{ .e = e, .pos = e.pos, .extra = try v.removalBlocks(e.ino, &i) };
    }

    /// The whiteout `c` was checked for (`checkCover`) put in place: what
    /// was there goes (a file with its last name, unless it is open: then
    /// on the orphan list), and `dir` is changed now.
    fn coverInner(v: *Volume, dir: u64, name: []const u8, c: Cover) Error!void {
        var links: i2 = 0;
        if (c.e) |e| {
            if (e.whiteout) return;
            if (e.type == .directory) {
                try v.dropEntries(e.ino);
                try v.deleteInode(e.ino);
                v.inodes -= 1;
                links = -1;
            } else try v.dropName(e.ino);
        }
        try v.putWhiteout(dir, c.pos, name);
        try v.dirChanged(dir, if (c.e == null) 1 else 0, links);
    }

    /// One name less for `ino` (not a directory), read here: its own
    /// frame, so that the inode is not in the caller's.
    noinline fn dropName(v: *Volume, ino: u64) Error!void {
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        if (try v.dropLink(ino, &i)) try v.removeInode(ino, &i);
    }

    /// Every entry of directory `dir` removed (whiteouts: `checkCover`
    /// found nothing else).
    noinline fn dropEntries(v: *Volume, dir: u64) Error!void {
        while (true) {
            const f = (try v.tree.findGE(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = 0 })) orelse return;
            if (f.key.ino != dir or f.key.kind != @backingInt(Kind.dirent)) return;
            const key = f.key;
            try v.deleteItem(key);
        }
    }

    /// Put a whiteout at `name` in `dir`, in place of what is there: one
    /// name of a file, a link or anything else but a directory (the file
    /// goes with its last name, or, open, onto the orphan list), or a
    /// directory holding nothing but whiteouts (which go with it); or
    /// where nothing is. Over a whiteout nothing changes. `NotEmpty` for a
    /// directory with anything else in it. One operation: what a layer
    /// above others does for `unlink` or `rmdir` of a name a layer below
    /// has too.
    pub fn whiteout(v: *Volume, dir: u64, name: []const u8) Error!void {
        try v.writable();
        const c = try v.checkCover(dir, name, 0);
        if (c.e) |e| {
            if (e.whiteout) return;
        }
        try v.reserve(6, c.extra, c.e != null);
        v.coverInner(dir, name, c) catch |err| return v.fail(err);
    }

    /// `rmdir` leaving a whiteout at the name, in one operation: `name` in
    /// `dir` must be a directory, and empty but for whiteouts, which go
    /// with it.
    pub fn rmdirWhiteout(v: *Volume, dir: u64, name: []const u8) Error!void {
        try v.writable();
        try v.mustBeDir(dir);
        try checkName(name);
        const e = (try v.findEntry(dir, name)) orelse return error.NotFound;
        if (e.type != .directory) return error.NotDirectory;
        const c = try v.checkCover(dir, name, 0);
        try v.reserve(6, c.extra, true);
        v.coverInner(dir, name, c) catch |err| return v.fail(err);
    }

    /// A file (mode `mode`'s permission bits, owner `uid`, group `gid`)
    /// with no name: link count 0, on the orphan list from the start, so
    /// that it goes when it is let go of (`releaseOrphan`) or after a
    /// crash, unless `linkUnnamed` gives it a name first. Read and written
    /// as any file meanwhile. Its inode number is returned. (Linux's
    /// `O_TMPFILE`; what a layer's copy of a file of a layer below is made
    /// in, so that only a whole copy is ever named.)
    pub fn createUnnamed(v: *Volume, mode: u32, uid: u32, gid: u32) Error!u64 {
        try v.writable();
        if (v.next_ino > format.MAX_INO) return error.NoSpace;
        try v.reserve(2, 0, false);
        const ino = v.next_ino;
        var i = v.newInode(.file, mode, uid, gid);
        i.nlink = 0;
        v.unnamedInner(ino, &i) catch |e| return v.fail(e);
        return ino;
    }

    fn unnamedInner(v: *Volume, ino: u64, i: *const Inode) Error!void {
        v.next_ino += 1;
        v.inodes += 1;
        try v.putInode(ino, i);
        v.sb.ro_compat |= format.RO_COMPAT_ORPHANS;
        v.touched.add(ino);
        try v.tree.put(orphanKey(ino), &.{});
    }

    /// What `linkUnnamed` does besides the link.
    pub const LinkUnnamed = struct {
        /// A whiteout put at this name too, in the same operation, in
        /// place of what is there (as `whiteout` puts one): for a file of
        /// a layer below copied and renamed at once.
        whiteout_at: ?At = null,
    };

    /// Give the file `ino`, which has no name and is on the orphan list
    /// (`createUnnamed`, or a file whose last name went while it was
    /// open), the name `name` in `dir`: off the list, link count 1. Over a
    /// whiteout there, or where nothing is; `Exists` over anything else.
    /// With `opts.whiteout_at`, a whiteout is put there too. All of it one
    /// operation: on the medium the file is nameless (and freed at the
    /// next open) or named, with the whiteout, never between.
    pub fn linkUnnamed(v: *Volume, ino: u64, dir: u64, name: []const u8, opts: LinkUnnamed) Error!void {
        try v.writable();
        if (!try v.isOrphan(ino)) return error.Invalid;
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        if (i.nlink != 0 or i.fileType() == .directory) return error.Corrupt;
        var d: Inode = undefined;
        const over = try v.checkNew(dir, name, &d);
        var cover: ?Cover = null;
        if (opts.whiteout_at) |w| {
            if (w.dir == dir and std.mem.eql(u8, w.name, name)) return error.Invalid;
            cover = try v.checkCover(w.dir, w.name, dir);
        }
        try v.reserve(12, if (cover) |c| c.extra else 0, false);
        const pos = try v.newPos(dir, name, over);
        i.nlink = 1;
        i.ctime = v.now;
        v.linkUnnamedInner(ino, &i, dir, pos, over != null, name, opts.whiteout_at, cover) catch |e| return v.fail(e);
    }

    fn linkUnnamedInner(v: *Volume, ino: u64, i: *const Inode, dir: u64, pos: u64, over: bool, name: []const u8, w: ?At, cover: ?Cover) Error!void {
        try v.deleteItem(orphanKey(ino));
        try v.putInode(ino, i);
        try v.putEntry(dir, pos, ino, i.fileType(), name);
        try v.dirChanged(dir, if (over) 0 else 1, 0);
        const at = w orelse return;
        var c = cover.?;
        // Two new names of one directory whose hashes found the same free
        // position: the whiteout takes the next one free now.
        if (c.e == null and at.dir == dir and c.pos == pos) c.pos = try v.freePos(dir, at.name);
        try v.coverInner(at.dir, at.name, c);
    }

    /// Whether `dir` is `ino` or below it, by its parents (bounded: a cycle
    /// in a damaged volume is found, not followed for ever).
    noinline fn isWithin(v: *Volume, dir: u64, ino: u64) Error!bool {
        var at = dir;
        var steps: u64 = 0;
        while (true) : (steps += 1) {
            if (at == ino) return true;
            if (at == format.ROOT_INO) return false;
            if (steps > v.inodes) return error.Corrupt;
            var i: Inode = undefined;
            try v.dirInode(at, &i);
            at = i.parent;
        }
    }

    /// Rename `old_name` in `old_dir` to `new_name` in `new_dir`, as POSIX
    /// has it: what `new_name` named is replaced (a file by a file, an
    /// empty directory by a directory); both names of one file: nothing
    /// happens. The whole change is in one transaction, so it is atomic on
    /// the medium, and after everything done before it.
    pub fn rename(v: *Volume, old_dir: u64, old_name: []const u8, new_dir: u64, new_name: []const u8) Error!void {
        return v.renameFlags(old_dir, old_name, new_dir, new_name, false);
    }

    /// `rename`, with a whiteout left at the old name in the same operation
    /// (Linux's `RENAME_WHITEOUT`): what a layer above others does when a
    /// name of its own is moved that a layer below has too. Where `rename`
    /// does nothing (both names of one file), so does this.
    pub fn renameWhiteout(v: *Volume, old_dir: u64, old_name: []const u8, new_dir: u64, new_name: []const u8) Error!void {
        return v.renameFlags(old_dir, old_name, new_dir, new_name, true);
    }

    /// What a rename found: the entry moved, what is at the new name, and
    /// the place the new entry goes to.
    const RenamePlan = struct { src: Found, dst: ?Found, pos: u64 };

    /// In three steps, each returned before the next: what there is to do
    /// (`renamePlan`), the names changed (`renameInner`), and the file
    /// that was at the new name removed if that was its last name
    /// (`removeReplaced`). The last frees a file's blocks, which merges
    /// nodes of the tree and reads their neighbours: the deepest a change
    /// goes, so it starts from this frame and not from under the others.
    fn renameFlags(v: *Volume, old_dir: u64, old_name: []const u8, new_dir: u64, new_name: []const u8, leave: bool) Error!void {
        var plan: RenamePlan = undefined;
        if (!try v.renamePlan(old_dir, old_name, new_dir, new_name, &plan)) return;
        const remove = v.renameInner(old_dir, &plan, old_name, new_dir, new_name, leave) catch |e| return v.fail(e);
        if (remove) v.removeReplaced(plan.dst.?.ino) catch |e| return v.fail(e);
    }

    /// For `renameFlags`: the checks, the room reserved, and what was
    /// found into `plan`. False if there is nothing to do.
    fn renamePlan(v: *Volume, old_dir: u64, old_name: []const u8, new_dir: u64, new_name: []const u8, plan: *RenamePlan) Error!bool {
        try v.writable();
        try v.mustBeDir(old_dir);
        try v.mustBeDir(new_dir);
        try checkName(old_name);
        try checkName(new_name);
        const src = (try v.findEntry(old_dir, old_name)) orelse return error.NotFound;
        const dst = try v.findEntry(new_dir, new_name);
        const is_dir = src.type == .directory;
        if (is_dir and old_dir != new_dir and try v.isWithin(new_dir, src.ino)) return error.Invalid;
        var extra: u64 = 0;
        if (dst) |t| {
            // The same name, or two names of one file: nothing to do.
            if (old_dir == new_dir and t.pos == src.pos) return false;
            if (!t.whiteout and t.ino == src.ino) return false;
            extra = try v.replaceable(t, is_dir);
        }
        // A directory moved in where nothing (or only a whiteout) was is a
        // link more for its new parent.
        if (is_dir and old_dir != new_dir and (dst == null or dst.?.whiteout)) try v.mayGainLink(new_dir);
        try v.reserve(10, extra, dst != null);
        plan.* = .{ .src = src, .dst = dst, .pos = if (dst) |t| t.pos else try v.freePos(new_dir, new_name) };
        return true;
    }

    /// Whether what `t` names may be replaced by a rename of a directory
    /// (`is_dir`) or of something else; the blocks removing it can cost.
    /// A whiteout may be replaced by anything, at no cost.
    noinline fn replaceable(v: *Volume, t: Found, is_dir: bool) Error!u64 {
        if (t.whiteout) return 0;
        var ti: Inode = undefined;
        try v.getInode(t.ino, &ti);
        if (is_dir) {
            if (t.type != .directory) return error.NotDirectory;
            if (ti.size != 0) return error.NotEmpty;
        } else if (t.type == .directory) return error.IsDirectory;
        return v.removalBlocks(t.ino, &ti);
    }

    /// Directory `dir` may get one more link (a subdirectory moved in).
    noinline fn mayGainLink(v: *Volume, dir: u64) Error!void {
        var nd: Inode = undefined;
        try v.getInode(dir, &nd);
        if (nd.nlink == std.math.maxInt(u32)) return error.TooManyLinks;
    }

    /// The rename's changes, each step a function of its own so that
    /// their inodes are not all in one frame (a kernel stack has little
    /// room under a system call).
    /// True if the file that was at the new name is left for the caller
    /// to remove (`dropReplaced`).
    fn renameInner(v: *Volume, old_dir: u64, plan: *const RenamePlan, old_name: []const u8, new_dir: u64, new_name: []const u8, leave: bool) Error!bool {
        const src = &plan.src;
        const is_dir = src.type == .directory;
        // What was at the new name goes.
        const remove = if (plan.dst) |*t| try v.dropReplaced(t, new_dir) else false;
        // The old name goes, or becomes a whiteout in its place.
        if (leave)
            try v.putWhiteout(old_dir, src.pos, old_name)
        else
            try v.deleteItem(.{ .ino = old_dir, .kind = @backingInt(Kind.dirent), .off = src.pos });
        try v.putFound(new_dir, plan.pos, src.*, new_name);
        if (!src.whiteout) try v.movedInode(src.ino, if (is_dir) new_dir else null);
        const moves_dir = is_dir and old_dir != new_dir;
        try v.dirChanged(old_dir, if (leave) 0 else -1, if (moves_dir) -1 else 0);
        try v.dirChanged(new_dir, if (plan.dst == null) 1 else 0, if (moves_dir) 1 else 0);
        return remove;
    }

    /// What a rename replaces goes: a whiteout (only its entry, which the
    /// new one takes the place of), an empty directory, or one name of a
    /// file (the file with it if it was the last).
    /// True if the file is to be removed by the caller, as `dropLink`
    /// says.
    noinline fn dropReplaced(v: *Volume, t: *const Found, new_dir: u64) Error!bool {
        var ti: Inode = undefined;
        if (t.whiteout) return false;
        if (t.type == .directory) {
            try v.deleteInode(t.ino);
            v.inodes -= 1;
            try v.dirChanged(new_dir, 0, -1);
            return false;
        }
        try v.getInode(t.ino, &ti);
        return v.dropLink(t.ino, &ti);
    }

    /// The file a rename replaced, which `dropReplaced` left to its
    /// caller, removed with its data.
    fn removeReplaced(v: *Volume, ino: u64) Error!void {
        var ti: Inode = undefined;
        try v.getInode(ino, &ti);
        try v.removeInode(ino, &ti);
    }

    /// The inode renamed: changed now, and a directory's parent is
    /// `parent` if not null.
    noinline fn movedInode(v: *Volume, ino: u64, parent: ?u64) Error!void {
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        i.ctime = v.now;
        if (parent) |p| i.parent = p;
        try v.putInode(ino, &i);
    }

    /// Directory `dir` has `entries` more entries and `links` more links
    /// (either may be negative or 0), and is changed now.
    noinline fn dirChanged(v: *Volume, dir: u64, entries: i2, links: i2) Error!void {
        var d: Inode = undefined;
        try v.getInode(dir, &d);
        if (entries != 0) d.size = if (entries > 0) d.size + 1 else d.size - 1;
        if (links != 0) d.nlink = if (links > 0) d.nlink + 1 else d.nlink - 1;
        d.mtime = v.now;
        d.ctime = v.now;
        try v.putInode(dir, &d);
    }

    // Metadata

    /// Change inode `ino`'s mode, owner, group or times: those `a` gives.
    pub fn setAttr(v: *Volume, ino: u64, a: Attr) Error!void {
        try v.writable();
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        try v.reserve(1, 0, false);
        if (a.mode) |m| i.mode = (i.mode & format.S_IFMT) | (m & format.PERM_MASK);
        if (a.uid) |u| i.uid = u;
        if (a.gid) |g| i.gid = g;
        if (a.clear_setid and i.mode & format.S_IFMT != format.S_IFDIR) {
            var kill: u32 = i.mode & 0o4000;
            if (i.mode & 0o2010 == 0o2010) kill |= 0o2000;
            i.mode &= ~kill;
        }
        if (a.atime) |t| {
            if (t.nsec >= std.time.ns_per_s) return error.Invalid;
            i.atime = t;
        }
        if (a.mtime) |t| {
            if (t.nsec >= std.time.ns_per_s) return error.Invalid;
            i.mtime = t;
        }
        i.ctime = v.now;
        v.putInode(ino, &i) catch |e| return v.fail(e);
    }

    // Data

    fn extentKey(ino: u64, fblock: u64) Key {
        return .{ .ino = ino, .kind = @backingInt(Kind.extent), .off = fblock };
    }

    pub const Located = struct { fstart: u64, ext: Extent };

    /// The extent of `ino` that holds file block `fb`, if any. It starts
    /// at most `MAX_EXTENT - 1` blocks before, so few are looked at.
    noinline fn findExtent(v: *Volume, ino: u64, fb: u64, out: *Located) Error!bool {
        // (`findInto`, not `findGE`: the answer not carried back through
        // an optional and an error union, each a copy in a Debug frame;
        // this lies under a page fault's read of a file's page, and above
        // the device's pages read for the tree.)
        var key = extentKey(ino, fb - @min(fb, format.MAX_EXTENT - 1));
        var f: tree_mod.Found = undefined;
        while (true) {
            if (!try v.tree.findInto(&key, &f)) return false;
            if (f.key.ino != ino or f.key.kind != @backingInt(Kind.extent) or f.key.off > fb) return false;
            try Extent.decode(f.value, f.key.off, v.sb.layout.dataStart(), v.sb.layout.blocks, &out.ext);
            if (f.key.off + out.ext.count > fb) {
                out.fstart = f.key.off;
                return true;
            }
            key = f.key.next() orelse return false;
        }
    }

    noinline fn putExtent(v: *Volume, ino: u64, fstart: u64, e: *const Extent) Error!void {
        var b: [Extent.HEADER + 4 * format.MAX_EXTENT]u8 = undefined;
        e.encode(&b);
        v.touched.add(ino);
        try v.tree.put(extentKey(ino, fstart), b[0..Extent.size(e.count)]);
        v.changed = true;
    }

    /// Read file block `fb` of `ino` into `buf` from `dev`, checked
    /// against its extent's checksum; a hole reads as zeroes. The block
    /// it was read from is returned (null for a hole).
    fn readFileBlock(v: *Volume, ino: u64, fb: u64, buf: *[BLOCK]u8, hint: *ExtentHint, dev: *const block.Device) Error!?u64 {
        // The extent found for the block before, if this one is in it and
        // the tree has not changed since: a file read block after block
        // walks the tree once an extent (64 blocks), not once a block.
        const known = hint.ino == ino and hint.changes == v.tree.changes and
            fb >= hint.loc.fstart and fb < hint.loc.fstart + hint.loc.ext.count;
        if (!known) {
            hint.ino = 0;
            if (!try v.findExtent(ino, fb, &hint.loc)) {
                @memset(buf, 0);
                return null;
            }
            hint.ino = ino;
            hint.changes = v.tree.changes;
        }
        const loc = &hint.loc;
        const k: usize = @intCast(fb - loc.fstart);
        const at = loc.ext.start + k;
        if (at >= v.sb.layout.blocks) return error.Corrupt;
        dev.read(at * v.per_block, v.per_block, buf) catch return error.Io;
        if (format.crc(buf) != loc.ext.csums[k]) return error.Corrupt;
        return at;
    }

    /// File block `fb` of the file `ino`, whole, into `buf`: zeroes for a
    /// hole or past the end; the volume's block it was read from returned
    /// (null for a hole), for a caller that keeps the file's data itself
    /// and need not have it kept as the device's as well. For a caller
    /// that knows `ino` is a file it holds and keeps its size itself (the
    /// kernel's cache of the file's pages, filling one): nothing but the
    /// block's extent is looked up, `hint` (the caller's, for this file)
    /// remembering it, and the path is short (it lies under a `read`, a
    /// page fault or an `execve`, and above the device's own reading).
    /// `quiet`: the block was read ahead for it, and is read from
    /// `quiet_dev`.
    pub fn readBlockOfFile(v: *Volume, ino: u64, fb: u64, buf: *[BLOCK]u8, hint: *ExtentHint, quiet: bool) Error!?u64 {
        try v.readable();
        const dev = if (quiet) if (v.quiet_dev) |*q| q else &v.dev else &v.dev;
        return v.readFileBlock(ino, fb, buf, hint, dev);
    }

    /// A piece of a file on the volume: `count` blocks from `start`.
    pub const Piece = struct { start: u64, count: u64 };

    /// Where file blocks `fb` and after of the file `ino` lie on the
    /// volume, as far as they are next to each other there (through
    /// extents that follow one another) and at most `max` blocks. Null
    /// for a hole, or past the file's last block. For a caller that reads
    /// a file ahead: the blocks to have ready, wherever they are.
    pub fn pieceOf(v: *Volume, ino: u64, fb: u64, max: u64) Error!?Piece {
        try v.readable();
        var loc: Located = undefined;
        var piece: Piece = .{ .start = 0, .count = 0 };
        while (piece.count < max) {
            if (!try v.findExtent(ino, fb + piece.count, &loc)) break;
            const k = fb + piece.count - loc.fstart;
            const at = loc.ext.start + k;
            if (piece.count == 0) piece.start = at else if (at != piece.start + piece.count) break;
            piece.count += @min(loc.ext.count - k, max - piece.count);
        }
        return if (piece.count == 0) null else piece;
    }

    /// What `readData` reads with: a block for a piece of one, and where
    /// its extent was, its own (readers may be in at once).
    const ReadScratch = struct { block: [BLOCK]u8, hint: ExtentHint };

    fn readData(v: *Volume, ino: u64, i: *const Inode, offset: u64, buf: []u8) Error!usize {
        if (offset >= i.size) return 0;
        const n: usize = @intCast(@min(buf.len, i.size - offset));
        const s = try v.gpa.create(ReadScratch);
        defer v.gpa.destroy(s);
        s.hint = .{};
        var done: usize = 0;
        while (done < n) {
            const at = offset + done;
            const in_block: usize = @intCast(at % BLOCK);
            const len = @min(n - done, BLOCK - in_block);
            if (len == BLOCK) {
                // A whole block: read where it is wanted, not copied.
                _ = try v.readFileBlock(ino, at / BLOCK, buf[done..][0..BLOCK], &s.hint, &v.dev);
            } else {
                _ = try v.readFileBlock(ino, at / BLOCK, &s.block, &s.hint, &v.dev);
                @memcpy(buf[done..][0..len], s.block[in_block..][0..len]);
            }
            done += len;
        }
        return n;
    }

    /// Copy up to `buf.len` bytes of file `ino` from `offset`; 0 at or past
    /// the end. Times are not changed (the kernel decides about `atime`).
    pub fn read(v: *Volume, ino: u64, offset: u64, buf: []u8) Error!usize {
        try v.readable();
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        switch (i.fileType()) {
            .file => {},
            .directory => return error.IsDirectory,
            else => return error.Invalid,
        }
        return v.readData(ino, &i, offset, buf);
    }

    /// Write `data` into file block `fb` of `ino` at `at` (bytes into the
    /// block): the block's old contents (or zeroes) with the new bytes go
    /// to a new block, which takes the old one's place in the extents.
    fn writeBlockOf(v: *Volume, ino: u64, i: *Inode, fb: u64, at: usize, data: []const u8) Error!void {
        const b = v.buf2;
        if (at != 0 or data.len != BLOCK) {
            // Only what the file holds is read: past its end is zeroes.
            if (fb * BLOCK < i.size) _ = try v.readFileBlock(ino, fb, b, &v.hint, &v.dev) else @memset(b, 0);
        }
        @memcpy(b[at..][0..data.len], data);
        const nb = try v.space.allocBlock();
        try v.writeBlock(nb, b);
        try v.mapBlock(ino, i, fb, nb, format.crc(b));
        v.written += 1;
    }

    /// File block `fb` of `ino` is now disk block `nb` (with checksum
    /// `csum`): the extent that held it is cut around it (its old block
    /// freed), and `nb` joins the extent before it when it follows it on
    /// the disk too, else becomes an extent of its own.
    fn mapBlock(v: *Volume, ino: u64, i: *Inode, fb: u64, nb: u64, csum: u32) Error!void {
        try v.unmapBlock(ino, i, fb);
        i.blocks += 1;
        return v.joinBlock(ino, fb, nb, csum);
    }

    /// File block `fb` of `ino` leaves the extent that holds it, if one
    /// does (which is cut around it), and its block is freed. Apart from
    /// `joinBlock`, so that the two extents each has are not in one frame.
    noinline fn unmapBlock(v: *Volume, ino: u64, i: *Inode, fb: u64) Error!void {
        var loc: Located = undefined;
        if (try v.findExtent(ino, fb, &loc)) {
            const e = &loc.ext;
            const k: u32 = @intCast(fb - loc.fstart);
            try v.space.freeBlock(e.start + k);
            i.blocks -= 1;
            try v.deleteItem(extentKey(ino, loc.fstart));
            if (k + 1 < e.count) {
                var right: Extent = .{ .start = e.start + k + 1, .count = e.count - k - 1 };
                @memcpy(right.csums[0..right.count], e.csums[k + 1 .. e.count]);
                try v.putExtent(ino, fb + 1, &right);
            }
            if (k > 0) {
                e.count = k;
                try v.putExtent(ino, loc.fstart, e);
            }
        }
    }

    /// Disk block `nb` (checksum `csum`) becomes file block `fb` of `ino`:
    /// at the end of the extent before it if it follows that one on the
    /// disk too, else an extent of its own.
    noinline fn joinBlock(v: *Volume, ino: u64, fb: u64, nb: u64, csum: u32) Error!void {
        var loc: Located = undefined;
        if (fb > 0 and try v.findExtent(ino, fb - 1, &loc)) {
            const e = &loc.ext;
            if (e.start + e.count == nb and e.count < format.MAX_EXTENT) {
                e.csums[e.count] = csum;
                e.count += 1;
                return v.putExtent(ino, loc.fstart, e);
            }
        }
        var e: Extent = .{ .start = nb, .count = 1 };
        e.csums[0] = csum;
        try v.putExtent(ino, fb, &e);
    }

    /// Remove every block of `ino` from file block `from` on (their
    /// extents go or are cut, the blocks are freed).
    fn dropBlocksFrom(v: *Volume, ino: u64, i: *Inode, from: u64) Error!void {
        var key = extentKey(ino, from - @min(from, format.MAX_EXTENT - 1));
        var e: Extent = undefined;
        var fstart: u64 = 0;
        while (true) {
            // (What is done with an extent found is `cutExtent`'s, which
            // has returned before its item goes or is put again: taking
            // an item out merges nodes of the tree and reads their
            // neighbours, the deepest a change goes.)
            switch (try v.cutExtent(ino, i, from, &key, &e, &fstart)) {
                .done => return,
                .next => {},
                .gone => try v.deleteItem(extentKey(ino, fstart)),
                .cut => try v.putExtent(ino, fstart, &e),
            }
        }
    }

    /// For `dropBlocksFrom`: the next extent of `ino` from `key` on (which
    /// moves past it), its blocks from file block `from` on freed. `gone`:
    /// the whole extent, at `fstart`, whose item the caller deletes;
    /// `cut`: its head is kept, `e`, which the caller puts; `next`:
    /// nothing of it was at or after `from`; `done`: there is none.
    fn cutExtent(v: *Volume, ino: u64, i: *Inode, from: u64, key: *Key, e: *Extent, fstart: *u64) Error!enum { done, next, gone, cut } {
        var f: tree_mod.Found = undefined;
        if (!try v.tree.findInto(key, &f)) return .done;
        if (f.key.ino != ino or f.key.kind != @backingInt(Kind.extent)) return .done;
        fstart.* = f.key.off;
        try Extent.decode(f.value, fstart.*, v.sb.layout.dataStart(), v.sb.layout.blocks, e);
        const more = f.key.next();
        if (more) |k| key.* = k;
        if (fstart.* + e.count > from) {
            const keep: u32 = if (fstart.* >= from) 0 else @intCast(from - fstart.*);
            var k = keep;
            while (k < e.count) : (k += 1) try v.space.freeBlock(e.start + k);
            i.blocks -= e.count - keep;
            if (keep == 0) return .gone;
            e.count = keep;
            return .cut;
        }
        return if (more == null) .done else .next;
    }

    /// Write `data` to file `ino` at `offset`, growing it as needed; the
    /// bytes written are returned. Every block written goes to a new
    /// place. If the volume fills, what was written so far is returned
    /// (or `NoSpace` if that is nothing).
    pub fn write(v: *Volume, ino: u64, offset: u64, data: []const u8) Error!usize {
        return v.writeTimed(ino, offset, data, true);
    }

    /// `write`, the file's modification and change times set to `now` only
    /// if `stamp`: for a caller that writes data back later than it was
    /// written (the kernel's cache of the file's pages), and sets `now` to
    /// when that was, or leaves the times alone when they were set since.
    pub fn writeTimed(v: *Volume, ino: u64, offset: u64, data: []const u8, stamp: bool) Error!usize {
        return v.writeData(ino, offset, .{ .bytes = data }, stamp);
    }

    /// `writeTimed` of whole blocks, one after another in the file from
    /// `offset` (a block's), `bytes` of them in all (the last may be cut
    /// short): many pages of a cache in one call, the inode read and
    /// written once.
    pub fn writeBlocks(v: *Volume, ino: u64, offset: u64, blocks: []const *const [BLOCK]u8, bytes: usize, stamp: bool) Error!usize {
        std.debug.assert(offset % BLOCK == 0 and bytes <= blocks.len * BLOCK);
        return v.writeData(ino, offset, .{ .blocks = .{ .blocks = blocks, .len = bytes } }, stamp);
    }

    /// What `writeData` writes: bytes, or whole blocks.
    const Data = union(enum) {
        bytes: []const u8,
        blocks: struct { blocks: []const *const [BLOCK]u8, len: usize },

        fn len(d: Data) usize {
            return switch (d) {
                .bytes => |b| b.len,
                .blocks => |b| b.len,
            };
        }

        /// The bytes from `at` (into the data) to the end of their block.
        fn piece(d: Data, at: usize, max: usize) []const u8 {
            return switch (d) {
                .bytes => |b| b[at..][0..max],
                .blocks => |b| b.blocks[at / BLOCK][at % BLOCK ..][0..max],
            };
        }
    };

    fn writeData(v: *Volume, ino: u64, offset: u64, data: Data, stamp: bool) Error!usize {
        try v.writable();
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        switch (i.fileType()) {
            .file => {},
            .directory => return error.IsDirectory,
            else => return error.Invalid,
        }
        const total = data.len();
        if (total == 0) return 0;
        const end = std.math.add(u64, offset, total) catch return error.TooLarge;
        if (end > format.MAX_FILE_SIZE) return error.TooLarge;
        var done: usize = 0;
        while (done < total) {
            const at = offset + done;
            const in_block: usize = @intCast(at % BLOCK);
            const len = @min(total - done, BLOCK - in_block);
            v.reserve(5, 1, false) catch |e| {
                if (done > 0) break;
                return e;
            };
            v.writeBlockOf(ino, &i, at / BLOCK, in_block, data.piece(done, len)) catch |e| return v.fail(e);
            done += len;
            if (at + len > i.size) i.size = at + len;
        }
        if (stamp) {
            i.mtime = v.now;
            i.ctime = v.now;
        }
        v.putInode(ino, &i) catch |e| return v.fail(e);
        return done;
    }

    /// Make file `ino` exactly `size` bytes: what is past it goes, and
    /// growing it adds zeroes (a hole, no blocks).
    pub fn truncate(v: *Volume, ino: u64, size: u64) Error!void {
        try v.writable();
        var i: Inode = undefined;
        try v.getInode(ino, &i);
        switch (i.fileType()) {
            .file => {},
            .directory => return error.IsDirectory,
            else => return error.Invalid,
        }
        if (size > format.MAX_FILE_SIZE) return error.TooLarge;
        const keep = format.blocksFor(size);
        const tail: usize = @intCast(size % BLOCK);
        if (size < i.size) {
            // The last block kept is cut at the new end, so that what was
            // past it reads as zeroes if the file grows again.
            const cut = tail != 0;
            const from = extentKey(ino, keep - @min(keep, format.MAX_EXTENT - 1));
            const cost = try v.tree.removalCost(from, extentKey(ino, std.math.maxInt(u64)));
            try v.reserve(2 + @as(usize, 5) * @intFromBool(cut), cost + @intFromBool(cut), true);
            v.shrink(ino, &i, size, keep, tail) catch |e| return v.fail(e);
        } else try v.reserve(1, 0, false);
        i.size = size;
        i.mtime = v.now;
        i.ctime = v.now;
        v.putInode(ino, &i) catch |e| return v.fail(e);
    }

    fn shrink(v: *Volume, ino: u64, i: *Inode, size: u64, keep: u64, tail: usize) Error!void {
        try v.dropBlocksFrom(ino, i, keep);
        if (tail == 0) return;
        var loc: Located = undefined;
        if (!try v.findExtent(ino, keep - 1, &loc)) return; // a hole: zeroes already
        const b = v.buf;
        _ = try v.readFileBlock(ino, keep - 1, b, &v.hint, &v.dev);
        @memset(b[tail..], 0);
        _ = size;
        const nb = try v.space.allocBlock();
        try v.writeBlock(nb, b);
        try v.mapBlock(ino, i, keep - 1, nb, format.crc(b));
        v.written += 1;
    }
};
