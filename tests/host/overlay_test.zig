//! Host tests for the overlay (`src/kernel/fs/overlay.zig`): a myfs volume
//! on a disk in memory laid over an EROFS image made in memory, each
//! reached through a `vfs.Fs` of its own here (what `myfsfs.zig` and
//! `erofsfs.zig` are in the kernel, without the page cache):
//!
//! - a seeded random sequence of operations (files made, written, removed
//!   and made again, directories made and removed, renames over what is
//!   there, hard and symbolic links, modes and owners) applied both to the
//!   overlay and to a model of one plain tree, with the overlay's rules
//!   (a directory the image has, or has a part of, is not renamed; a file
//!   of the image is not written yet); results agree error for error, and
//!   after every few operations the two are compared whole (names, types,
//!   modes, owners, contents, link targets), the volume committed, checked
//!   (`fsck`) and opened again; the image's bytes never change;
//! - one case each for what the random sequence does not show: whiteouts
//!   and opaque directories on the volume, a listing's positions, the
//!   directories copied up with the image's times, and the handles kept
//!   by the cache of names.
//!
//! Seeds and bounds are fixed, and said where they are used.

const std = @import("std");
const vfs = @import("vfs");
const erofs = @import("erofs");
const mkerofs = @import("mkerofs");
const myfs = @import("myfs");
const myfs_test = @import("myfs_test.zig");
const overlay = vfs.overlay;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;
const gpa = std.testing.allocator;

const Disk = myfs_test.Disk;
const Volume = myfs.Volume;

// ---------------------------------------------------------------------------
// The image: an EROFS volume in memory, as a `vfs.Fs`

const Image = struct {
    bytes: []u8,
    vol: *erofs.Volume,
    fs: vfs.Fs,

    fn make(tree: []const mkerofs.Node) !*Image {
        const img = try gpa.create(Image);
        errdefer gpa.destroy(img);
        img.bytes = try mkerofs.make(gpa, tree, .{ .block_size = 512 });
        errdefer gpa.free(img.bytes);
        img.vol = try gpa.create(erofs.Volume);
        errdefer gpa.destroy(img.vol);
        try img.vol.open(.{ .ctx = img, .block_size = 512, .blocks = img.bytes.len / 512, .read = readFn });
        img.fs = .{
            .ctx = img,
            .lookup = lookup,
            .is_dir = isDir,
            .next = next,
            .readlink = readLink,
            .mode_of = modeOf,
            .owner_of = ownerOf,
            .meta_of = metaOf,
            .what = what,
        };
        return img;
    }

    fn deinit(img: *Image) void {
        gpa.destroy(img.vol);
        gpa.free(img.bytes);
        gpa.destroy(img);
    }

    fn readFn(ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void {
        const img: *const Image = @ptrCast(@alignCast(ctx));
        const at: usize = @intCast(lba * 512);
        if (at + @as(usize, count) * 512 > img.bytes.len) return error.Io;
        @memcpy(buf[0 .. @as(usize, count) * 512], img.bytes[at..][0 .. @as(usize, count) * 512]);
    }

    fn of(ctx: *anyopaque) *Image {
        return @ptrCast(@alignCast(ctx));
    }

    fn find(img: *Image, path: []const u8, out: *erofs.Inode) bool {
        img.vol.lookupInto(path, out) catch return false;
        return true;
    }

    /// A file's node holds a copy of its inode.
    const File = struct { img: *Image, ino: erofs.Inode };
    const ops: vfs.Ops = .{ .read = read, .release = release };

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const img = of(ctx);
        var ino: erofs.Inode = undefined;
        if (!img.find(path, &ino) or ino.kind != .file) return null;
        const f = gpa.create(File) catch return null;
        f.* = .{ .img = img, .ino = ino };
        return .{ .size = ino.size, .ctx = @intFromPtr(f), .ops = &ops, .ino = ino.nid + 1 };
    }

    fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
        const f: *File = @ptrFromInt(node.ctx);
        return f.img.vol.read(&f.ino, offset, buf) catch 0;
    }

    fn release(node: *const vfs.Node) void {
        gpa.destroy(@as(*File, @ptrFromInt(node.ctx)));
    }

    fn isDir(ctx: *anyopaque, path: []const u8) bool {
        var ino: erofs.Inode = undefined;
        return of(ctx).find(path, &ino) and ino.kind == .directory;
    }

    fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
        const img = of(ctx);
        var ino: erofs.Inode = undefined;
        if (!img.find(dir, &ino) or ino.kind != .directory) return null;
        var e: erofs.DirEntry = undefined;
        while (img.vol.nextEntry(&ino, cookie, name_buf, &e) catch return null) {
            return .{ .name = e.name, .kind = switch (e.file_type) {
                erofs.ft.REG => .file,
                erofs.ft.DIR => .directory,
                erofs.ft.SYMLINK => .symlink,
                else => continue,
            } };
        }
        return null;
    }

    fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
        const img = of(ctx);
        var ino: erofs.Inode = undefined;
        if (!img.find(path, &ino) or ino.kind != .symlink) return null;
        return img.vol.readLink(&ino, buf) catch null;
    }

    fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
        var ino: erofs.Inode = undefined;
        return if (of(ctx).find(path, &ino)) ino.permissions() else null;
    }

    fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
        var ino: erofs.Inode = undefined;
        return if (of(ctx).find(path, &ino)) .{ ino.uid, ino.gid } else null;
    }

    fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
        var ino: erofs.Inode = undefined;
        if (!of(ctx).find(path, &ino)) return false;
        out.* = .{ .atime = ino.mtime, .mtime = ino.mtime, .ctime = ino.mtime, .nlink = ino.nlink, .mode = ino.permissions(), .uid = ino.uid, .gid = ino.gid, .ino = ino.nid + 1 };
        return true;
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
        const img = of(ctx);
        out.* = .{};
        var ino: erofs.Inode = undefined;
        img.vol.lookupInto(path, &ino) catch |e| {
            if (e == error.NotFound or e == error.NotDirectory) out.kind = .none;
            return;
        };
        out.handle = ino.nid + 1;
        out.kind = switch (ino.kind) {
            .file => .file,
            .directory => .directory,
            .symlink => blk: {
                out.target_len = img.vol.readLink(&ino, target) catch return;
                break :blk .symlink;
            },
            else => .other,
        };
    }
};

// ---------------------------------------------------------------------------
// The state: a myfs volume, as a `vfs.Fs` with the calls for a layer

