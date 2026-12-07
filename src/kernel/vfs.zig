//! Virtual filesystem layer.
//!
//! Filesystems are mounted at paths: one at "/", others below it (`mount`).
//! A path goes to the filesystem mounted at its longest matching prefix,
//! which is asked with the rest of the path. Filesystems turn paths into
//! `Node`s for files, say which paths are directories, and list them. All
//! paths here are absolute and normalized (`normalize`): no "." or "..",
//! no doubled or trailing slashes.
//!
//! A path inside a filesystem is walked a name at a time through the
//! cache of names (`names_core.zig`, whose top says what is kept and
//! when it goes; the kernel's cache is `names.zig`'s, given here with
//! `useNames`): `whatAt` asks the cache about each name in turn, and the
//! filesystem (`Fs.what`, by the path up to that name) only about a name
//! the cache does not have. What a path names, whether it is a link (and
//! where to), a directory or a FIFO, and that it names nothing, are
//! answered from the cache; a file's node is asked of its filesystem by
//! the handle kept (`Fs.node_of`), or by the path. Every change of a
//! name (`create`, `mkdir`, `unlink`, `rmdir`, `rename`, `link`,
//! `symlink`, `makeFifo`) is counted in its mount while it is made
//! (`beginChange`) and removes the entries of the names it changed
//! (`endChange`). Mounts come before the cache: a path goes to the
//! filesystem mounted at its longest prefix first, and each mount has
//! names of its own (`Slot.instance`).
//!
//! This module has no kernel dependencies, so it is also tested natively
//! on the host.

const std = @import("std");
pub const names_core = @import("names_core.zig");

/// What can go wrong with a path or a file. `syscall.zig` gives each its
/// Linux error number.
pub const Error = error{
    /// Nothing has that name.
    NotFound,
    /// A part of the path that has to be a directory is not one.
    NotDirectory,
    /// A directory where a file is needed.
    IsDirectory,
    /// The path or one of its parts is too long.
    NameTooLong,
    /// Something has that name already.
    Exists,
    /// A directory that still holds something.
    NotEmpty,
    /// The filesystem is full, or there is no memory for it.
    NoSpace,
    /// The filesystem cannot be changed.
    ReadOnly,
    /// What cannot be done to this file or directory at all: a directory
    /// moved into itself, the root removed.
    Invalid,
    /// Larger than a file can be.
    TooLarge,
    /// A mount point, or what leads to one, cannot be removed or renamed.
    Busy,
    /// A rename from one filesystem to another.
    CrossDevice,
    /// Forbidden for this file (a sealed memory object: `memfd.zig`).
    NotPermitted,
    /// The device failed, or what is on it is damaged (a filesystem on a
    /// disk: `fs/fatfs.zig`), or a write-back or flush of the file did
    /// not succeed (`fsync`, `docs/persistence.md`).
    Io,
    /// A file has as many names as its filesystem allows.
    TooManyLinks,
};

/// Longest name of one file or directory, as on Linux.
pub const NAME_MAX = 255;

const Mount = struct {
    /// Where it is mounted: "/" or a normalized path. Not copied.
    path: []const u8,
    fs: Fs,
};

/// More mounts than a small system has; the table is searched in full
/// for every path.
pub const MAX_MOUNTS = 8;

/// A place in the mount table. Mounts come and go while other CPUs walk
/// paths through the table, without a lock: each slot has a word that
/// says whether it holds a mount, and counts the calls using it. A call
/// pins a slot (the count up, only while it holds a mount) before it reads
/// it, and unpins it when it is done with the mount and its filesystem;
/// `unmount` empties a slot only when the count is 0, in the same atomic
/// step, so a pinned mount, its path and its filesystem stay as they are.
/// `mount` fills an empty slot before it says it holds a mount.
const Slot = struct {
    state: std.atomic.Value(u32) = .init(0),
    mount: Mount = undefined,
    /// The mount's id in the cache of names, the parent of its root's
    /// names: a new one for every mount, so nothing kept of another
    /// filesystem is found under it.
    instance: u64 = 0,
    /// Changes of names begun in the mount, and those not yet ended
    /// (`beginChange`): a walk keeps what it found only if the first has
    /// not moved, and keeps nothing while the second is not 0.
    gen: std.atomic.Value(u64) = .init(0),
    changing: std.atomic.Value(u32) = .init(0),
};

/// The ids of mounts, apart from the cache's own (which count from 1).
var next_instance: std.atomic.Value(u64) = .init(1 << 63);

fn newInstance() u64 {
    return next_instance.fetchAdd(1, .monotonic);
}

/// The cache of names, once there is one (`useNames`).
var names: ?names_core.Interface = null;

/// Walk paths through `cache` from now on (null: ask the filesystems
/// every time). Set once at boot, and by tests.
pub fn useNames(cache: ?names_core.Interface) void {
    names = cache;
}

/// The slot holds a mount (and the low bits count its users).
const LIVE: u32 = 1 << 31;
/// The slot is being filled.
const FILLING: u32 = 1 << 30;

var slots: [MAX_MOUNTS]Slot = @splat(.{});

/// The mount in `s`, with one more user, or null if it holds none.
fn pin(s: *Slot) ?*const Mount {
    var st = s.state.load(.acquire);
    while (st & LIVE != 0) {
        st = s.state.cmpxchgWeak(st, st + 1, .acquire, .acquire) orelse return &s.mount;
    }
    return null;
}

fn unpin(s: *Slot) void {
    _ = s.state.fetchSub(1, .release);
}

/// What is in a directory, one entry at a time.
pub const DirEntry = struct {
    /// In the buffer the caller gave.
    name: []const u8,
    kind: enum { file, directory, symlink, fifo },
    /// Its inode number, for a filesystem that has numbers that stay the
    /// same (one on a disk); 0: none given.
    ino: u64 = 0,
};

/// A file as the rest of the kernel sees it.
pub const Node = struct {
    /// File size in bytes.
    size: u64,
    /// Filesystem-specific data (e.g. a pointer to the file contents).
    ctx: usize,
    /// Operations implemented by the node's filesystem.
    ops: *const Ops,
    /// Its inode number, for a filesystem that has numbers that stay the
    /// same each time a file is looked up (one on a disk); 0: `ctx` is it.
    ino: u64 = 0,
};

/// The file's inode number: what tells it from every other file.
pub fn inoOf(node: *const Node) u64 {
    return if (node.ino != 0) node.ino else node.ctx;
}

