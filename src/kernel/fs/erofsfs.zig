//! EROFS volumes mounted in the VFS, read-only: the reader of `erofs.zig`
//! on a block device of the registry, behind a `vfs.Fs`. What the system
//! image will be read through (`docs/todo.md`, 11.6); today `mount(2)`
//! puts one at a directory (`syscall.zig`), as it does a FAT32 volume,
//! and the table of mounted volumes and the counting of held files are
//! `blockfs.zig`'s, shared with `fatfs.zig`.
//!
//! Each volume has a mutex around its reader (its block buffer is the
//! volume's, and reading the disk sleeps). Its files are on a disk
//! (`vfs.Ops.on_disk`), so `read` calls in with up to 64 KiB at a time,
//! not 256 bytes. In 256-byte pieces a 4 KiB `read` was 16 calls, each
//! taking the mutex; with two threads reading, the mutex went to each in
//! turn (`Mutex.unlock` hands it to the longest waiter), each piece found
//! the other thread's block in the buffer, and every piece read the disk
//! again: 2.8 ms a 4 KiB read with two threads, against 90 µs with one.
//! A file looked up is a small block of the heap (`File`) holding its
//! inode, which the node points at, counted. A file's inode number is its nid plus one (nid 0 is a
//! real inode; the VFS takes 0 to mean "none"), the same each time.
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
//! memory), and mapped as FAT32's are: the pages a mapping covers are
//! read when it is made (a page fault cannot read a disk), and it is
//! then memory of its own (`user_memory.mmap`); a shared mapping can only
//! be read, and is the same as a private one.

const std = @import("std");
const erofs = @import("erofs.zig");
const vfs = @import("../vfs.zig");
const blk = @import("../block/device.zig");
const blockfs = @import("blockfs.zig");
const heap = @import("../heap.zig");

const log = std.log.scoped(.erofs);

/// A volume, mounted.
const Volume = struct {
    common: blockfs.Mounted,
    vol: erofs.Volume,
};

/// A file of a volume, as a node holds it.
const File = struct {
    mounted: *blockfs.Mounted,
    refs: std.atomic.Value(u32),
    inode: erofs.Inode,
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

/// Unmount what `mount` (of any filesystem on a block device) put at
/// `path`.
pub const unmount = blockfs.unmount;

/// How many volumes are mounted, of any filesystem on a block device: for
/// tests.
pub const mountedCount = blockfs.mountedCount;

fn open(dev: *const blk.Device, name: []const u8, _: bool) MountError!*blockfs.Mounted {
    const v = try heap.allocator.create(Volume);
    errdefer heap.allocator.destroy(v);
    v.common = .{ .dev = dev, .destroy = destroy };
    v.vol.open(.{ .ctx = dev, .block_size = dev.block_size, .blocks = dev.blocks, .read = blockfs.diskRead }) catch |e| {
        log.warn("{s}: not mounted: {s}", .{ name, @errorName(e) });
        return if (e == error.Io) error.Io else error.Unrecognized;
    };
    const ev = &v.vol;
    log.info("{s}: EROFS \"{s}\", {d} blocks of {d} bytes, {d} inodes{s}", .{ name, ev.label(), ev.blocks, ev.block_size, ev.inos, if (ev.checksummed) ", superblock checksum good" else "" });
    return &v.common;
}

fn destroy(m: *blockfs.Mounted) void {
    const v: *Volume = @fieldParentPtr("common", m);
    heap.allocator.destroy(v);
}

fn fsOf(m: *blockfs.Mounted) vfs.Fs {
    return .{
        .ctx = m,
        .lookup = lookup,
        .is_dir = isDir,
        .next = next,
        .readlink = readLink,
        .mode_of = modeOf,
        .owner_of = ownerOf,
        .meta_of = metaOf,
        .busy = blockfs.busy,
    };
}

fn volumeOf(ctx: *anyopaque) *Volume {
    return @fieldParentPtr("common", blockfs.mountedOf(ctx));
}

const ops: vfs.Ops = .{
    .read = read,
    .read_checked = readChecked,
    .meta = meta,
    .retain = Files.retain,
    .release = Files.release,
    .on_disk = true,
};

/// The inode at `path` (links not followed) into `out`, with the volume
/// locked; false if there is none or it cannot be read (a read failed,
/// or what is on the volume is damaged: then the path names nothing).
fn find(v: *Volume, path: []const u8, out: *erofs.Inode) bool {
    v.common.lock.lock();
    defer v.common.lock.unlock();
    v.vol.lookupInto(path, out) catch return false;
    return true;
}

/// `vfs.Fs.lookup`: a node for the regular file at `path`, or null.
fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const v = volumeOf(ctx);
    const f = Files.make(&v.common) orelse return null;
    if (!find(v, path, &f.inode) or f.inode.kind != .file) {
        const node: vfs.Node = .{ .size = 0, .ctx = @intFromPtr(f), .ops = &ops };
        Files.release(&node);
        return null;
    }
    return .{ .size = f.inode.size, .ctx = @intFromPtr(f), .ops = &ops, .ino = f.inode.nid + 1 };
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
    var ino: erofs.Inode = undefined;
    v.vol.lookupInto(dir, &ino) catch return null;
    if (ino.kind != .directory) return null;
    var e: erofs.DirEntry = undefined;
    while (v.vol.nextEntry(&ino, cookie, name_buf, &e) catch return null) {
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
        } };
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
    v.vol.lookupInto(path, &ino) catch return null;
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

fn metaFor(ino: *const erofs.Inode) vfs.Meta {
    return .{ .atime = ino.mtime, .mtime = ino.mtime, .ctime = ino.mtime, .nlink = ino.nlink, .mode = ino.permissions(), .uid = ino.uid, .gid = ino.gid, .ino = ino.nid + 1 };
}

/// `vfs.Ops.read_checked`: a damaged file is an I/O error, as Linux says.
fn readChecked(node: *const vfs.Node, offset: u64, buf: []u8) vfs.Error!usize {
    const f = Files.of(node);
    const v: *Volume = @fieldParentPtr("common", f.mounted);
    v.common.lock.lock();
    defer v.common.lock.unlock();
    return v.vol.read(&f.inode, offset, buf) catch error.Io;
}

fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    return readChecked(node, offset, buf) catch 0;
}

fn meta(node: *const vfs.Node) vfs.Meta {
    return metaFor(&Files.of(node).inode);
}