const State = struct {
    disk: *Disk,
    vol: *Volume,
    fs: vfs.Fs,
    /// The time each change is stamped with (advanced by `tick`).
    now: i64 = 1_800_000_000 * std.time.ns_per_s,

    fn make() !*State {
        const s = try gpa.create(State);
        errdefer gpa.destroy(s);
        s.* = .{ .disk = try Disk.init(8 << 20, 512), .vol = undefined, .fs = undefined };
        errdefer s.disk.deinit();
        s.vol = try myfs_test.makeOn(s.disk);
        s.fill();
        return s;
    }

    fn fill(s: *State) void {
        s.fs = .{
            .ctx = s,
            .lookup = lookup,
            .is_dir = isDir,
            .next = next,
            .readlink = readLink,
            .create = create,
            .mkdir = mkdir,
            .unlink = unlink,
            .rmdir = rmdir,
            .rename = rename,
            .symlink = symlink,
            .mode_of = modeOf,
            .set_mode = setMode,
            .owner_of = ownerOf,
            .meta_of = metaOf,
            .set_owner = setOwner,
            .link = link,
            .what = what,
            .node_of = nodeOf,
            .whiteout = whiteout,
            .rename_whiteout = renameWhiteout,
            .rmdir_whiteout = rmdirWhiteout,
            .mkdir_opaque = mkdirOpaque,
            .mkdir_as = mkdirAs,
            .symlink_as = symlinkAs,
        };
    }

    /// Committed, checked whole, and opened again from the disk.
    fn reopen(s: *State) !void {
        try s.vol.commit();
        s.vol.close();
        try myfs_test.expectClean(s.disk);
        s.vol = try myfs_test.openOn(s.disk);
    }

    fn deinit(s: *State) void {
        s.vol.close();
        s.disk.deinit();
        gpa.destroy(s);
    }

    fn of(ctx: *anyopaque) *State {
        return @ptrCast(@alignCast(ctx));
    }

    fn stamp(s: *State) void {
        s.now += std.time.ns_per_ms;
        s.vol.now = timeOf(s.now);
    }

    fn timeOf(ns: i64) myfs.Time {
        return .{ .sec = @divFloor(ns, std.time.ns_per_s), .nsec = @intCast(@mod(ns, std.time.ns_per_s)) };
    }

    fn nanos(t: myfs.Time) i64 {
        return t.sec * std.time.ns_per_s + t.nsec;
    }

    fn err(e: myfs.Error) vfs.Error {
        return switch (e) {
            error.NoSpace, error.OutOfMemory => error.NoSpace,
            error.NotFound => error.NotFound,
            error.Exists => error.Exists,
            error.NotDirectory => error.NotDirectory,
            error.IsDirectory => error.IsDirectory,
            error.NotEmpty => error.NotEmpty,
            error.NameTooLong => error.NameTooLong,
            error.InvalidName, error.Invalid => error.Invalid,
            error.TooManyLinks => error.TooManyLinks,
            error.TooLarge => error.TooLarge,
            error.ReadOnly => error.ReadOnly,
            else => error.Io,
        };
    }

    const Place = struct { dir: u64, name: []const u8 };

    fn place(s: *State, path: []const u8) vfs.Error!Place {
        const p = s.vol.parentOf(path) catch |e| return err(e);
        return .{ .dir = p.dir, .name = p.name };
    }

    fn inodeAt(s: *State, path: []const u8) ?struct { ino: u64, i: myfs.Inode } {
        const ino = s.vol.resolve(path) catch return null;
        if (ino == 0) return null;
        const i = s.vol.stat(ino) catch return null;
        return .{ .ino = ino, .i = i };
    }

    const File = struct { s: *State, ino: u64 };
    const ops: vfs.Ops = .{ .read = read, .write = write, .truncate = truncate, .size = size, .release = release };

    fn nodeFor(s: *State, ino: u64) ?vfs.Node {
        const i = s.vol.stat(ino) catch return null;
        if (i.fileType() != .file) return null;
        const f = gpa.create(File) catch return null;
        f.* = .{ .s = s, .ino = ino };
        return .{ .size = i.size, .ctx = @intFromPtr(f), .ops = &ops, .ino = ino };
    }

    fn fileOf(node: *const vfs.Node) *File {
        return @ptrFromInt(node.ctx);
    }

    fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
        const f = fileOf(node);
        return f.s.vol.read(f.ino, offset, buf) catch 0;
    }

    fn write(node: *const vfs.Node, offset: u64, data: []const u8) vfs.Error!usize {
        const f = fileOf(node);
        f.s.stamp();
        return f.s.vol.write(f.ino, offset, data) catch |e| err(e);
    }

    fn truncate(node: *const vfs.Node, to: u64) vfs.Error!void {
        const f = fileOf(node);
        f.s.stamp();
        f.s.vol.truncate(f.ino, to) catch |e| return err(e);
    }

    fn size(node: *const vfs.Node) u64 {
        const f = fileOf(node);
        const i = f.s.vol.stat(f.ino) catch return 0;
        return i.size;
    }

    fn release(node: *const vfs.Node) void {
        gpa.destroy(fileOf(node));
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const s = of(ctx);
        const at = s.inodeAt(path) orelse return null;
        return s.nodeFor(at.ino);
    }

    fn nodeOf(ctx: *anyopaque, handle: u64, _: []const u8) ?vfs.Node {
        return of(ctx).nodeFor(handle);
    }

    fn isDir(ctx: *anyopaque, path: []const u8) bool {
        const at = of(ctx).inodeAt(path) orelse return false;
        return at.i.fileType() == .directory;
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
        const s = of(ctx);
        out.* = .{};
        const ino = s.vol.resolve(path) catch |e| {
            if (e == error.NotFound or e == error.NotDirectory) out.kind = .none;
            return;
        };
        if (ino == 0) {
            out.kind = .other;
            out.whiteout = true;
            return;
        }
        const i = s.vol.stat(ino) catch return;
        out.handle = ino;
        switch (i.fileType()) {
            .file => out.kind = .file,
            .directory => {
                out.kind = .directory;
                out.opaque_dir = i.isOpaque();
            },
            .symlink => {
                out.target_len = s.vol.readlink(ino, target) catch return;
                out.kind = .symlink;
            },
            else => out.kind = .other,
        }
    }

    fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
        const s = of(ctx);
        const ino = s.vol.resolve(dir) catch return null;
        while (true) {
            const e = (s.vol.readDir(ino, cookie, name_buf[0..myfs.format.NAME_MAX]) catch return null) orelse return null;
            return .{
                .name = e.name,
                .ino = e.ino,
                .kind = switch (e.type) {
                    .file => .file,
                    .directory => .directory,
                    .symlink => .symlink,
                    .fifo, .socket => .fifo,
                    .char_device, .block_device => continue, // whiteouts among them
                },
            };
        }
    }

    fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
        const s = of(ctx);
        const at = s.inodeAt(path) orelse return null;
        if (at.i.fileType() != .symlink) return null;
        return s.vol.readlink(at.ino, buf) catch null;
    }

    fn create(ctx: *anyopaque, path: []const u8) vfs.Error!vfs.Node {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        const ino = s.vol.create(at.dir, at.name, .{}) catch |e| return err(e);
        return s.nodeFor(ino) orelse error.NoSpace;
    }

    fn mkdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        _ = s.vol.mkdir(at.dir, at.name, 0o755, 0, 0) catch |e| return err(e);
    }

    fn unlink(ctx: *anyopaque, path: []const u8) vfs.Error!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        s.vol.unlink(at.dir, at.name) catch |e| return err(e);
    }

    fn rmdir(ctx: *anyopaque, path: []const u8) vfs.Error!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        s.vol.rmdir(at.dir, at.name) catch |e| return err(e);
    }

    fn rename(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
        const s = of(ctx);
        const from = try s.place(old);
        const to = try s.place(new);
        s.stamp();
        s.vol.rename(from.dir, from.name, to.dir, to.name) catch |e| return err(e);
    }

    fn link(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
        const s = of(ctx);
        const ino = s.vol.resolve(old) catch |e| return err(e);
        const to = try s.place(new);
        s.stamp();
        s.vol.link(ino, to.dir, to.name) catch |e| return err(e);
    }

    fn symlink(ctx: *anyopaque, path: []const u8, target: []const u8) vfs.Error!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        _ = s.vol.symlink(at.dir, at.name, target, 0, 0) catch |e| return err(e);
    }

    fn modeOf(ctx: *anyopaque, path: []const u8) ?u16 {
        const at = of(ctx).inodeAt(path) orelse return null;
        return @intCast(at.i.mode & 0o7777);
    }

    fn ownerOf(ctx: *anyopaque, path: []const u8) ?[2]u32 {
        const at = of(ctx).inodeAt(path) orelse return null;
        return .{ at.i.uid, at.i.gid };
    }

    fn metaOf(ctx: *anyopaque, path: []const u8, out: *vfs.Meta) bool {
        const at = of(ctx).inodeAt(path) orelse return false;
        const i = &at.i;
        out.* = .{ .atime = nanos(i.atime), .mtime = nanos(i.mtime), .ctime = nanos(i.ctime), .nlink = i.nlink, .mode = @intCast(i.mode & 0o7777), .uid = i.uid, .gid = i.gid, .ino = at.ino };
        return true;
    }

    fn attr(s: *State, path: []const u8, a: myfs.volume.Attr) vfs.Error!void {
        const ino = s.vol.resolve(path) catch |e| return err(e);
        s.stamp();
        s.vol.setAttr(ino, a) catch |e| return err(e);
    }

    fn setMode(ctx: *anyopaque, path: []const u8, mode: u16) vfs.Error!void {
        return of(ctx).attr(path, .{ .mode = mode });
    }

    fn setOwner(ctx: *anyopaque, path: []const u8, uid: ?u32, gid: ?u32) vfs.Error!void {
        return of(ctx).attr(path, .{ .uid = uid, .gid = gid });
    }

    fn whiteout(ctx: *anyopaque, path: []const u8) vfs.Error!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        s.vol.whiteout(at.dir, at.name) catch |e| return err(e);
    }

    fn renameWhiteout(ctx: *anyopaque, old: []const u8, new: []const u8) vfs.Error!void {
        const s = of(ctx);
        const from = try s.place(old);
        const to = try s.place(new);
        s.stamp();
        s.vol.renameWhiteout(from.dir, from.name, to.dir, to.name) catch |e| return err(e);
    }

    fn rmdirWhiteout(ctx: *anyopaque, path: []const u8) vfs.Error!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        s.vol.rmdirWhiteout(at.dir, at.name) catch |e| return err(e);
    }

    fn mkdirOpaque(ctx: *anyopaque, path: []const u8) vfs.Error!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        _ = s.vol.mkdirOpaque(at.dir, at.name, 0o755, 0, 0) catch |e| return err(e);
    }

    /// As `myfsfs.zig`'s: the copy given the times it was made with, its
    /// directory its own again.
    fn madeAs(s: *State, ino: u64, dir: u64, was: myfs.Inode, copy: *const vfs.CopyOf) vfs.Error!void {
        const a: myfs.volume.Attr = .{
            .atime = if (copy.atime) |t| timeOf(t) else null,
            .mtime = if (copy.mtime) |t| timeOf(t) else null,
        };
        if (a.atime != null or a.mtime != null) s.vol.setAttr(ino, a) catch |e| return err(e);
        s.vol.setAttr(dir, .{ .atime = was.atime, .mtime = was.mtime }) catch |e| return err(e);
    }

    fn mkdirAs(ctx: *anyopaque, path: []const u8, copy: *const vfs.CopyOf) vfs.Error!void {
        const s = of(ctx);
        const at = try s.place(path);
        const was = s.vol.stat(at.dir) catch |e| return err(e);
        s.stamp();
        const ino = s.vol.mkdir(at.dir, at.name, copy.mode, copy.uid, copy.gid) catch |e| return err(e);
        return s.madeAs(ino, at.dir, was, copy);
    }

    fn symlinkAs(ctx: *anyopaque, path: []const u8, target: []const u8, copy: *const vfs.CopyOf) vfs.Error!void {
        const s = of(ctx);
        const at = try s.place(path);
        const was = s.vol.stat(at.dir) catch |e| return err(e);
        s.stamp();
        const ino = s.vol.symlink(at.dir, at.name, target, copy.uid, copy.gid) catch |e| return err(e);
        return s.madeAs(ino, at.dir, was, copy);
    }
};