/// Operations a filesystem implements for its nodes.
pub const Ops = struct {
    /// Copy up to `buf.len` bytes starting at `offset` into `buf`. Returns the
    /// number of bytes copied, or 0 at or past the end of the file.
    read: *const fn (node: *const Node, offset: u64, buf: []u8) usize,
    /// `read` for a file whose reads can fail (one on a disk): the error
    /// instead of a short count. `read` is then what it gives, with 0 for
    /// an error, for callers that cannot tell one.
    read_checked: ?*const fn (node: *const Node, offset: u64, buf: []u8) Error!usize = null,
    /// `read_checked` straight into user memory at `addr`, for a file whose
    /// pages the page cache has (`pagecache.readUser`): no buffer of the
    /// kernel's between, and a page of user memory that would fault stops
    /// it (`UserRead.stopped`; the caller moves that part through a
    /// buffer, where the fault can be handled). Null: through a buffer
    /// only (`readUser` says stopped at 0).
    read_user: ?*const fn (node: *const Node, offset: u64, addr: u64, len: usize) Error!UserRead = null,
    /// Write `data` at `offset`, growing the file as needed, and return
    /// the bytes written. Null for a file that cannot be written.
    write: ?*const fn (node: *const Node, offset: u64, data: []const u8) Error!usize = null,
    /// Make the file exactly `size` bytes.
    truncate: ?*const fn (node: *const Node, size: u64) Error!void = null,
    /// The file's size now, for a file whose size changes (`Node.size`
    /// is what it was when the node was made).
    size: ?*const fn (node: *const Node) u64 = null,
    /// For a file a shared mapping can map (`MAP_SHARED`): the page at
    /// `offset`, with one more owner taken for the mapping's entry
    /// (`pmm.share`); `error.PastEnd` beyond the file. Called with the
    /// address-space lock held: takes no lock that sleeps.
    map_page: ?*const fn (node: *const Node, offset: u64) MapError!u64 = null,
    /// A region of a mapping of it comes (`take`) or goes: it holds the
    /// file meanwhile. `may_write`: a shared mapping that may write.
    hold_map: ?*const fn (node: *const Node, take: bool, may_write: bool) void = null,
    /// For a file on a disk that a shared mapping maps through the page
    /// cache (`filemap.zig`): the node of the file's object, which the
    /// mapping maps, made on the first use and held once for the caller.
    /// Sleeps.
    map_object: ?*const fn (node: *const Node) Error!Node = null,
    /// A file on a disk, whose reads may wait for it: a page fault of a
    /// private mapping of it reads the page with the address-space lock let
    /// go (`user_memory.handleFault`); and `read` and `write` move its data
    /// in pieces of up to 64 KiB, not 256 bytes, since each call into its
    /// filesystem costs more than a copy.
    on_disk: bool = false,
    /// Its times and number of names, for `stat`; null for a file whose
    /// times are not kept (those of the image: the boot time is given).
    meta: ?*const fn (node: *const Node) Meta = null,
    /// Its permission bits, for a filesystem that keeps them but no other
    /// metadata (the image's tar headers).
    mode: ?*const fn (node: *const Node) u16 = null,
    /// Set its access and modification times (null: leave it; nanoseconds
    /// since 1970); the change time becomes now.
    set_times: ?*const fn (node: *const Node, atime: ?i64, mtime: ?i64) Error!void = null,
    /// Set its permission bits (`fchmod`).
    set_mode: ?*const fn (node: *const Node, mode: u16) Error!void = null,
    /// Give it an owner and group (`fchown`; null: unchanged).
    set_owner: ?*const fn (node: *const Node, uid: ?u32, gid: ?u32) Error!void = null,
    /// A file that can go away while someone uses it is counted: every
    /// node `Fs.lookup` or `Fs.create` hands out holds the file until it
    /// is given to `release`; `retain` makes a second holder of one. Null
    /// where files stay for good.
    retain: ?*const fn (node: *const Node) void = null,
    release: ?*const fn (node: *const Node) void = null,
    /// Put what was written to the file on the medium (`fsync`; with
    /// `data_only`, `fdatasync`: its size and data, not its times), and
    /// return `error.Io` if that failed or ever failed since the file was
    /// last rewritten or truncated. Null for a file kept in memory only:
    /// there is nothing to put anywhere.
    sync: ?*const fn (node: *const Node, data_only: bool) Error!void = null,
    /// A descriptor of it is closed (`close`): an error its filesystem met
    /// writing back what was written through this node, since the node
    /// last told one, is told now, once (Linux's `errseq`; the file's
    /// writes are in its pages only until write-back). Null: none can be.
    flush: ?*const fn (node: *const Node) Error!void = null,
};

/// `Ops.flush` of `node`, if it has one.
pub fn flush(node: *const Node) Error!void {
    if (node.ops.flush) |f| return f(node);
}

pub const MapError = error{ PastEnd, OutOfMemory };

/// Whether a shared mapping can map the file's pages themselves.
pub fn canMapShared(node: *const Node) bool {
    return node.ops.map_page != null;
}

/// What `stat` tells about a file besides its size.
/// `ino`: an inode number that stays the same (as `Node.ino`), or 0.
pub const Meta = struct { atime: i64, mtime: i64, ctime: i64, nlink: u32, mode: u16, uid: u32 = 0, gid: u32 = 0, ino: u64 = 0 };

/// What `stat` tells about a file, by its handle (`Fs.file_meta`).
pub const FileMeta = struct { size: u64, meta: Meta };

/// The file's times and names, if its filesystem keeps them.
pub fn metaOf(node: *const Node) ?Meta {
    return if (node.ops.meta) |f| f(node) else null;
}

/// A file's permission bits, where its filesystem keeps them.
pub fn modeOfNode(node: *const Node) ?u16 {
    if (node.ops.meta) |f| return f(node).mode;
    if (node.ops.mode) |f| return f(node);
    return null;
}

/// Set the file's times (`utimensat`). `error.ReadOnly` for a file whose
/// times are not kept.
pub fn setTimes(node: *const Node, atime: ?i64, mtime: ?i64) Error!void {
    const f = node.ops.set_times orelse return error.ReadOnly;
    return f(node, atime, mtime);
}

