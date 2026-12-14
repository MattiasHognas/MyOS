//! EROFS volumes mounted in the VFS, read-only: the reader of `erofs.zig`
//! on a block device of the registry, behind a `vfs.Fs`. What the system
//! image is read through when it is the root (`sysdisk.zig`); `mount(2)`
//! also puts one at a directory (`syscall.zig`), as it does a FAT32 volume,
//! and the table of mounted volumes and the counting of held files are
//! `blockfs.zig`'s, shared with `fatfs.zig`.
//!
//! Each volume has a mutex around its reader (its block buffer is the
//! volume's, and reading the disk sleeps). A file looked up is a small
//! block of the heap (`File`) holding its inode, which the node points
//! at, counted. A file's inode number is its nid plus one (nid 0 is a
//! real inode; the VFS takes 0 to mean "none"), the same each time.
//!
//! The volume is read through the page cache:
//! its inodes, directories and tables as the device's cached pages
//! (`blockfs.Cached`: read once, read ahead, in large requests), and a
//! file's data as the file's own pages (`filemap.zig`, "Files that are
//! only read"). A file gets its object at its first read, kept by the
//! volume (at most `OBJECTS_KEPT`, let go of before an unmount) and held
//! by each open file that read through it, so a read of what was read
//! before is a look in the cache and a copy, with no lock of the
//! volume's. A page that is not there is filled once: where the block's
//! place needs nothing read (a flat inode's whole block:
//! `erofs.Volume.plainBlock`) straight from the device's cache without
//! the volume's mutex, so threads that read at once do not wait for each
//! other across the disk (they took turns: N threads, N times as long a
//! read); else by the reader, with it: a compressed file's page is
//! decoded there, into the volume's window (`erofs.zig`, "Compressed
//! files"), and a pcluster that does not decode is `EIO` to the read.
//! The device's page a file's block
//! came through is not kept as well (`pagecache.forget`).
//!
//! What the image keeps, `stat` shows: modes (set-user-ID and the others
//! too), owners, groups, link counts and the modification time (also the
//! access and change time, as Linux shows them), of directories as well
//! as files. Symbolic links are read (`readlink`, and followed by the
//! VFS). Devices, FIFOs and sockets are read by the reader but not shown:
//! the VFS has no nodes for them outside `/dev` (an open task).
//!
//! Every change is `EROFS` (the `Fs` has no functions that change it). A
//! file can be read and run (`execve` reads the whole program into
//! memory), and mapped privately: a page fault reads the page it needs
//! with the address-space lock let go (`vfs.Ops.on_disk`,
//! `user_memory.handleFault`), the region holding the file
//! (`Files.holdMap`). A shared mapping that may only read is a private
//! one (the volume never changes); one that may write is refused.

const std = @import("std");
const erofs = @import("erofs.zig");
const vfs = @import("../vfs.zig");
const blk = @import("../block/device.zig");
const blockfs = @import("blockfs.zig");
const heap = @import("../heap.zig");
const pagecache = @import("../pagecache.zig");
const filemap = @import("../filemap.zig");

const log = std.log.scoped(.erofs);

const PAGE = pagecache.PAGE_SIZE;
const OBJECT_CHAINS = 64;
/// The files a volume keeps the pages of at most (each holds a `File`;
/// their pages are the page cache's, counted and given up there).
const OBJECTS_KEPT = 1024;
/// The longest path of a directory remembered between two steps of its
/// listing (`next`).
const DIR_PATH_MAX = 255;