// ---------------------------------------------------------------------------
// The two layers and the overlay over them

/// The image every case starts from: something of every kind, at several
/// depths, as the system's image has (`/usr`, `/etc`, links of `/bin`
/// and `/sbin` into `/usr`, empty `/var` and `/home`).
const IMAGE_TIME = 1_767_225_600; // 2026-01-01 00:00 UTC
const image_tree = [_]mkerofs.Node{
    .{ .name = "README", .data = "the image\n" },
    .{ .name = "bin", .kind = .symlink, .data = "usr/bin" },
    .{ .name = "sbin", .kind = .symlink, .data = "usr/sbin" },
    .{ .name = "etc", .kind = .directory, .children = &.{
        .{ .name = "motd", .data = "Welcome!\n" },
        .{ .name = "passwd", .data = "root:x:0:0::/root:/bin/sh\n" },
        .{ .name = "secret", .data = "s\n", .mode = 0o600, .uid = 1000, .gid = 1000 },
        .{ .name = "conf.d", .kind = .directory, .children = &.{
            .{ .name = "a.conf", .data = "a=1\n" },
        } },
    } },
    .{ .name = "usr", .kind = .directory, .children = &.{
        .{ .name = "bin", .kind = .directory, .children = &.{
            .{ .name = "ls", .data = "ls program" },
            .{ .name = "sh", .kind = .symlink, .data = "busybox" },
            .{ .name = "busybox", .data = "busybox program" },
        } },
        .{ .name = "lib", .kind = .directory, .mode = 0o750, .uid = 3, .gid = 4, .children = &.{
            .{ .name = "myos", .kind = .directory, .children = &.{
                .{ .name = "init", .data = "init program" },
            } },
            .{ .name = "libc.so", .data = "libc" },
        } },
        .{ .name = "sbin", .kind = .directory, .children = &.{
            .{ .name = "init", .kind = .symlink, .data = "../lib/myos/init" },
        } },
        .{ .name = "share", .kind = .directory, .children = &.{
            .{ .name = "doc", .kind = .directory, .children = &.{
                .{ .name = "deep", .kind = .directory, .children = &.{
                    .{ .name = "file", .data = "deep down\n" },
                } },
            } },
        } },
    } },
    .{ .name = "var", .kind = .directory },
    .{ .name = "home", .kind = .directory },
};