/// A mounted filesystem: turns paths into nodes.
pub const Fs = struct {
    /// Filesystem-specific state passed back to `lookup`.
    ctx: *anyopaque,
    /// Return the node for `path`, or null if it doesn't exist.
    lookup: *const fn (ctx: *anyopaque, path: []const u8) ?Node,
    /// Whether `path` is a directory. A filesystem without the function
    /// has none but its root.
    is_dir: ?*const fn (ctx: *anyopaque, path: []const u8) bool = null,
    /// The next entry of the directory `dir` after the place `cookie`
    /// stands for (0: the first), with its name in `name_buf`; null at the
    /// end. `cookie` is moved past the entry returned; what it means is
    /// the filesystem's business, as long as it stays below 2^63. A
    /// filesystem without the function has only empty directories.
    next: ?*const fn (ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?DirEntry = null,
    /// What the symbolic link `path` points to, as it was stored (absolute,
    /// or relative to the directory the link is in), copied into `buf` as
    /// far as it fits; its whole length is returned. Null if `path` is not
    /// a link. A filesystem without the function has none. Copied, not
    /// lent: a link of a filesystem that changes can go meanwhile.
    readlink: ?*const fn (ctx: *anyopaque, path: []const u8, buf: []u8) ?usize = null,
    /// The functions that change the filesystem; all null for one that
    /// cannot be changed. `create` makes an empty file and returns its
    /// node (to be released, like one from `lookup`).
    create: ?*const fn (ctx: *anyopaque, path: []const u8) Error!Node = null,
    mkdir: ?*const fn (ctx: *anyopaque, path: []const u8) Error!void = null,
    unlink: ?*const fn (ctx: *anyopaque, path: []const u8) Error!void = null,
    rmdir: ?*const fn (ctx: *anyopaque, path: []const u8) Error!void = null,
    rename: ?*const fn (ctx: *anyopaque, old: []const u8, new: []const u8) Error!void = null,
    /// FIFOs (named pipes): the number of the one at `path`, null if that
    /// is not one; and making one known by `id`. Their pipes are the
    /// kernel's (`fifo.zig`).
    fifo_at: ?*const fn (ctx: *anyopaque, path: []const u8) ?u64 = null,
    mkfifo: ?*const fn (ctx: *anyopaque, path: []const u8, id: u64) Error!void = null,
    /// A symbolic link at `path` to `target`; a second name `new` for the
    /// file at `old` (a hard link: `error.Invalid` for what is not a file).
    symlink: ?*const fn (ctx: *anyopaque, path: []const u8, target: []const u8) Error!void = null,
    /// The permission bits of what `path` names (its root included); and
    /// giving it others (`chmod`). Null where they are not kept.
    mode_of: ?*const fn (ctx: *anyopaque, path: []const u8) ?u16 = null,
    set_mode: ?*const fn (ctx: *anyopaque, path: []const u8, mode: u16) Error!void = null,
    /// The owner and group of what `path` names, and giving it others
    /// (`chown`, `lchown`: links not followed here; null: unchanged).
    owner_of: ?*const fn (ctx: *anyopaque, path: []const u8) ?[2]u32 = null,
    /// What `stat` says of what `path` names besides its type and size,
    /// into `out`, for a filesystem that keeps it for directories too (an
    /// image on a disk); false if there is nothing there. Null: not kept.
    meta_of: ?*const fn (ctx: *anyopaque, path: []const u8, out: *Meta) bool = null,
    set_owner: ?*const fn (ctx: *anyopaque, path: []const u8, uid: ?u32, gid: ?u32) Error!void = null,
    link: ?*const fn (ctx: *anyopaque, old: []const u8, new: []const u8) Error!void = null,
    /// Whether something of the filesystem is in use (a file of it open),
    /// so that it cannot be unmounted. Null: it never is.
    busy: ?*const fn (ctx: *anyopaque) bool = null,
    /// Put everything changed in the filesystem on the medium (`syncfs`,
    /// `sync`, and `fsync` of a directory), with `error.Io` if that failed
    /// or ever failed since it was mounted. Null: kept in memory only.
    sync: ?*const fn (ctx: *anyopaque) Error!void = null,
    /// How large it is and how full, for `statfs`. Null: in memory.
    statfs: ?*const fn (ctx: *anyopaque, out: *Space) void = null,
    /// What `path` names, in one call, for the cache of names: into
    /// `out`, a link's target copied into `target` as far as it fits.
    /// `.unknown` if that could not be found out (a read failed), which
    /// is not kept. Null: the VFS asks `readlink`, `is_dir`, `fifo_at`
    /// and `lookup` in turn.
    what: ?*const fn (ctx: *anyopaque, path: []const u8, out: *What, target: []u8) void = null,
    /// The node of the file whose handle `what` gave (`What.handle`),
    /// which `path` named then, as `lookup` would give it, without a
    /// walk of the path; null if it is not a file (any more), and the VFS
    /// then asks `lookup`. Null: `lookup` is asked.
    node_of: ?*const fn (ctx: *anyopaque, handle: u64, path: []const u8) ?Node = null,
    /// What `stat` says of the file whose handle `what` gave, into `out`,
    /// with no node made (nothing held, nothing listed): false if it is
    /// not a file (any more) or could not be read, and the VFS then makes
    /// its node. Null: the node is made.
    file_meta: ?*const fn (ctx: *anyopaque, handle: u64, out: *FileMeta) bool = null,
    /// Names are found without regard to the case of ASCII letters (FAT32):
    /// the cache of names keeps one entry for every spelling.
    fold_case: bool = false,
    /// What a filesystem that can be the writable layer under a filesystem
    /// laid over others (an overlay) offers it: each call one operation,
    /// whole or not there after a crash. Null for every other filesystem;
    /// the VFS itself calls none of them.
    ///
    /// A whiteout at `path` (a name taken away from the layers below), in
    /// place of what is there: a name of anything but a directory, or a
    /// directory holding nothing but whiteouts (`error.NotEmpty` for one
    /// with anything else).
    whiteout: ?*const fn (ctx: *anyopaque, path: []const u8) Error!void = null,
    /// `rename`, leaving a whiteout at `old`.
    rename_whiteout: ?*const fn (ctx: *anyopaque, old: []const u8, new: []const u8) Error!void = null,
    /// `rmdir` of a directory empty but for whiteouts (which go with it),
    /// leaving a whiteout at `path`.
    rmdir_whiteout: ?*const fn (ctx: *anyopaque, path: []const u8) Error!void = null,
    /// `mkdir` over a whiteout (or where nothing is), the directory opaque
    /// (`What.opaque_dir`): the layers below are not looked into under it.
    mkdir_opaque: ?*const fn (ctx: *anyopaque, path: []const u8) Error!void = null,
    /// A file with no name, of mode `mode`, owner `uid` and group `gid`:
    /// its node (to be released), read and written as any file's. Freed
    /// when it is let go of, or by a crash, unless `link_unnamed` names it
    /// first.
    create_unnamed: ?*const fn (ctx: *anyopaque, mode: u16, uid: u32, gid: u32) Error!Node = null,
    /// The file of `node` (made by `create_unnamed`) named `path`, over a
    /// whiteout there or where nothing is; with `whiteout_at`, a whiteout
    /// put there too (as `whiteout` puts one), in the same operation.
    link_unnamed: ?*const fn (ctx: *anyopaque, node: *const Node, path: []const u8, whiteout_at: ?[]const u8) Error!void = null,
};

/// What a name is, as a filesystem says it (`Fs.what`).
pub const What = struct {
    kind: names_core.Kind = .unknown,
    /// The filesystem's own for it, for `Fs.node_of` (0: none).
    handle: u64 = 0,
    /// A FIFO's or a socket's number (`Fs.fifo_at`).
    fifo: u64 = 0,
    /// A link's whole target length.
    target_len: usize = 0,
    /// For a filesystem laid over others, which asks its layers: the name
    /// is a whiteout, and the layers below are not asked about it; to
    /// that filesystem, nothing is there. `kind` says what it is to a
    /// program of a filesystem mounted alone, and is all the VFS goes by
    /// (myfs: `.other`, a character device 0/0 as Linux shows overlayfs's
    /// whiteouts in an upper directory, which the VFS has no node for).
    whiteout: bool = false,
    /// With `kind` `.directory`: the directory is opaque, and the layers
    /// below are not looked into under it. To the VFS, a directory.
    opaque_dir: bool = false,
};

/// `fs.what` of `path`, or what the other calls of `fs` say if it has
/// none. For a filesystem made of others (`fs/subtree.zig`) too.
pub fn whatIn(fs: *const Fs, path: []const u8, out: *What, target: []u8) void {
    if (fs.what) |f| return f(fs.ctx, path, out, target);
    whatByCalls(fs, path, out, target);
}

/// `whatIn` of a filesystem without `what`, in a frame of its own (under
/// a walk, `whatIn`'s is under the filesystem's).
noinline fn whatByCalls(fs: *const Fs, path: []const u8, out: *What, target: []u8) void {
    out.* = .{ .kind = .none };
    if (path.len == 1) {
        out.kind = .directory;
        return;
    }
    if (fs.readlink) |f| if (f(fs.ctx, path, target)) |n| {
        out.* = .{ .kind = .symlink, .target_len = n };
        return;
    };
    // (In the order `syscall.named` asked them before there was a cache.)
    if (fs.fifo_at) |f| if (f(fs.ctx, path)) |id| {
        out.* = .{ .kind = .fifo, .fifo = id };
        return;
    };
    if (fs.lookup(fs.ctx, path)) |node| {
        release(&node);
        out.kind = .file;
        return;
    }
    if (fs.is_dir) |f| if (f(fs.ctx, path)) {
        out.kind = .directory;
    };
}

/// What `statfs` says of a filesystem on a disk.
pub const Space = struct {
    /// Its `f_type` (a magic number of its own).
    magic: i64,
    block_size: u32,
    blocks: u64,
    free: u64,
    /// Free for anyone (`f_bavail`).
    available: u64,
    files: u64,
    free_files: u64,
    read_only: bool,
};

/// `Fs.sync` of the filesystem `path` is on; nothing for one in memory.
pub fn syncAt(path: []const u8) Error!void {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().sync orelse return;
    return f(at.fs().ctx);
}

/// `Fs.sync` of every filesystem mounted (`sync`). False if one failed.
pub fn syncAll() bool {
    var ok = true;
    for (&slots) |*s| {
        const m = pin(s) orelse continue;
        defer unpin(s);
        const f = m.fs.sync orelse continue;
        f(m.fs.ctx) catch {
            ok = false;
        };
    }
    return ok;
}

/// What `statfs` says of the filesystem `path` is on, into `out`; false
/// for one kept in memory.
pub fn spaceAt(path: []const u8, out: *Space) bool {
    const at = resolve(path) orelse return false;
    defer at.done();
    const f = at.fs().statfs orelse return false;
    f(at.fs().ctx, out);
    return true;
}

/// The permission bits of what `path` names, where its filesystem keeps
/// them (null elsewhere).
pub fn modeOf(path: []const u8) ?u16 {
    const at = resolve(path) orelse return null;
    defer at.done();
    const f = at.fs().mode_of orelse return null;
    return f(at.fs().ctx, at.rest);
}

/// Give what `path` names the permission bits `mode`. `error.ReadOnly`
/// where they are not kept.
pub fn setMode(path: []const u8, mode: u16) Error!void {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().set_mode orelse return error.ReadOnly;
    return f(at.fs().ctx, at.rest, mode);
}

/// What `stat` says of what `path` names, where its filesystem keeps it
/// (`Fs.meta_of`), into `out`; false elsewhere.
pub fn metaAt(path: []const u8, out: *Meta) bool {
    const at = resolve(path) orelse return false;
    defer at.done();
    const f = at.fs().meta_of orelse return false;
    return f(at.fs().ctx, at.rest, out);
}

/// The owner and group of what `path` names, where its filesystem keeps
/// them (null elsewhere: the image's files are root's).
pub fn ownerOf(path: []const u8) ?[2]u32 {
    const at = resolve(path) orelse return null;
    defer at.done();
    const f = at.fs().owner_of orelse return null;
    return f(at.fs().ctx, at.rest);
}

/// Give what `path` names an owner and group. `error.ReadOnly` where they
/// are not kept.
pub fn setOwner(path: []const u8, uid: ?u32, gid: ?u32) Error!void {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().set_owner orelse return error.ReadOnly;
    return f(at.fs().ctx, at.rest, uid, gid);
}

/// The same through a file's node (`fchown`).
pub fn setNodeOwner(node: *const Node, uid: ?u32, gid: ?u32) Error!void {
    const f = node.ops.set_owner orelse return error.ReadOnly;
    return f(node, uid, gid);
}

/// Set a file's permission bits through its node (`fchmod`).
pub fn setNodeMode(node: *const Node, mode: u16) Error!void {
    const f = node.ops.set_mode orelse return error.ReadOnly;
    return f(node, mode);
}

/// Make a symbolic link at `path` to `target` (stored as given).
pub fn symlink(path: []const u8, target: []const u8) Error!void {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().symlink orelse return error.ReadOnly;
    beginChange(&at);
    defer endChange(&at);
    return f(at.fs().ctx, at.rest, target);
}

/// Give the file at `old` the second name `new`, in the same filesystem.
pub fn link(old: []const u8, new: []const u8) Error!void {
    const from = resolve(old) orelse return error.NotFound;
    defer from.done();
    const to = resolve(new) orelse return error.NotFound;
    defer to.done();
    if (from.fs().ctx != to.fs().ctx or from.skipped() != to.skipped()) return error.CrossDevice;
    const f = from.fs().link orelse return error.ReadOnly;
    beginChange(&to);
    defer endChange(&to);
    return f(from.fs().ctx, from.rest, to.rest);
}

/// The number of the FIFO at `path` (normalized, absolute), or null if
/// there is none.
pub fn fifoAt(path: []const u8) ?u64 {
    const at = resolve(path) orelse return null;
    defer at.done();
    if (names == null or at.fs().what == null and at.fs().fifo_at == null) {
        const f = at.fs().fifo_at orelse return null;
        return f(at.fs().ctx, at.rest);
    }
    var a: Answer = undefined;
    whatAt(&at, &.{}, &a);
    return if (a.w.kind == .fifo) a.w.fifo else null;
}

/// Make a FIFO at `path`, known as `id`. `error.ReadOnly` on a filesystem
/// that cannot have one.
pub fn makeFifo(path: []const u8, id: u64) Error!void {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().mkfifo orelse return error.ReadOnly;
    beginChange(&at);
    defer endChange(&at);
    return f(at.fs().ctx, at.rest, id);
}

/// Mount `fs` as the root filesystem, replacing any previous one. The
/// kernel calls this during boot, and tests do, with nothing else using
/// the root meanwhile (it waits until nothing does).
pub fn mountRoot(fs: Fs) void {
    for (&slots) |*s| {
        const m = pin(s) orelse continue;
        const is_root = m.path.len == 1;
        unpin(s);
        if (!is_root) continue;
        while (s.state.cmpxchgWeak(LIVE, FILLING, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        s.mount = .{ .path = "/", .fs = fs };
        s.instance = newInstance();
        s.state.store(LIVE, .release);
        return;
    }
    mount("/", fs) catch unreachable; // the first mount
}

/// Mount `fs` at `path`, which must be normalized and stay valid until it
/// is unmounted. Paths at and below it go to `fs` from now on, whatever
/// was there before.
pub fn mount(path: []const u8, fs: Fs) error{TooManyMounts}!void {
    for (&slots) |*s| {
        if (s.state.cmpxchgStrong(0, FILLING, .acquire, .monotonic) != null) continue;
        s.mount = .{ .path = path, .fs = fs };
        s.instance = newInstance();
        s.state.store(LIVE, .release);
        return;
    }
    return error.TooManyMounts;
}

pub const UnmountError = error{
    /// Nothing is mounted at the path.
    NotMounted,
    /// A call is using the filesystem right now, the filesystem says it
    /// is in use (`Fs.busy`: a file of it is open), or another filesystem
    /// is mounted below it.
    Busy,
};

/// Remove the mount at `path` (normalized), and return its filesystem for
/// the caller to take apart: nothing reaches it through the table any
/// more. Calls to `mount` and `unmount` must not be made at once (the
/// kernel's mount call holds a lock); calls walking paths may be. While
/// an unmount that turns out to be `Busy` asks the filesystem, paths below
/// the mount point go to the filesystem it is on, for that moment.
pub fn unmount(path: []const u8) UnmountError!Fs {
    var found: ?*Slot = null;
    for (&slots) |*s| {
        const m = pin(s) orelse continue;
        defer unpin(s);
        if (std.mem.eql(u8, m.path, path)) {
            found = s;
        } else if (m.path.len > path.len and within(m.path, path)) return error.Busy;
    }
    const s = found orelse return error.NotMounted;
    // No users, in the same step: no call is inside the filesystem, and
    // none can start.
    if (s.state.cmpxchgStrong(LIVE, FILLING, .acquire, .monotonic) != null) return error.Busy;
    const fs = s.mount.fs;
    if (fs.busy) |busy| {
        if (busy(fs.ctx)) {
            s.state.store(LIVE, .release);
            return error.Busy;
        }
    }
    s.state.store(0, .release);
    return fs;
}

/// Remove every mount: for tests.
pub fn unmountAll() void {
    slots = @splat(.{});
}

/// Remove every mount for a reboot or a power-off, after the syncs: each
/// filesystem is out of the table, so nothing reaches it while the
/// firmware ends the machine. The deepest first, the root last. A mount a
/// caller still holds stays where it is (its data is synced by the syncs)
/// and is counted in the answer. The filesystems are not taken apart:
/// there is nothing left to flush, and the machine is going down.
pub fn unmountForShutdown() usize {
    var paths: [MAX_MOUNTS][]const u8 = undefined;
    var n: usize = 0;
    for (&slots) |*s| {
        if (pin(s)) |m| {
            paths[n] = m.path;
            n += 1;
            unpin(s);
        }
    }
    // The deepest first: a parent is never unmounted below a child.
    var i: usize = 1;
    while (i < n) : (i += 1) {
        var j = i;
        while (j > 0 and depth(paths[j]) > depth(paths[j - 1])) : (j -= 1) {
            const t = paths[j];
            paths[j] = paths[j - 1];
            paths[j - 1] = t;
        }
    }
    var left: usize = 0;
    for (paths[0..n]) |p| {
        if (unmount(p)) |_| {} else |_| {
            left += 1;
        }
    }
    return left;
}

/// How deep a path is: its names, the root included.
fn depth(path: []const u8) usize {
    var d: usize = 0;
    for (path) |c| {
        if (c == '/') d += 1;
    }
    return d;
}

/// Whether `path` is `dir` or below it. Both normalized.
fn within(path: []const u8, dir: []const u8) bool {
    if (dir.len == 1) return true; // everything is below "/"
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// Where a path is: the mount (pinned until `done`) and the path inside
/// its filesystem (which starts with a slash; the mount point itself is
/// "/"). Small, since every call that takes a path keeps one in its frame.
const At = struct {
    slot: *Slot,
    rest: []const u8,

    fn fs(at: *const At) *const Fs {
        return &at.slot.mount.fs;
    }

    /// How much of a path the mount point takes: nothing for the root.
    fn skipped(at: *const At) usize {
        const p = at.slot.mount.path;
        return if (p.len == 1) 0 else p.len;
    }

    fn done(at: *const At) void {
        unpin(at.slot);
    }
};

/// The filesystem `path` belongs to: the one mounted at its longest
/// matching prefix.
fn resolve(path: []const u8) ?At {
    if (path.len == 0 or path[0] != '/') return null;
    var best: ?*Slot = null;
    var best_len: usize = 0;
    for (&slots) |*s| {
        const m = pin(s) orelse continue;
        if (within(path, m.path) and (best == null or m.path.len > best_len)) {
            if (best) |b| unpin(b);
            best = s;
            best_len = m.path.len;
        } else unpin(s);
    }
    const s = best orelse return null;
    // By pointer: a mount is large (all of a filesystem's functions), and
    // copies of the table would fill a kernel stack frame.
    const m = &s.mount;
    const rest = path[if (m.path.len == 1) 0 else m.path.len..];
    return .{ .slot = s, .rest = if (rest.len == 0) "/" else rest };
}

/// What `whatAt` found.
const Answer = struct {
    w: What = .{},
    /// The mount's change count when the walk began, if no change was in
    /// progress then: a handle in `w` may be used if it has not moved
    /// since (`lookup`).
    seen: ?u64 = null,
};

/// What `at.rest` names: from the cache of names as far as it has the
/// path, a name at a time, and from the filesystem for the rest (what it
/// says is kept, unless a change of a name began meanwhile). A link's
/// target is copied into `target` as far as it fits (its whole length in
/// `out.w.target_len`).
///
/// (Its frame, and `missed`'s, are under the filesystem's when it is
/// asked, the deepest place a path walk goes: both are kept small, the
/// walk's state in a `Walk`, the looking in the cache in `walkCached`.)
fn whatAt(at: *const At, target: []u8, out: *Answer) void {
    out.* = .{};
    if (at.rest.len == 1) {
        out.w.kind = .directory; // the filesystem's root
        return;
    }
    var walk: Walk = .{ .parent = at.slot.instance, .start = 1, .seen = at.slot.gen.load(.acquire) };
    if (names == null or at.slot.changing.load(.acquire) != 0) return whatIn(at.fs(), at.rest, &out.w, target);
    out.seen = walk.seen;
    while (true) switch (walkCached(at, target, &walk, out)) {
        .done => return,
        .miss => if (!missed(at, target, &walk, out)) return,
        .whole => return whatIn(at.fs(), at.rest, &out.w, target),
    };
}

/// Where a walk through the cache is: the directory's entry, where the
/// next name starts in the path, and the mount's change count it began
/// with.
const Walk = struct { parent: u64, start: usize, seen: u64 };

/// What `walkCached` came to: the answer is in `out`; the next name is
/// not in the cache (`missed`); or the whole path is the filesystem's to
/// say.
const Step = enum { done, miss, whole };

/// The names of `at.rest` from `walk.start` on, as far as the cache has
/// them.
noinline fn walkCached(at: *const At, target: []u8, walk: *Walk, out: *Answer) Step {
    const nc = names.?;
    const rest = at.rest;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, rest, walk.start, '/') orelse rest.len;
        const last = end == rest.len;
        const info = nc.find(nc.ctx, walk.parent, rest[walk.start..end], at.fs().fold_case, if (last) target else &.{}) orelse return .miss;
        if (last) {
            // A link kept without its target, which is wanted now: asked
            // again, and kept with it.
            if (info.kind == .symlink and info.target_len == null and target.len != 0) return .miss;
            out.w = .{ .kind = info.kind, .handle = info.handle, .fifo = info.fifo, .target_len = info.target_len orelse 0 };
            return .done;
        }
        switch (info.kind) {
            .directory => {
                walk.parent = info.id;
                walk.start = end + 1;
            },
            // Nothing on the way: nothing at the end.
            .none => {
                out.w = .{ .kind = .none };
                return .done;
            },
            // A file on the way: the filesystem says what the whole path
            // is (`ENOTDIR` is the caller's).
            else => return .whole,
        }
    }
}

/// For `whatAt`: the name at `walk.start` of `at.rest` was not in the
/// cache (or not all of it). What its filesystem says of the path up to
/// it is kept, and the walk goes on past it (true), or the answer is in
/// `out` (false).
noinline fn missed(at: *const At, target: []u8, walk: *Walk, out: *Answer) bool {
    const end = std.mem.indexOfScalarPos(u8, at.rest, walk.start, '/') orelse at.rest.len;
    const last = end == at.rest.len;
    const t = if (last) target else target[0..0];
    whatIn(at.fs(), at.rest[0..end], &out.w, t);
    const id = keep(at, walk, end, t, &out.w);
    if (last) return false;
    switch (out.w.kind) {
        .directory => if (id) |i| {
            walk.parent = i;
            walk.start = end + 1;
            return true;
        },
        .none => return false,
        else => {},
    }
    // A file on the way, what could not be read, or a directory not kept.
    whatIn(at.fs(), at.rest, &out.w, target);
    return false;
}

/// What `missed` found of the name ending at `end`, kept in the cache;
/// its entry's id, or null.
noinline fn keep(at: *const At, walk: *const Walk, end: usize, target: []u8, w: *const What) ?u64 {
    const nc = names.?;
    const name = at.rest[walk.start..end];
    const whole = w.kind == .symlink and target.len != 0 and w.target_len <= target.len;
    const found: names_core.Found = .{ .kind = w.kind, .handle = w.handle, .fifo = w.fifo, .target = if (whole) target[0..w.target_len] else null };
    return nc.insert(nc.ctx, walk.parent, name, at.fs().fold_case, &found, &at.slot.gen, walk.seen);
}

/// What `path` names, for a caller that would otherwise ask whether it is
/// a link, a FIFO, a file and a directory in turn (`syscall.named`): the
/// kind (a mount point, and what leads to one, are directories) and a
/// FIFO's number.
pub const Kind = struct {
    kind: names_core.Kind,
    fifo: u64 = 0,
    /// A mount lies below it: it is a directory if it is nothing else.
    mount_below: bool = false,
};

pub fn kindOf(path: []const u8) Kind {
    const at = resolve(path) orelse return .{ .kind = .none };
    defer at.done();
    var a: Answer = undefined;
    whatAt(&at, &.{}, &a);
    return .{ .kind = a.w.kind, .fifo = a.w.fifo, .mount_below = mountBelow(path) };
}

/// Look up the file at `path`. Returns null if there is none (or it is a
/// directory, or nothing is mounted). The node holds the file until it is
/// given to `release`.
pub fn lookup(path: []const u8) ?Node {
    return switch (lookupFile(path, null)) {
        .node => |n| n,
        else => null,
    };
}

/// What `statFile` found.
pub const FileFound = union(enum) {
    /// Nothing, or not a file.
    none,
    /// Its metadata, in the caller's `FileMeta`.
    meta,
    /// Its node, to be released.
    node: Node,
};

/// What `stat` needs of the file at `path`, in one walk: its metadata by
/// the handle the cache of names kept, from its filesystem with no node
/// made (`Fs.file_meta`), into `out`; else its node, as `lookup` gives it.
pub fn statFile(path: []const u8, out: *FileMeta) FileFound {
    return lookupFile(path, out);
}

/// `lookup`, or with `meta` `statFile`.
fn lookupFile(path: []const u8, meta: ?*FileMeta) FileFound {
    const at = resolve(path) orelse return .none;
    defer at.done();
    if (names == null) return nodeFound(at.fs().lookup(at.fs().ctx, at.rest));
    var a: Answer = undefined;
    whatAt(&at, &.{}, &a);
    switch (a.w.kind) {
        .file => {},
        .unknown => return nodeFound(at.fs().lookup(at.fs().ctx, at.rest)),
        else => return .none,
    }
    if (a.w.handle != 0 and a.seen != null) {
        if (meta) |out| if (at.fs().file_meta) |f| {
            // (As `nodeByHandle`: the handle may be another file's after
            // a change.)
            if (f(at.fs().ctx, a.w.handle, out) and at.slot.changing.load(.acquire) == 0 and at.slot.gen.load(.acquire) == a.seen.?) return .meta;
        };
        if (at.fs().node_of != null) if (nodeByHandle(&at, &a)) |node| return .{ .node = node };
    }
    return nodeFound(at.fs().lookup(at.fs().ctx, at.rest));
}

fn nodeFound(n: ?Node) FileFound {
    return if (n) |node| .{ .node = node } else .none;
}


/// The node of the file `a` found, by its handle; null if it is not a file
/// any more, or a change of a name began since the walk did (the handle
/// may be another file's after one).
noinline fn nodeByHandle(at: *const At, a: *const Answer) ?Node {
    const node = at.fs().node_of.?(at.fs().ctx, a.w.handle, at.rest) orelse return null;
    if (at.slot.changing.load(.acquire) == 0 and at.slot.gen.load(.acquire) == a.seen.?) return node;
    release(&node);
    return null;
}

/// Whether a mount lies below `path` (not at it).
fn mountBelow(path: []const u8) bool {
    for (&slots) |*s| {
        const m = pin(s) orelse continue;
        defer unpin(s);
        if (m.path.len > path.len and within(m.path, path)) return true;
    }
    return false;
}

/// A change of names in the mount of `at` begins: walks keep nothing
/// they find from now until it ends, and what they found before is not
/// kept either.
fn beginChange(at: *const At) void {
    _ = at.slot.changing.fetchAdd(1, .seq_cst);
    _ = at.slot.gen.fetchAdd(1, .seq_cst);
}

/// The change ends: the entry of `at.rest`, whose name it changed, is
/// removed (and with a directory's, everything below it).
fn endChange(at: *const At) void {
    forget(at, at.rest);
    _ = at.slot.changing.fetchSub(1, .seq_cst);
}

/// The entry kept for `rest` (a path in the filesystem of `at`), if the
/// cache has it: found by the names before it, as a walk finds it; if
/// one of them is not kept, neither is it.
fn forget(at: *const At, rest: []const u8) void {
    const nc = names orelse return;
    if (rest.len <= 1) return;
    var parent = at.slot.instance;
    var start: usize = 1;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, rest, start, '/') orelse rest.len;
        const name = rest[start..end];
        if (end == rest.len) return nc.remove(nc.ctx, parent, name, at.fs().fold_case);
        const info = nc.find(nc.ctx, parent, name, at.fs().fold_case, &.{}) orelse return;
        if (info.kind != .directory) return;
        parent = info.id;
        start = end + 1;
    }
}