/// A volume, mounted.
const Volume = struct {
    common: blockfs.Mounted,
    /// The device through the cache, which the reader reads.
    cached: blockfs.Cached,
    dev: blk.Device,
    vol: erofs.Volume,
    /// The cache objects of files that were read, in chains by nid
    /// (`FileObject.key`, `.next`); one at most for a file. With the
    /// volume's lock.
    objects: [OBJECT_CHAINS]?*filemap.FileObject,
    object_count: usize,
    /// The chain the next object to let go of is looked for in.
    object_hand: usize,
    /// The directory listed last, with its inode: `getdents64` asks for
    /// one entry after another by the directory's path, and looking the
    /// path up for each (from the root, through every directory on the
    /// way) took most of a listing's time. With the volume's lock.
    dir_path: [DIR_PATH_MAX]u8,
    dir_len: usize,
    dir_inode: erofs.Inode,
    /// The directory a name was asked of last by its handle (`whatIn`),
    /// with its inode (0: none): a walk asks the names of one directory
    /// one after another, and reading its inode again for each held the
    /// volume's lock longer. With the volume's lock. (The image never
    /// changes: what is kept stays right.)
    in_handle: u64,
    in_inode: erofs.Inode,
    /// Paths looked up before, and what they named (`findLocked`).
    names: blockfs.Names(erofs.Inode),
};

/// A file of a volume, as a node holds it.
const File = struct {
    mounted: *blockfs.Mounted,
    refs: std.atomic.Value(u32),
    later: blockfs.Later,
    inode: erofs.Inode,
    /// The file's cache object, held once for as long as this is, from
    /// its first read (`objectOfFile`); null before, and in the object's
    /// own `File`.
    object: ?*filemap.FileObject,
};

const Files = blockfs.Files(File);

pub const MountError = blockfs.MountError;

/// Mount the EROFS volume on the block device `device` at `path` (an
/// absolute, normalized path of a directory: the caller has checked).
/// `error.Unrecognized` for a device without one, or with one this reader
/// does not read (the log says why).
pub fn mount(device: []const u8, path: []const u8) MountError!void {
    return blockfs.mount(device, path, true, open, fsOf);
}

/// `mount` with the mount's `flags` (`mount`'s `MS_NOSUID`).
pub fn mountWith(device: []const u8, path: []const u8, flags: vfs.MountFlags) MountError!void {
    return blockfs.mountWith(device, path, true, flags, open, fsOf);
}

/// The EROFS volume on `dev` as the root filesystem (`blockfs.mountRoot`):
/// the system's image.
pub fn mountRoot(dev: *const blk.Device) MountError!void {
    return blockfs.mountRoot(dev, dev.name, true, open, fsOf);
}

/// Unmount what `mount` (of any filesystem on a block device) put at
/// `path`.
pub const unmount = blockfs.unmount;

/// How many volumes are mounted, of any filesystem on a block device: for
/// tests.
pub const mountedCount = blockfs.mountedCount;

fn open(dev: *const blk.Device, name: []const u8, _: bool) MountError!*blockfs.Mounted {
    const obj = pagecache.openDevice(dev) orelse {
        log.warn("{s}: not mounted: its blocks cannot be cached", .{name});
        return error.Unrecognized;
    };
    errdefer pagecache.closeDevice(obj);
    const v = try heap.allocator.create(Volume);
    errdefer heap.allocator.destroy(v);
    // Field by field: the volume is larger than a frame may be.
    v.common = .{ .dev = dev, .destroy = destroy, .uncache = uncacheAll };
    v.cached = .{ .inner = dev, .obj = obj };
    v.dev = v.cached.device(true);
    v.objects = @splat(null);
    v.object_count = 0;
    v.object_hand = 0;
    v.dir_len = 0;
    v.in_handle = 0;
    v.names.init();
    errdefer v.names.deinit();
    v.vol.open(.{ .ctx = &v.dev, .block_size = dev.block_size, .blocks = dev.blocks, .read = blockfs.diskRead }) catch |e| {
        log.warn("{s}: not mounted: {s}", .{ name, @errorName(e) });
        return if (e == error.Io) error.Io else error.Unrecognized;
    };
    const ev = &v.vol;
    log.info("{s}: EROFS \"{s}\", {d} blocks of {d} bytes, {d} inodes{s}", .{ name, ev.label(), ev.blocks, ev.block_size, ev.inos, if (ev.checksummed) ", superblock checksum good" else "" });
    return &v.common;
}

