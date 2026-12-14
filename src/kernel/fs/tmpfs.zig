//! The filesystems in memory: `ramfs.zig` with pages for its blocks and
//! a lock around it, one for each mount. The kernel mounts one at `/tmp`
//! at boot (`init`) and another at `/dev/shm` (`initShm`), which stay;
//! `mount -t tmpfs` makes another for each call (`mountAt`: an
//! `Instance`, with its own entries, lock and limits, in the caller's
//! mount table), and it is taken apart, its
//! pages and entries given back, once its mount is gone: by `umount2`
//! (`unmountAt`) or, where it left its last table with something still
//! holding it or with the view that mounted it, by the VFS
//! (`vfs.reapGone`, through `gone`). Two mounts never share a file: what
//! one view writes into its own is in no other's.
//!
//! Its options are Linux's (`tmpfs_options.zig`): `size=` or
//! `nr_blocks=` for the most its files hold, `nr_inodes=` for the most
//! entries, `mode=`, `uid=` and `gid=` for its own directory. Without
//! `size=` it may hold half of the machine's memory and as many entries
//! as half its pages, as Linux's by default; with `size=0` there is no
//! limit, as there. A write past the limit is `ENOSPC`, and so is a
//! name made past `nr_inodes=`. What every mount holds is the machine's
//! memory, taken from the page allocator as the boot one's is.
//!
//! A file open, or mapped, keeps its mount from being taken apart
//! (`Instance.open`, `vfs.Fs.busy`): `umount2` says `EBUSY`, and a
//! detached mount waits for the last of them (`vfs.askReap`).
//!
//! The lock is a spinlock (rank `memory_object`): what is done under it
//! allocates and copies within the kernel and never waits, and a page
//! fault of a mapping of a file here takes it. A file's blocks are pages
//! of the page allocator: a shared mapping maps them themselves (one
//! more owner each, `pmm.share`), so a block freed by the file stays
//! while a mapping has it.
//!
//! What it holds is not charged to any process (`docs/todo.md`,
//! "A process charged for the kernel memory it causes").

const std = @import("std");