/// Let go of a node from `lookup` or `create`.
pub fn release(node: *const Node) void {
    if (node.ops.release) |f| f(node);
}

/// A second holder of the file behind `node`, to be released as well.
pub fn retain(node: *const Node) void {
    if (node.ops.retain) |f| f(node);
}

/// Whether the file can go away while it is in use (and so is counted).
pub fn isCounted(node: *const Node) bool {
    return node.ops.release != null;
}

/// The size of the file now.
pub fn sizeOf(node: *const Node) u64 {
    return if (node.ops.size) |f| f(node) else node.size;
}

/// Whether the node's filesystem can write it.
pub fn isWritable(node: *const Node) bool {
    return node.ops.write != null;
}

/// Write `data` to the file at `offset`: see `Ops.write`.
pub fn write(node: *const Node, offset: u64, data: []const u8) Error!usize {
    const f = node.ops.write orelse return error.ReadOnly;
    return f(node, offset, data);
}

/// `fsync` and `fdatasync` of a file: see `Ops.sync`.
pub fn sync(node: *const Node, data_only: bool) Error!void {
    const f = node.ops.sync orelse return;
    return f(node, data_only);
}

/// Make the file exactly `size` bytes.
pub fn truncate(node: *const Node, size: u64) Error!void {
    const f = node.ops.truncate orelse return error.ReadOnly;
    return f(node, size);
}