const Stack = struct {
    image: *Image,
    state: *State,
    fs: vfs.Fs = undefined,
    /// A digest of the image's bytes: they must never change.
    sum: u64,

    fn make() !*Stack {
        const k = try gpa.create(Stack);
        errdefer gpa.destroy(k);
        const image = try Image.make(&image_tree);
        errdefer image.deinit();
        k.* = .{ .image = image, .state = try State.make(), .sum = std.hash.Wyhash.hash(0, image.bytes) };
        try k.lay();
        return k;
    }

    fn lay(k: *Stack) !void {
        if (!overlay.make(gpa, &.{ &k.state.fs, &k.image.fs }, null, &k.fs)) return error.OutOfMemory;
    }

    /// The state committed, checked and opened again, and the overlay
    /// made again over it.
    fn reopen(k: *Stack) !void {
        try k.state.reopen();
        overlay.destroy(k.fs);
        try k.lay();
    }

    fn deinit(k: *Stack) void {
        overlay.destroy(k.fs);
        k.state.deinit();
        k.image.deinit();
        gpa.destroy(k);
    }

    fn untouched(k: *const Stack) bool {
        return std.hash.Wyhash.hash(0, k.image.bytes) == k.sum;
    }

    // What the VFS would ask, by path.

    fn kind(k: *Stack, path: []const u8) vfs.names_core.Kind {
        var w: vfs.What = undefined;
        k.fs.what.?(k.fs.ctx, path, &w, &.{});
        return w.kind;
    }

    fn contents(k: *Stack, path: []const u8, buf: []u8) ?[]const u8 {
        const node = k.fs.lookup(k.fs.ctx, path) orelse return null;
        defer vfs.release(&node);
        const n = vfs.read(&node, 0, buf);
        return buf[0..n];
    }

    fn put(k: *Stack, path: []const u8, data: []const u8) vfs.Error!void {
        const node = try k.fs.create.?(k.fs.ctx, path);
        defer vfs.release(&node);
        _ = try vfs.write(&node, 0, data);
    }

    /// The file at `path` written over: emptied, then `data`.
    fn rewrite(k: *Stack, path: []const u8, data: []const u8) vfs.Error!void {
        const node = k.fs.lookup(k.fs.ctx, path) orelse return error.NotFound;
        defer vfs.release(&node);
        try vfs.truncate(&node, 0);
        _ = try vfs.write(&node, 0, data);
    }

    fn linkTarget(k: *Stack, path: []const u8, buf: []u8) ?[]const u8 {
        const n = k.fs.readlink.?(k.fs.ctx, path, buf) orelse return null;
        return buf[0..n];
    }

    /// The names in `dir`, sorted, joined with '|'.
    fn listing(k: *Stack, dir: []const u8, out: *std.ArrayList(u8)) !void {
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        var cookie: u64 = 0;
        var buf: [vfs.NAME_MAX]u8 = undefined;
        while (k.fs.next.?(k.fs.ctx, dir, &cookie, &buf)) |e| try names.append(gpa, try gpa.dupe(u8, e.name));
        std.mem.sort([]u8, names.items, {}, lessThan);
        out.clearRetainingCapacity();
        for (names.items, 0..) |n, i| {
            if (i != 0) try out.append(gpa, '|');
            try out.appendSlice(gpa, n);
        }
    }
};