const heap = @import("../heap.zig");
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const pmm = @import("../pmm.zig");
const ramfs = @import("ramfs.zig");
const vfs = @import("../vfs.zig");
const clock = @import("../clock.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;
const blockfs = @import("blockfs.zig");
pub const options = @import("tmpfs_options.zig");

/// The wall clock, for files' times.
fn now() i64 {
    return @intCast(clock.wallNanos());
}

const PageBlocks = struct {
    /// A page for a block of a file (contents undefined).
    pub fn alloc() ?*[ramfs.BLOCK]u8 {
        const phys = pmm.alloc() orelse return null;
        return @ptrCast(pmm.physToVirt(phys));
    }

    /// Give up the file's hold on a block.
    pub fn free(block: *[ramfs.BLOCK]u8) void {
        // One owner less: a shared mapping may have it still.
        pmm.release(pmm.virtToPhys(@intFromPtr(block)));
    }
};

const Fs = ramfs.RamFs(PageBlocks);

/// One filesystem in memory: the boot's, or one a `mount -t tmpfs` made.
const Instance = struct {
    /// A spinlock, not a mutex: a page fault of a shared mapping of a
    /// file here takes it (under the address-space lock), and nothing
    /// done under it sleeps (it allocates and copies within the kernel).
    /// The rank of a memory object's lock, which it is to a mapping; the
    /// two never nest, nor do two instances'.
    lock: SpinLock = .{ .rank = .memory_object },
    fs: Fs,
    /// Its files' operations: a copy of `file_ops` of its own, by whose
    /// place a node says which instance it is of (`instanceOf`).
    ops: vfs.Ops = file_ops,
    /// The holds of its files by nodes (`lookup`, `create`, `retain`,
    /// each given up by `release`): open files and mappings. Not taken
    /// apart while there is one (`busy`).
    open: std.atomic.Value(usize) = .init(0),
    /// The most entries it holds (`nr_inodes=`, its own directory
    /// counted); 0: any number.
    inodes_max: u64 = 0,
    /// Where `mountAt` mounted it: the heap's, the mount's path in the
    /// VFS. Empty for the boot's.
    path: []u8 = &.{},

    /// Whether one more entry may be made (`nr_inodes=`). The lock held.
    fn room(in: *const Instance) bool {
        return in.inodes_max == 0 or in.fs.entries.items.len + 1 < in.inodes_max;
    }
};

/// The one the kernel mounts at `/tmp` (`init`).
var boot: Instance = undefined;
/// The one the kernel mounts at `/dev/shm` (`initShm`), where `shm_open`
/// makes its files.
var shm: Instance = undefined;

fn instance(ctx: *anyopaque) *Instance {
    return @ptrCast(@alignCast(ctx));
}

/// The instance the file of `node` is in: the one whose copy of the
/// operations the node has.
fn instanceOf(node: *const vfs.Node) *Instance {
    const in: *const Instance = @fieldParentPtr("ops", node.ops);
    return @constCast(in);
}

const file_ops = vfs.Ops{
    .read = read,
    .write = write,
    .truncate = truncate,
    .size = size,
    .retain = retain,
    .release = release,
    .meta = meta,
    .set_times = setTimes,
    .map_page = mapPage,
    .hold_map = holdMap,
    .set_mode = setNodeMode,
    .set_owner = setNodeOwner,
};

fn setNodeOwner(node: *const vfs.Node, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.Error!void {
    const in = instanceOf(node);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const f = fileOf(node);
    if (uid) |u| f.uid = u;
    if (gid) |g| f.gid = g;
    if (clear_setid) f.mode = ramfs.withoutSetid(f.mode);
    f.ctime = now();
}

fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
    const in = instance(ctx);
    if (path.len == 1) return .{ in.fs.root_uid, in.fs.root_gid }; // the mount's own directory
    const held = in.lock.acquire();
    defer in.lock.release(held);
    return in.fs.ownerOf(path);
}

fn setOwner(ctx: *anyopaque, at: *const vfs.Name, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const path = try pathOf(in, at);
    defer done(path);
    in.fs.setOwner(path, uid, gid, clear_setid) catch |e| return toVfs(e);
    if (in.fs.fileAt(path)) |f| f.ctime = now();
}

fn setNodeMode(node: *const vfs.Node, mode: u16) vfs.Error!void {
    const in = instanceOf(node);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const f = fileOf(node);
    f.mode = mode & 0o7777;
    f.ctime = now();
}

/// Room for `n` entries in `/tmp`'s table. The table keeps the room it
/// grows to while it has entries, and gives it back with its last one
/// (`ramfs`'s `trim`); this keeps room for a program that will make
/// files, for tests that measure memory around them.
pub fn reserve(n: usize) error{OutOfMemory}!void {
    const in = &boot;
    const held = in.lock.acquire();
    defer in.lock.release(held);
    try in.fs.entries.ensureTotalCapacity(heap.allocator, n);
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    const in = instance(ctx);
    if (path.len == 1) return in.fs.root_mode; // the mount's own directory (`/tmp`: anyone, sticky)
    const held = in.lock.acquire();
    defer in.lock.release(held);
    return in.fs.modeOf(path);
}

fn setMode(ctx: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const path = try pathOf(in, at);
    defer done(path);
    in.fs.setMode(path, mode) catch |e| return toVfs(e);
    if (in.fs.fileAt(path)) |f| f.ctime = now();
}

/// The block at `offset` of the file, as a page for a shared mapping:
/// made (zeroed) where there is none, with one more owner for the
/// mapping. Past the end (rounded up to a page): `error.PastEnd`.
fn mapPage(node: *const vfs.Node, offset: u64) vfs.MapError!u64 {
    const in = instanceOf(node);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const f = fileOf(node);
    if (offset >= std.mem.alignForward(u64, f.size, ramfs.BLOCK)) return error.PastEnd;
    const block = in.fs.blockAt(f, @intCast(offset / ramfs.BLOCK)) catch return error.OutOfMemory;
    const phys = pmm.virtToPhys(@intFromPtr(block));
    if (!pmm.share(phys)) return error.OutOfMemory;
    return phys;
}

/// A mapping's region holds the file as an open file does.
fn holdMap(node: *const vfs.Node, take: bool, _: bool) void {
    if (take) retain(node) else release(node);
}

/// The boot's filesystem, empty, to be mounted. Call once.
pub fn init() vfs.Fs {
    const t = now();
    boot = .{ .fs = .{ .gpa = heap.allocator, .blocks_max = pmm.totalPages() / 2, .root_times = .{ .atime = t, .mtime = t, .ctime = t } } };
    return fsOf(&boot);
}

/// The filesystem of POSIX shared memory, empty, to be mounted at
/// `/dev/shm`: one of its own, with Linux's defaults for a `tmpfs` (half
/// of the machine's memory, as many entries as half its pages, mode
/// 1777, root's). Call once.
pub fn initShm() vfs.Fs {
    const t = now();
    const half = pmm.totalPages() / 2;
    shm = .{
        .fs = .{ .gpa = heap.allocator, .blocks_max = half, .root_times = .{ .atime = t, .mtime = t, .ctime = t }, .root_mode = 0o1777 },
        .inodes_max = half,
    };
    return fsOf(&shm);
}

/// The filesystem of the instance `in`, for the VFS.
fn fsOf(in: *Instance) vfs.Fs {
    return .{
        .ctx = @ptrCast(in),
        .kind = "tmpfs",
        .lookup = lookup,
        .is_dir = isDirectory,
        .next = next,
        .create = create,
        .create_as = createAs,
        .mkdir = mkdir,
        .unlink = unlink,
        .rmdir = rmdir,
        .rename = rename,
        .fifo_at = fifoAt,
        .mkfifo = mkfifo,
        .readlink = readLink,
        .link_of = linkOf,
        .symlink = symlink,
        .link = link,
        .mode_of = modeOf,
        .set_mode = setMode,
        .owner_of = ownerOf,
        .set_owner = setOwner,
        .meta_of = metaOf,
        .meta_at = metaAt,
        .set_times = setTimesAt,
        .what = what,
        .what_in = whatIn,
        .busy = busy,
        .statfs = statFs,
        .root = ramfs.ROOT,
        // An entry's number is its own for good, and a rename keeps it.
        .dirs_last = true,
    };
}

/// Blocks in use, for tests.
pub fn blocksUsed() usize {
    const in = &boot;
    const held = in.lock.acquire();
    defer in.lock.release(held);
    return in.fs.blocks_used;
}

fn nodeOf(in: *const Instance, file: *Fs.File) vfs.Node {
    return .{ .size = file.size, .ctx = @intFromPtr(file), .ops = &in.ops, .ino = file.ino };
}

fn fileOf(node: *const vfs.Node) *Fs.File {
    return @ptrFromInt(node.ctx);
}

fn toVfs(e: ramfs.Error) vfs.Error {
    return switch (e) {
        error.NotFound => error.NotFound,
        error.NotDirectory => error.NotDirectory,
        error.IsDirectory => error.IsDirectory,
        error.Exists => error.Exists,
        error.NotEmpty => error.NotEmpty,
        error.NoSpace => error.NoSpace,
        error.Invalid => error.Invalid,
        error.TooLarge => error.TooLarge,
        // (Only `pathIn` says it, which `toChange` is for.)
        error.Stale => error.NotFound,
    };
}

/// `toVfs` of what `pathIn` says: `error.Stale` stays.
fn toChange(e: ramfs.Error) vfs.ChangeError {
    return if (e == error.Stale) error.Stale else toVfs(e);
}

fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const f = in.fs.open(path) catch return null;
    _ = in.open.fetchAdd(1, .seq_cst);
    return nodeOf(in, f);
}