/// Whether `path` is a mount point or has one below it: such a directory
/// stays where and what it is.
fn holdsMount(path: []const u8) bool {
    for (&slots) |*s| {
        const m = pin(s) orelse continue;
        defer unpin(s);
        if (m.path.len > 1 and within(m.path, path)) return true;
    }
    return false;
}

/// Whether a filesystem is mounted at `path` itself.
pub fn isMountPoint(path: []const u8) bool {
    for (&slots) |*s| {
        const m = pin(s) orelse continue;
        defer unpin(s);
        if (std.mem.eql(u8, m.path, path)) return true;
    }
    return false;
}

/// Whether the filesystem `path` belongs to can be changed.
pub fn isWritablePath(path: []const u8) bool {
    const at = resolve(path) orelse return false;
    defer at.done();
    return at.fs().create != null;
}

/// Make an empty file at `path`; `error.Exists` if anything is there.
/// The node is to be released like one from `lookup`.
pub fn create(path: []const u8) Error!Node {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    const f = at.fs().create orelse return error.ReadOnly;
    if (at.rest.len == 1) return error.Exists; // a mount point is a directory
    beginChange(&at);
    defer endChange(&at);
    return f(at.fs().ctx, at.rest);
}

/// Make the directory `path`, in the filesystem it falls in.
pub fn mkdir(path: []const u8) Error!void {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    if (at.rest.len == 1 or isDirectory(path)) return error.Exists;
    const f = at.fs().mkdir orelse return error.ReadOnly;
    beginChange(&at);
    defer endChange(&at);
    return f(at.fs().ctx, at.rest);
}