/// The pages that the volume `node` (a node of an EROFS volume) is on has
/// asked of the cache to read, ever: of its device's object and of the
/// objects of its files that it keeps (`pagecache.askedOf`). What a test
/// that reads again what is cached counts, rather than the cache's reads
/// of every object, which grow as requests started earlier end.
pub fn pagesAsked(node: *const vfs.Node) u64 {
    std.debug.assert(node.ops == &ops);
    const v: *Volume = @fieldParentPtr("common", Files.of(node).mounted);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var n = pagecache.askedOf(v.cached.obj);
    for (v.objects) |head| {
        var it = head;
        while (it) |fo| : (it = fo.next) n += pagecache.askedOf(&fo.obj);
    }
    return n;
}

/// The pages of the objects `pagesAsked` counts that the cache has
/// dropped to make room, ever (`pagecache.evictedOf`): a page of them
/// evicted is a page the volume may rightly be asked for again.
pub fn pagesEvicted(node: *const vfs.Node) u64 {
    std.debug.assert(node.ops == &ops);
    const v: *Volume = @fieldParentPtr("common", Files.of(node).mounted);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var n = pagecache.evictedOf(v.cached.obj);
    for (v.objects) |head| {
        var it = head;
        while (it) |fo| : (it = fo.next) n += pagecache.evictedOf(&fo.obj);
    }
    return n;
}

fn destroy(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    // (No object is left: each holds a file, and the volume was not busy.)
    std.debug.assert(v.object_count == 0);
    v.names.deinit();
    pagecache.closeDevice(v.cached.obj);
    heap.allocator.destroy(v);
}

fn fsOf(m: *blockfs.Mounted) vfs.Fs {
    return .{
        .ctx = m,
        .kind = "erofs",
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .readlink = readLink,
        .mode_of = modeOf,
        .owner_of = ownerOf,
        .meta_of = metaOf,
        .meta_at = metaAt,
        .busy = blockfs.busy,
        .what = what,
        .node_of = nodeOf,
        .file_meta = fileMeta,
        .link_of = linkOf,
        // A directory's place on the volume, which never changes.
        .dirs_last = true,
        .list = list,
        .what_in = whatIn,
    };
}

fn volumeOf(ctx: *anyopaque) *Volume {
    return @fieldParentPtr("common", blockfs.mountedOf(ctx));
}

const ops: vfs.Ops = .{
    .read = read,
    .read_checked = readChecked,
    .read_user = readUser,
    .meta = meta,
    .retain = Files.retain,
    .release = releaseFile,
    .hold_map = holdMap,
    .on_disk = true,
};

/// `vfs.Ops.release`: as `Files.release`, and the file's hold on its
/// cache object goes with it.
fn releaseFile(node: *const vfs.Node) void {
    const f = Files.of(node);
    if (f.refs.fetchSub(1, .acq_rel) != 1) return;
    if (f.object) |fo| filemap.put(fo);
    const m = f.mounted;
    heap.allocator.destroy(f);
    _ = m.open.fetchSub(1, .release);
}

/// `vfs.Ops.hold_map`: as `Files.holdMap`, given up through `releaseFile`.
fn holdMap(node: *const vfs.Node, take: bool, _: bool) void {
    if (take) Files.retain(node) else blockfs.releaseLater(&Files.of(node).later, node.*);
}

// Files' pages in the cache

fn chainOf(v: *Volume, nid: u64) *?*filemap.FileObject {
    return &v.objects[@intCast(nid % OBJECT_CHAINS)];
}