/// `vfs.Fs.what`: what `path` names, in one turn at the lock. No handle:
/// a file's node is `lookup`'s (a file's place in memory is no handle,
/// as it may be freed).
fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    out.* = .{ .kind = .none };
    const info = in.fs.info(path) orelse return;
    // Its entry's number: never another's, and a rename keeps it.
    defer out.handle = in.fs.handleAt(path);
    switch (info.kind) {
        .file => out.kind = .file,
        .directory => out.kind = .directory,
        .fifo => out.* = .{ .kind = .fifo, .fifo = in.fs.fifoAt(path) orelse 0 },
        .symlink => {
            const t = in.fs.readlink(path) orelse "";
            const n = @min(t.len, target.len);
            @memcpy(target[0..n], t[0..n]);
            out.* = .{ .kind = .symlink, .target_len = t.len };
        },
    }
}

/// `vfs.Fs.what_in`: what `name` in the directory whose handle is `dir`,
/// the directory found by its handle and the name looked for in it, not
/// walked to by its path (where the VFS asks by a handle: a walk from a
/// held directory, the working directory).
fn whatIn(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    out.* = .{ .kind = .none };
    const found = in.fs.foundIn(dir, name) orelse return;
    // Its entry's number: never another's, and a rename keeps it.
    defer out.handle = found.handle;
    switch (found.kind) {
        .file => out.kind = .file,
        .directory => out.kind = .directory,
        .fifo => out.* = .{ .kind = .fifo, .fifo = found.fifo },
        .symlink => {
            const t = found.link orelse "";
            const n = @min(t.len, target.len);
            @memcpy(target[0..n], t[0..n]);
            out.* = .{ .kind = .symlink, .target_len = t.len };
        },
    }
}

