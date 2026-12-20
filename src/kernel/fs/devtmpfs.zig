//! `/dev`: the kernel's filesystem of device nodes, as Linux's devtmpfs.
//!
//! A filesystem in memory (`ramfs.zig`, with its own table and lock)
//! that the kernel fills when it is first mounted (`devices.fill`): a
//! node for each character device the kernel has (`devices.standard`),
//! the directories `pts` (where `devpts.zig` is mounted) and `shm` (where
//! the kernel mounts a `tmpfs` of its own, `tmpfs.initShm`), the links `fd`,
//! `stdin`, `stdout` and `stderr`, and a node for each block device and
//! partition of the block layer's registry, and for one it adds later
//! (`added`), and the input devices' event devices in `input`
//! (`inputAdded`), and the PCI devices that can be handed to a process
//! in `bus/pci` (`pcidev.zig`), and the nodes drivers that are processes
//! serve, made when the first driver of each asks (`servedAdded`).
//! Everything in it is root's, with the modes Linux's devtmpfs gives.
//! Programs change it as any filesystem in memory: `mknod`, `unlink`,
//! `rename`, `mkdir`, `symlink`, `chmod`, `chown`; regular files can be
//! made too (not mapped shared: `/dev/shm` is the
//! `tmpfs` mounted over its `shm`, not part of it). What the kernel
//! makes and what a program makes are alike: a node opens the device of
//! its number, whatever its name (`devices.zig`).
//!
//! It is one filesystem wherever it is mounted (`mount -t devtmpfs`
//! mounts it again, as Linux's is one superblock), with one device
//! number (`DEV`). A change made through one mount is told to the cache
//! of names of every other (`vfs.changeBy`, `others`).

const std = @import("std");

const heap = @import("../heap.zig");
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const Mutex = @import("../sync/mutex.zig").Mutex;
const pmm = @import("../pmm.zig");
const ramfs = @import("ramfs.zig");
const vfs = @import("../vfs.zig");
const clock = @import("../clock.zig");
const devices = @import("../devices.zig");
const blk = @import("../block/device.zig");
const table = @import("../block/table.zig");
const registry = @import("../block/registry.zig");
const devnode = @import("../block/devnode.zig");
const evdev = @import("../input/evdev.zig");
const pcidev = @import("../pcidev.zig");
const pcidev_uapi = @import("../../drivers/pcidev_uapi.zig");
const pcnode = @import("../pcnode.zig");
const blockfs = @import("blockfs.zig");

/// The device number `stat` gives everything in it: the one `/dev` has
/// had since before it was a filesystem of its own.
pub const DEV = 23;

const PageBlocks = struct {
    pub fn alloc() ?*[ramfs.BLOCK]u8 {
        const phys = pmm.alloc() orelse return null;
        return @ptrCast(pmm.physToVirt(phys));
    }

    pub fn free(block: *[ramfs.BLOCK]u8) void {
        pmm.release(pmm.virtToPhys(@intFromPtr(block)));
    }
};

const Fs = ramfs.RamFs(PageBlocks);

/// Its lock: short turns, nothing done under it sleeps (as `tmpfs.zig`'s,
/// which it never nests with).
var lock: SpinLock = .{ .rank = .memory_object };
var fs: Fs = undefined;
var filled = false;
/// What tells its mounts from others' (`vfs.changeBy`): its address.
var instance: u8 = 0;

fn now() i64 {
    return @intCast(clock.wallNanos());
}

/// The filesystem, to be mounted (at `/dev`, and wherever `mount` puts
/// it again): filled the first time.
pub fn get() vfs.Fs {
    if (!filled) fill();
    return .{
        .ctx = @ptrCast(&instance),
        .kind = "devtmpfs",
        .dev = DEV,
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
        .symlink = symlink,
        .link = link,
        .mode_of = modeOf,
        .set_mode = setMode,
        .owner_of = ownerOf,
        .set_owner = setOwner,
        .what = what,
        .root = ramfs.ROOT,
        // An entry's number is its own for good, and a rename keeps it:
        // a name is found in a directory by its number, and what `stat`
        // says of a directory or a link, and a link's target, are read
        // by it, as `tmpfs.zig` does.
        .dirs_last = true,
        .what_in = whatIn,
        .meta_at = metaAt,
        .link_of = linkOf,
    };
}