/// The cache object of the file `f`, held by `f` from now on: the one it
/// has, the one its volume keeps for the inode, or a new one, which the
/// volume keeps (`FileObject.cached`). Null without memory (the caller
/// reads without it).
noinline fn objectOfFile(v: *Volume, f: *File) ?*filemap.FileObject {
    if (@atomicLoad(?*filemap.FileObject, &f.object, .acquire)) |fo| return fo;
    v.common.lock.lock();
    defer v.common.lock.unlock();
    if (f.object) |fo| return fo;
    const nid = f.inode.nid;
    var it = chainOf(v, nid).*;
    while (it) |fo| : (it = fo.next) {
        if (fo.key != nid) continue;
        filemap.get(fo);
        @atomicStore(?*filemap.FileObject, &f.object, fo, .release);
        return fo;
    }
    if (v.object_count >= OBJECTS_KEPT) letOneGo(v);
    // A `File` of the object's own (the caller's goes with its
    // descriptor), which holds no object itself.
    const own = Files.make(&v.common) orelse return null;
    own.inode = f.inode;
    own.object = null;
    const own_node: vfs.Node = .{ .size = own.inode.size, .ctx = @intFromPtr(own), .ops = &ops, .ino = nid + 1 };
    const fo = filemap.create(&object_fs, &own_node, nid, own.inode.size) orelse {
        releaseFile(&own_node);
        return null;
    };
    releaseFile(&own_node); // (the object has its own hold on it now)
    const head = chainOf(v, nid);
    fo.next = head.*;
    head.* = fo;
    v.object_count += 1;
    // The volume's hold (its pages stay from one open to the next); the
    // one `create` gave is `f`'s.
    filemap.get(fo);
    fo.cached = true;
    @atomicStore(?*filemap.FileObject, &f.object, fo, .release);
    return fo;
}

/// The volume (locked) no longer keeps `fo`: it goes with its last other
/// hold.
fn uncache(fo: *filemap.FileObject) void {
    if (!fo.cached) return;
    fo.cached = false;
    filemap.put(fo);
}

/// Too many objects kept: one that no open file holds is let go of, the
/// next one found from where the last was (`v` locked).
fn letOneGo(v: *Volume) void {
    for (0..OBJECT_CHAINS) |_| {
        const chain = v.object_hand;
        v.object_hand = (v.object_hand + 1) % OBJECT_CHAINS;
        var it = v.objects[chain];
        while (it) |fo| : (it = fo.next) {
            if (fo.cached and filemap.holds(fo) == 1) {
                uncache(fo);
                return;
            }
        }
    }
}

/// `blockfs.Mounted.uncache`: before the volume is unmounted, nothing is
/// kept (each object holds a file, and would make the volume busy).
fn uncacheAll(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    for (&v.objects) |*chain| {
        const head = chain.*;
        var it = head;
        while (it) |fo| : (it = fo.next) uncache(fo);
    }
}

const object_fs: filemap.Fs = .{ .read = objectRead, .write = objectWrite, .forget = objectForget };

/// `filemap.Fs.read`: a page of the file, zeroes past its end.
fn objectRead(fo: *filemap.FileObject, offset: u64, buf: []u8) filemap.IoError!void {
    const f = Files.of(&fo.file);
    const v: *Volume = @fieldParentPtr("common", f.mounted);
    const size = f.inode.size;
    if (offset >= size) return @memset(buf, 0);
    // A whole block of the volume whose place needs nothing read: from
    // the device's cache into the page, without the volume's mutex (the
    // reader's buffer is not used). Readers of other pages, and of other
    // files, are not waited for while the disk is read.
    if (buf.len == PAGE and offset % PAGE == 0 and v.vol.block_size == PAGE) {
        if (v.vol.plainBlock(&f.inode, offset / PAGE)) |b| {
            const n = pagecache.read(v.cached.obj, b * PAGE, buf) catch return error.Io;
            if (n != PAGE) return error.Io;
            if (size - offset < PAGE) @memset(buf[@intCast(size - offset)..], 0);
            // The file's page has it now: not the device's as well.
            _ = pagecache.forget(v.cached.obj, b, 1);
            return;
        }
    }
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const n = v.vol.read(&f.inode, offset, buf) catch return error.Io;
    @memset(buf[n..], 0);
}

/// `filemap.Fs.write`: nothing of the volume is ever written (and no
/// page of it is ever dirty: a shared mapping that may write is refused).
fn objectWrite(_: *filemap.FileObject, _: u64, _: []const u8) filemap.IoError!void {
    return error.ReadOnly;
}

/// `filemap.Fs.forget`: out of its chain, if nobody found it again.
fn objectForget(fo: *filemap.FileObject, _: bool, seen: u64) bool {
    const v: *Volume = @fieldParentPtr("common", Files.of(&fo.file).mounted);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    if (!filemap.isIdle(fo, seen)) return false;
    var at = chainOf(v, fo.key);
    while (at.*) |one| : (at = &one.next) {
        if (one == fo) {
            at.* = one.next;
            v.object_count -= 1;
            break;
        }
    }
    return true;
}

