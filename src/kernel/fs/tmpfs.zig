//! The filesystem in memory as the kernel mounts it (at `/tmp`):
//! `ramfs.zig` with pages for its blocks and one lock around it.
//!
//! The lock is a spinlock (rank `memory_object`): what is done under it
//! allocates and copies within the kernel and never waits, and a page
//! fault of a mapping of a file here takes it. A file's blocks are pages
//! of the page allocator: a shared mapping maps them themselves (one
//! more owner each, `pmm.share`), so a block freed by the file stays
//! while a mapping has it.
//!
//! It may hold half of the machine's memory, as Linux's tmpfs does by
//! default. What it holds is not charged to any process (`docs/todo.md`,
//! "A process charged for the kernel memory it causes").

const std = @import("std");

const heap = @import("../heap.zig");
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const pmm = @import("../pmm.zig");
const ramfs = @import("ramfs.zig");
const vfs = @import("../vfs.zig");
const clock = @import("../clock.zig");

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

/// A spinlock, not a mutex: a page fault of a shared mapping of a file
/// here takes it (under the address-space lock), and nothing done under
/// it sleeps (it allocates and copies within the kernel). The rank of a
/// memory object's lock, which it is to a mapping; the two never nest.
var lock: SpinLock = .{ .rank = .memory_object };
var fs: Fs = undefined;

const ops = vfs.Ops{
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
    const held = lock.acquire();
    defer lock.release(held);
    const f = fileOf(node);
    if (uid) |u| f.uid = u;
    if (gid) |g| f.gid = g;
    if (clear_setid) f.mode = ramfs.withoutSetid(f.mode);
    f.ctime = now();
}

fn ownerOf(_: *anyopaque, path: []const u8) ?[2]u32 {
    if (path.len == 1) return .{ 0, 0 }; // the mount point: root's
    const held = lock.acquire();
    defer lock.release(held);
    return fs.ownerOf(path);
}

fn setOwner(_: *anyopaque, at: *const vfs.Name, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    fs.setOwner(path, uid, gid, clear_setid) catch |e| return toVfs(e);
    if (fs.fileAt(path)) |f| f.ctime = now();
}

fn setNodeMode(node: *const vfs.Node, mode: u16) vfs.Error!void {
    const held = lock.acquire();
    defer lock.release(held);
    const f = fileOf(node);
    f.mode = mode & 0o7777;
    f.ctime = now();
}

/// Room for `n` entries in `/tmp`'s table. The table keeps the room it
/// grows to while it has entries, and gives it back with its last one
/// (`ramfs`'s `trim`); this keeps room for a program that will make
/// files, for tests that measure memory around them.
pub fn reserve(n: usize) error{OutOfMemory}!void {
    const held = lock.acquire();
    defer lock.release(held);
    try fs.entries.ensureTotalCapacity(heap.allocator, n);
}

fn modeOf(_: *anyopaque, path: []const u8) ?u16 {
    if (path.len == 1) return 0o1777; // the mount point, as Linux's /tmp: anyone, sticky
    const held = lock.acquire();
    defer lock.release(held);
    return fs.modeOf(path);
}

fn setMode(_: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    fs.setMode(path, mode) catch |e| return toVfs(e);
    if (fs.fileAt(path)) |f| f.ctime = now();
}

/// The block at `offset` of the file, as a page for a shared mapping:
/// made (zeroed) where there is none, with one more owner for the
/// mapping. Past the end (rounded up to a page): `error.PastEnd`.
fn mapPage(node: *const vfs.Node, offset: u64) vfs.MapError!u64 {
    const held = lock.acquire();
    defer lock.release(held);
    const f = fileOf(node);
    if (offset >= std.mem.alignForward(u64, f.size, ramfs.BLOCK)) return error.PastEnd;
    const block = fs.blockAt(f, @intCast(offset / ramfs.BLOCK)) catch return error.OutOfMemory;
    const phys = pmm.virtToPhys(@intFromPtr(block));
    if (!pmm.share(phys)) return error.OutOfMemory;
    return phys;
}

/// A mapping's region holds the file as an open file does.
fn holdMap(node: *const vfs.Node, take: bool, _: bool) void {
    if (take) retain(node) else release(node);
}