fn isDirectory(ctx: *anyopaque, path: []const u8) bool {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const info = in.fs.info(path) orelse return false;
    return info.kind == .directory;
}

fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const entry = in.fs.next(dir, cookie, name_buf) orelse return null;
    return .{ .name = entry.name, .kind = switch (entry.kind) {
        .directory => .directory,
        .file => .file,
        .fifo => .fifo,
        .symlink => .symlink,
    }, .ino = if (entry.file) |f| f.ino else 0 }; // a file's, as `stat` gives it (`nodeOf`)
}

/// The path of the name `at` (`ramfs`'s `pathIn`: the filesystem keeps
/// its entries by path), in memory of its own, to be given to `done`;
/// the lock held. `error.Stale` if the name is not what the caller found.
fn pathOf(in: *Instance, at: *const vfs.Name) vfs.ChangeError![]u8 {
    return in.fs.pathIn(at.dir, at.name, at.was) catch |e| toChange(e);
}

fn done(path: []u8) void {
    heap.allocator.free(path);
}

fn create(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
    return createWith(ctx, at, null);
}

/// `create` with the mode and owner the file is to have, under the one
/// hold of the lock (`vfs.Fs.create_as`).
fn createAs(ctx: *anyopaque, at: *const vfs.Name, as: *const vfs.Made) vfs.ChangeError!vfs.Node {
    return createWith(ctx, at, as);
}

inline fn createWith(ctx: *anyopaque, at: *const vfs.Name, as: ?*const vfs.Made) vfs.ChangeError!vfs.Node {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const path = try pathOf(in, at);
    defer done(path);
    if (!in.room() and in.fs.info(path) == null) return error.NoSpace;
    const f = in.fs.create(path) catch |e| return toVfs(e);
    if (as) |a| {
        f.mode = a.mode & 0o7777;
        f.uid = a.uid;
        f.gid = a.gid;
    }
    const t = now();
    f.atime = t;
    f.mtime = t;
    f.ctime = t;
    changedIn(in, path, t);
    _ = in.open.fetchAdd(1, .seq_cst);
    return nodeOf(in, f);
}

/// A name was made, removed or changed at `path`: its directory's
/// contents changed then (`t`), as Linux's tmpfs says. The lock held.
fn changedIn(in: *Instance, path: []const u8, t: i64) void {
    const times = in.fs.parentTimes(path) orelse return;
    times.mtime = t;
    times.ctime = t;
}

/// The directory, FIFO or link just made at `path` is of now, and its
/// directory changed. The lock held.
fn made(in: *Instance, path: []const u8) void {
    const t = now();
    if (in.fs.timesAt(path)) |times| times.* = .{ .atime = t, .mtime = t, .ctime = t };
    changedIn(in, path, t);
}