/// The kernel's nodes, once, before the first mount; and a node for
/// every block device the registry adds from now on.
fn fill() void {
    fs = .{ .gpa = heap.allocator, .blocks_max = pmm.totalPages() / 2 };
    const held = lock.acquire();
    defer lock.release(held);
    devices.fill(&fs, &.{}) catch {};
    var it = registry.iterator();
    while (it.next()) |d| devices.addBlock(&fs, d.name, @intCast(devnode.number(d))) catch {};
    for (0..evdev.deviceCount()) |i| devices.addInput(&fs, @intCast(i)) catch {};
    if (@import("../drm/drm.zig").hasRenderNode()) devices.addRender(&fs) catch {};
    for (pcidev.all()) |*s| devices.addPci(&fs, s.nodeName(), pcidev_uapi.minorOf(s.dev.bus, s.dev.dev, s.dev.func)) catch {};
    pcnode.each(addServedLocked);
    @import("../drm/served.zig").each(addDrmServedLocked);
    filled = true;
    registry.on_added = added;
    evdev.on_added = inputAdded;
}

/// A node for the block device `d`, which the registry has just added:
/// told to every mount's cache of names.
fn added(d: *const blk.Device) void {
    var buf: [table.MAX_NAME + 1]u8 = undefined;
    buf[0] = '/';
    @memcpy(buf[1..][0..d.name.len], d.name);
    const path = buf[0 .. d.name.len + 1];
    const c = vfs.changeBy(@ptrCast(&instance), path);
    defer c.end();
    const held = lock.acquire();
    defer lock.release(held);
    devices.addBlock(&fs, d.name, @intCast(devnode.number(d))) catch {};
}

/// The node of the event device `index`, which the input layer has just
/// added: told to every mount's cache of names, and so is the directory,
/// which the first one makes.
fn inputAdded(index: u32) void {
    var buf: [32]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/input/event{d}", .{index}) catch return;
    const dir = others("/input");
    defer dir.end();
    const c = others(path);
    defer c.end();
    const held = lock.acquire();
    defer lock.release(held);
    devices.addInput(&fs, index) catch {};
}

/// The display's render node, once its driver has made it one with a 3D
/// side (`pcgpu.zig`, after the nodes were made): told to every mount's
/// cache of names, and so is the directory.
pub fn renderAdded() void {
    {
        // Before `fill`, which makes it then (it looks under the lock).
        const held = lock.acquire();
        defer lock.release(held);
        if (!filled) return;
    }
    const dir = others("/dri");
    defer dir.end();
    const c = others("/dri/renderD128");
    defer c.end();
    const held = lock.acquire();
    defer lock.release(held);
    devices.addRender(&fs) catch {};
}

fn addDrmServedLocked(minor: u32) void {
    devices.addRenderMinor(&fs, minor) catch {};
}

/// The render node of minor `minor` a driver that is a process has made
/// for its device (`drm/served.zig`): told to every mount's cache of
/// names, and so is the directory. Before the first mount, `fill` makes
/// it then.
pub fn drmServedAdded(minor: u32) void {
    {
        const held = lock.acquire();
        defer lock.release(held);
        if (!filled) return;
    }
    var buf: [40]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/dri/renderD{d}", .{minor}) catch return;
    const dir = others("/dri");
    defer dir.end();
    const c = others(path);
    defer c.end();
    const held = lock.acquire();
    defer lock.release(held);
    addDrmServedLocked(minor);
}

fn addServedLocked(name: []const u8, minor: u32) void {
    devices.addServed(&fs, name, minor) catch {};
}