/// The filesystem, empty, to be mounted. Call once.
pub fn init() vfs.Fs {
    const t = now();
    fs = .{ .gpa = heap.allocator, .blocks_max = pmm.totalPages() / 2, .root_times = .{ .atime = t, .mtime = t, .ctime = t } };
    return .{
        // (Not read by its functions: what tells it apart from another
        // filesystem, `vfs.identOf`.)
        .ctx = @ptrCast(&fs),
        .kind = "tmpfs",
        .lookup = lookup,
        .is_dir = isDirectory,
        .next = next,
        .create = create,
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
        .root = ramfs.ROOT,
        // An entry's number is its own for good, and a rename keeps it.
        .dirs_last = true,
    };
}

/// Blocks in use, for tests.
pub fn blocksUsed() usize {
    const held = lock.acquire();
    defer lock.release(held);
    return fs.blocks_used;
}

fn nodeOf(file: *Fs.File) vfs.Node {
    return .{ .size = file.size, .ctx = @intFromPtr(file), .ops = &ops, .ino = file.ino };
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

fn lookup(_: *anyopaque, path: []const u8) ?vfs.Node {
    const held = lock.acquire();
    defer lock.release(held);
    return nodeOf(fs.open(path) catch return null);
}

/// `vfs.Fs.what`: what `path` names, in one turn at the lock. No handle:
/// a file's node is `lookup`'s (a file's place in memory is no handle,
/// as it may be freed).
fn what(_: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const held = lock.acquire();
    defer lock.release(held);
    out.* = .{ .kind = .none };
    const info = fs.info(path) orelse return;
    // Its entry's number: never another's, and a rename keeps it.
    defer out.handle = fs.handleAt(path);
    switch (info.kind) {
        .file => out.kind = .file,
        .directory => out.kind = .directory,
        .fifo => out.* = .{ .kind = .fifo, .fifo = fs.fifoAt(path) orelse 0 },
        .symlink => {
            const t = fs.readlink(path) orelse "";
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
fn whatIn(_: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    const held = lock.acquire();
    defer lock.release(held);
    out.* = .{ .kind = .none };
    const found = fs.foundIn(dir, name) orelse return;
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

fn isDirectory(_: *anyopaque, path: []const u8) bool {
    const held = lock.acquire();
    defer lock.release(held);
    const info = fs.info(path) orelse return false;
    return info.kind == .directory;
}

fn next(_: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const held = lock.acquire();
    defer lock.release(held);
    const entry = fs.next(dir, cookie, name_buf) orelse return null;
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
fn pathOf(at: *const vfs.Name) vfs.ChangeError![]u8 {
    return fs.pathIn(at.dir, at.name, at.was) catch |e| toChange(e);
}

fn done(path: []u8) void {
    heap.allocator.free(path);
}

fn create(_: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    const f = fs.create(path) catch |e| return toVfs(e);
    const t = now();
    f.atime = t;
    f.mtime = t;
    f.ctime = t;
    changedIn(path, t);
    return nodeOf(f);
}

/// A name was made, removed or changed at `path`: its directory's
/// contents changed then (`t`), as Linux's tmpfs says. The lock held.
fn changedIn(path: []const u8, t: i64) void {
    const times = fs.parentTimes(path) orelse return;
    times.mtime = t;
    times.ctime = t;
}

/// The directory, FIFO or link just made at `path` is of now, and its
/// directory changed. The lock held.
fn made(path: []const u8) void {
    const t = now();
    if (fs.timesAt(path)) |times| times.* = .{ .atime = t, .mtime = t, .ctime = t };
    changedIn(path, t);
}

/// `vfs.Fs.meta_of`: what `stat` says of a directory, a FIFO or a link
/// besides its type; a file's is its node's (`meta`).
fn metaOf(_: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    const held = lock.acquire();
    defer lock.release(held);
    const info = fs.info(path) orelse return false;
    const times = fs.timesAt(path) orelse return false; // a file
    const owner: [2]u32 = if (path.len == 1) .{ 0, 0 } else fs.ownerOf(path) orelse .{ 0, 0 };
    out.* = .{
        .atime = times.atime,
        .mtime = times.mtime,
        .ctime = times.ctime,
        .nlink = if (info.kind == .directory) 2 else 1,
        .mode = if (path.len == 1) 0o1777 else fs.modeOf(path) orelse 0,
        .uid = owner[0],
        .gid = owner[1],
    };
    return true;
}

/// `vfs.Fs.meta_at`: what `stat` says of the directory, FIFO or link
/// whose handle `what` gave, by the handle with no path walked.
fn metaAt(_: *anyopaque, handle: u64, out: *vfs.Meta) bool {
    const held = lock.acquire();
    defer lock.release(held);
    const attr = fs.attrAt(handle) orelse return false;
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
fn setTimesAt(_: *anyopaque, at: *const vfs.Name, atime: ?i64, mtime: ?i64) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    const t = now();
    if (fs.fileAt(path)) |f| {
        if (atime) |a| f.atime = a;
        if (mtime) |m| f.mtime = m;
        f.ctime = t;
        return;
    }
    const times = fs.timesAt(path) orelse return error.NotFound;
    if (atime) |a| times.atime = a;
    if (mtime) |m| times.mtime = m;
    times.ctime = t;
}

fn readLink(_: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const held = lock.acquire();
    defer lock.release(held);
    const target = fs.readlink(path) orelse return null;
    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]); // copied under the lock: the link may go after
    return target.len;
}

/// `vfs.Fs.link_of`: the target of the link whose handle is `handle`, in
/// one turn at the lock and with no path walked -- what the walk found
/// by the handle (`readLinkWalked`).
fn linkOf(_: *anyopaque, handle: u64, buf: []u8) ?usize {
    const held = lock.acquire();
    defer lock.release(held);
    const target = fs.linkAt(handle) orelse return null;
    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]); // copied under the lock: the link may go after
    return target.len;
}

fn symlink(_: *anyopaque, at: *const vfs.Name, target: []const u8, uid: u32, gid: u32) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    fs.symlinkWith(path, target, uid, gid) catch |e| return toVfs(e);
    made(path);
}

fn link(_: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const old = try pathOf(old_at);
    defer done(old);
    const new = try pathOf(new_at);
    defer done(new);
    const f = fs.link(old, new) catch |e| return toVfs(e);
    const t = now();
    f.ctime = t;
    changedIn(new, t);
}

fn meta(node: *const vfs.Node) vfs.Meta {
    const held = lock.acquire();
    defer lock.release(held);
    const f = fileOf(node);
    return .{ .atime = f.atime, .mtime = f.mtime, .ctime = f.ctime, .nlink = f.nlink, .mode = f.mode, .uid = f.uid, .gid = f.gid, .ino = f.ino };
}

fn setTimes(node: *const vfs.Node, atime: ?i64, mtime: ?i64) vfs.Error!void {
    const held = lock.acquire();
    defer lock.release(held);
    const f = fileOf(node);
    if (atime) |t| f.atime = t;
    if (mtime) |t| f.mtime = t;
    f.ctime = now();
}

fn fifoAt(_: *anyopaque, path: []const u8) ?u64 {
    const held = lock.acquire();
    defer lock.release(held);
    return fs.fifoAt(path);
}

fn mkfifo(_: *anyopaque, at: *const vfs.Name, id: u64, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    fs.mkfifoWith(path, id, mode, uid, gid) catch |e| return toVfs(e);
    made(path);
}

fn mkdir(_: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    fs.mkdirWith(path, mode, uid, gid) catch |e| return toVfs(e);
    made(path);
}

fn unlink(_: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    const t = now();
    if (fs.fileAt(path)) |f| f.ctime = t; // one name fewer
    fs.unlink(path) catch |e| return toVfs(e);
    changedIn(path, t);
}

fn rmdir(_: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    fs.rmdir(path) catch |e| return toVfs(e);
    changedIn(path, now());
}

fn rename(_: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const old = try pathOf(old_at);
    defer done(old);
    const new = try pathOf(new_at);
    defer done(new);
    fs.rename(old, new) catch |e| return toVfs(e);
    const t = now();
    changedIn(old, t);
    changedIn(new, t);
}

fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    const held = lock.acquire();
    defer lock.release(held);
    return fs.read(fileOf(node), offset, buf);
}

fn write(node: *const vfs.Node, offset: u64, data: []const u8) vfs.Error!usize {
    const held = lock.acquire();
    defer lock.release(held);
    const f = fileOf(node);
    const n = fs.write(f, offset, data) catch |e| return toVfs(e);
    const t = now();
    f.mtime = t;
    f.ctime = t;
    return n;
}

fn truncate(node: *const vfs.Node, new_size: u64) vfs.Error!void {
    const held = lock.acquire();
    defer lock.release(held);
    const f = fileOf(node);
    fs.truncate(f, new_size) catch |e| return toVfs(e);
    const t = now();
    f.mtime = t;
    f.ctime = t;
}

fn size(node: *const vfs.Node) u64 {
    const held = lock.acquire();
    defer lock.release(held);
    return fileOf(node).size;
}

fn retain(node: *const vfs.Node) void {
    const held = lock.acquire();
    defer lock.release(held);
    fs.retain(fileOf(node));
}

fn release(node: *const vfs.Node) void {
    const held = lock.acquire();
    defer lock.release(held);
    fs.release(fileOf(node));
}