/// Remove the file at `path`.
pub fn unlink(path: []const u8) Error!void {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    if (holdsMount(path)) return error.IsDirectory;
    const f = at.fs().unlink orelse return if (lookupExists(path) or isLink(path)) error.ReadOnly else if (isDirectory(path)) error.IsDirectory else error.NotFound;
    beginChange(&at);
    defer endChange(&at);
    return f(at.fs().ctx, at.rest);
}

/// Remove the empty directory at `path`.
pub fn rmdir(path: []const u8) Error!void {
    const at = resolve(path) orelse return error.NotFound;
    defer at.done();
    if (holdsMount(path)) return error.Busy;
    const f = at.fs().rmdir orelse return if (isDirectory(path)) error.ReadOnly else if (lookupExists(path)) error.NotDirectory else error.NotFound;
    beginChange(&at);
    defer endChange(&at);
    return f(at.fs().ctx, at.rest);
}

/// Give what is at `old` the name `new`, within one filesystem.
pub fn rename(old: []const u8, new: []const u8) Error!void {
    const from = resolve(old) orelse return error.NotFound;
    defer from.done();
    const to = resolve(new) orelse return error.NotFound;
    defer to.done();
    if (holdsMount(old) or holdsMount(new)) return error.Busy;
    if (from.fs().ctx != to.fs().ctx or from.skipped() != to.skipped()) return error.CrossDevice;
    const f = from.fs().rename orelse return if (lookupExists(old) or isDirectory(old) or isLink(old)) error.ReadOnly else error.NotFound;
    beginChange(&from);
    defer endChange(&from);
    if (to.slot != from.slot) beginChange(&to);
    defer if (to.slot != from.slot) endChange(&to) else forget(&to, to.rest);
    return f(from.fs().ctx, from.rest, to.rest);
}