/// The node `/<name>` a driver that is a process has made for its device
/// (`pcnode.zig`), of minor `minor`: told to every mount's cache of names.
/// Before the first mount, `fill` makes it then.
pub fn servedAdded(name: []const u8, minor: u32) void {
    {
        const held = lock.acquire();
        defer lock.release(held);
        if (!filled) return;
    }
    var buf: [40]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/{s}", .{name}) catch return;
    const c = others(path);
    defer c.end();
    const held = lock.acquire();
    defer lock.release(held);
    addServedLocked(name, minor);
}

/// The places `mount` (the system call) put this filesystem or devpts
/// (`fs/devpts.zig`): their paths, the heap's, so that `umount` finds
/// them. The boot's mounts are not here, and stay.
var mounted_paths: [vfs.MAX_MOUNTS]?[]u8 = @splat(null);
var mounts_lock: Mutex = .{};

pub const MountError = error{ OutOfMemory, TooManyMounts, Busy };

/// `fs` (this filesystem's or devpts's) mounted at `target` too, by the
/// system call, with the mount's `flags`. `error.Busy` if something is
/// mounted there.
pub fn mountAt(target: []const u8, fs_: vfs.Fs, flags: vfs.MountFlags) MountError!void {
    // What takes it apart once no table holds it (a view's that ended).
    blockfs.startReleaser();
    mounts_lock.lock();
    defer mounts_lock.unlock();
    if (vfs.isMountPoint(target)) return error.Busy;
    const free = for (&mounted_paths) |*slot| {
        if (slot.* == null) break slot;
    } else return error.TooManyMounts;
    const path = try heap.allocator.dupe(u8, target);
    // Recorded before it is in the VFS: the slot is taken under the lock,
    // which `goneFree` takes too.
    free.* = path;
    vfs.mountOwned(path, fs_, flags, &gone) catch |e| {
        free.* = null;
        heap.allocator.free(path);
        return e;
    };
}

/// The mount `mountAt` put at `target` in the caller's table taken out of
/// it (another view's may be at the same path); `error.NotMounted` if
/// the mount there is none of `mountAt`'s.
pub fn unmountAt(target: []const u8) vfs.UnmountError!void {
    mounts_lock.lock();
    defer mounts_lock.unlock();
    // Whether the mount there is one of these: by its path's own memory
    // (a mount of another kind, or another view's, may be at that path).
    const at = vfs.mountTextAt(target) orelse return error.NotMounted;
    const mine = for (mounted_paths) |slot| {
        const path = slot orelse continue;
        if (path.ptr == at) break true;
    } else false;
    if (!mine) return error.NotMounted;
    const u = try vfs.unmountFrom(target);
    for (&mounted_paths) |*slot| {
        const path = slot.* orelse continue;
        if (path.ptr != u.path.ptr) continue;
        // Still in another table: kept until the last lets it go (`gone`).
        if (!u.last) return;
        slot.* = null;
        heap.allocator.free(path);
        return;
    }
}

/// A mount of `mountAt`'s no table holds any more, taken apart by the VFS
/// (`vfs.reapGone`, from `blockfs`'s releaser): its path given back.
const gone: vfs.Release = .{ .free = goneFree };

fn goneFree(path: []const u8, _: *const vfs.Fs) void {
    mounts_lock.lock();
    defer mounts_lock.unlock();
    for (&mounted_paths) |*slot| {
        const own = slot.* orelse continue;
        if (own.ptr != path.ptr) continue;
        slot.* = null;
        heap.allocator.free(own);
        return;
    }
}

/// A change of `path` through one mount, told to the others (a change
/// through each mount is counted in it by the VFS already): from here
/// until `end`.
fn others(path: []const u8) vfs.Changing {
    return vfs.changeBy(@ptrCast(&instance), path);
}

const ops = vfs.Ops{
    .read = read,
    .write = write,
    .truncate = truncate,
    .size = size,
    .retain = retain,
    .release = release,
    .meta = meta,
    .set_times = setTimes,
    .set_mode = setNodeMode,
    .set_owner = setNodeOwner,
};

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

// What is asked of it by a path.