/// `vfs.Fs.meta_of`: what `stat` says of a directory, a FIFO or a link
/// besides its type; a file's is its node's (`meta`).
fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const info = in.fs.info(path) orelse return false;
    const times = in.fs.timesAt(path) orelse return false; // a file
    const owner: [2]u32 = if (path.len == 1) .{ in.fs.root_uid, in.fs.root_gid } else in.fs.ownerOf(path) orelse .{ 0, 0 };
    out.* = .{
        .atime = times.atime,
        .mtime = times.mtime,
        .ctime = times.ctime,
        .nlink = if (info.kind == .directory) 2 else 1,
        .mode = if (path.len == 1) in.fs.root_mode else in.fs.modeOf(path) orelse 0,
        .uid = owner[0],
        .gid = owner[1],
    };
    return true;
}

/// `vfs.Fs.meta_at`: what `stat` says of the directory, FIFO or link
/// whose handle `what` gave, by the handle with no path walked.
fn metaAt(ctx: *anyopaque, handle: u64, out: *vfs.Meta) bool {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const attr = in.fs.attrAt(handle) orelse return false;
    out.* = .{
        .atime = attr.times.atime,
        .mtime = attr.times.mtime,
        .ctime = attr.times.ctime,
        .nlink = attr.nlink,
        .mode = attr.mode,
        .uid = attr.uid,
        .gid = attr.gid,
    };
    return true;
}

/// `vfs.Fs.set_times`: of what `at` names itself, a directory and a link
/// too (`utimensat`, `touch -d`, what `rsync -a` and `tar` do to every
/// directory they make).
fn setTimesAt(ctx: *anyopaque, at: *const vfs.Name, atime: ?i64, mtime: ?i64) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const path = try pathOf(in, at);
    defer done(path);
    const t = now();
    if (in.fs.fileAt(path)) |f| {
        if (atime) |a| f.atime = a;
        if (mtime) |m| f.mtime = m;
        f.ctime = t;
        return;
    }
    const times = in.fs.timesAt(path) orelse return error.NotFound;
    if (atime) |a| times.atime = a;
    if (mtime) |m| times.mtime = m;
    times.ctime = t;
}

fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const target = in.fs.readlink(path) orelse return null;
    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]); // copied under the lock: the link may go after
    return target.len;
}

/// `vfs.Fs.link_of`: the target of the link whose handle is `handle`, in
/// one turn at the lock and with no path walked -- what the walk found
/// by the handle (`readLinkWalked`).
fn linkOf(ctx: *anyopaque, handle: u64, buf: []u8) ?usize {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const target = in.fs.linkAt(handle) orelse return null;
    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]); // copied under the lock: the link may go after
    return target.len;
}

fn symlink(ctx: *anyopaque, at: *const vfs.Name, target: []const u8, uid: u32, gid: u32) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const path = try pathOf(in, at);
    defer done(path);
    if (!in.room() and in.fs.info(path) == null) return error.NoSpace;
    in.fs.symlinkWith(path, target, uid, gid) catch |e| return toVfs(e);
    made(in, path);
}

fn link(ctx: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const old = try pathOf(in, old_at);
    defer done(old);
    const new = try pathOf(in, new_at);
    defer done(new);
    if (!in.room() and in.fs.info(new) == null) return error.NoSpace;
    const f = in.fs.link(old, new) catch |e| return toVfs(e);
    const t = now();
    f.ctime = t;
    changedIn(in, new, t);
}

fn meta(node: *const vfs.Node) vfs.Meta {
    const in = instanceOf(node);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const f = fileOf(node);
    return .{ .atime = f.atime, .mtime = f.mtime, .ctime = f.ctime, .nlink = f.nlink, .mode = f.mode, .uid = f.uid, .gid = f.gid, .ino = f.ino };
}

fn setTimes(node: *const vfs.Node, atime: ?i64, mtime: ?i64) vfs.Error!void {
    const in = instanceOf(node);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const f = fileOf(node);
    if (atime) |t| f.atime = t;
    if (mtime) |t| f.mtime = t;
    f.ctime = now();
}