fn lookupExists(path: []const u8) bool {
    const node = lookup(path) orelse return false;
    release(&node);
    return true;
}

/// Whether `path` is a directory: a mount point, something a mount point
/// is below, or what its filesystem says is one.
pub fn isDirectory(path: []const u8) bool {
    const at = resolve(path) orelse return false;
    defer at.done();
    if (at.rest.len == 1) return true; // the root of a filesystem
    if (mountBelow(path)) return true;
    if (names == null) {
        const is_dir = at.fs().is_dir orelse return false;
        return is_dir(at.fs().ctx, at.rest);
    }
    var a: Answer = undefined;
    whatAt(&at, &.{}, &a);
    return a.w.kind == .directory;
}

/// The name mount `m` (pinned) puts into the directory `dir`: the part of
/// its path right after `dir`, whether the mount point is that or lies
/// further down. Null if it is not below `dir`.
fn mountNameIn(m: *const Mount, dir: []const u8) ?[]const u8 {
    if (m.path.len <= dir.len or !within(m.path, dir)) return null;
    const rest = m.path[(if (dir.len == 1) 1 else dir.len + 1)..];
    return rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
}

/// Set in a listing's cookie once the filesystem's own entries are done
/// and the mount points directly in the directory follow.
const MOUNTS_PHASE: u64 = 1 << 63;

/// The next entry of the directory `dir`: see `Fs.next`. After the
/// filesystem's own entries come the directories that mounts put into
/// `dir` (a mount point, or the way to one) and that the filesystem does
/// not have itself. Start with `cookie` 0.
pub fn next(dir: []const u8, cookie: *u64, name_buf: []u8) ?DirEntry {
    const at = resolve(dir) orelse return null;
    defer at.done();
    if (cookie.* & MOUNTS_PHASE == 0) {
        if (at.fs().next) |next_fn| {
            if (next_fn(at.fs().ctx, at.rest, cookie, name_buf)) |entry| return entry;
        }
        cookie.* = MOUNTS_PHASE;
    }
    return nextMount(&at, dir, cookie, name_buf);
}

/// `next` once the filesystem's own entries are done: the mount points.
/// A function of its own, so that its frame is not under the
/// filesystem's (which can be deep: one on a disk reads it).
noinline fn nextMount(at: *const At, dir: []const u8, cookie: *u64, name_buf: []u8) ?DirEntry {
    var index: usize = @intCast(cookie.* & ~MOUNTS_PHASE);
    while (index < slots.len) : (index += 1) {
        const s = &slots[index];
        const m = pin(s) orelse continue;
        defer unpin(s);
        const name = mountNameIn(m, dir) orelse continue;
        if (name.len > name_buf.len) continue;
        // Once only: not if a mount earlier in the table gives the same
        // name, nor if the filesystem has listed a directory of that name.
        var seen = false;
        for (slots[0..index]) |*e| {
            const other = pin(e) orelse continue;
            defer unpin(e);
            if (mountNameIn(other, dir)) |n| seen = seen or std.mem.eql(u8, n, name);
        }
        if (seen) continue;
        if (at.fs().is_dir) |is_dir| {
            const end = @intFromPtr(name.ptr) + name.len - @intFromPtr(m.path.ptr);
            if (is_dir(at.fs().ctx, m.path[at.skipped()..end])) continue;
        }
        @memcpy(name_buf[0..name.len], name);
        cookie.* = MOUNTS_PHASE | (index + 1);
        return .{ .name = name_buf[0..name.len], .kind = .directory };
    }
    cookie.* = MOUNTS_PHASE | slots.len;
    return null;
}

/// What the symbolic link at `path` (normalized; links before its last
/// part already followed) points to, or null if it is not one.
pub fn readLink(path: []const u8, buf: []u8) ?usize {
    const at = resolve(path) orelse return null;
    defer at.done();
    if (at.rest.len == 1) return null; // a mount point is a directory
    if (names == null or at.fs().what == null and at.fs().readlink == null) {
        const f = at.fs().readlink orelse return null;
        return f(at.fs().ctx, at.rest, buf);
    }
    var a: Answer = undefined;
    whatAt(&at, buf, &a);
    return if (a.w.kind == .symlink) a.w.target_len else null;
}