fn lookup(_: *anyopaque, path: []const u8) ?vfs.Node {
    const held = lock.acquire();
    defer lock.release(held);
    return nodeOf(fs.open(path) catch return null);
}

/// `vfs.Fs.what`: in one turn at the lock; a node's word as a FIFO's.
/// The handle is its entry's number, as `tmpfs.zig`'s.
fn what(_: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const held = lock.acquire();
    defer lock.release(held);
    out.* = .{ .kind = .none };
    const info = fs.info(path) orelse return;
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
/// the directory found by its handle, not walked to by its path.
fn whatIn(_: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    const held = lock.acquire();
    defer lock.release(held);
    out.* = .{ .kind = .none };
    const found = fs.foundIn(dir, name) orelse return;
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

/// `vfs.Fs.meta_at`: what `stat` says of the directory, node or link
/// whose handle `what` gave, by the handle. The root is 0755, as
/// `modeOf` says (the filesystem in memory's own is `/tmp`'s, 1777).
fn metaAt(_: *anyopaque, handle: u64, out: *vfs.Meta) bool {
    const held = lock.acquire();
    defer lock.release(held);
    const attr = fs.attrAt(handle) orelse return false;
    out.* = .{
        .atime = attr.times.atime,
        .mtime = attr.times.mtime,
        .ctime = attr.times.ctime,
        .nlink = attr.nlink,
        .mode = if (handle == ramfs.ROOT) 0o755 else attr.mode,
        .uid = attr.uid,
        .gid = attr.gid,
    };
    return true;
}

/// `vfs.Fs.link_of`: the target of the link whose handle is `handle`.
fn linkOf(_: *anyopaque, handle: u64, buf: []u8) ?usize {
    const held = lock.acquire();
    defer lock.release(held);
    const target = fs.linkAt(handle) orelse return null;
    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]);
    return target.len;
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
    }, .ino = if (entry.file) |f| f.ino else 0 };
}

fn readLink(_: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const held = lock.acquire();
    defer lock.release(held);
    const target = fs.readlink(path) orelse return null;
    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]);
    return target.len;
}

fn fifoAt(_: *anyopaque, path: []const u8) ?u64 {
    const held = lock.acquire();
    defer lock.release(held);
    return fs.fifoAt(path);
}

fn modeOf(_: *anyopaque, path: []const u8) ?u16 {
    if (path.len == 1) return 0o755;
    const held = lock.acquire();
    defer lock.release(held);
    return fs.modeOf(path);
}

fn ownerOf(_: *anyopaque, path: []const u8) ?[2]u32 {
    if (path.len == 1) return .{ 0, 0 };
    const held = lock.acquire();
    defer lock.release(held);
    return fs.ownerOf(path);
}

// What changes it, by a directory's handle and a name (`vfs.Name`): each
// change told to the other mounts too (`Change`).

/// A change of a name: its path (`ramfs`'s `pathIn`, in memory of its
/// own), and the change told to every mount's cache of names from
/// `begin`, under the lock, until `end`, after it (`others`).
const Change = struct {
    path: ?[]u8 = null,
    changing: vfs.Changing = undefined,

    /// The path of `at`, the lock held. `error.Stale` if the name is not
    /// what the caller found.
    fn begin(self: *Change, at: *const vfs.Name) vfs.ChangeError![]u8 {
        const path = fs.pathIn(at.dir, at.name, at.was) catch |e| return toChange(e);
        self.changing = others(path);
        self.path = path;
        return path;
    }

    /// The lock let go.
    fn end(self: *const Change) void {
        const path = self.path orelse return;
        self.changing.end();
        heap.allocator.free(path);
    }
};

/// The path of `at`, for a change no other mount's cache keeps a sign of
/// (a mode, an owner); to be given to `done`. The lock held.
fn pathOf(at: *const vfs.Name) vfs.ChangeError![]u8 {
    return fs.pathIn(at.dir, at.name, at.was) catch |e| toChange(e);
}

fn done(path: []u8) void {
    heap.allocator.free(path);
}