fn lessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn lessConst(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn expectListing(k: *Stack, dir: []const u8, want: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try k.listing(dir, &out);
    try expectEqualStrings(want, out.items);
}

// ---------------------------------------------------------------------------
// Cases

test "the image's names are there, merged with the state's" {
    const k = try Stack.make();
    defer k.deinit();
    var buf: [64]u8 = undefined;
    try expect(k.kind("/usr/lib/myos") == .directory);
    try expectEqualStrings("init program", k.contents("/usr/lib/myos/init", &buf).?);
    try expectEqualStrings("../lib/myos/init", k.linkTarget("/usr/sbin/init", &buf).?);
    try expect(k.kind("/usr/nothing") == .none);
    try expect(k.kind("/etc/motd/below-a-file") == .none);
    try expectListing(k, "/etc", "conf.d|motd|passwd|secret");
    // Made on the state, beside the image's: one listing, a name once.
    try k.put("/etc/hostname", "myos\n");
    try expectListing(k, "/etc", "conf.d|hostname|motd|passwd|secret");
    try expectEqual(@as(u16, 0o600), k.fs.mode_of.?(k.fs.ctx, "/etc/secret").?);
    try expectEqual([2]u32{ 1000, 1000 }, k.fs.owner_of.?(k.fs.ctx, "/etc/secret").?);
    try expect(k.untouched());
}

test "a name of the image taken away, made again, renamed over" {
    const k = try Stack.make();
    defer k.deinit();
    var buf: [64]u8 = undefined;
    const ov = &k.fs;
    // Not written, not given a mode, not linked to (its data is not
    // copied up yet).
    try expectError(error.ReadOnly, k.rewrite("/etc/motd", "x"));
    try expectError(error.ReadOnly, ov.set_mode.?(ov.ctx, "/etc/motd", 0o600));
    try expectError(error.ReadOnly, ov.link.?(ov.ctx, "/etc/motd", "/etc/motd2"));
    try expectError(error.ReadOnly, ov.rename.?(ov.ctx, "/etc/motd", "/etc/motd2"));
    try expectError(error.Exists, k.put("/etc/motd", "x"));
    // Taken away: a whiteout on the state, which the state's listing does
    // not show, nor the overlay's.
    try ov.unlink.?(ov.ctx, "/etc/motd");
    try expect(k.kind("/etc/motd") == .none);
    try expectError(error.NotFound, ov.unlink.?(ov.ctx, "/etc/motd"));
    try expectListing(k, "/etc", "conf.d|passwd|secret");
    var w: vfs.What = undefined;
    k.state.fs.what.?(k.state.fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.whiteout);
    // Made again.
    try k.put("/etc/motd", "again\n");
    try expectEqualStrings("again\n", k.contents("/etc/motd", &buf).?);
    try expectListing(k, "/etc", "conf.d|motd|passwd|secret");
    // Taken away again: the state's file goes, and the whiteout is back.
    try ov.unlink.?(ov.ctx, "/etc/motd");
    try expect(k.kind("/etc/motd") == .none);
    // A new file renamed over a name of the image; then renamed away,
    // which leaves a whiteout: the image's does not come back.
    try k.put("/etc/passwd.new", "new\n");
    try ov.rename.?(ov.ctx, "/etc/passwd.new", "/etc/passwd");
    try expectEqualStrings("new\n", k.contents("/etc/passwd", &buf).?);
    try expectListing(k, "/etc", "conf.d|passwd|secret");
    try ov.rename.?(ov.ctx, "/etc/passwd", "/etc/passwd.old");
    try expect(k.kind("/etc/passwd") == .none);
    try expectListing(k, "/etc", "conf.d|passwd.old|secret");
    // A link of the image renamed: copied up, with its target.
    try ov.rename.?(ov.ctx, "/usr/sbin/init", "/usr/sbin/init.old");
    try expectEqualStrings("../lib/myos/init", k.linkTarget("/usr/sbin/init.old", &buf).?);
    try expect(k.kind("/usr/sbin/init") == .none);
    try k.put("/usr/sbin/init", "another init");
    try expectEqualStrings("another init", k.contents("/usr/sbin/init", &buf).?);
    // All of it as it was after the state is opened again.
    try k.reopen();
    try expectListing(k, "/etc", "conf.d|passwd.old|secret");
    try expectListing(k, "/usr/sbin", "init|init.old");
    try expectEqualStrings("another init", k.contents("/usr/sbin/init", &buf).?);
    try expect(k.untouched());
}

test "directories: copied up with the image's metadata, removed and made again, not renamed" {
    const k = try Stack.make();
    defer k.deinit();
    var buf: [64]u8 = undefined;
    const ov = &k.fs;
    // A file made where only the image has the directories: they are
    // made on the state with the image's mode, owner and times, which a
    // copy made below them does not change.
    try k.put("/usr/lib/myos/note", "n\n");
    var m: vfs.Meta = undefined;
    try expect(k.state.fs.meta_of.?(k.state.fs.ctx, "/usr/lib", &m));
    try expectEqual(@as(u16, 0o750), m.mode);
    try expectEqual(@as(u32, 3), m.uid);
    try expectEqual(@as(u32, 4), m.gid);
    try expectEqual(@as(i64, IMAGE_TIME * std.time.ns_per_s), m.mtime);
    try expect(k.state.fs.meta_of.?(k.state.fs.ctx, "/usr", &m));
    try expectEqual(@as(i64, IMAGE_TIME * std.time.ns_per_s), m.mtime);
    // The overlay says the state's, the same.
    try expect(ov.meta_of.?(ov.ctx, "/usr/lib", &m));
    try expectEqual(@as(u16, 0o750), m.mode);
    try expectListing(k, "/usr/lib/myos", "init|note");
    // Not empty: not removed; emptied: removed, a whiteout in its place;
    // made again: opaque, and empty.
    try expectError(error.NotEmpty, ov.rmdir.?(ov.ctx, "/usr/lib/myos"));
    try ov.unlink.?(ov.ctx, "/usr/lib/myos/init");
    try expectError(error.NotEmpty, ov.rmdir.?(ov.ctx, "/usr/lib/myos"));
    try ov.unlink.?(ov.ctx, "/usr/lib/myos/note");
    try ov.rmdir.?(ov.ctx, "/usr/lib/myos");
    try expect(k.kind("/usr/lib/myos") == .none);
    try expect(k.kind("/usr/lib/myos/init") == .none);
    try expectListing(k, "/usr/lib", "libc.so");
    try ov.mkdir.?(ov.ctx, "/usr/lib/myos");
    try expectListing(k, "/usr/lib/myos", "");
    try expect(k.kind("/usr/lib/myos/init") == .none);
    var w: vfs.What = undefined;
    k.state.fs.what.?(k.state.fs.ctx, "/usr/lib/myos", &w, &.{});
    try expect(w.opaque_dir);
    // A directory only the image has removed whole (no copy of it made).
    try ov.unlink.?(ov.ctx, "/usr/share/doc/deep/file");
    try ov.rmdir.?(ov.ctx, "/usr/share/doc/deep");
    try ov.rmdir.?(ov.ctx, "/usr/share/doc");
    try expectListing(k, "/usr/share", "");
    // Renamed: not a directory the image has, or has a part of
    // (`EXDEV`), nor one over a name it has; one of the state's alone is.
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, "/usr/bin", "/usr/bin2"));
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, "/etc", "/etc2"));
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, "/usr/lib", "/lib2"));
    try ov.mkdir.?(ov.ctx, "/d");
    try k.put("/d/f", "f\n");
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, "/d", "/usr/share/doc"));
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, "/d", "/var"));
    // (Over the opaque directory made where the image's was: it would
    // have to be opaque too.)
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, "/d", "/usr/lib/myos"));
    try ov.rename.?(ov.ctx, "/d", "/usr/lib/mine");
    try expectEqualStrings("f\n", k.contents("/usr/lib/mine/f", &buf).?);
    try ov.rename.?(ov.ctx, "/usr/lib/mine", "/e");
    try expectEqualStrings("f\n", k.contents("/e/f", &buf).?);
    // The opaque directory renamed away: the image's does not come back.
    try ov.rename.?(ov.ctx, "/usr/lib/myos", "/g");
    try expect(k.kind("/usr/lib/myos") == .none);
    try expect(k.kind("/usr/lib/myos/init") == .none);
    try expectListing(k, "/g", "");
    // A directory of the image given a mode and an owner: copied up.
    try ov.set_mode.?(ov.ctx, "/usr/bin", 0o700);
    try ov.set_owner.?(ov.ctx, "/usr/bin", 7, null);
    try expectEqual(@as(u16, 0o700), ov.mode_of.?(ov.ctx, "/usr/bin").?);
    try expectEqual([2]u32{ 7, 0 }, ov.owner_of.?(ov.ctx, "/usr/bin").?);
    try expectListing(k, "/usr/bin", "busybox|ls|sh");
    // A link of the image given an owner: copied up.
    try ov.set_owner.?(ov.ctx, "/bin", 5, 6);
    try expectEqual([2]u32{ 5, 6 }, ov.owner_of.?(ov.ctx, "/bin").?);
    try expectEqualStrings("usr/bin", k.linkTarget("/bin", &buf).?);
    try k.reopen();
    try expectListing(k, "/usr/lib", "libc.so");
    try expectListing(k, "/usr/share", "");
    try expectEqual(@as(u16, 0o700), ov.mode_of.?(k.fs.ctx, "/usr/bin").?);
    try expect(k.untouched());
}

test "a listing's position stays good, the state's entries first" {
    const k = try Stack.make();
    defer k.deinit();
    try k.put("/etc/zz", "z");
    try k.put("/etc/aa", "a");
    var cookie: u64 = 0;
    var buf: [vfs.NAME_MAX]u8 = undefined;
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(gpa);
    // One at a time, each from the position the last left: every name
    // once, the state's before the image's.
    var n: usize = 0;
    var state_done = false;
    while (k.fs.next.?(k.fs.ctx, "/etc", &cookie, &buf)) |e| : (n += 1) {
        const from_state = std.mem.eql(u8, e.name, "zz") or std.mem.eql(u8, e.name, "aa");
        if (!from_state) state_done = true;
        try expect(!(from_state and state_done));
        try expect(std.mem.indexOf(u8, seen.items, e.name) == null);
        try seen.appendSlice(gpa, e.name);
        try seen.append(gpa, '|');
    }
    try expectEqual(@as(usize, 6), n);
    // At the end, the end it stays.
    try expect(k.fs.next.?(k.fs.ctx, "/etc", &cookie, &buf) == null);
    try expect(cookie < (1 << 63));
}