fn fifoAt(ctx: *anyopaque, path: []const u8) ?u64 {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    return in.fs.fifoAt(path);
}

fn mkfifo(ctx: *anyopaque, at: *const vfs.Name, id: u64, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const path = try pathOf(in, at);
    defer done(path);
    if (!in.room() and in.fs.info(path) == null) return error.NoSpace;
    in.fs.mkfifoWith(path, id, mode, uid, gid) catch |e| return toVfs(e);
    made(in, path);
}

fn mkdir(ctx: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const path = try pathOf(in, at);
    defer done(path);
    if (!in.room() and in.fs.info(path) == null) return error.NoSpace;
    in.fs.mkdirWith(path, mode, uid, gid) catch |e| return toVfs(e);
    made(in, path);
}

fn unlink(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const path = try pathOf(in, at);
    defer done(path);
    const t = now();
    if (in.fs.fileAt(path)) |f| f.ctime = t; // one name fewer
    in.fs.unlink(path) catch |e| return toVfs(e);
    changedIn(in, path, t);
}

fn rmdir(ctx: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const path = try pathOf(in, at);
    defer done(path);
    in.fs.rmdir(path) catch |e| return toVfs(e);
    changedIn(in, path, now());
}

fn rename(ctx: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const old = try pathOf(in, old_at);
    defer done(old);
    const new = try pathOf(in, new_at);
    defer done(new);
    in.fs.rename(old, new) catch |e| return toVfs(e);
    const t = now();
    changedIn(in, old, t);
    changedIn(in, new, t);
}

fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    const in = instanceOf(node);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    return in.fs.read(fileOf(node), offset, buf);
}

fn write(node: *const vfs.Node, offset: u64, data: []const u8) vfs.Error!usize {
    const in = instanceOf(node);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const f = fileOf(node);
    const n = in.fs.write(f, offset, data) catch |e| return toVfs(e);
    const t = now();
    f.mtime = t;
    f.ctime = t;
    return n;
}

fn truncate(node: *const vfs.Node, new_size: u64) vfs.Error!void {
    const in = instanceOf(node);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const f = fileOf(node);
    in.fs.truncate(f, new_size) catch |e| return toVfs(e);
    const t = now();
    f.mtime = t;
    f.ctime = t;
}

fn size(node: *const vfs.Node) u64 {
    const in = instanceOf(node);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    return fileOf(node).size;
}

fn retain(node: *const vfs.Node) void {
    const in = instanceOf(node);
    _ = in.open.fetchAdd(1, .seq_cst);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    in.fs.retain(fileOf(node));
}

fn release(node: *const vfs.Node) void {
    const in = instanceOf(node);
    {
        const held = in.lock.acquire();
        defer in.lock.release(held);
        in.fs.release(fileOf(node));
    }
    // The last of a mount no table holds: it can be taken apart now
    // (nothing of the instance is touched after the count is given up).
    if (in.open.fetchSub(1, .seq_cst) == 1 and vfs.goneWaiting()) vfs.askReap();
}

/// `vfs.Fs.busy`: a file of it is open or mapped.
fn busy(ctx: *anyopaque) bool {
    return instance(ctx).open.load(.seq_cst) != 0;
}

/// `vfs.Fs.statfs`: its limits and what is used of them, as Linux's
/// tmpfs says them (no limit: zeroes).
fn statFs(ctx: *anyopaque, out: *vfs.Space) void {
    const in = instance(ctx);
    const held = in.lock.acquire();
    defer in.lock.release(held);
    const limited = in.fs.blocks_max != std.math.maxInt(usize);
    const blocks: u64 = if (limited) in.fs.blocks_max else 0;
    const free: u64 = if (limited) in.fs.blocks_max -| in.fs.blocks_used else 0;
    const used: u64 = in.fs.entries.items.len + 1;
    out.* = .{
        .magic = 0x01021994, // TMPFS_MAGIC
        .block_size = ramfs.BLOCK,
        .blocks = blocks,
        .free = free,
        .available = free,
        .files = in.inodes_max,
        .free_files = in.inodes_max -| used,
        .read_only = false,
    };
}

