//! Read-only filesystem backed by a ustar archive in memory (the initrd).
//!
//! The root's archive is indexed once, when it is mounted (`tar.Index`): a
//! lookup is a hash of the path and one compare, a listing goes from one
//! name of a directory to the next. An archive without an index (one
//! `use` is given, or the root's if there was no memory for it) is found
//! in by scanning its 512-byte headers on every lookup. File data is
//! served directly from the archive without copying.
//!
//! A directory is whatever some file is in: `bin` exists because
//! `bin/hello` does, whether or not the archive has an entry for it.

const std = @import("std");

const tar = @import("tar.zig");
const vfs = @import("../vfs.zig");
const heap = @import("../heap.zig");
const random = @import("../random.zig");

const log = std.log.scoped(.tarfs);

/// An archive and its index, if it has one: a filesystem's `ctx`.
const Archive = struct {
    image: []const u8 = &.{},
    index: ?tar.Index = null,
};

/// The root's archive (`init`), for as long as the kernel runs, and the
/// one `use` was given last.
var root: Archive = .{};
var other: Archive = .{};

fn of(ctx: *anyopaque) *const Archive {
    return @ptrCast(@alignCast(ctx));
}

/// Node operations shared by every tarfs file. `Node.ctx` holds a pointer to the file data.
const ops = vfs.Ops{ .read = read, .mode = modeOf };

/// `vfs.Ops.mode`: the permission bits of its tar header, which is the
/// 512 bytes before the file's data.
fn modeOf(node: *const vfs.Node) u16 {
    const header: [*]const u8 = @ptrFromInt(node.ctx - 512);
    return @truncate(tar.octal(header[100..108]) & 0o7777);
}

/// `vfs.Fs.lookup` implementation: find the regular file at `path` and return
/// a node for it, or null if there is none. Directories are not returned.
fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
    const a = of(ctx);
    const want = tar.normalize(path);
    const e = (if (a.index) |*x| x.file(want) else tar.scanFile(a.image, want)) orelse return null;
    return .{ .size = e.data.len, .ctx = @intFromPtr(e.data.ptr), .ops = &ops, .ino = tar.inoOf(a.image, e) };
}

/// `vfs.Fs.is_dir` implementation: `path` is a directory if a file is
/// somewhere below it, or the archive has a directory entry for it.
fn isDirectory(ctx: *anyopaque, path: []const u8) bool {
    const a = of(ctx);
    const want = tar.normalize(path);
    return if (a.index) |*x| x.isDir(want) else tar.scanIsDir(a.image, want);
}

/// `vfs.Fs.next` implementation: the cookie is where the listing is (the
/// index's, or the offset of the next archive header to look at).
fn nextEntry(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
    const a = of(ctx);
    const entry = if (a.index) |*x| x.nextIn(tar.normalize(dir), cookie, name_buf) orelse return null else blk: {
        var offset: usize = @intCast(cookie.*);
        defer cookie.* = offset;
        break :blk tar.nextInDirectory(a.image, tar.normalize(dir), &offset, name_buf) orelse return null;
    };
    // A file's inode number is the one `stat` gives (`tar.inoOf`, as
    // `lookup`'s node has it).
    return .{ .name = entry.name, .kind = if (entry.link) .symlink else if (entry.directory) .directory else .file, .ino = entry.ino };
}

/// `vfs.Fs.readlink` implementation.
fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
    const a = of(ctx);
    const want = tar.normalize(path);
    const target = (if (a.index) |*x| x.linkTarget(want) else tar.linkTarget(a.image, want)) orelse return null;
    const n = @min(target.len, buf.len);
    @memcpy(buf[0..n], target[0..n]);
    return target.len;
}

/// `vfs.Ops.read` implementation: copy up to `buf.len` bytes starting at
/// `offset` into `buf`. Returns the number of bytes copied, or 0 if `offset`
/// is at or beyond the end of the file.
fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
    if (offset >= node.size) return 0;
    const data: [*]const u8 = @ptrFromInt(node.ctx);
    const n = @min(buf.len, node.size - offset);
    @memcpy(buf[0..n], data[offset..][0..n]);
    return n;
}

/// Use the tar archive `image` as the root's filesystem, indexed, and log
/// (at debug level) the files it contains. Once, at boot.
///
/// `image` is not copied and must stay valid for as long as the filesystem is
/// used. Returns a `vfs.Fs` to pass to `vfs.mountRoot`.
pub fn init(image: []const u8) vfs.Fs {
    root = .{ .image = image };
    if (tar.Index.build(heap.allocator, image, random.int(u64))) |x| {
        root.index = x;
        log.info("initrd: {d} names indexed in {d} KiB", .{ x.names.len, x.bytes() / 1024 });
    } else |e| log.warn("initrd: not indexed ({s}): every lookup walks the archive", .{@errorName(e)});
    var off: usize = 0;
    while (tar.next(image, &off)) |e| {
        if (tar.isFile(e)) log.debug("/{s}{s}{s} ({d} bytes)", .{ e.prefix, if (e.prefix.len != 0) "/" else "", e.name, e.data.len });
    }
    return fsOf(&root);
}

/// A filesystem of `image` without the list of files in the log: the
/// root's (indexed) if it is the root's archive; else one found in by
/// walking its headers, good until the next `use` (for tests, which read
/// small archives of their own, and the driver loader).
pub fn use(image: []const u8) vfs.Fs {
    if (image.ptr == root.image.ptr and image.len == root.image.len) return fsOf(&root);
    other = .{ .image = image };
    return fsOf(&other);
}

/// An indexed archive's own directory's handle (`what`); every other
/// directory's is its place in the index, above it.
const ROOT_HANDLE: u64 = 1;

/// `vfs.Fs.what` of an indexed archive: what the VFS finds asking the
/// other calls in turn (`vfs.whatIn`), in one look in the index, with a
/// directory's handle (`ROOT_HANDLE`, or its name's place in the index
/// after it), which is the same for as long as the archive is mounted
/// (`vfs.Fs.dirs_last`): an overlay over the archive (the test kernel's
/// own cases) keeps its directories by it. A file has none: it is found
/// by its path.
fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
    const x = &of(ctx).index.?;
    out.* = .{ .kind = .none };
    const want = tar.normalize(path);
    if (want.len == 0) {
        out.* = .{ .kind = .directory, .handle = ROOT_HANDLE };
        return;
    }
    const n = x.get(want) orelse return;
    if (x.linkTarget(want)) |t| {
        const k = @min(t.len, target.len);
        @memcpy(target[0..k], t[0..k]);
        out.* = .{ .kind = .symlink, .target_len = t.len };
        return;
    }
    if (n.file != 0) {
        out.kind = .file;
        return;
    }
    if (n.flags & (tar.Index.Name.BELOW | tar.Index.Name.DIR_ENTRY) != 0) {
        out.* = .{ .kind = .directory, .handle = ROOT_HANDLE + 1 + x.indexOf(n) };
    }
}

fn fsOf(a: *Archive) vfs.Fs {
    var fs: vfs.Fs = .{ .ctx = a, .lookup = lookup, .is_dir = isDirectory, .next = nextEntry, .readlink = readLink, .kind = "tarfs" };
    if (a.index != null) {
        fs.what = what;
        fs.dirs_last = true;
    }
    return fs;
}