test "three layers: a whiteout and an opaque directory of a middle one" {
    const image = try Image.make(&image_tree);
    defer image.deinit();
    const middle = try State.make();
    defer middle.deinit();
    const top = try State.make();
    defer top.deinit();
    // The middle layer: `/etc/motd` taken away, a file of its own beside
    // the image's, `/usr/lib/myos` made again empty, `/usr/bin/ls` over
    // the image's.
    const mf = &middle.fs;
    try mf.mkdir.?(middle, "/etc");
    try mf.whiteout.?(middle, "/etc/motd");
    const n = try mf.create.?(middle, "/etc/middle");
    vfs.release(&n);
    try mf.mkdir.?(middle, "/usr");
    try mf.mkdir.?(middle, "/usr/lib");
    try mf.mkdir_opaque.?(middle, "/usr/lib/myos");
    try mf.mkdir.?(middle, "/usr/bin");
    const ls = try mf.create.?(middle, "/usr/bin/ls");
    _ = try vfs.write(&ls, 0, "middle ls");
    vfs.release(&ls);
    var fs: vfs.Fs = undefined;
    try expect(overlay.make(gpa, &.{ &top.fs, &middle.fs, &image.fs }, null, &fs));
    defer overlay.destroy(fs);
    var w: vfs.What = undefined;
    fs.what.?(fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.kind == .none);
    fs.what.?(fs.ctx, "/usr/lib/myos/init", &w, &.{});
    try expect(w.kind == .none);
    fs.what.?(fs.ctx, "/usr/lib/libc.so", &w, &.{});
    try expect(w.kind == .file and w.handle >> 56 == 2);
    fs.what.?(fs.ctx, "/usr/bin/ls", &w, &.{});
    try expect(w.kind == .file and w.handle >> 56 == 1);
    var buf: [vfs.NAME_MAX]u8 = undefined;
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    var cookie: u64 = 0;
    while (fs.next.?(fs.ctx, "/etc", &cookie, &buf)) |e| {
        try names.appendSlice(gpa, e.name);
        try names.append(gpa, ' ');
    }
    // (The middle's own names are left out of the test: a myfs's listing
    // positions do not fit below the top, `LOWER` in overlay.zig.)
    try expect(std.mem.endsWith(u8, names.items, "conf.d passwd secret "));
    try expect(std.mem.indexOf(u8, names.items, "motd") == null);
    cookie = 0;
    try expect(fs.next.?(fs.ctx, "/usr/lib/myos", &cookie, &buf) == null);
    // Something of the middle's in a directory: it is not empty.
    const m = try mf.create.?(middle, "/usr/lib/myos/m");
    vfs.release(&m);
    try expectError(error.NotEmpty, fs.rmdir.?(fs.ctx, "/usr/lib/myos"));
    try mf.unlink.?(middle, "/usr/lib/myos/m");
    // Made on the top over the middle's whiteout; taken away again, with
    // no whiteout of the top's (the middle's still hides the image's).
    const made = try fs.create.?(fs.ctx, "/etc/motd");
    vfs.release(&made);
    fs.what.?(fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.kind == .file and w.handle >> 56 == 0);
    try fs.unlink.?(fs.ctx, "/etc/motd");
    fs.what.?(fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.kind == .none);
    top.fs.what.?(top, "/etc/motd", &w, &.{});
    try expect(w.kind == .none and !w.whiteout);
    // The middle's file taken away on the top: a whiteout there.
    try fs.unlink.?(fs.ctx, "/usr/bin/ls");
    top.fs.what.?(top, "/usr/bin/ls", &w, &.{});
    try expect(w.whiteout);
    fs.what.?(fs.ctx, "/usr/bin/ls", &w, &.{});
    try expect(w.kind == .none);
}

test "handles are the layers', marked with the layer" {
    const k = try Stack.make();
    defer k.deinit();
    try k.put("/etc/hostname", "myos\n");
    var w: vfs.What = undefined;
    k.fs.what.?(k.fs.ctx, "/etc/hostname", &w, &.{});
    try expect(w.kind == .file);
    const up = k.fs.node_of.?(k.fs.ctx, w.handle, "/etc/hostname").?;
    defer vfs.release(&up);
    try expectEqual(@as(u64, 5), up.size);
    k.fs.what.?(k.fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.handle >> 56 == 1);
    // The image's layer has no `node_of`: the VFS then looks the path up.
    try expect(k.fs.node_of.?(k.fs.ctx, w.handle, "/etc/motd") == null);
    // A whiteout is nothing to the VFS.
    try k.fs.unlink.?(k.fs.ctx, "/etc/motd");
    k.fs.what.?(k.fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.kind == .none);
    try expect(!w.whiteout);
}

fn alwaysBusy(_: *anyopaque) bool {
    return true;
}

test "busy while mounted for good; loosened, not for what a layer holds" {
    const k = try Stack.make();
    defer k.deinit();
    // A top that says it is in use, as a myfs does while it keeps a file
    // it read: the overlay's own unmount is not held up by it.
    var top = k.state.fs;
    top.busy = alwaysBusy;
    var fs: vfs.Fs = undefined;
    try expect(overlay.make(gpa, &.{ &top, &k.image.fs }, null, &fs));
    defer overlay.destroy(fs);
    try expect(fs.busy.?(fs.ctx));
    overlay.loosen(fs);
    try expect(!fs.busy.?(fs.ctx));
}

// ---------------------------------------------------------------------------
// Against a model of one plain tree

const MKind = enum { file, dir, link };

const MNode = struct {
    kind: MKind,
    /// A file's bytes, a link's target.
    data: std.ArrayList(u8) = .empty,
    mode: u16,
    uid: u32 = 0,
    gid: u32 = 0,
    /// A file or link: still the image's. A directory: the image has it
    /// (and so it is merged, or the image's alone).
    image: bool,
    children: std.StringArrayHashMapUnmanaged(*MNode) = .empty,
};