fn create(_: *anyopaque, at: *const vfs.Name) vfs.ChangeError!vfs.Node {
    var ch: Change = .{};
    defer ch.end();
    const held = lock.acquire();
    defer lock.release(held);
    const path = try ch.begin(at);
    const f = fs.create(path) catch |e| return toVfs(e);
    const t = now();
    f.atime = t;
    f.mtime = t;
    f.ctime = t;
    return nodeOf(f);
}

fn mkdir(_: *anyopaque, at: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    var ch: Change = .{};
    defer ch.end();
    const held = lock.acquire();
    defer lock.release(held);
    const path = try ch.begin(at);
    return fs.mkdirWith(path, mode, uid, gid) catch |e| toVfs(e);
}

fn mkfifo(_: *anyopaque, at: *const vfs.Name, id: u64, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
    var ch: Change = .{};
    defer ch.end();
    const held = lock.acquire();
    defer lock.release(held);
    const path = try ch.begin(at);
    return fs.mkfifoWith(path, id, mode, uid, gid) catch |e| toVfs(e);
}

fn symlink(_: *anyopaque, at: *const vfs.Name, target: []const u8, uid: u32, gid: u32) vfs.ChangeError!void {
    var ch: Change = .{};
    defer ch.end();
    const held = lock.acquire();
    defer lock.release(held);
    const path = try ch.begin(at);
    return fs.symlinkWith(path, target, uid, gid) catch |e| toVfs(e);
}

fn link(_: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
    var ch: Change = .{};
    defer ch.end();
    const held = lock.acquire();
    defer lock.release(held);
    const old = try pathOf(old_at);
    defer done(old);
    const new = try ch.begin(new_at);
    const f = fs.link(old, new) catch |e| return toVfs(e);
    f.ctime = now();
}

fn unlink(_: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    var ch: Change = .{};
    defer ch.end();
    const held = lock.acquire();
    defer lock.release(held);
    const path = try ch.begin(at);
    if (fs.fileAt(path)) |f| f.ctime = now();
    return fs.unlink(path) catch |e| toVfs(e);
}

fn rmdir(_: *anyopaque, at: *const vfs.Name) vfs.ChangeError!void {
    var ch: Change = .{};
    defer ch.end();
    const held = lock.acquire();
    defer lock.release(held);
    const path = try ch.begin(at);
    return fs.rmdir(path) catch |e| toVfs(e);
}

fn rename(_: *anyopaque, old_at: *const vfs.Name, new_at: *const vfs.Name) vfs.ChangeError!void {
    var ch_old: Change = .{};
    defer ch_old.end();
    var ch_new: Change = .{};
    defer ch_new.end();
    const held = lock.acquire();
    defer lock.release(held);
    const old = try ch_old.begin(old_at);
    const new = try ch_new.begin(new_at);
    return fs.rename(old, new) catch |e| toVfs(e);
}

fn setMode(_: *anyopaque, at: *const vfs.Name, mode: u16) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    fs.setMode(path, mode) catch |e| return toVfs(e);
    if (fs.fileAt(path)) |f| f.ctime = now();
}

fn setOwner(_: *anyopaque, at: *const vfs.Name, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.ChangeError!void {
    const held = lock.acquire();
    defer lock.release(held);
    const path = try pathOf(at);
    defer done(path);
    fs.setOwner(path, uid, gid, clear_setid) catch |e| return toVfs(e);
    if (fs.fileAt(path)) |f| f.ctime = now();
}

// A regular file's node.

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

fn setNodeMode(node: *const vfs.Node, mode: u16) vfs.Error!void {
    const held = lock.acquire();
    defer lock.release(held);
    const f = fileOf(node);
    f.mode = mode & 0o7777;
    f.ctime = now();
}

fn setNodeOwner(node: *const vfs.Node, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.Error!void {
    const held = lock.acquire();
    defer lock.release(held);
    const f = fileOf(node);
    if (uid) |u| f.uid = u;
    if (gid) |g| f.gid = g;
    if (clear_setid) f.mode = ramfs.withoutSetid(f.mode);
    f.ctime = now();
}
