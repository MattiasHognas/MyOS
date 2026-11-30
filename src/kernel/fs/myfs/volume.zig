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
//! File data was written to new blocks as it came (before 3). Until step
//! 4 is on the medium the newest valid superblock is that of `g - 1`, and
//! nothing it reaches was written over; after it, `g`'s.
//!
//! Opening reads both superblocks and takes the valid one with the higher
//! generation: that is all recovery is.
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
//! Nothing here locks: the caller lets one thread in at a time. Times are
//! `now`, which the caller sets.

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

pub const OpenOptions = struct {
    read_only: bool = false,
};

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

/// A name looked up: the inode it names and its type.
pub const Entry = struct {
    ino: u64,
    type: FileType,
};

/// A directory entry listed.
pub const DirEntry = struct {
    /// In the buffer given.
    name: []const u8,
    ino: u64,
    type: FileType,
};

/// What `setAttr` changes; null fields stay.
pub const Attr = struct {
    mode: ?u32 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    atime: ?Time = null,
    mtime: ?Time = null,
};

pub const Stats = struct {
    blocks: u64,
    /// Blocks not used by the tree being built.
    free: u64,
    inodes: u64,
    generation: u64,
};

/// Blocks kept back from every operation that does not remove anything,
/// so that removing still has room to copy the nodes it changes on a full
/// volume: 1/64 of it, at least 16 blocks, at most 8192 (32 MiB). Below
/// the 5% ext4 keeps for root by default.
fn slackOf(blocks: u64) u64 {
    return std.math.clamp(blocks / 64, 16, 8192);
}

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
    buf: *[BLOCK]u8,
    buf2: *[BLOCK]u8,

    // -----------------------------------------------------------------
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

    fn readBlock(v: *Volume, b: u64, buf: *[BLOCK]u8) error{ Io, Corrupt }!void {
        if (b >= v.sb.layout.blocks) return error.Corrupt;
        v.dev.read(b * v.per_block, v.per_block, buf) catch return error.Io;
    }

    fn writeBlock(v: *Volume, b: u64, buf: *const [BLOCK]u8) error{ Io, Corrupt }!void {
        if (b >= v.sb.layout.blocks) return error.Corrupt;
        v.dev.write(b * v.per_block, v.per_block, buf) catch return error.Io;
    }

    fn allocBuffers(gpa: std.mem.Allocator) error{OutOfMemory}![2]*[BLOCK]u8 {
        const a = try gpa.create([BLOCK]u8);
        errdefer gpa.destroy(a);
        return .{ a, try gpa.create([BLOCK]u8) };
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
            .space = try Space.initEmpty(gpa, layout),
            .read_only = false,
            .next_ino = format.ROOT_INO + 1,
            .inodes = 1,
            .slack = slackOf(blocks),
            .now = opts.time,
            .buf = bufs[0],
            .buf2 = bufs[1],
        };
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
        v.putInode(format.ROOT_INO, root) catch |e| return openErr(e);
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
    pub noinline fn newestSuperblock(dev: *const block.Device, buf: *[BLOCK]u8) OpenError!format.Superblock {
        const per = try perBlock(dev);
        const avail = deviceBlocks(dev, per);
        if (avail < 2) return error.BadSize;
        var best: ?format.Superblock = null;
        var why: OpenError = error.NotMyfs;
        for (format.SB_BLOCK, 0..) |at, slot| {
            dev.read(at * per, per, buf) catch return error.Io;
            const sb = format.Superblock.decode(buf, @intCast(slot), avail) catch |e| {
                // The most telling reason, if neither is good.
                why = switch (e) {
                    error.Unsupported => error.Unsupported,
                    error.Corrupt => if (why == error.Unsupported) why else error.Corrupt,
                    error.NotMyfs => why,
                };
                continue;
            };
            if (best == null or sb.generation > best.?.generation) best = sb;
        }
        return best orelse why;
    }

    /// Open the volume on `dev` at its newest commit.
    pub fn open(gpa: std.mem.Allocator, dev: *const block.Device, opts: OpenOptions) OpenError!*Volume {
        const per = try perBlock(dev);
        const bufs = try allocBuffers(gpa);
        errdefer for (bufs) |b| gpa.destroy(b);
        const sb = try newestSuperblock(dev, bufs[0]);
        const read_only = opts.read_only or dev.ops.write == null;
        if (!read_only and sb.ro_compat & ~format.KNOWN_RO_COMPAT != 0) return error.Unsupported;

        const v = try gpa.create(Volume);
        errdefer gpa.destroy(v);
        v.* = .{
            .gpa = gpa,
            .dev = dev.*,
            .per_block = per,
            .sb = sb,
            .tree = undefined,
            .space = undefined,
            .read_only = read_only,
            .next_ino = sb.next_ino,
            .inodes = sb.inodes,
            .slack = slackOf(sb.layout.blocks),
            .buf = bufs[0],
            .buf2 = bufs[1],
        };
        v.space = Space.load(gpa, &v.sb, v.io(), v.buf) catch |e| return switch (e) {
            error.Io => error.Io,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Corrupt,
        };
        errdefer v.space.deinit();
        v.tree = Tree.init(gpa, v.store(), sb.root, sb.root_level, sb.generation) catch return error.OutOfMemory;
        errdefer v.tree.deinit();
        // The root directory must be there and be one.
        const root = v.getInode(format.ROOT_INO) catch |e| return openErr(e);
        if (root.fileType() != .directory or root.parent != format.ROOT_INO) return error.Corrupt;
        return v;
    }

    /// Let go of the volume. What was not committed is lost.
    pub fn close(v: *Volume) void {
        const gpa = v.gpa;
        v.tree.deinit();
        v.space.deinit();
        gpa.destroy(v.buf);
        gpa.destroy(v.buf2);
        gpa.destroy(v);
    }

    pub fn generation(v: *const Volume) u64 {
        return v.sb.generation;
    }

    pub fn stats(v: *const Volume) Stats {
        return .{
            .blocks = v.sb.layout.blocks,
            .free = v.sb.layout.blocks - v.space.used,
            .inodes = v.inodes,
            .generation = v.sb.generation,
        };
    }

    // -----------------------------------------------------------------
    // Commit

    /// Make everything done since the last commit the volume's state on
    /// the medium (see the top of the file). Nothing to do if nothing
    /// changed. A failure leaves the medium at the last commit and the
    /// volume `Failed`.
    pub fn commit(v: *Volume) Error!void {
        if (v.failed) return error.Failed;
        if (v.read_only) return error.ReadOnly;
        if (!v.changed) return;
        v.commitInner() catch |e| {
            v.failed = true;
            return e;
        };
    }

    fn commitInner(v: *Volume) Error!void {
        const gen = v.sb.generation + 1;
        const slot: u1 = @intCast(gen % 2);
        try v.tree.writeDirty(gen);
        const csums = try v.space.writeRegion(slot, v.io(), v.buf);
        v.dev.flush() catch return error.Io;
        var sb = v.sb;
        sb.generation = gen;
        sb.slot = slot;
        sb.root = v.tree.root.ptr;
        sb.root_level = v.tree.root_level;
        sb.next_ino = v.next_ino;
        sb.inodes = v.inodes;
        sb.used_blocks = v.space.used;
        @memcpy(sb.index_csums[0..csums.len], csums);
        sb.encode(v.buf);
        try v.writeBlock(format.SB_BLOCK[slot], v.buf);
        v.dev.flush() catch return error.Io;
        v.sb = sb;
        v.space.committed(slot);
        v.tree.committed(gen);
        v.changed = false;
    }

    // -----------------------------------------------------------------
    // Guards

    fn readable(v: *Volume) Error!void {
        if (v.failed) return error.Failed;
        v.tree.trim();
    }

    fn writable(v: *Volume) Error!void {
        try v.readable();
        if (v.read_only) return error.ReadOnly;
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
        v.failed = true;
        return e;
    }

    // -----------------------------------------------------------------
    // Items

    fn inodeKey(ino: u64) Key {
        return .{ .ino = ino, .kind = @backingInt(Kind.inode), .off = 0 };
    }

    fn getInode(v: *Volume, ino: u64) Error!Inode {
        if (ino == 0 or ino > format.MAX_INO) return error.NotFound;
        const val = (try v.tree.get(inodeKey(ino))) orelse return error.NotFound;
        return Inode.decode(val);
    }

    fn putInode(v: *Volume, ino: u64, i: Inode) Error!void {
        var b: [Inode.SIZE]u8 = undefined;
        i.encode(&b);
        try v.tree.put(inodeKey(ino), &b);
        v.changed = true;
    }

    fn dirInode(v: *Volume, dir: u64) Error!Inode {
        const i = try v.getInode(dir);
        if (i.fileType() != .directory) return error.NotDirectory;
        return i;
    }

    fn checkName(name: []const u8) Error!void {
        if (name.len > format.NAME_MAX) return error.NameTooLong;
        if (!format.validName(name)) return error.InvalidName;
    }

    const Found = struct { pos: u64, ino: u64, type: FileType };

    /// The entry `name` of directory `dir`, by walking the positions its
    /// hash allows (at most `POS_SLOTS` entries, in practice one).
    fn findEntry(v: *Volume, dir: u64, name: []const u8) Error!?Found {
        const base = format.direntHash(&v.sb.hash_key, name);
        var key: Key = .{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = base };
        while (true) {
            const f = (try v.tree.findGE(key)) orelse return null;
            if (f.key.ino != dir or f.key.kind != @backingInt(Kind.dirent) or f.key.off >= base + format.POS_SLOTS) return null;
            const d = try format.Dirent.decode(f.value, &v.sb.hash_key, f.key.off);
            if (std.mem.eql(u8, d.name, name)) return .{ .pos = f.key.off, .ino = d.ino, .type = d.type };
            key = f.key.next() orelse return null;
        }
    }

    /// The first free position for `name` in `dir`.
    fn freePos(v: *Volume, dir: u64, name: []const u8) Error!u64 {
        const base = format.direntHash(&v.sb.hash_key, name);
        var want = base;
        while (want < base + format.POS_SLOTS) {
            const f = (try v.tree.findGE(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = want })) orelse return want;
            if (f.key.ino != dir or f.key.kind != @backingInt(Kind.dirent) or f.key.off != want) return want;
            want += 1;
        }
        return error.NoSpace;
    }

    fn putEntry(v: *Volume, dir: u64, pos: u64, ino: u64, t: FileType, name: []const u8) Error!void {
        var b: [format.Dirent.HEADER + format.NAME_MAX]u8 = undefined;
        const d: format.Dirent = .{ .ino = ino, .type = t, .name = name };
        d.encode(&b);
        try v.tree.put(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = pos }, b[0..format.Dirent.size(name.len)]);
        v.changed = true;
    }

    fn deleteItem(v: *Volume, key: Key) Error!void {
        if (!try v.tree.delete(key)) return error.Corrupt;
        v.changed = true;
    }

    // -----------------------------------------------------------------
    // Looking up and listing

    pub fn stat(v: *Volume, ino: u64) Error!Inode {
        try v.readable();
        return v.getInode(ino);
    }

    /// What `name` in directory `dir` names, or null.
    pub fn lookup(v: *Volume, dir: u64, name: []const u8) Error!?Entry {
        try v.readable();
        _ = try v.dirInode(dir);
        try checkName(name);
        const f = (try v.findEntry(dir, name)) orelse return null;
        return .{ .ino = f.ino, .type = f.type };
    }

    /// The entry of directory `dir` after the place `cookie` stands for
    /// (0: the first), with its name copied into `name_buf`; null at the
    /// end. `cookie` moves past the entry and stays below 2^62. Entries
    /// come in the order of their positions (their names' hashes): an
    /// entry made or removed meanwhile does not move the others.
    pub fn readDir(v: *Volume, dir: u64, cookie: *u64, name_buf: *[format.NAME_MAX]u8) Error!?DirEntry {
        try v.readable();
        _ = try v.dirInode(dir);
        if (cookie.* >> 62 != 0) return null;
        const f = (try v.tree.findGE(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = cookie.* })) orelse return null;
        if (f.key.ino != dir or f.key.kind != @backingInt(Kind.dirent)) return null;
        const d = try format.Dirent.decode(f.value, &v.sb.hash_key, f.key.off);
        @memcpy(name_buf[0..d.name.len], d.name);
        cookie.* = f.key.off + 1;
        return .{ .name = name_buf[0..d.name.len], .ino = d.ino, .type = d.type };
    }

    /// The target of the symbolic link `ino`, copied into `buf` as far as
    /// it fits; its whole length is returned.
    pub fn readlink(v: *Volume, ino: u64, buf: []u8) Error!usize {
        try v.readable();
        const i = try v.getInode(ino);
        if (i.fileType() != .symlink) return error.Invalid;
        const n: usize = @intCast(i.size);
        _ = try v.readData(ino, i, 0, buf[0..@min(buf.len, n)]);
        return n;
    }

    /// The inode `path` names (absolute, normalized, within the volume:
    /// "/" is the root), walking directories; links are not followed.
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

    // -----------------------------------------------------------------
    // Making

    pub const New = struct {
        type: FileType = .file,
        /// Permission bits.
        mode: u32 = 0o644,
        uid: u32 = 0,
        gid: u32 = 0,
        /// For a device.
        rdev: u64 = 0,
    };

    /// Checks for adding `name` to `dir`, which must not have it.
    fn checkNew(v: *Volume, dir: u64, name: []const u8) Error!Inode {
        try v.writable();
        const d = try v.dirInode(dir);
        try checkName(name);
        if (try v.findEntry(dir, name) != null) return error.Exists;
        return d;
    }

    /// Make a file of any type but a directory or a link (`New.type`) named
    /// `name` in `dir`; its inode number is returned.
    pub fn create(v: *Volume, dir: u64, name: []const u8, new: New) Error!u64 {
        if (new.type == .directory or new.type == .symlink) return error.Invalid;
        var d = try v.checkNew(dir, name);
        if (v.next_ino > format.MAX_INO) return error.NoSpace;
        try v.reserve(3, 0, false);
        const pos = try v.freePos(dir, name);
        const ino = v.next_ino;
        const i = v.newInode(new.type, new.mode, new.uid, new.gid);
        var node = i;
        if (new.type == .char_device or new.type == .block_device) node.rdev = new.rdev;
        v.addNew(dir, &d, pos, ino, node, name) catch |e| return v.fail(e);
        return ino;
    }

    fn newInode(v: *Volume, t: FileType, mode: u32, uid: u32, gid: u32) Inode {
        return .{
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

    /// Put a new inode and its entry in `dir`, and count it in `dir`.
    fn addNew(v: *Volume, dir: u64, d: *Inode, pos: u64, ino: u64, i: Inode, name: []const u8) Error!void {
        v.next_ino += 1;
        v.inodes += 1;
        try v.putInode(ino, i);
        try v.putEntry(dir, pos, ino, i.fileType(), name);
        d.size += 1;
        d.mtime = v.now;
        d.ctime = v.now;
        try v.putInode(dir, d.*);
    }

    pub fn mkdir(v: *Volume, dir: u64, name: []const u8, mode: u32, uid: u32, gid: u32) Error!u64 {
        var d = try v.checkNew(dir, name);
        if (d.nlink == std.math.maxInt(u32)) return error.TooManyLinks;
        if (v.next_ino > format.MAX_INO) return error.NoSpace;
        try v.reserve(3, 0, false);
        const pos = try v.freePos(dir, name);
        const ino = v.next_ino;
        var i = v.newInode(.directory, mode, uid, gid);
        i.nlink = 2;
        i.parent = dir;
        d.nlink += 1;
        v.addNew(dir, &d, pos, ino, i, name) catch |e| return v.fail(e);
        return ino;
    }

    /// A symbolic link `name` in `dir` to `target`, stored as given (it
    /// may name nothing). Its target is its data.
    pub fn symlink(v: *Volume, dir: u64, name: []const u8, target: []const u8, uid: u32, gid: u32) Error!u64 {
        if (target.len > format.SYMLINK_MAX) return error.NameTooLong;
        if (target.len == 0 or std.mem.indexOfScalar(u8, target, 0) != null) return error.InvalidName;
        var d = try v.checkNew(dir, name);
        if (v.next_ino > format.MAX_INO) return error.NoSpace;
        const nblocks = format.blocksFor(target.len);
        try v.reserve(3 + 4 * nblocks, nblocks, false);
        const pos = try v.freePos(dir, name);
        const ino = v.next_ino;
        var i = v.newInode(.symlink, 0o777, uid, gid);
        v.addNew(dir, &d, pos, ino, i, name) catch |e| return v.fail(e);
        var off: u64 = 0;
        while (off < target.len) {
            const n = @min(target.len - off, BLOCK);
            v.writeBlockOf(ino, &i, off / BLOCK, 0, target[off..][0..n]) catch |e| return v.fail(e);
            off += n;
        }
        i.size = target.len;
        v.putInode(ino, i) catch |e| return v.fail(e);
        return ino;
    }

    /// A second name `name` in `dir` for `ino`, which is not a directory.
    pub fn link(v: *Volume, ino: u64, dir: u64, name: []const u8) Error!void {
        var d = try v.checkNew(dir, name);
        var i = try v.getInode(ino);
        if (i.fileType() == .directory) return error.Invalid;
        if (i.nlink >= format.LINK_MAX) return error.TooManyLinks;
        try v.reserve(3, 0, false);
        const pos = try v.freePos(dir, name);
        i.nlink += 1;
        i.ctime = v.now;
        d.size += 1;
        d.mtime = v.now;
        d.ctime = v.now;
        v.linkInner(ino, i, dir, d, pos, name) catch |e| return v.fail(e);
    }

    fn linkInner(v: *Volume, ino: u64, i: Inode, dir: u64, d: Inode, pos: u64, name: []const u8) Error!void {
        try v.putInode(ino, i);
        try v.putEntry(dir, pos, ino, i.fileType(), name);
        try v.putInode(dir, d);
    }

    // -----------------------------------------------------------------
    // Removing

    /// Blocks removing the last name of a file can cost beyond its inode:
    /// its extents' (`Tree.removalCost`).
    fn removalBlocks(v: *Volume, ino: u64, i: Inode) Error!u64 {
        if (!i.fileType().hasData() or i.nlink > 1) return 0;
        return v.tree.removalCost(extentKey(ino, 0), extentKey(ino, std.math.maxInt(u64)));
    }

    /// Remove the name `name` (not a directory) from `dir`; the file goes
    /// with its last name.
    pub fn unlink(v: *Volume, dir: u64, name: []const u8) Error!void {
        try v.writable();
        var d = try v.dirInode(dir);
        try checkName(name);
        const e = (try v.findEntry(dir, name)) orelse return error.NotFound;
        if (e.type == .directory) return error.IsDirectory;
        const i = try v.getInode(e.ino);
        try v.reserve(3, try v.removalBlocks(e.ino, i), true);
        v.unlinkInner(dir, &d, e, i) catch |err| return v.fail(err);
    }

    fn unlinkInner(v: *Volume, dir: u64, d: *Inode, e: Found, i: Inode) Error!void {
        try v.deleteItem(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = e.pos });
        d.size -= 1;
        d.mtime = v.now;
        d.ctime = v.now;
        try v.putInode(dir, d.*);
        try v.dropLink(e.ino, i);
    }

    /// One name less for `ino`: the file goes when it was the last.
    fn dropLink(v: *Volume, ino: u64, i_in: Inode) Error!void {
        var i = i_in;
        if (i.nlink > 1) {
            i.nlink -= 1;
            i.ctime = v.now;
            return v.putInode(ino, i);
        }
        if (i.fileType().hasData()) try v.dropBlocksFrom(ino, &i, 0);
        try v.deleteItem(inodeKey(ino));
        v.inodes -= 1;
    }

    /// Remove the empty directory `name` from `dir`.
    pub fn rmdir(v: *Volume, dir: u64, name: []const u8) Error!void {
        try v.writable();
        var d = try v.dirInode(dir);
        try checkName(name);
        const e = (try v.findEntry(dir, name)) orelse return error.NotFound;
        if (e.type != .directory) return error.NotDirectory;
        const i = try v.getInode(e.ino);
        if (i.fileType() != .directory or i.parent != dir) return error.Corrupt;
        if (i.size != 0) return error.NotEmpty;
        try v.reserve(4, 0, true);
        v.rmdirInner(dir, &d, e) catch |err| return v.fail(err);
    }

    fn rmdirInner(v: *Volume, dir: u64, d: *Inode, e: Found) Error!void {
        try v.deleteItem(.{ .ino = dir, .kind = @backingInt(Kind.dirent), .off = e.pos });
        try v.deleteItem(inodeKey(e.ino));
        v.inodes -= 1;
        d.size -= 1;
        d.nlink -= 1;
        d.mtime = v.now;
        d.ctime = v.now;
        try v.putInode(dir, d.*);
    }

    /// Whether `dir` is `ino` or below it, by its parents (bounded: a cycle
    /// in a damaged volume is found, not followed for ever).
    fn isWithin(v: *Volume, dir: u64, ino: u64) Error!bool {
        var at = dir;
        var steps: u64 = 0;
        while (true) : (steps += 1) {
            if (at == ino) return true;
            if (at == format.ROOT_INO) return false;
            if (steps > v.inodes) return error.Corrupt;
            const i = try v.dirInode(at);
            at = i.parent;
        }
    }

    /// Rename `old_name` in `old_dir` to `new_name` in `new_dir`, as POSIX
    /// has it: what `new_name` named is replaced (a file by a file, an
    /// empty directory by a directory); both names of one file: nothing
    /// happens. The whole change is in one transaction, so it is atomic on
    /// the medium, and after everything done before it.
    pub fn rename(v: *Volume, old_dir: u64, old_name: []const u8, new_dir: u64, new_name: []const u8) Error!void {
        try v.writable();
        _ = try v.dirInode(old_dir);
        _ = try v.dirInode(new_dir);
        try checkName(old_name);
        try checkName(new_name);
        const src = (try v.findEntry(old_dir, old_name)) orelse return error.NotFound;
        const dst = try v.findEntry(new_dir, new_name);
        const src_i = try v.getInode(src.ino);
        const is_dir = src.type == .directory;
        if (is_dir and old_dir != new_dir and try v.isWithin(new_dir, src.ino)) return error.Invalid;
        var extra: u64 = 0;
        var dst_i: ?Inode = null;
        if (dst) |t| {
            if (t.ino == src.ino) return;
            const ti = try v.getInode(t.ino);
            if (is_dir) {
                if (t.type != .directory) return error.NotDirectory;
                if (ti.size != 0) return error.NotEmpty;
            } else if (t.type == .directory) return error.IsDirectory;
            extra = try v.removalBlocks(t.ino, ti);
            dst_i = ti;
        } else if (is_dir and old_dir != new_dir) {
            const nd = try v.getInode(new_dir);
            if (nd.nlink == std.math.maxInt(u32)) return error.TooManyLinks;
        }
        try v.reserve(9, extra, dst != null);
        const pos = if (dst) |t| t.pos else try v.freePos(new_dir, new_name);
        v.renameInner(old_dir, src, src_i, new_dir, new_name, pos, dst, dst_i) catch |e| return v.fail(e);
    }

    fn renameInner(v: *Volume, old_dir: u64, src: Found, src_i: Inode, new_dir: u64, new_name: []const u8, pos: u64, dst: ?Found, dst_i: ?Inode) Error!void {
        const is_dir = src.type == .directory;
        // What was at the new name goes.
        if (dst) |t| {
            if (t.type == .directory) {
                try v.deleteItem(inodeKey(t.ino));
                v.inodes -= 1;
                var nd = try v.getInode(new_dir);
                nd.nlink -= 1;
                try v.putInode(new_dir, nd);
            } else try v.dropLink(t.ino, dst_i.?);
        }
        try v.deleteItem(.{ .ino = old_dir, .kind = @backingInt(Kind.dirent), .off = src.pos });
        try v.putEntry(new_dir, pos, src.ino, src.type, new_name);
        var si = src_i;
        si.ctime = v.now;
        if (is_dir) si.parent = new_dir;
        try v.putInode(src.ino, si);
        var od = try v.getInode(old_dir);
        od.size -= 1;
        od.mtime = v.now;
        od.ctime = v.now;
        if (is_dir and old_dir != new_dir) od.nlink -= 1;
        try v.putInode(old_dir, od);
        var nd = try v.getInode(new_dir);
        if (dst == null) nd.size += 1;
        if (is_dir and old_dir != new_dir) nd.nlink += 1;
        nd.mtime = v.now;
        nd.ctime = v.now;
        try v.putInode(new_dir, nd);
    }

    // -----------------------------------------------------------------
    // Metadata

    pub fn setAttr(v: *Volume, ino: u64, a: Attr) Error!void {
        try v.writable();
        var i = try v.getInode(ino);
        try v.reserve(1, 0, false);
        if (a.mode) |m| i.mode = (i.mode & format.S_IFMT) | (m & format.PERM_MASK);
        if (a.uid) |u| i.uid = u;
        if (a.gid) |g| i.gid = g;
        if (a.atime) |t| {
            if (t.nsec >= std.time.ns_per_s) return error.Invalid;
            i.atime = t;
        }
        if (a.mtime) |t| {
            if (t.nsec >= std.time.ns_per_s) return error.Invalid;
            i.mtime = t;
        }
        i.ctime = v.now;
        v.putInode(ino, i) catch |e| return v.fail(e);
    }

    // -----------------------------------------------------------------
    // Data

    fn extentKey(ino: u64, fblock: u64) Key {
        return .{ .ino = ino, .kind = @backingInt(Kind.extent), .off = fblock };
    }

    const Located = struct { fstart: u64, ext: Extent };

    /// The extent of `ino` that holds file block `fb`, if any. It starts
    /// at most `MAX_EXTENT - 1` blocks before, so few are looked at.
    fn findExtent(v: *Volume, ino: u64, fb: u64, out: *Located) Error!bool {
        var key = extentKey(ino, fb - @min(fb, format.MAX_EXTENT - 1));
        while (true) {
            const f = (try v.tree.findGE(key)) orelse return false;
            if (f.key.ino != ino or f.key.kind != @backingInt(Kind.extent) or f.key.off > fb) return false;
            try Extent.decode(f.value, f.key.off, v.sb.layout.dataStart(), v.sb.layout.blocks, &out.ext);
            if (f.key.off + out.ext.count > fb) {
                out.fstart = f.key.off;
                return true;
            }
            key = f.key.next() orelse return false;
        }
    }

    fn putExtent(v: *Volume, ino: u64, fstart: u64, e: *const Extent) Error!void {
        var b: [Extent.HEADER + 4 * format.MAX_EXTENT]u8 = undefined;
        e.encode(&b);
        try v.tree.put(extentKey(ino, fstart), b[0..Extent.size(e.count)]);
        v.changed = true;
    }

    /// Read file block `fb` of `ino` into `buf`, checked against its
    /// extent's checksum; a hole reads as zeroes.
    fn readFileBlock(v: *Volume, ino: u64, fb: u64, buf: *[BLOCK]u8) Error!void {
        var loc: Located = undefined;
        if (!try v.findExtent(ino, fb, &loc)) {
            @memset(buf, 0);
            return;
        }
        const k: usize = @intCast(fb - loc.fstart);
        try v.readBlock(loc.ext.start + k, buf);
        if (format.crc(buf) != loc.ext.csums[k]) return error.Corrupt;
    }

    fn readData(v: *Volume, ino: u64, i: Inode, offset: u64, buf: []u8) Error!usize {
        if (offset >= i.size) return 0;
        const n: usize = @intCast(@min(buf.len, i.size - offset));
        var done: usize = 0;
        while (done < n) {
            const at = offset + done;
            const in_block: usize = @intCast(at % BLOCK);
            const len = @min(n - done, BLOCK - in_block);
            try v.readFileBlock(ino, at / BLOCK, v.buf2);
            @memcpy(buf[done..][0..len], v.buf2[in_block..][0..len]);
            done += len;
        }
        return n;
    }

    /// Copy up to `buf.len` bytes of file `ino` from `offset`; 0 at or past
    /// the end. Times are not changed (the kernel decides about `atime`).
    pub fn read(v: *Volume, ino: u64, offset: u64, buf: []u8) Error!usize {
        try v.readable();
        const i = try v.getInode(ino);
        switch (i.fileType()) {
            .file => {},
            .directory => return error.IsDirectory,
            else => return error.Invalid,
        }
        return v.readData(ino, i, offset, buf);
    }

    /// Write `data` into file block `fb` of `ino` at `at` (bytes into the
    /// block): the block's old contents (or zeroes) with the new bytes go
    /// to a new block, which takes the old one's place in the extents.
    fn writeBlockOf(v: *Volume, ino: u64, i: *Inode, fb: u64, at: usize, data: []const u8) Error!void {
        const b = v.buf2;
        if (at != 0 or data.len != BLOCK) {
            // Only what the file holds is read: past its end is zeroes.
            if (fb * BLOCK < i.size) try v.readFileBlock(ino, fb, b) else @memset(b, 0);
        }
        @memcpy(b[at..][0..data.len], data);
        const nb = try v.space.allocBlock();
        try v.writeBlock(nb, b);
        try v.mapBlock(ino, i, fb, nb, format.crc(b));
    }

    /// File block `fb` of `ino` is now disk block `nb` (with checksum
    /// `csum`): the extent that held it is cut around it (its old block
    /// freed), and `nb` joins the extent before it when it follows it on
    /// the disk too, else becomes an extent of its own.
    fn mapBlock(v: *Volume, ino: u64, i: *Inode, fb: u64, nb: u64, csum: u32) Error!void {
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
        i.blocks += 1;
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
        while (true) {
            const f = (try v.tree.findGE(key)) orelse return;
            if (f.key.ino != ino or f.key.kind != @backingInt(Kind.extent)) return;
            const fstart = f.key.off;
            try Extent.decode(f.value, fstart, v.sb.layout.dataStart(), v.sb.layout.blocks, &e);
            key = f.key.next() orelse return;
            if (fstart + e.count <= from) continue;
            const keep: u32 = if (fstart >= from) 0 else @intCast(from - fstart);
            var k = keep;
            while (k < e.count) : (k += 1) try v.space.freeBlock(e.start + k);
            i.blocks -= e.count - keep;
            if (keep == 0) {
                try v.deleteItem(extentKey(ino, fstart));
            } else {
                e.count = keep;
                try v.putExtent(ino, fstart, &e);
            }
        }
    }

    /// Write `data` to file `ino` at `offset`, growing it as needed; the
    /// bytes written are returned. Every block written goes to a new
    /// place. If the volume fills, what was written so far is returned
    /// (or `NoSpace` if that is nothing).
    pub fn write(v: *Volume, ino: u64, offset: u64, data: []const u8) Error!usize {
        try v.writable();
        var i = try v.getInode(ino);
        switch (i.fileType()) {
            .file => {},
            .directory => return error.IsDirectory,
            else => return error.Invalid,
        }
        if (data.len == 0) return 0;
        const end = std.math.add(u64, offset, data.len) catch return error.TooLarge;
        if (end > format.MAX_FILE_SIZE) return error.TooLarge;
        var done: usize = 0;
        while (done < data.len) {
            const at = offset + done;
            const in_block: usize = @intCast(at % BLOCK);
            const len = @min(data.len - done, BLOCK - in_block);
            v.reserve(5, 1, false) catch |e| {
                if (done > 0) break;
                return e;
            };
            v.writeBlockOf(ino, &i, at / BLOCK, in_block, data[done..][0..len]) catch |e| return v.fail(e);
            done += len;
            if (at + len > i.size) i.size = at + len;
        }
        i.mtime = v.now;
        i.ctime = v.now;
        v.putInode(ino, i) catch |e| return v.fail(e);
        return done;
    }

    /// Make file `ino` exactly `size` bytes: what is past it goes, and
    /// growing it adds zeroes (a hole, no blocks).
    pub fn truncate(v: *Volume, ino: u64, size: u64) Error!void {
        try v.writable();
        var i = try v.getInode(ino);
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
        v.putInode(ino, i) catch |e| return v.fail(e);
    }

    fn shrink(v: *Volume, ino: u64, i: *Inode, size: u64, keep: u64, tail: usize) Error!void {
        try v.dropBlocksFrom(ino, i, keep);
        if (tail == 0) return;
        var loc: Located = undefined;
        if (!try v.findExtent(ino, keep - 1, &loc)) return; // a hole: zeroes already
        const b = v.buf;
        try v.readFileBlock(ino, keep - 1, b);
        @memset(b[tail..], 0);
        _ = size;
        const nb = try v.space.allocBlock();
        try v.writeBlock(nb, b);
        try v.mapBlock(ino, i, keep - 1, nb, format.crc(b));
    }
};