/// One plain tree, with the overlay's rules, in an arena.
const Model = struct {
    arena: std.heap.ArenaAllocator,
    root: *MNode,
    /// Every path the image has.
    image_paths: std.StringHashMapUnmanaged(void) = .empty,

    fn init(img: *Image) !*Model {
        const m = try gpa.create(Model);
        m.* = .{ .arena = .init(gpa), .root = undefined };
        const a = m.arena.allocator();
        m.root = try a.create(MNode);
        m.root.* = .{ .kind = .dir, .mode = 0o755, .image = true };
        try m.load(img, "/", m.root);
        return m;
    }

    fn deinit(m: *Model) void {
        m.arena.deinit();
        gpa.destroy(m);
    }

    /// The image's directory `path` into `node`, as its reader has it.
    fn load(m: *Model, img: *Image, path: []const u8, node: *MNode) !void {
        const a = m.arena.allocator();
        var cookie: u64 = 0;
        var buf: [vfs.NAME_MAX]u8 = undefined;
        while (img.fs.next.?(img, path, &cookie, &buf)) |e| {
            const name = try a.dupe(u8, e.name);
            const child_path = try join(a, path, name);
            try m.image_paths.put(a, child_path, {});
            const c = try a.create(MNode);
            var ino: erofs.Inode = undefined;
            try expect(img.find(child_path, &ino));
            c.* = .{ .kind = switch (e.kind) {
                .file => .file,
                .directory => .dir,
                .symlink => .link,
                else => unreachable,
            }, .mode = ino.permissions(), .uid = ino.uid, .gid = ino.gid, .image = true };
            switch (c.kind) {
                .file => {
                    try c.data.resize(a, @intCast(ino.size));
                    _ = try img.vol.read(&ino, 0, c.data.items);
                },
                .link => {
                    try c.data.resize(a, @intCast(ino.size));
                    _ = try img.vol.readLink(&ino, c.data.items);
                },
                .dir => try m.load(img, child_path, c),
            }
            try node.children.put(a, name, c);
        }
    }

    fn get(m: *Model, path: []const u8) ?*MNode {
        var node = m.root;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |name| {
            if (node.kind != .dir) return null;
            node = node.children.get(name) orelse return null;
        }
        return node;
    }

    /// Whether the image has something at `path` under a directory it
    /// still applies in: what a directory renamed there would show.
    fn imageHas(m: *Model, path: []const u8) bool {
        const dir = m.get(parentOf(path)) orelse return false;
        return dir.kind == .dir and dir.image and m.image_paths.contains(path);
    }

    /// Where something new goes: its directory, or why not.
    fn room(m: *Model, path: []const u8) vfs.Error!*MNode {
        if (m.get(path) != null) return error.Exists;
        const dir = m.get(parentOf(path)) orelse return error.NotFound;
        if (dir.kind != .dir) return error.NotDirectory;
        return dir;
    }

    fn add(m: *Model, dir: *MNode, path: []const u8, kind: MKind, data: []const u8) void {
        const a = m.arena.allocator();
        const c = a.create(MNode) catch @panic("out of memory");
        c.* = .{ .kind = kind, .mode = switch (kind) {
            .file => 0o644,
            .dir => 0o755,
            .link => 0o777,
        }, .image = false };
        c.data.appendSlice(a, data) catch @panic("out of memory");
        m.put(dir, path, c);
    }

    /// `node` at the last name of `path`, in `dir`, over what is there.
    fn put(m: *Model, dir: *MNode, path: []const u8, node: *MNode) void {
        const a = m.arena.allocator();
        dir.children.put(a, a.dupe(u8, baseName(path)) catch @panic("out of memory"), node) catch @panic("out of memory");
    }

    fn create(m: *Model, path: []const u8, data: []const u8) vfs.Error!void {
        const dir = try m.room(path);
        m.add(dir, path, .file, data);
    }

    fn mkdir(m: *Model, path: []const u8) vfs.Error!void {
        const dir = try m.room(path);
        m.add(dir, path, .dir, "");
    }

    fn symlink(m: *Model, path: []const u8, target: []const u8) vfs.Error!void {
        const dir = try m.room(path);
        m.add(dir, path, .link, target);
    }

    fn rewrite(m: *Model, path: []const u8, data: []const u8) vfs.Error!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind != .file) return error.NotFound; // (no node for it)
        if (n.image) return error.ReadOnly;
        n.data.clearRetainingCapacity();
        n.data.appendSlice(m.arena.allocator(), data) catch @panic("out of memory");
    }

    fn unlink(m: *Model, path: []const u8) vfs.Error!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind == .dir) return error.IsDirectory;
        _ = m.get(parentOf(path)).?.children.orderedRemove(baseName(path));
    }

    fn rmdir(m: *Model, path: []const u8) vfs.Error!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind != .dir) return error.NotDirectory;
        if (n.children.count() != 0) return error.NotEmpty;
        _ = m.get(parentOf(path)).?.children.orderedRemove(baseName(path));
    }

    fn rename(m: *Model, old: []const u8, new: []const u8) vfs.Error!void {
        const o = m.get(old) orelse return error.NotFound;
        if (std.mem.eql(u8, old, new)) return;
        if (o.kind == .dir) {
            if (within(new, old)) return error.Invalid;
            if (o.image) return error.CrossDevice;
        } else if (o.image and o.kind != .link) return error.ReadOnly;
        const n = m.get(new);
        if (n) |t| {
            if (t.kind == .dir and o.kind != .dir) return error.IsDirectory;
            if (t.kind != .dir and o.kind == .dir) return error.NotDirectory;
            if (o.kind == .dir and t.image) return error.CrossDevice;
        }
        if (o.kind == .dir and m.imageHas(new)) return error.CrossDevice;
        const dir = m.get(parentOf(new)) orelse return error.NotFound;
        if (dir.kind != .dir) return error.NotDirectory;
        if (n) |t| if (t.kind == .dir and t.children.count() != 0) return error.NotEmpty;
        _ = m.get(parentOf(old)).?.children.orderedRemove(baseName(old));
        o.image = false; // (a link of the image: copied up)
        m.put(dir, new, o);
    }

    fn link(m: *Model, old: []const u8, new: []const u8) vfs.Error!void {
        const o = m.get(old) orelse return error.NotFound;
        if (o.kind == .dir) return error.Invalid;
        if (o.image) return error.ReadOnly;
        const dir = try m.room(new);
        m.put(dir, new, o);
    }

    fn setMode(m: *Model, path: []const u8, mode: u16) vfs.Error!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind == .file and n.image) return error.ReadOnly;
        n.mode = mode;
        if (n.kind == .link) n.image = false;
    }

    fn setOwner(m: *Model, path: []const u8, uid: u32, gid: u32) vfs.Error!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind == .file and n.image) return error.ReadOnly;
        n.uid = uid;
        n.gid = gid;
        if (n.kind == .link) n.image = false;
    }

    /// Every path of the tree, directories with a slash at the end of
    /// none: into `out`, from `path` down.
    fn paths(m: *Model, a: std.mem.Allocator, path: []const u8, node: *MNode, out: *std.ArrayList(Entry)) !void {
        for (node.children.keys(), node.children.values()) |name, c| {
            const p = try join(a, path, name);
            try out.append(a, .{ .path = p, .node = c });
            if (c.kind == .dir) try m.paths(a, p, c, out);
        }
    }

    const Entry = struct { path: []const u8, node: *MNode };
};

fn join(a: std.mem.Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ if (dir.len == 1) "" else dir, name });
}

fn parentOf(path: []const u8) []const u8 {
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    return if (cut == 0) "/" else path[0..cut];
}

fn baseName(path: []const u8) []const u8 {
    return path[(std.mem.lastIndexOfScalar(u8, path, '/') orelse 0) + 1 ..];
}