/// The inode at `path` (links not followed) into `out`, with the volume
/// locked; false if there is none or it cannot be read (a read failed,
/// or what is on the volume is damaged: then the path names nothing).
fn find(v: *Volume, path: []const u8, out: *erofs.Inode) bool {
    v.common.lock.lock();
    defer v.common.lock.unlock();
    return findLocked(v, path, out);
}

/// `find` with the volume locked. A path looked up before is not walked
/// again (`blockfs.Names`: the volume never changes, so what a path named
/// it names for as long as the volume is mounted).
fn findLocked(v: *Volume, path: []const u8, out: *erofs.Inode) bool {
    switch (v.names.get(path)) {
        .value => |known| {
            out.* = known.*;
            return true;
        },
        .nothing => return false,
        .unknown => {},
    }
    v.vol.lookupInto(path, out) catch |e| {
        // (Only what the volume says is not there: a read that failed
        // may work the next time.)
        if (e == error.NotFound or e == error.NotDirectory) v.names.put(path, null);
        return false;
    };
    v.names.put(path, out);
    return true;
}

/// `vfs.Fs.lookup`: a node for the regular file at `path`, or null.
fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const v = volumeOf(ctx);
    const f = Files.make(&v.common) orelse return null;
    f.object = null;
    if (!find(v, path, &f.inode) or f.inode.kind != .file) {
        const node: vfs.Node = .{ .size = 0, .ctx = @intFromPtr(f), .ops = &ops };
        releaseFile(&node);
        return null;
    }
    return .{ .size = f.inode.size, .ctx = @intFromPtr(f), .ops = &ops, .ino = f.inode.nid + 1 };
}

/// `vfs.Fs.what`: what `path` names, its nid plus one as the handle.
fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    whatLocked(v, path, out, target);
}

/// `what` with the volume locked, in a frame of its own (the inode).
noinline fn whatLocked(v: *Volume, path: []const u8, out: *vfs.What, target: []u8) void {
    out.* = .{};
    var ino: erofs.Inode = undefined;
    switch (v.names.get(path)) {
        .value => |known| ino = known.*,
        .nothing => {
            out.kind = .none;
            return;
        },
        .unknown => {
            v.vol.lookupInto(path, &ino) catch |e| {
                // A read that failed, or damage, is not kept: `unknown`.
                if (e == error.NotFound or e == error.NotDirectory) {
                    v.names.put(path, null);
                    out.kind = .none;
                }
                return;
            };
            v.names.put(path, &ino);
        },
    }
    whatOfInode(v, &ino, out, target);
}

/// `vfs.Fs.what_in`: `what` of `name` in the directory whose nid is
/// `dir - 1`, found in it by name, not by the path from the root.
fn whatIn(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    whatInLocked(v, dir, name, out, target);
}

/// `whatIn` with the volume locked, in a frame of its own (an inode).
noinline fn whatInLocked(v: *Volume, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
    out.* = .{};
    if (v.in_handle != dir) {
        v.in_handle = 0;
        v.vol.inode(dir - 1, &v.in_inode) catch return;
        v.in_handle = dir;
    }
    var ino: erofs.Inode = undefined;
    v.vol.find(&v.in_inode, name, &ino) catch |e| {
        if (e == error.NotFound or e == error.NotDirectory) out.kind = .none;
        return;
    };
    whatOfInode(v, &ino, out, target);
}

/// The rest of `what` once the inode is found: its kind, its handle, a
/// link's target.
fn whatOfInode(v: *Volume, ino: *const erofs.Inode, out: *vfs.What, target: []u8) void {
    out.handle = ino.nid + 1;
    switch (ino.kind) {
        .file => out.kind = .file,
        .directory => out.kind = .directory,
        .symlink => {
            out.target_len = v.vol.readLink(ino, target) catch return;
            out.kind = .symlink;
        },
        else => out.kind = .other,
    }
}