/// Whether `path` is a symbolic link.
pub fn isLink(path: []const u8) bool {
    return readLink(path, &.{}) != null;
}

/// Most links one path may go through, as on Linux (`ELOOP` beyond).
pub const MAX_LINKS = 40;

/// Follow the symbolic links in the normalized path `path`, in every part
/// of it, the last too unless `follow_last` is false. The result, also
/// normalized, is in `out`; `scratch` is space of the same size to work
/// in. A link's target is taken relative to the directory the link is
/// in, unless it is absolute.
///
/// Paths are made plain before links are followed (`normalize`), so ".."
/// after a link goes back to where the link is, not up from where it
/// points: Linux does the latter. Programs rarely notice.
///
/// `error.Loop` after `MAX_LINKS` links, `error.NameTooLong` if the result
/// does not fit.
pub fn followLinks(out: []u8, scratch: []u8, path: []const u8, follow_last: bool) (Error || error{Loop})![]const u8 {
    return followLinksChecked(out, scratch, path, follow_last, null);
}

/// What a path walk may go through: `allows(ctx, path)` for each part's
/// path as it is reached, and the path it comes to (a process's view,
/// `view.zig`); `error.NotFound` for one it may not.
pub const Allowed = struct {
    ctx: *const anyopaque,
    allows: *const fn (ctx: *const anyopaque, path: []const u8) bool,
};

/// `followLinks`, asking `allowed` (if given) about every part of the path
/// before it looks at it, the parts a link leads to included.
pub fn followLinksChecked(out: []u8, scratch: []u8, path: []const u8, follow_last: bool, allowed: ?Allowed) (Error || error{Loop})![]const u8 {
    if (out.len < path.len) return error.NameTooLong;
    @memcpy(out[0..path.len], path);
    var len = path.len;
    var hops: usize = 0;
    // Each pass looks at the parts of the path from the first on, and
    // starts again after replacing a link with its target.
    outer: while (true) {
        var end: usize = 1;
        while (end < len) {
            // The next part ends at the next slash or at the end.
            end = (std.mem.indexOfScalarPos(u8, out[0..len], end, '/') orelse len);
            const last = end == len;
            if (allowed) |a| if (!a.allows(a.ctx, out[0..end])) return error.NotFound;
            if (last and !follow_last) break;
            // The target, read into the start of `scratch`.
            const target_len = readLink(out[0..end], scratch) orelse {
                end += 1;
                continue;
            };
            hops += 1;
            if (hops > MAX_LINKS) return error.Loop;
            len = try spliceTarget(out, scratch, end, len, target_len);
            continue :outer;
        }
        return out[0..len];
    }
}

/// For `followLinksChecked`: the link that is `out[0..end]` of the path
/// `out[0..len]` replaced by its target (the first `target_len` bytes of
/// `scratch`), the rest of the path after it, made plain again in `out`;
/// the new length. Its own function, not inlined: its temporaries stay
/// out of the frame that is on the stack while a link is read, which for
/// a filesystem on a disk is the deepest the kernel's stack goes.
noinline fn spliceTarget(out: []u8, scratch: []u8, end: usize, len: usize, target_len: usize) Error!usize {
    const dir_end = std.mem.lastIndexOfScalar(u8, out[0..end], '/').?;
    const base = if (dir_end == 0) "/" else out[0..dir_end];
    const rest = out[end..len];
    if (target_len + rest.len > scratch.len) return error.NameTooLong;
    const target = scratch[0..target_len];
    @memcpy(scratch[target.len..][0..rest.len], rest);
    const joined = scratch[0 .. target.len + rest.len];
    // `normalize` writes `out` while reading `base` from it: the base is
    // copied first, behind the joined path.
    if (joined.len + base.len > scratch.len) return error.NameTooLong;
    @memcpy(scratch[joined.len..][0..base.len], base);
    const plain = try normalize(out, scratch[joined.len..][0..base.len], if (joined.len == 0) "." else joined);
    return plain.len;
}

/// Make an absolute, normalized path of `path` in `out`: relative to the
/// directory `base` (itself normalized) unless it starts with a slash,
/// with "." and empty parts dropped and ".." taking the part before it
/// away (at the root it does nothing). The result has no slash at its
/// end; the root is "/".
///
/// `error.NotFound` for an empty path, as Linux has it;
/// `error.NameTooLong` if the result does not fit `out` or a part is
/// longer than `NAME_MAX`.
pub fn normalize(out: []u8, base: []const u8, path: []const u8) Error![]const u8 {
    if (path.len == 0) return error.NotFound;
    var len: usize = 0;
    if (path[0] != '/' and base.len > 1) {
        if (base.len > out.len) return error.NameTooLong;
        @memcpy(out[0..base.len], base);
        len = base.len;
    }
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            len = std.mem.lastIndexOfScalar(u8, out[0..len], '/') orelse 0;
            continue;
        }
        if (part.len > NAME_MAX or len + 1 + part.len > out.len) return error.NameTooLong;
        out[len] = '/';
        @memcpy(out[len + 1 ..][0..part.len], part);
        len += 1 + part.len;
    }
    if (len == 0) {
        if (out.len == 0) return error.NameTooLong;
        out[0] = '/';
        len = 1;
    }
    return out[0..len];
}

/// Read up to `buf.len` bytes from `node` starting at `offset`. Returns the
/// number of bytes read, or 0 if `offset` is at or beyond the end of the file.
pub fn read(node: *const Node, offset: u64, buf: []u8) usize {
    return node.ops.read(node, offset, buf);
}

/// `read`, with the error of a file whose reads can fail (`error.Io`).
pub fn readChecked(node: *const Node, offset: u64, buf: []u8) Error!usize {
    const f = node.ops.read_checked orelse return node.ops.read(node, offset, buf);
    return f(node, offset, buf);
}

/// What a read straight into user memory did (`Ops.read_user`).
pub const UserRead = struct { n: usize, stopped: bool = false };

/// `Ops.read_user`: up to `len` bytes from `offset` into user memory at
/// `addr` without a buffer between, stopped at a page that would fault;
/// for a file that cannot, stopped at once.
pub fn readUser(node: *const Node, offset: u64, addr: u64, len: usize) Error!UserRead {
    const f = node.ops.read_user orelse return .{ .n = 0, .stopped = true };
    return f(node, offset, addr, len);
}

/// The root filesystem as it is now, for a caller that lays another over
/// a directory of it (`fs/subtree.zig`) and knows it stays: the kernel's
/// own, at boot. Null before there is one.
pub fn rootFs() ?Fs {
    for (&slots) |*s| {
        const m = pin(s) orelse continue;
        defer unpin(s);
        if (m.path.len == 1) return m.fs;
    }
    return null;
}

/// The filesystem mounted at `path` itself, for a caller that knows it
/// stays (`rootFs`).
pub fn fsMountedAt(path: []const u8) ?Fs {
    for (&slots) |*s| {
        const m = pin(s) orelse continue;
        defer unpin(s);
        if (std.mem.eql(u8, m.path, path)) return m.fs;
    }
    return null;
}