fn within(path: []const u8, dir: []const u8) bool {
    if (dir.len == 1) return true;
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// The overlay and the model the same: every directory's names, every
/// name's type, mode and owner, every file's bytes, every link's target.
fn compare(k: *Stack, m: *Model, path: []const u8, node: *MNode) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try k.listing(path, &out);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    {
        const names = try gpa.dupe([]const u8, node.children.keys());
        defer gpa.free(names);
        std.mem.sort([]const u8, names, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        for (names, 0..) |n, i| {
            if (i != 0) try want.append(gpa, '|');
            try want.appendSlice(gpa, n);
        }
    }
    if (!std.mem.eql(u8, want.items, out.items)) {
        std.debug.print("{s}: listed {s}, the model has {s}\n", .{ path, out.items, want.items });
        return error.TestUnexpectedResult;
    }
    var buf: [256]u8 = undefined;
    for (node.children.keys(), node.children.values()) |name, c| {
        const p = try join(gpa, path, name);
        defer gpa.free(p);
        errdefer std.debug.print("at {s}\n", .{p});
        try expectEqual(@as(vfs.names_core.Kind, switch (c.kind) {
            .file => .file,
            .dir => .directory,
            .link => .symlink,
        }), k.kind(p));
        try expectEqual([2]u32{ c.uid, c.gid }, k.fs.owner_of.?(k.fs.ctx, p).?);
        switch (c.kind) {
            .file => {
                try expectEqual(c.mode, k.fs.mode_of.?(k.fs.ctx, p).?);
                try expectEqualStrings(c.data.items, k.contents(p, &buf).?);
            },
            .link => try expectEqualStrings(c.data.items, k.linkTarget(p, &buf).?),
            .dir => {
                try expectEqual(c.mode, k.fs.mode_of.?(k.fs.ctx, p).?);
                try compare(k, m, p, c);
            },
        }
    }
}

/// Names the random operations use, so that they meet: the image's
/// among them.
const pool = [_][]const u8{ "a", "b", "c", "motd", "passwd", "bin", "lib", "myos", "init", "doc", "deep", "file", "etc", "conf.d", "sbin", "x" };

fn pick(r: std.Random, comptime T: type, items: []const T) T {
    return items[r.uintLessThan(usize, items.len)];
}

/// `seed`'s sequence of `ops` operations, the state opened again every
/// `reopen_every`.
fn randomRun(seed: u64, ops: usize, reopen_every: usize) !void {
    const k = try Stack.make();
    defer k.deinit();
    const m = try Model.init(k.image);
    defer m.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    try compare(k, m, "/", m.root);
    // The image's paths, which are met again once taken away (a whiteout
    // there).
    var image_paths: std.ArrayList([]const u8) = .empty;
    defer image_paths.deinit(gpa);
    var it = m.image_paths.keyIterator();
    while (it.next()) |p| try image_paths.append(gpa, p.*);
    std.mem.sort([]const u8, image_paths.items, {}, lessConst);
    for (0..ops) |i| {
        _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        var all: std.ArrayList(Model.Entry) = .empty;
        try all.append(a, .{ .path = "/", .node = m.root });
        try m.paths(a, "/", m.root, &all);
        // A path that is there, and a new one in a directory that is.
        const there = pick(r, Model.Entry, all.items);
        var dirs: std.ArrayList([]const u8) = .empty;
        for (all.items) |e| if (e.node.kind == .dir) try dirs.append(a, e.path);
        const fresh = try join(a, pick(r, []const u8, dirs.items), pick(r, []const u8, &pool));
        const one = switch (r.uintLessThan(u8, 3)) {
            0 => there.path,
            1 => fresh,
            else => pick(r, []const u8, image_paths.items),
        };
        const other = if (r.boolean()) pick(r, Model.Entry, all.items).path else try join(a, pick(r, []const u8, dirs.items), pick(r, []const u8, &pool));
        const data = try std.fmt.allocPrint(a, "data {d} of seed {d}\n", .{ i, seed });
        try step(k, m, r, one, other, data);
        if (!k.untouched()) return error.ImageWritten;
        if ((i + 1) % reopen_every == 0) {
            try compare(k, m, "/", m.root);
            try k.reopen();
            try compare(k, m, "/", m.root);
            const rep = try myfs_test.report(k.state.disk);
            tally.whiteouts = @max(tally.whiteouts, rep.whiteouts);
            tally.opaque_dirs = @max(tally.opaque_dirs, rep.opaque_dirs);
        }
    }
    try compare(k, m, "/", m.root);
}

/// One random operation on `one` (and `other`), applied to both; their
/// results must agree.
fn step(k: *Stack, m: *Model, r: std.Random, one: []const u8, other: []const u8, data: []const u8) !void {
    const ov = &k.fs;
    if (std.mem.eql(u8, one, "/")) return;
    const op = r.uintLessThan(u8, 10);
    errdefer std.debug.print("operation {d} on {s} ({s})\n", .{ op, one, other });
    switch (op) {
        0 => try agreeAs(op, m.create(one, data), k.put(one, data)),
        1 => try agreeAs(op, m.mkdir(one), ov.mkdir.?(ov.ctx, one)),
        2 => try agreeAs(op, m.symlink(one, other), ov.symlink.?(ov.ctx, one, other)),
        3 => {
            const n = m.get(one) orelse return;
            if (n.kind != .file) return;
            try agreeAs(op, m.rewrite(one, data), k.rewrite(one, data));
        },
        4 => try agreeAs(op, m.unlink(one), ov.unlink.?(ov.ctx, one)),
        5 => try agreeAs(op, m.rmdir(one), ov.rmdir.?(ov.ctx, one)),
        6 => {
            if (std.mem.eql(u8, other, "/") or within(one, other)) return; // (over a directory it is in: myfs's own rule)
            if (m.get(one)) |a| if (m.get(other)) |b| if (a == b) return; // (two names of one file)
            try agreeAs(op, m.rename(one, other), ov.rename.?(ov.ctx, one, other));
        },
        7 => {
            const n = m.get(one) orelse return;
            if (n.kind != .file) return;
            try agreeAs(op, m.link(one, other), ov.link.?(ov.ctx, one, other));
        },
        8 => {
            const n = m.get(one) orelse return;
            if (n.kind == .link) return; // (`chmod` follows links)
            const mode: u16 = pick(r, u16, &.{ 0o700, 0o755, 0o640, 0o600 });
            try agreeAs(op, m.setMode(one, mode), ov.set_mode.?(ov.ctx, one, mode));
        },
        9 => {
            const uid = r.uintLessThan(u32, 3);
            const gid = r.uintLessThan(u32, 3);
            try agreeAs(op, m.setOwner(one, uid, gid), ov.set_owner.?(ov.ctx, one, uid, gid));
        },
        else => unreachable,
    }
}

fn agree(want: vfs.Error!void, got: vfs.Error!void) !void {
    if (want) |_| {
        got catch |e| {
            std.debug.print("the model did it; the overlay said {s}\n", .{@errorName(e)});
            return error.TestUnexpectedResult;
        };
    } else |w| {
        if (got) |_| {
            std.debug.print("the model said {s}; the overlay did it\n", .{@errorName(w)});
            return error.TestUnexpectedResult;
        } else |g| if (g != w) {
            std.debug.print("the model said {s}; the overlay {s}\n", .{ @errorName(w), @errorName(g) });
            return error.TestUnexpectedResult;
        }
    }
}

/// What the random sequences did, so that a case can tell they did it:
/// each operation done, refused for the overlay's own reasons, and
/// whiteouts and opaque directories left on the volume.
const Tally = struct {
    done: [10]u32 = @splat(0),
    cross_device: u32 = 0,
    read_only: u32 = 0,
    whiteouts: u64 = 0,
    opaque_dirs: u64 = 0,
};

var tally: Tally = .{};

/// `agree`, counted in `tally` as operation `op`.
fn agreeAs(op: u8, want: vfs.Error!void, got: vfs.Error!void) !void {
    try agree(want, got);
    if (want) |_| {
        tally.done[op] += 1;
    } else |e| switch (e) {
        error.CrossDevice => tally.cross_device += 1,
        error.ReadOnly => tally.read_only += 1,
        else => {},
    }
}

test "random operations agree with a model of one tree, across reopens (seeds 1 to 4, 300 each)" {
    tally = .{};
    for (1..5) |seed| try randomRun(seed, 300, 25);
    // Every operation was done, and refused for the overlay's reasons.
    for (tally.done) |n| try expect(n > 0);
    try expect(tally.cross_device > 0 and tally.read_only > 0);
    try expect(tally.whiteouts > 0 and tally.opaque_dirs > 0);
}