/// `vfs.Fs.node_of`: the node of the file whose nid is `handle - 1`.
fn nodeOf(ctx: *anyopaque, handle: u64, _: *const vfs.Name) ?vfs.Node {
    const v = volumeOf(ctx);
    const f = Files.make(&v.common) orelse return null;
    f.object = null;
    const ok = blk: {
        v.common.lock.lock();
        defer v.common.lock.unlock();
        v.vol.inode(handle - 1, &f.inode) catch break :blk false;
        break :blk f.inode.kind == .file;
    };
    if (!ok) {
        const node: vfs.Node = .{ .size = 0, .ctx = @intFromPtr(f), .ops = &ops };
        releaseFile(&node);
        return null;
    }
    return .{ .size = f.inode.size, .ctx = @intFromPtr(f), .ops = &ops, .ino = handle };
}

/// `vfs.Fs.file_meta`: what `stat` says of the file whose nid is
/// `handle - 1`, as its node's `meta` says it, with no node made (no
/// record of an open file taken from the heap and given back).
fn fileMeta(ctx: *anyopaque, handle: u64, out: *vfs.FileMeta) bool {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var ino: erofs.Inode = undefined;
    v.vol.inode(handle - 1, &ino) catch return false;
    if (ino.kind != .file) return false;
    out.* = .{ .size = ino.size, .meta = metaFor(&ino) };
    return true;
}

/// `vfs.Fs.link_of`: the target of the link whose nid is `handle - 1`.
fn linkOf(ctx: *anyopaque, handle: u64, buf: []u8) ?usize {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var ino: erofs.Inode = undefined;
    v.vol.inode(handle - 1, &ino) catch return null;
    if (ino.kind != .symlink) return null;
    return v.vol.readLink(&ino, buf) catch null;
}

fn isDir(ctx: *anyopaque, path: []const u8) bool {
    var ino: erofs.Inode = undefined;
    return find(volumeOf(ctx), path, &ino) and ino.kind == .directory;
}

/// `vfs.Fs.next`: the cookie is the reader's (a byte position in the
/// directory). Devices, FIFOs and sockets are passed over.
fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const ino = listedDir(v, dir) orelse return null;
    return nextLocked(v, ino, cookie, name_buf);
}

/// The inode of the directory `dir`, with the volume locked; null if it
/// is not one. The directory listed last is not looked up again (the
/// volume never changes: its inode is what it was).
fn listedDir(v: *Volume, dir: []const u8) ?*const erofs.Inode {
    if (v.dir_len == 0 or !std.mem.eql(u8, v.dir_path[0..v.dir_len], dir)) {
        v.dir_len = 0;
        if (!findLocked(v, dir, &v.dir_inode)) return null;
        if (dir.len <= DIR_PATH_MAX) {
            @memcpy(v.dir_path[0..dir.len], dir);
            v.dir_len = dir.len;
        }
    }
    return if (v.dir_inode.kind == .directory) &v.dir_inode else null;
}

/// `vfs.Fs.list`: what `next` gives, a stage at a time
/// (`vfs.listGathered`): the directory found once a stage, under the
/// volume's lock, and its entries handed over with the lock let go of.
fn list(ctx: *anyopaque, dir: []const u8, cookie: *u64, to: *vfs.List) void {
    vfs.listGathered(ctx, gather, next, dir, cookie, to);
}

/// `vfs.listGathered`'s `gather` (`list`).
fn gather(ctx: *anyopaque, dir: []const u8, at: *u64, g: *vfs.Gathered, name_buf: []u8) vfs.Gather {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    const ino = listedDir(v, dir) orelse return .failed;
    while (true) {
        var past = at.*;
        const e = nextLocked(v, ino, &past, name_buf) orelse {
            at.* = past;
            return .end;
        };
        if (!g.add(&e, past)) return .more;
        at.* = past;
    }
}