/// The instances `mountAt` made that are mounted still (in a table, or
/// waiting to be taken apart).
var mounted: std.atomic.Value(usize) = .init(0);

/// How many of `mountAt`'s filesystems there are: for tests, which count
/// what is left once the views that mounted them end.
pub fn mountedCount() usize {
    return mounted.load(.seq_cst);
}

/// One mount or unmount of these at a time.
var mounts_lock: Mutex = .{};

pub const MountError = error{ OutOfMemory, TooManyMounts, Busy };

/// `mount -t tmpfs` at `target` (a directory, as walked), in the caller's
/// table: a filesystem in memory of its own, empty, with the limits and
/// the directory's bits and owner `opts` says, and where it says none,
/// Linux's: half of the machine's memory, as many entries as half its
/// pages, mode 1777, and the owner `uid` and `gid` (the caller's).
/// `error.Busy` if something is mounted there.
pub fn mountAt(target: []const u8, opts: options.Options, uid: u32, gid: u32, flags: vfs.MountFlags) MountError!void {
    // What takes it apart once no table holds it (a view's that ended).
    blockfs.startReleaser();
    mounts_lock.lock();
    defer mounts_lock.unlock();
    if (vfs.isMountPoint(target)) return error.Busy;
    const half: u64 = pmm.totalPages() / 2;
    const blocks = opts.blocks orelse half;
    const inodes = opts.inodes orelse half;
    const in = try heap.allocator.create(Instance);
    errdefer heap.allocator.destroy(in);
    const path = try heap.allocator.dupe(u8, target);
    errdefer heap.allocator.free(path);
    const t = now();
    in.* = .{
        .fs = .{
            .gpa = heap.allocator,
            .blocks_max = if (blocks == 0) std.math.maxInt(usize) else std.math.cast(usize, blocks) orelse std.math.maxInt(usize),
            .root_times = .{ .atime = t, .mtime = t, .ctime = t },
            .root_mode = opts.mode orelse 0o1777,
            .root_uid = opts.uid orelse uid,
            .root_gid = opts.gid orelse gid,
        },
        .inodes_max = inodes,
        .path = path,
    };
    _ = mounted.fetchAdd(1, .seq_cst);
    errdefer _ = mounted.fetchSub(1, .seq_cst);
    try vfs.mountOwned(path, fsOf(in), flags, &gone);
}

/// The mount `mountAt` put at `target` in the caller's table taken out of
/// it, and the filesystem taken apart if that was its last table and
/// nothing is made of it; `error.NotMounted` if the mount there is none
/// of `mountAt`'s, `error.Busy` while a file of it is open, a directory
/// of it is held, or another is mounted below it.
pub fn unmountAt(target: []const u8) vfs.UnmountError!void {
    mounts_lock.lock();
    defer mounts_lock.unlock();
    const at = vfs.fsMountedAt(target) orelse return error.NotMounted;
    if (at.lookup != &lookup or at.ctx == @as(*anyopaque, @ptrCast(&boot)) or at.ctx == @as(*anyopaque, @ptrCast(&shm))) return error.NotMounted;
    // (A bind of one has its filesystem, and is `vfs.unbind`'s.)
    if (vfs.isBind(target)) return error.NotMounted;
    const in = instance(at.ctx);
    const u = try vfs.unmountFrom(target);
    if (u.last) destroy(in);
}

/// A mount of `mountAt`'s no table holds any more, taken apart by the VFS
/// (`vfs.reapGone`, from `blockfs`'s releaser).
const gone: vfs.Release = .{ .free = goneFree };

fn goneFree(_: []const u8, f: *const vfs.Fs) void {
    destroy(instance(f.ctx));
}

/// The instance `in`, out of the VFS, is no more: its files' pages and
/// its entries given back.
fn destroy(in: *Instance) void {
    in.fs.deinit();
    heap.allocator.free(in.path);
    heap.allocator.destroy(in);
    _ = mounted.fetchSub(1, .seq_cst);
}