/// `next` of the directory `ino`, with the volume locked.
fn nextLocked(v: *Volume, ino: *const erofs.Inode, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    var e: erofs.DirEntry = undefined;
    while (v.vol.nextEntry(ino, cookie, name_buf, &e) catch return null) {
        var t = e.file_type;
        if (t == erofs.ft.UNKNOWN) {
            // The entry does not say: its inode does.
            var child: erofs.Inode = undefined;
            v.vol.inode(e.nid, &child) catch continue;
            t = switch (child.kind) {
                .file => erofs.ft.REG,
                .directory => erofs.ft.DIR,
                .symlink => erofs.ft.SYMLINK,
                else => continue,
            };
        }
        return .{ .name = e.name, .kind = switch (t) {
            erofs.ft.REG => .file,
            erofs.ft.DIR => .directory,
            erofs.ft.SYMLINK => .symlink,
            else => continue,
        }, .ino = e.nid + 1 }; // the number `stat` gives (`metaFor`)
    }
    return null;
}

/// `vfs.Fs.readlink`: the target of the symbolic link at `path`, copied
/// into `buf` as far as it fits; null if it is not one.
fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var ino: erofs.Inode = undefined;
    if (!findLocked(v, path, &ino)) return null;
    if (ino.kind != .symlink) return null;
    return v.vol.readLink(&ino, buf) catch null;
}

fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
    var ino: erofs.Inode = undefined;
    return if (find(volumeOf(ctx), path, &ino)) ino.permissions() else null;
}

fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
    var ino: erofs.Inode = undefined;
    return if (find(volumeOf(ctx), path, &ino)) .{ ino.uid, ino.gid } else null;
}

/// `vfs.Fs.meta_of`: what `stat` says of a directory (or anything) at
/// `path`.
fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
    var ino: erofs.Inode = undefined;
    if (!find(volumeOf(ctx), path, &ino)) return false;
    out.* = metaFor(&ino);
    return true;
}

/// `vfs.Fs.meta_at`: what `stat` says of the inode whose handle `what`
/// gave (its place on the volume, `nid + 1`), by the handle with no path
/// walked.
fn metaAt(ctx: *anyopaque, handle: u64, out: *vfs.Meta) bool {
    if (handle == 0) return false;
    const v = volumeOf(ctx);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    var ino: erofs.Inode = undefined;
    v.vol.inode(handle - 1, &ino) catch return false;
    out.* = metaFor(&ino);
    return true;
}

fn metaFor(ino: *const erofs.Inode) vfs.Meta {
    return .{ .atime = ino.mtime, .mtime = ino.mtime, .ctime = ino.mtime, .nlink = ino.nlink, .mode = ino.permissions(), .uid = ino.uid, .gid = ino.gid, .ino = ino.nid + 1 };
}

/// `vfs.Ops.read_checked`: a damaged file is an I/O error, as Linux says.
fn readChecked(node: *const vfs.Node, offset: u64, buf: []u8) vfs.Error!usize {
    const f = Files.of(node);
    const v: *Volume = @fieldParentPtr("common", f.mounted);
    // Through the file's pages in the cache (`objectOfFile`): what was
    // read before is a look there and a copy, the volume not asked.
    if (objectOfFile(v, f)) |fo| return pagecache.read(&fo.obj, offset, buf) catch error.Io;
    // (No memory for an object: the reader, with its lock.)
    v.common.lock.lock();
    defer v.common.lock.unlock();
    return v.vol.read(&f.inode, offset, buf) catch error.Io;
}

fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    return readChecked(node, offset, buf) catch 0;
}

/// `vfs.Ops.read_user`: from the file's pages in the cache straight into
/// the program's memory (without an object, stopped at once: the caller
/// reads through a buffer).
fn readUser(node: *const vfs.Node, offset: u64, addr: u64, len: usize) vfs.Error!vfs.UserRead {
    const f = Files.of(node);
    const v: *Volume = @fieldParentPtr("common", f.mounted);
    const fo = objectOfFile(v, f) orelse return .{ .n = 0, .stopped = true };
    const r = pagecache.readUser(&fo.obj, offset, addr, len) catch return error.Io;
    return .{ .n = r.n, .stopped = r.stopped };
}

fn meta(node: *const vfs.Node) vfs.Meta {
    return metaFor(&Files.of(node).inode);
}
