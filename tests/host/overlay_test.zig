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
const expectEqualSlices = std.testing.expectEqualSlices;
const gpa = std.testing.allocator;

const Disk = myfs_test.Disk;
const Volume = myfs.Volume;

// The image: an EROFS volume in memory, as a `vfs.Fs`

const Image = struct {
    bytes: []u8,
    vol: *erofs.Volume,
    fs: vfs.Fs,
    /// The times a listing found a directory (`list`, a stage each).
    dirs_found: usize,
    /// The questions asked of it by a path (`what`), counted.
    asked: usize,

    fn make(tree: []const mkerofs.Node) !*Image {
        const img = try gpa.create(Image);
        errdefer gpa.destroy(img);
        img.dirs_found = 0;
        img.asked = 0;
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
            // (A directory's place on a volume that does not change.)
            .dirs_last = true,
            .list = list,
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

    /// A file's node holds a copy of its inode, counted.
    const File = struct { img: *Image, ino: erofs.Inode, refs: u32 = 1 };
    const ops: vfs.Ops = .{ .read = read, .retain = retain, .release = release };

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

    fn retain(node: *const vfs.Node) void {
        @as(*File, @ptrFromInt(node.ctx)).refs += 1;
    }

    fn release(node: *const vfs.Node) void {
        const f: *File = @ptrFromInt(node.ctx);
        f.refs -= 1;
        if (f.refs == 0) gpa.destroy(f);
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
            }, .ino = e.nid + 1 };
        }
        return null;
    }

    /// `vfs.Fs.list`, as `erofsfs.zig`'s: the directory found once a
    /// stage (`vfs.listGathered`).
    fn list(ctx: *anyopaque, dir: []const u8, cookie: *u64, to: *vfs.List) void {
        vfs.listGathered(ctx, gather, next, dir, cookie, to);
    }

    fn gather(ctx: *anyopaque, dir: []const u8, at: *u64, g: *vfs.Gathered, name_buf: []u8) vfs.Gather {
        const img = of(ctx);
        img.dirs_found += 1;
        var ino: erofs.Inode = undefined;
        if (!img.find(dir, &ino) or ino.kind != .directory) return .failed;
        var e: erofs.DirEntry = undefined;
        while (true) {
            var past = at.*;
            if (!(img.vol.nextEntry(&ino, &past, name_buf, &e) catch return .failed)) {
                at.* = past;
                return .end;
            }
            const kind: @FieldType(vfs.DirEntry, "kind") = switch (e.file_type) {
                erofs.ft.REG => .file,
                erofs.ft.DIR => .directory,
                erofs.ft.SYMLINK => .symlink,
                else => {
                    at.* = past;
                    continue;
                },
            };
            if (!g.add(&.{ .name = e.name, .kind = kind, .ino = e.nid + 1 }, past)) return .more;
            at.* = past;
        }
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
        img.asked += 1;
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

// The state: a myfs volume, as a `vfs.Fs` with the calls for a layer

const State = struct {
    disk: *Disk,
    vol: *Volume,
    fs: vfs.Fs,
    /// The times a listing found a directory (`list`, a stage each).
    dirs_found: usize = 0,
    /// The time each change is stamped with (advanced by `tick`).
    now: i64 = 1_800_000_000 * std.time.ns_per_s,
    /// Files made with no name and named, counted.
    steps: u32 = 0,
    /// With a list: after each change a copy-up makes (a file made with
    /// no name, a piece of its data written, its times set, it named),
    /// the volume committed and the disk copied into the list, as a crash
    /// right then would leave it (`point`).
    crashes: ?*std.ArrayList(*Disk) = null,
    /// The questions asked of it by a path (`what`) and by a directory's
    /// handle (`what_in`, and each change, given a name in a directory),
    /// counted.
    by_path: usize = 0,
    by_handle: usize = 0,
    /// What `stat` says asked by an inode number (`meta_at`), counted.
    meta_by_handle: usize = 0,
    /// How many nodes each inode has out: a file whose last name goes
    /// while it is open stays, on the orphan list, as myfsfs keeps it
    /// (`KeepOpen`), until its last node goes.
    open: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    fn make() !*State {
        const s = try gpa.create(State);
        errdefer gpa.destroy(s);
        s.* = .{ .disk = try Disk.init(8 << 20, 512), .vol = undefined, .fs = undefined };
        errdefer s.disk.deinit();
        s.vol = try myfs_test.makeOn(s.disk);
        s.keep();
        s.fill();
        return s;
    }

    /// A crash state now, if they are collected (`crashes`).
    fn point(s: *State) void {
        const list = s.crashes orelse return;
        s.vol.commit() catch @panic("commit");
        const d = s.disk.copy() catch @panic("out of memory");
        list.append(gpa, d) catch @panic("out of memory");
    }

    /// A state on `disk` (taken over), as a boot after a crash opens it.
    fn adopt(disk: *Disk) !*State {
        const s = try gpa.create(State);
        errdefer gpa.destroy(s);
        s.* = .{ .disk = disk, .vol = try myfs_test.openOn(disk), .fs = undefined };
        s.keep();
        s.fill();
        return s;
    }

    fn keep(s: *State) void {
        s.vol.keep_open = .{ .ctx = s, .is_open = isOpen };
    }

    fn isOpen(ctx: *anyopaque, ino: u64) bool {
        return of(ctx).open.contains(ino);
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
            .meta_at = metaAt,
            .set_owner = setOwner,
            .link = link,
            .what = what,
            .what_in = whatInDir,
            .node_of = nodeOf,
            .whiteout = whiteout,
            .rename_whiteout = renameWhiteout,
            .rmdir_whiteout = rmdirWhiteout,
            .mkdir_opaque = mkdirOpaque,
            .mkdir_as = mkdirAs,
            .symlink_as = symlinkAs,
            .create_unnamed = createUnnamed,
            .link_unnamed = linkUnnamed,
            .set_times = setTimesAt,
            .root = myfs.format.ROOT_INO,
            // (A directory's inode number.)
            .dirs_last = true,
            .list = listOf,
        };
    }

    /// Committed, checked whole, and opened again from the disk.
    fn reopen(s: *State) !void {
        try s.vol.commit();
        s.vol.close();
        try myfs_test.expectClean(s.disk);
        s.vol = try myfs_test.openOn(s.disk);
        s.keep();
    }

    fn deinit(s: *State) void {
        s.vol.close();
        s.disk.deinit();
        s.open.deinit(gpa);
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

    /// As `myfsfs.zig`: a name is its directory's inode number and the
    /// name there, and is what the caller found, if it found something
    /// (`error.Stale` else).
    fn place(s: *State, at: *const vfs.Name) vfs.ChangeError!Place {
        if (at.was != 0) _ = try s.named(at);
        return .{ .dir = try s.dirOf(at), .name = at.name };
    }

    /// The directory of `at` (a test that calls the layer by a path makes
    /// its name with `nameOf`). Counted with the names asked by a
    /// directory's handle (`by_handle`): a change is given one.
    fn dirOf(s: *State, at: *const vfs.Name) vfs.ChangeError!u64 {
        s.by_handle += 1;
        return at.dir;
    }

    /// The inode `at` names: the one its caller found, if it is still
    /// the name's.
    fn named(s: *State, at: *const vfs.Name) vfs.ChangeError!u64 {
        if (at.name.len == 0) return at.was; // the volume's own directory
        const e = s.vol.lookup(try s.dirOf(at), at.name) catch |e| return err(e);
        if (e) |found| if (at.was == 0 or found.ino == at.was) return found.ino;
        return if (at.was != 0) error.Stale else error.NotFound;
    }

    fn inodeAt(s: *State, path: []const u8) ?struct { ino: u64, i: myfs.Inode } {
        const ino = s.vol.resolve(path) catch return null;
        if (ino == 0) return null;
        const i = s.vol.stat(ino) catch return null;
        return .{ .ino = ino, .i = i };
    }

    /// A file's node, counted.
    const File = struct { s: *State, ino: u64, refs: u32 = 1 };
    const ops: vfs.Ops = .{
        .read = read,
        .write = write,
        .truncate = truncate,
        .size = size,
        .meta = meta,
        .set_times = setTimes,
        .set_mode = setNodeMode,
        .set_owner = setNodeOwner,
        .retain = retain,
        .release = release,
    };

    fn nodeFor(s: *State, ino: u64) ?vfs.Node {
        const i = s.vol.stat(ino) catch return null;
        if (i.fileType() != .file) return null;
        const f = gpa.create(File) catch return null;
        const n = s.open.getOrPut(gpa, ino) catch {
            gpa.destroy(f);
            return null;
        };
        n.value_ptr.* = if (n.found_existing) n.value_ptr.* + 1 else 1;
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
        const n = f.s.vol.write(f.ino, offset, data) catch |e| return err(e);
        f.s.point();
        return n;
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

    fn meta(node: *const vfs.Node) vfs.Meta {
        const f = fileOf(node);
        const i = f.s.vol.stat(f.ino) catch return .{ .atime = 0, .mtime = 0, .ctime = 0, .nlink = 0, .mode = 0 };
        return .{ .atime = nanos(i.atime), .mtime = nanos(i.mtime), .ctime = nanos(i.ctime), .nlink = i.nlink, .mode = @intCast(i.mode & 0o7777), .uid = i.uid, .gid = i.gid, .ino = f.ino };
    }

    fn nodeAttr(node: *const vfs.Node, a: myfs.volume.Attr) vfs.Error!void {
        const f = fileOf(node);
        f.s.stamp();
        f.s.vol.setAttr(f.ino, a) catch |e| return err(e);
    }

    fn setTimes(node: *const vfs.Node, atime: ?i64, mtime: ?i64) vfs.Error!void {
        try nodeAttr(node, .{ .atime = if (atime) |t| timeOf(t) else null, .mtime = if (mtime) |t| timeOf(t) else null });
        fileOf(node).s.point();
    }

    fn setNodeMode(node: *const vfs.Node, mode: u16) vfs.Error!void {
        return nodeAttr(node, .{ .mode = mode });
    }

    fn setNodeOwner(node: *const vfs.Node, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.Error!void {
        return nodeAttr(node, .{ .uid = uid, .gid = gid, .clear_setid = clear_setid });
    }

    fn retain(node: *const vfs.Node) void {
        fileOf(node).refs += 1;
    }

    fn release(node: *const vfs.Node) void {
        const f = fileOf(node);
        f.refs -= 1;
        if (f.refs != 0) return;
        const s = f.s;
        const n = s.open.getPtr(f.ino).?;
        n.* -= 1;
        if (n.* == 0) {
            _ = s.open.remove(f.ino);
            // Its last name gone, or never given (a copy not named): it
            // goes, as myfsfs's last release frees it.
            if (s.vol.isOrphan(f.ino) catch false) s.vol.releaseOrphan(f.ino) catch {};
        }
        gpa.destroy(f);
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const s = of(ctx);
        const at = s.inodeAt(path) orelse return null;
        return s.nodeFor(at.ino);
    }

    fn nodeOf(ctx: *anyopaque, handle: u64, _: *const vfs.Name) ?vfs.Node {
        return of(ctx).nodeFor(handle);
    }

    fn isDir(ctx: *anyopaque, path: []const u8) bool {
        const at = of(ctx).inodeAt(path) orelse return false;
        return at.i.fileType() == .directory;
    }

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
        const s = of(ctx);
        s.by_path += 1;
        out.* = .{};
        const ino = s.vol.resolve(path) catch |e| {
            if (e == error.NotFound or e == error.NotDirectory) out.kind = .none;
            return;
        };
        s.whatOf(ino, out, target);
    }

    /// `vfs.Fs.what_in`, as `myfsfs.zig`'s: the entry looked up in the
    /// directory by its inode number.
    fn whatInDir(ctx: *anyopaque, dir: u64, name: []const u8, out: *vfs.What, target: []u8) void {
        const s = of(ctx);
        s.by_handle += 1;
        out.* = .{};
        const found = s.vol.lookup(dir, name) catch |e| {
            if (e == error.NotFound or e == error.NotDirectory) out.kind = .none;
            return;
        };
        const e = found orelse {
            out.kind = .none;
            return;
        };
        s.whatOf(if (e.whiteout) 0 else e.ino, out, target);
    }

    /// What the inode `ino` is (0: a whiteout), into `out`.
    fn whatOf(s: *State, ino: u64, out: *vfs.What, target: []u8) void {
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

    /// `vfs.Fs.list`, as `myfsfs.zig`'s: the directory found once a stage
    /// and read in one pass over the tree's leaves (`readDirEach`).
    fn listOf(ctx: *anyopaque, dir: []const u8, cookie: *u64, to: *vfs.List) void {
        vfs.listGathered(ctx, gather, next, dir, cookie, to);
    }

    const Stage = struct {
        g: *vfs.Gathered,
        full: bool = false,

        pub fn entry(st: *Stage, e: *const myfs.volume.DirEntry) bool {
            const kind: @FieldType(vfs.DirEntry, "kind") = switch (e.type) {
                .file => .file,
                .directory => .directory,
                .symlink => .symlink,
                .fifo, .socket => .fifo,
                .char_device, .block_device => return true,
            };
            if (st.g.add(&.{ .name = e.name, .kind = kind, .ino = e.ino }, e.after)) return true;
            st.full = true;
            return false;
        }
    };

    fn gather(ctx: *anyopaque, dir: []const u8, at: *u64, g: *vfs.Gathered, _: []u8) vfs.Gather {
        const s = of(ctx);
        s.dirs_found += 1;
        const ino = s.vol.resolve(dir) catch return .failed;
        var st: Stage = .{ .g = g };
        s.vol.readDirEach(ino, at, &st) catch return .failed;
        return if (st.full) .more else .end;
    }

    fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
        const s = of(ctx);
        const at = s.inodeAt(path) orelse return null;
        if (at.i.fileType() != .symlink) return null;
        return s.vol.readlink(at.ino, buf) catch null;
    }

    fn create(ctx: *anyopaque, path: *const vfs.Name) vfs.ChangeError!vfs.Node {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        const ino = s.vol.create(at.dir, at.name, .{}) catch |e| return err(e);
        return s.nodeFor(ino) orelse error.NoSpace;
    }

    fn mkdir(ctx: *anyopaque, path: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        _ = s.vol.mkdir(at.dir, at.name, mode, uid, gid) catch |e| return err(e);
    }

    fn unlink(ctx: *anyopaque, path: *const vfs.Name) vfs.ChangeError!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        s.vol.unlink(at.dir, at.name) catch |e| return err(e);
    }

    fn rmdir(ctx: *anyopaque, path: *const vfs.Name) vfs.ChangeError!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        s.vol.rmdir(at.dir, at.name) catch |e| return err(e);
    }

    fn rename(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
        const s = of(ctx);
        const from = try s.place(old);
        const to = try s.place(new);
        s.stamp();
        s.vol.rename(from.dir, from.name, to.dir, to.name) catch |e| return err(e);
    }

    fn link(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
        const s = of(ctx);
        const ino = try s.named(old);
        const to = try s.place(new);
        s.stamp();
        s.vol.link(ino, to.dir, to.name) catch |e| return err(e);
    }

    fn symlink(ctx: *anyopaque, path: *const vfs.Name, target: []const u8, uid: u32, gid: u32) vfs.ChangeError!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        _ = s.vol.symlink(at.dir, at.name, target, uid, gid) catch |e| return err(e);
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

    /// As `myfsfs.zig`: by the inode number `what` gave, counted.
    fn metaAt(ctx: *anyopaque, ino: u64, out: *vfs.Meta) bool {
        const s = of(ctx);
        s.meta_by_handle += 1;
        const i = s.vol.stat(ino) catch return false;
        out.* = .{ .atime = nanos(i.atime), .mtime = nanos(i.mtime), .ctime = nanos(i.ctime), .nlink = i.nlink, .mode = @intCast(i.mode & 0o7777), .uid = i.uid, .gid = i.gid, .ino = ino };
        return true;
    }

    fn attr(s: *State, path: *const vfs.Name, a: myfs.volume.Attr) vfs.ChangeError!void {
        const ino = try s.named(path);
        s.stamp();
        s.vol.setAttr(ino, a) catch |e| return err(e);
    }

    fn setMode(ctx: *anyopaque, path: *const vfs.Name, mode: u16) vfs.ChangeError!void {
        return of(ctx).attr(path, .{ .mode = mode });
    }

    fn setOwner(ctx: *anyopaque, path: *const vfs.Name, uid: ?u32, gid: ?u32, clear_setid: bool) vfs.ChangeError!void {
        return of(ctx).attr(path, .{ .uid = uid, .gid = gid, .clear_setid = clear_setid });
    }

    fn whiteout(ctx: *anyopaque, path: *const vfs.Name) vfs.ChangeError!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        s.vol.whiteout(at.dir, at.name) catch |e| return err(e);
    }

    fn renameWhiteout(ctx: *anyopaque, old: *const vfs.Name, new: *const vfs.Name) vfs.ChangeError!void {
        const s = of(ctx);
        const from = try s.place(old);
        const to = try s.place(new);
        s.stamp();
        s.vol.renameWhiteout(from.dir, from.name, to.dir, to.name) catch |e| return err(e);
    }

    fn rmdirWhiteout(ctx: *anyopaque, path: *const vfs.Name) vfs.ChangeError!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        s.vol.rmdirWhiteout(at.dir, at.name) catch |e| return err(e);
    }

    fn mkdirOpaque(ctx: *anyopaque, path: *const vfs.Name, mode: u16, uid: u32, gid: u32) vfs.ChangeError!void {
        const s = of(ctx);
        const at = try s.place(path);
        s.stamp();
        _ = s.vol.mkdirOpaque(at.dir, at.name, mode, uid, gid) catch |e| return err(e);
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

    fn mkdirAs(ctx: *anyopaque, path: *const vfs.Name, copy: *const vfs.CopyOf) vfs.ChangeError!void {
        const s = of(ctx);
        const at = try s.place(path);
        const was = s.vol.stat(at.dir) catch |e| return err(e);
        s.stamp();
        const ino = s.vol.mkdir(at.dir, at.name, copy.mode, copy.uid, copy.gid) catch |e| return err(e);
        return s.madeAs(ino, at.dir, was, copy);
    }

    fn symlinkAs(ctx: *anyopaque, path: *const vfs.Name, target: []const u8, copy: *const vfs.CopyOf) vfs.ChangeError!void {
        const s = of(ctx);
        const at = try s.place(path);
        const was = s.vol.stat(at.dir) catch |e| return err(e);
        s.stamp();
        const ino = s.vol.symlink(at.dir, at.name, target, copy.uid, copy.gid) catch |e| return err(e);
        return s.madeAs(ino, at.dir, was, copy);
    }

    fn createUnnamed(ctx: *anyopaque, mode: u16, uid: u32, gid: u32) vfs.Error!vfs.Node {
        const s = of(ctx);
        s.stamp();
        const ino = s.vol.createUnnamed(mode, uid, gid) catch |e| return err(e);
        s.steps += 1;
        s.point();
        return s.nodeFor(ino) orelse {
            s.vol.releaseOrphan(ino) catch {};
            return error.NoSpace;
        };
    }

    fn linkUnnamed(ctx: *anyopaque, node: *const vfs.Node, path: *const vfs.Name, whiteout_at: ?*const vfs.Name) vfs.ChangeError!void {
        const s = of(ctx);
        if (node.ops != &ops) return error.Invalid;
        const f = fileOf(node);
        const to = try s.place(path);
        var wh: ?myfs.volume.At = null;
        if (whiteout_at) |p| {
            const w = try s.place(p);
            wh = .{ .dir = w.dir, .name = w.name };
        }
        s.stamp();
        s.vol.linkUnnamed(f.ino, to.dir, to.name, .{ .whiteout_at = wh }) catch |e| return err(e);
        s.steps += 1;
        s.point();
    }

    fn setTimesAt(ctx: *anyopaque, path: *const vfs.Name, atime: ?i64, mtime: ?i64) vfs.ChangeError!void {
        return of(ctx).attr(path, .{ .atime = if (atime) |t| timeOf(t) else null, .mtime = if (mtime) |t| timeOf(t) else null });
    }
};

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
        return makeWith(&image_tree);
    }

    fn makeWith(tree: []const mkerofs.Node) !*Stack {
        const k = try gpa.create(Stack);
        errdefer gpa.destroy(k);
        const image = try Image.make(tree);
        errdefer image.deinit();
        k.* = .{ .image = image, .state = try State.make(), .sum = std.hash.Wyhash.hash(0, image.bytes) };
        try k.lay();
        return k;
    }

    fn lay(k: *Stack) !void {
        if (!overlay.make(gpa, &.{ &k.state.fs, &k.image.fs }, .{}, &k.fs)) return error.OutOfMemory;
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

    fn put(k: *Stack, path: []const u8, data: []const u8) vfs.ChangeError!void {
        const node = try k.fs.create.?(k.fs.ctx, &nameOf(k.fs, path));
        defer vfs.release(&node);
        _ = try vfs.write(&node, 0, data);
    }

    /// The file at `path` written over: emptied, then `data`. As the VFS
    /// opens it with `O_TRUNC`: copied up first if it is the image's,
    /// without its data (`vfs.prepareWrite`).
    fn rewrite(k: *Stack, path: []const u8, data: []const u8) vfs.ChangeError!void {
        try k.prepare(path, false);
        const node = k.fs.lookup(k.fs.ctx, path) orelse return error.NotFound;
        defer vfs.release(&node);
        try vfs.truncate(&node, 0);
        _ = try vfs.write(&node, 0, data);
    }

    /// What `vfs.prepareWrite` does before a file is changed: a file the
    /// overlay says is the image's (`What.lower`) copied up.
    fn prepare(k: *Stack, path: []const u8, keep_data: bool) vfs.ChangeError!void {
        var w: vfs.What = undefined;
        k.fs.what.?(k.fs.ctx, path, &w, &.{});
        if (w.lower) try k.fs.copy_up.?(k.fs.ctx, &nameOf(k.fs, path), keep_data);
    }

    /// The file at `path` made `size` bytes long (`truncate`).
    fn truncateTo(k: *Stack, path: []const u8, size: u64) vfs.ChangeError!void {
        try k.prepare(path, size != 0);
        const node = k.fs.lookup(k.fs.ctx, path) orelse return error.NotFound;
        defer vfs.release(&node);
        try vfs.truncate(&node, size);
    }

    /// The modification time `stat` gives for what `path` names.
    fn mtimeOf(k: *Stack, path: []const u8) ?i64 {
        var m: vfs.Meta = undefined;
        return if (k.fs.meta_of.?(k.fs.ctx, path, &m)) m.mtime else null;
    }

    /// The inode number and link count `stat` gives `path` (as the
    /// kernel's `syscall.zig` makes them: a file's node's number, else
    /// what `meta_of` says).
    fn statIno(k: *Stack, path: []const u8) ?struct { ino: u64, nlink: u32 } {
        if (k.fs.lookup(k.fs.ctx, path)) |node| {
            defer vfs.release(&node);
            return .{ .ino = vfs.inoOf(&node), .nlink = 1 };
        }
        var m: vfs.Meta = undefined;
        if (!k.fs.meta_of.?(k.fs.ctx, path, &m)) return null;
        return .{ .ino = m.ino, .nlink = m.nlink };
    }

    /// Every name below `dir` over the layers: each listed with the
    /// number `stat` gives it, and none with another's (`seen`).
    fn walkNumbers(k: *Stack, dir: []const u8, seen: *std.AutoHashMapUnmanaged(u64, void)) !void {
        var cookie: u64 = 0;
        var name_buf: [vfs.NAME_MAX]u8 = undefined;
        var path_buf: [256]u8 = undefined;
        while (k.fs.next.?(k.fs.ctx, dir, &cookie, &name_buf)) |e| {
            const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ if (dir.len == 1) "" else dir, e.name });
            const st = k.statIno(path) orelse return error.TestUnexpectedResult;
            try expect(e.ino != 0);
            try expectEqual(st.ino, e.ino);
            try expect(!(try seen.getOrPut(gpa, e.ino)).found_existing);
            if (e.kind == .directory) try k.walkNumbers(path, seen);
        }
    }

    fn linkTarget(k: *Stack, path: []const u8, buf: []u8) ?[]const u8 {
        const n = k.fs.readlink.?(k.fs.ctx, path, buf) orelse return null;
        return buf[0..n];
    }

    /// `dir` listed by `next`, an entry at a time, as `Listed` writes it.
    fn listedByNext(k: *Stack, dir: []const u8, out: *Listed) !void {
        var cookie: u64 = 0;
        var buf: [vfs.NAME_MAX]u8 = undefined;
        while (k.fs.next.?(k.fs.ctx, dir, &cookie, &buf)) |e| try out.add(&e, cookie);
    }

    /// `dir` listed by `list` (`vfs.Fs.list`, through `vfs.listIn`), at
    /// most `per` entries a call, each call from where the last stopped.
    fn listedInBatches(k: *Stack, dir: []const u8, per: usize, out: *Listed) !void {
        try listedInBatchesOf(&k.fs, dir, per, 0, out);
    }

    /// `dir` listed in batches of 1, 2, 3 and all is what `next` lists,
    /// through the overlay and on each layer by its own `list`, with no
    /// stage and with stages of a few sizes (`vfs.List.stage`); and from
    /// the position after each entry, `next` gives the one after it
    /// (`getdents64`'s `d_off`, `seekdir`).
    fn expectBatches(k: *Stack, dir: []const u8) !void {
        try expectBatchesOf(&k.fs, dir);
        try expectBatchesOf(&k.state.fs, dir);
        try expectBatchesOf(&k.image.fs, dir);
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
        // Listed in batches (`vfs.Fs.list`), it is the same, in the same
        // order, with the same numbers, however few a batch takes.
        try k.expectBatches(dir);
        std.mem.sort([]u8, names.items, {}, lessThan);
        out.clearRetainingCapacity();
        for (names.items, 0..) |n, i| {
            if (i != 0) try out.append(gpa, '|');
            try out.appendSlice(gpa, n);
        }
    }
};

/// The stages a listing is tried with (`vfs.List.stage`): none (by
/// `next`), one that holds the longest name once, one a little more,
/// and one as `getdents64` gives.
const stage_sizes = [_]usize{ 0, vfs.Gathered.MIN, vfs.Gathered.MIN + 40, 1792 };

/// `dir` of `fs` listed by `next`, an entry at a time, as `Listed` writes
/// it.
fn listedByNextOf(fs: *const vfs.Fs, dir: []const u8, out: *Listed) !void {
    var cookie: u64 = 0;
    var buf: [vfs.NAME_MAX]u8 = undefined;
    while (fs.next.?(fs.ctx, dir, &cookie, &buf)) |e| try out.add(&e, cookie);
}

/// `dir` of `fs` listed by `list` (`vfs.Fs.list`, through `vfs.listIn`),
/// at most `per` entries a call, each call from where the last stopped,
/// with a stage of `stage` bytes.
fn listedInBatchesOf(fs: *const vfs.Fs, dir: []const u8, per: usize, stage: usize, out: *Listed) !void {
    var cookie: u64 = 0;
    var buf: [vfs.NAME_MAX]u8 = undefined;
    var stage_buf: [stage_sizes[stage_sizes.len - 1]]u8 = undefined;
    var calls: usize = 0;
    while (true) : (calls += 1) {
        if (calls > 100_000) return error.TestUnexpectedResult; // it ends
        out.left = per;
        var l: vfs.List = .{ .ctx = out, .take = Listed.take, .name_buf = &buf, .stage = stage_buf[0..stage] };
        vfs.listIn(fs, dir, &cookie, &l);
        if (out.failed) return error.OutOfMemory;
        if (!l.full) break;
        // Stopped for want of room: it took what it could.
        try expect(out.left == 0);
    }
    // At the end, the end it stays.
    var t: Listed = .{};
    defer t.deinit();
    var l: vfs.List = .{ .ctx = &t, .take = Listed.take, .name_buf = &buf, .stage = stage_buf[0..stage] };
    vfs.listIn(fs, dir, &cookie, &l);
    try expect(!l.full and t.text.items.len == 0);
}

/// `Stack.expectBatches` of one filesystem.
fn expectBatchesOf(fs: *const vfs.Fs, dir: []const u8) !void {
    var want: Listed = .{};
    defer want.deinit();
    try listedByNextOf(fs, dir, &want);
    for (stage_sizes) |stage| {
        for ([_]usize{ 1, 2, 3, 1 << 20 }) |per| {
            var got: Listed = .{};
            defer got.deinit();
            try listedInBatchesOf(fs, dir, per, stage, &got);
            try expectEqualStrings(want.text.items, got.text.items);
            if (per != 1 << 20 or stage != 0) continue;
            var buf: [vfs.NAME_MAX]u8 = undefined;
            for (got.afters.items, 0..) |after, i| {
                var cookie = after;
                const e = fs.next.?(fs.ctx, dir, &cookie, &buf);
                if (i + 1 == got.afters.items.len) {
                    try expect(e == null);
                } else try expectEqualStrings(got.nameAt(i + 1), e.?.name);
            }
        }
    }
}

/// A listing written down: each entry's name, kind, number and the
/// position after it ("name:kind:ino:after|"), in order; as a
/// `vfs.List`, taking `left` entries more at most.
const Listed = struct {
    text: std.ArrayList(u8) = .empty,
    afters: std.ArrayList(u64) = .empty,
    starts: std.ArrayList(usize) = .empty,
    left: usize = std.math.maxInt(usize),
    failed: bool = false,

    fn add(t: *Listed, e: *const vfs.DirEntry, after: u64) !void {
        try t.starts.append(gpa, t.text.items.len);
        try t.text.print(gpa, "{s}:{s}:{d}:{d}|", .{ e.name, @tagName(e.kind), e.ino, after });
        try t.afters.append(gpa, after);
    }

    fn take(ctx: *anyopaque, e: *const vfs.DirEntry, after: u64) bool {
        const t: *Listed = @ptrCast(@alignCast(ctx));
        if (t.left == 0) return false;
        t.left -= 1;
        t.add(e, after) catch {
            t.failed = true;
            return false;
        };
        return true;
    }

    fn nameAt(t: *const Listed, i: usize) []const u8 {
        const rest = t.text.items[t.starts.items[i]..];
        return rest[0..std.mem.indexOfScalar(u8, rest, ':').?];
    }

    fn deinit(t: *Listed) void {
        t.text.deinit(gpa);
        t.afters.deinit(gpa);
        t.starts.deinit(gpa);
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
    try expectError(error.Exists, k.put("/etc/motd", "x"));
    // Taken away: a whiteout on the state, which the state's listing does
    // not show, nor the overlay's.
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/etc/motd"));
    try expect(k.kind("/etc/motd") == .none);
    try expectError(error.NotFound, ov.unlink.?(ov.ctx, &nameOf(ov, "/etc/motd")));
    try expectListing(k, "/etc", "conf.d|passwd|secret");
    var w: vfs.What = undefined;
    k.state.fs.what.?(k.state.fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.whiteout);
    // Made again.
    try k.put("/etc/motd", "again\n");
    try expectEqualStrings("again\n", k.contents("/etc/motd", &buf).?);
    try expectListing(k, "/etc", "conf.d|motd|passwd|secret");
    // Taken away again: the state's file goes, and the whiteout is back.
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/etc/motd"));
    try expect(k.kind("/etc/motd") == .none);
    // A new file renamed over a name of the image; then renamed away,
    // which leaves a whiteout: the image's does not come back.
    try k.put("/etc/passwd.new", "new\n");
    try ov.rename.?(ov.ctx, &nameOf(ov, "/etc/passwd.new"), &nameOf(ov, "/etc/passwd"));
    try expectEqualStrings("new\n", k.contents("/etc/passwd", &buf).?);
    try expectListing(k, "/etc", "conf.d|passwd|secret");
    try ov.rename.?(ov.ctx, &nameOf(ov, "/etc/passwd"), &nameOf(ov, "/etc/passwd.old"));
    try expect(k.kind("/etc/passwd") == .none);
    try expectListing(k, "/etc", "conf.d|passwd.old|secret");
    // A link of the image renamed: copied up, with its target.
    try ov.rename.?(ov.ctx, &nameOf(ov, "/usr/sbin/init"), &nameOf(ov, "/usr/sbin/init.old"));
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
    try expectError(error.NotEmpty, ov.rmdir.?(ov.ctx, &nameOf(ov, "/usr/lib/myos")));
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/usr/lib/myos/init"));
    try expectError(error.NotEmpty, ov.rmdir.?(ov.ctx, &nameOf(ov, "/usr/lib/myos")));
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/usr/lib/myos/note"));
    try ov.rmdir.?(ov.ctx, &nameOf(ov, "/usr/lib/myos"));
    try expect(k.kind("/usr/lib/myos") == .none);
    try expect(k.kind("/usr/lib/myos/init") == .none);
    try expectListing(k, "/usr/lib", "libc.so");
    try ov.mkdir.?(ov.ctx, &nameOf(ov, "/usr/lib/myos"), 0o700, 1234, 567);
    try expectListing(k, "/usr/lib/myos", "");
    try expect(k.kind("/usr/lib/myos/init") == .none);
    var w: vfs.What = undefined;
    k.state.fs.what.?(k.state.fs.ctx, "/usr/lib/myos", &w, &.{});
    try expect(w.opaque_dir);
    // Made over the whiteout with the mode and owner it was asked for,
    // as anywhere else.
    try expectEqual(@as(u16, 0o700), ov.mode_of.?(ov.ctx, "/usr/lib/myos").?);
    try expectEqual([2]u32{ 1234, 567 }, ov.owner_of.?(ov.ctx, "/usr/lib/myos").?);
    // A directory only the image has removed whole (no copy of it made).
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/usr/share/doc/deep/file"));
    try ov.rmdir.?(ov.ctx, &nameOf(ov, "/usr/share/doc/deep"));
    try ov.rmdir.?(ov.ctx, &nameOf(ov, "/usr/share/doc"));
    try expectListing(k, "/usr/share", "");
    // Renamed: not a directory the image has, or has a part of
    // (`EXDEV`), nor one over a name it has; one of the state's alone is.
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, &nameOf(ov, "/usr/bin"), &nameOf(ov, "/usr/bin2")));
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, &nameOf(ov, "/etc"), &nameOf(ov, "/etc2")));
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, &nameOf(ov, "/usr/lib"), &nameOf(ov, "/lib2")));
    try ov.mkdir.?(ov.ctx, &nameOf(ov, "/d"), 0o755, 0, 0);
    try k.put("/d/f", "f\n");
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, &nameOf(ov, "/d"), &nameOf(ov, "/usr/share/doc")));
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, &nameOf(ov, "/d"), &nameOf(ov, "/var")));
    // (Over the opaque directory made where the image's was: it would
    // have to be opaque too.)
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, &nameOf(ov, "/d"), &nameOf(ov, "/usr/lib/myos")));
    try ov.rename.?(ov.ctx, &nameOf(ov, "/d"), &nameOf(ov, "/usr/lib/mine"));
    try expectEqualStrings("f\n", k.contents("/usr/lib/mine/f", &buf).?);
    try ov.rename.?(ov.ctx, &nameOf(ov, "/usr/lib/mine"), &nameOf(ov, "/e"));
    try expectEqualStrings("f\n", k.contents("/e/f", &buf).?);
    // The opaque directory renamed away: the image's does not come back.
    try ov.rename.?(ov.ctx, &nameOf(ov, "/usr/lib/myos"), &nameOf(ov, "/g"));
    try expect(k.kind("/usr/lib/myos") == .none);
    try expect(k.kind("/usr/lib/myos/init") == .none);
    try expectListing(k, "/g", "");
    // A directory of the image given a mode and an owner: copied up.
    try ov.set_mode.?(ov.ctx, &nameOf(ov, "/usr/bin"), 0o700);
    try ov.set_owner.?(ov.ctx, &nameOf(ov, "/usr/bin"), 7, null, false);
    try expectEqual(@as(u16, 0o700), ov.mode_of.?(ov.ctx, "/usr/bin").?);
    try expectEqual([2]u32{ 7, 0 }, ov.owner_of.?(ov.ctx, "/usr/bin").?);
    try expectListing(k, "/usr/bin", "busybox|ls|sh");
    // A link of the image given an owner: copied up.
    try ov.set_owner.?(ov.ctx, &nameOf(ov, "/bin"), 5, 6, false);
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

test "listings through the overlay: a directory of the top alone, one merged with whiteouts, an opaque one" {
    const k = try Stack.make();
    defer k.deinit();
    const ov = &k.fs;
    // The top's alone: what the state has, the image asked nothing.
    try ov.mkdir.?(ov.ctx, &nameOf(ov, "/mine"), 0o755, 0, 0);
    for ([_][]const u8{ "c", "a", "b" }) |n| {
        var pb: [32]u8 = undefined;
        try k.put(try std.fmt.bufPrint(&pb, "/mine/{s}", .{n}), n);
    }
    try expectListing(k, "/mine", "a|b|c");
    // Merged: the state's names and the image's, a name both have once
    // (the state's), and none of those taken away (whiteouts).
    try k.rewrite("/usr/bin/ls", "the state's ls");
    try k.put("/usr/bin/cat", "cat");
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/usr/bin/busybox"));
    try expectListing(k, "/usr/bin", "cat|ls|sh");
    var l: Listed = .{};
    defer l.deinit();
    try k.listedByNext("/usr/bin", &l);
    // ("ls" the state's: listed with its number, among the state's
    // entries, which come first.)
    try expectEqualStrings("ls", l.nameAt(1));
    try expectEqual(@as(u64, 0), l.afters.items[1] >> 62);
    try expect(l.afters.items[2] >> 62 == 1);
    // Opaque: made where the image's was taken away, the image's names
    // are not listed, nor asked about.
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/etc/conf.d/a.conf"));
    try ov.rmdir.?(ov.ctx, &nameOf(ov, "/etc/conf.d"));
    try ov.mkdir.?(ov.ctx, &nameOf(ov, "/etc/conf.d"), 0o755, 0, 0);
    try k.put("/etc/conf.d/b.conf", "b=2\n");
    try expectListing(k, "/etc/conf.d", "b.conf");
    try k.reopen();
    try expectListing(k, "/mine", "a|b|c");
    try expectListing(k, "/usr/bin", "cat|ls|sh");
    try expectListing(k, "/etc/conf.d", "b.conf");
    try expect(k.untouched());
}

/// `meta_at` of what `what` gives for `path`, which must be what
/// `meta_of` says by the path if it answers; whether it did.
fn metaByHandle(k: *Stack, path: []const u8) !bool {
    var w: vfs.What = undefined;
    k.fs.what.?(k.fs.ctx, path, &w, &.{});
    try expect(w.handle != 0);
    var by_handle: vfs.Meta = undefined;
    // (Counted here: by the path the overlay asks the top by its handle
    // too, of a directory it found there.)
    const before = k.state.meta_by_handle;
    if (!k.fs.meta_at.?(k.fs.ctx, w.handle, &by_handle)) {
        try expectEqual(before, k.state.meta_by_handle);
        return false;
    }
    try expectEqual(before + 1, k.state.meta_by_handle);
    var by_path: vfs.Meta = undefined;
    try expect(k.fs.meta_of.?(k.fs.ctx, path, &by_path));
    try expectEqual(by_path, by_handle);
    return true;
}

test "what stat says of a link and a directory of the top, by the handle: the top's alone, not a directory merged over the layers, the root or what a lower layer has" {
    const k = try Stack.make();
    defer k.deinit();
    const ov = &k.fs;
    try ov.symlink.?(ov.ctx, &nameOf(ov, "/usr/bin/ll"), "ls", 0, 0);
    try ov.mkdir.?(ov.ctx, &nameOf(ov, "/mine"), 0o700, 5, 6);
    try ov.mkdir.?(ov.ctx, &nameOf(ov, "/usr/bin/sub"), 0o750, 0, 0);
    // The image's directory taken away and made again: opaque, the top's.
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/usr/share/doc/deep/file"));
    try ov.rmdir.?(ov.ctx, &nameOf(ov, "/usr/share/doc/deep"));
    try ov.mkdir.?(ov.ctx, &nameOf(ov, "/usr/share/doc/deep"), 0o711, 0, 0);
    // The top's alone: a link in a directory merged with the image's, a
    // directory of the top in one and in its own root, an opaque one.
    for ([_][]const u8{ "/usr/bin/ll", "/mine", "/usr/bin/sub", "/usr/share/doc/deep" }) |p| try expect(try metaByHandle(k, p));
    // A directory merged with the image's (copied up: `/usr/bin`, which
    // the link was made in), the root, the image's link and directory:
    // by the path, the top not asked by a handle.
    for ([_][]const u8{ "/usr/bin", "/", "/bin", "/etc", "/usr/sbin/init" }) |p| try expect(!try metaByHandle(k, p));
    try expect(k.untouched());
}

test "a listing takes room for a path from the heap only where an entry needs one: none for the top's files in a merged directory, nor in a directory of the top alone" {
    const k = try Stack.make();
    defer k.deinit();
    for (0..40) |i| {
        var pb: [32]u8 = undefined;
        try k.put(try std.fmt.bufPrint(&pb, "/usr/bin/t{d:0>3}", .{i}), "");
    }
    try k.fs.mkdir.?(k.fs.ctx, &nameOf(k.fs, "/mine"), 0o755, 0, 0);
    try k.put("/mine/a", "");
    // An overlay of the same layers whose memory is counted.
    var counted: CountingAllocator = .{};
    var fs: vfs.Fs = undefined;
    try expect(overlay.make(counted.allocator(), &.{ &k.state.fs, &k.image.fs }, .{}, &fs));
    defer overlay.destroy(fs);
    var buf: [vfs.NAME_MAX]u8 = undefined;
    var stage_buf: [1792]u8 = undefined;
    // The top's 40 entries of `/usr/bin` taken 10 a batch: no room
    // taken for the first three. The rest, the image's, each asked of the
    // top by a path: room once a batch (the fourth batch too, which comes
    // to the first of them before it is full).
    var cookie: u64 = 0;
    var got: Listed = .{};
    defer got.deinit();
    var batches: usize = 0;
    while (true) : (batches += 1) {
        got.left = 10;
        const was = counted.allocs;
        var l: vfs.List = .{ .ctx = &got, .take = Listed.take, .name_buf = &buf, .stage = &stage_buf };
        vfs.listIn(&fs, "/usr/bin", &cookie, &l);
        const took = counted.allocs - was;
        if (batches < 3) try expectEqual(@as(usize, 0), took) else try expect(took <= 1);
        if (!l.full) break;
    }
    try expectEqual(@as(usize, 43), got.afters.items.len);
    // A directory of the top alone: none.
    const was = counted.allocs;
    cookie = 0;
    var mine: Listed = .{};
    defer mine.deinit();
    var l: vfs.List = .{ .ctx = &mine, .take = Listed.take, .name_buf = &buf, .stage = &stage_buf };
    vfs.listIn(&fs, "/mine", &cookie, &l);
    try expectEqual(@as(usize, 1), mine.afters.items.len);
    try expectEqual(was, counted.allocs);
}

/// The test allocator, its allocations counted.
const CountingAllocator = struct {
    allocs: usize = 0,

    fn allocator(c: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *CountingAllocator = @ptrCast(@alignCast(ctx));
        c.allocs += 1;
        return gpa.rawAlloc(len, a, ra);
    }

    fn resize(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        return gpa.rawResize(m, a, n, ra);
    }

    fn remap(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        return gpa.rawRemap(m, a, n, ra);
    }

    fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        gpa.rawFree(m, a, ra);
    }
};

test "a large directory merged over the layers, listed in pieces with names made and taken away between them: every name there throughout listed once, none twice" {
    const N = 3000;
    const names = try gpa.alloc([16]u8, N);
    defer gpa.free(names);
    const kids = try gpa.alloc(mkerofs.Node, N);
    defer gpa.free(kids);
    for (kids, names, 0..) |*kid, *b, i| kid.* = .{ .name = bigName(b, i) };
    const tree = [_]mkerofs.Node{.{ .name = "big", .kind = .directory, .children = kids }};
    for (stage_sizes, 0..) |stage, round| {
        const k = try Stack.makeWith(&tree);
        defer k.deinit();
        const ov = &k.fs;
        // The state's own names beside the image's, a few of the image's
        // the state's too (copied up), and a few taken away (whiteouts).
        var present: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = present.keyIterator();
            while (it.next()) |key| gpa.free(key.*);
            present.deinit(gpa);
        }
        for (0..N) |i| {
            var b: [16]u8 = undefined;
            const n = bigName(&b, i);
            var pb: [32]u8 = undefined;
            const p = try std.fmt.bufPrint(&pb, "/big/{s}", .{n});
            if (i % 7 == 3) {
                try ov.unlink.?(ov.ctx, &nameOf(ov, p));
                continue;
            }
            if (i % 5 == 1) try k.rewrite(p, "");
            try present.put(gpa, try gpa.dupe(u8, n), {});
        }
        for (0..N / 2) |i| {
            const n = try std.fmt.allocPrint(gpa, "s{d:0>6}", .{i});
            try present.put(gpa, n, {});
            var pb: [32]u8 = undefined;
            try k.put(try std.fmt.bufPrint(&pb, "/big/{s}", .{n}), "");
        }
        // Names there from the start to the end of the listing.
        var kept: std.StringHashMapUnmanaged(void) = .empty;
        defer kept.deinit(gpa);
        {
            var it = present.keyIterator();
            while (it.next()) |key| try kept.put(gpa, key.*, {});
        }
        var listed: std.StringHashMapUnmanaged(u32) = .empty;
        defer {
            var it = listed.keyIterator();
            while (it.next()) |key| gpa.free(key.*);
            listed.deinit(gpa);
        }
        var prng = std.Random.DefaultPrng.init(round + 11);
        const random = prng.random();
        var cookie: u64 = 0;
        var buf: [vfs.NAME_MAX]u8 = undefined;
        var stage_buf: [stage_sizes[stage_sizes.len - 1]]u8 = undefined;
        var made: usize = 0;
        var calls: usize = 0;
        var lower_seen = false;
        while (true) : (calls += 1) {
            try expect(calls < 10_000);
            var batch: Listed = .{ .left = 1 + random.uintLessThan(usize, 60) };
            defer batch.deinit();
            var l: vfs.List = .{ .ctx = &batch, .take = Listed.take, .name_buf = &buf, .stage = stage_buf[0..stage] };
            vfs.listIn(ov, "/big", &cookie, &l);
            try expect(!batch.failed);
            for (0..batch.afters.items.len) |i| {
                const name = batch.nameAt(i);
                try expect(present.contains(name));
                const gop = try listed.getOrPut(gpa, name);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try gpa.dupe(u8, name);
                    gop.value_ptr.* = 0;
                }
                gop.value_ptr.* += 1;
            }
            if (cookie >> 62 == 1) lower_seen = true;
            if (!l.full) break;
            // Between the pieces, through the overlay: the last name
            // listed taken away (the position stands past it), another
            // at random (a whiteout where it is the image's), and a new
            // one made.
            const last = batch.nameAt(batch.afters.items.len - 1);
            var pb: [32]u8 = undefined;
            try ov.unlink.?(ov.ctx, &nameOf(ov, try std.fmt.bufPrint(&pb, "/big/{s}", .{last})));
            if (present.fetchRemove(last)) |kv| {
                _ = kept.remove(kv.key);
                gpa.free(kv.key);
            }
            var it = present.keyIterator();
            var skip = random.uintLessThan(usize, present.count());
            while (it.next()) |key| {
                if (skip == 0) {
                    const victim = key.*;
                    try ov.unlink.?(ov.ctx, &nameOf(ov, try std.fmt.bufPrint(&pb, "/big/{s}", .{victim})));
                    _ = kept.remove(victim);
                    _ = present.remove(victim);
                    gpa.free(victim);
                    break;
                }
                skip -= 1;
            }
            const fresh = try std.fmt.allocPrint(gpa, "m{d}", .{made});
            made += 1;
            try present.put(gpa, fresh, {});
            try k.put(try std.fmt.bufPrint(&pb, "/big/{s}", .{fresh}), "");
        }
        try expect(lower_seen);
        try expect(kept.count() > N);
        var it = kept.keyIterator();
        while (it.next()) |key| try expectEqual(@as(?u32, 1), listed.get(key.*));
        var counts = listed.valueIterator();
        while (counts.next()) |n| try expectEqual(@as(u32, 1), n.*);
        // At the end, the end it stays.
        var t: Listed = .{};
        defer t.deinit();
        var l: vfs.List = .{ .ctx = &t, .take = Listed.take, .name_buf = &buf, .stage = stage_buf[0..stage] };
        vfs.listIn(ov, "/big", &cookie, &l);
        try expect(!l.full and t.afters.items.len == 0);
        try expect(k.untouched());
    }
}

test "telldir and seekdir through the overlay: a position kept, the listing gone on, and back to it lists the same rest, in the state's entries and in the image's" {
    const k = try Stack.make();
    defer k.deinit();
    for ([_][]const u8{ "x1", "x2", "x3", "x4" }) |n| {
        var pb: [32]u8 = undefined;
        try k.put(try std.fmt.bufPrint(&pb, "/etc/{s}", .{n}), n);
    }
    try k.fs.unlink.?(k.fs.ctx, &nameOf(k.fs, "/etc/passwd"));
    var whole: Listed = .{};
    defer whole.deinit();
    try k.listedByNext("/etc", &whole);
    const all = whole.afters.items.len;
    try expectEqual(@as(usize, 7), all);
    var saw_lower = false;
    // Each position a listing gives (`telldir`), the start too: kept,
    // the listing gone on to its end, then started from it again
    // (`seekdir`) by `next` and in batches: the same entries after it.
    for (0..all + 1) |i| {
        const at: u64 = if (i == 0) 0 else whole.afters.items[i - 1];
        if (at >> 62 == 1) saw_lower = true;
        var buf: [vfs.NAME_MAX]u8 = undefined;
        var c = at;
        while (k.fs.next.?(k.fs.ctx, "/etc", &c, &buf)) |_| {}
        for ([_]bool{ false, true }) |batches| {
            var rest: Listed = .{};
            defer rest.deinit();
            c = at;
            if (batches) {
                var stage_buf: [1792]u8 = undefined;
                while (true) {
                    rest.left = 2;
                    var l: vfs.List = .{ .ctx = &rest, .take = Listed.take, .name_buf = &buf, .stage = &stage_buf };
                    vfs.listIn(&k.fs, "/etc", &c, &l);
                    if (!l.full) break;
                }
            } else {
                while (k.fs.next.?(k.fs.ctx, "/etc", &c, &buf)) |e| try rest.add(&e, c);
            }
            const want = if (i == all) "" else whole.text.items[whole.starts.items[i]..];
            try expectEqualStrings(want, rest.text.items);
        }
    }
    try expect(saw_lower);
}

/// The name of the `i`th file of a large directory.
fn bigName(buf: *[16]u8, i: usize) []const u8 {
    return std.fmt.bufPrint(buf, "n{d:0>6}", .{i}) catch unreachable;
}

test "myfs's and EROFS's own listings, a stage at a time: a directory of 10 000 names found once a stage, not once an entry" {
    const N = 10_000;
    const names = try gpa.alloc([16]u8, N);
    defer gpa.free(names);
    const kids = try gpa.alloc(mkerofs.Node, N);
    defer gpa.free(kids);
    for (kids, names, 0..) |*kid, *b, i| kid.* = .{ .name = bigName(b, i) };
    const tree = [_]mkerofs.Node{.{ .name = "big", .kind = .directory, .children = kids }};
    const k = try Stack.makeWith(&tree);
    defer k.deinit();
    // The state's own directory of the same names, over many leaves of
    // its tree (the image's is over many blocks of 512 bytes).
    const dir = try k.state.vol.mkdir(myfs.format.ROOT_INO, "big", 0o755, 0, 0);
    for (0..N) |i| {
        var nb: [16]u8 = undefined;
        _ = try k.state.vol.create(dir, bigName(&nb, i), .{});
    }
    const counts = [_]*usize{ &k.state.dirs_found, &k.image.dirs_found };
    for ([_]*const vfs.Fs{ &k.state.fs, &k.image.fs }, counts) |fs, found| {
        var want: Listed = .{};
        defer want.deinit();
        try listedByNextOf(fs, "/big", &want);
        try expectEqual(@as(usize, N), want.afters.items.len);
        // As `getdents64` asks: a stage of 1792 bytes, each entry 25 of
        // them (71 a stage), and records taking 56 a call (32 bytes each
        // of 1792): the directory found once a stage, once more a call
        // where the call took fewer than the stage held, and once for
        // the call that finds the end.
        for ([_]usize{ 1 << 20, 56 }) |per| {
            found.* = 0;
            var got: Listed = .{};
            defer got.deinit();
            try listedInBatchesOf(fs, "/big", per, 1792, &got);
            try expectEqualStrings(want.text.items, got.text.items);
            const stages = N / (1792 / 25) + 1;
            const calls = if (per == 1 << 20) 1 else N / per + 1;
            try expect(found.* <= stages + calls + 1);
            try expect(found.* < N / 50);
        }
        // With no stage, by `next`: once an entry.
        found.* = 0;
        var got: Listed = .{};
        defer got.deinit();
        try listedInBatchesOf(fs, "/big", 1 << 20, 0, &got);
        try expectEqualStrings(want.text.items, got.text.items);
        try expectEqual(@as(usize, 0), found.*);
    }
    // Through the overlay: the same names once, the state's.
    var got: Listed = .{};
    defer got.deinit();
    try listedInBatchesOf(&k.fs, "/big", 1 << 20, 1792, &got);
    try expectEqual(@as(usize, N), got.afters.items.len);
}

test "myfs's own listing goes on right over names made and removed between its batches, and ends in a directory emptied" {
    const k = try Stack.make();
    defer k.deinit();
    const vol = k.state.vol;
    const dir = try vol.mkdir(myfs.format.ROOT_INO, "d", 0o755, 0, 0);
    const N = 600;
    var b: [16]u8 = undefined;
    for (0..N) |i| _ = try vol.create(dir, bigName(&b, i), .{});
    for (stage_sizes) |stage| {
        // Present: what is in the directory now; listed: how often each
        // name was.
        var present: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = present.keyIterator();
            while (it.next()) |key| gpa.free(key.*);
            present.deinit(gpa);
        }
        var listed: std.StringHashMapUnmanaged(u32) = .empty;
        defer {
            var it = listed.keyIterator();
            while (it.next()) |key| gpa.free(key.*);
            listed.deinit(gpa);
        }
        var cookie: u64 = 0;
        var buf: [vfs.NAME_MAX]u8 = undefined;
        var stage_buf: [stage_sizes[stage_sizes.len - 1]]u8 = undefined;
        {
            var c: u64 = 0;
            var nb: [myfs.format.NAME_MAX]u8 = undefined;
            while (try vol.readDir(dir, &c, &nb)) |e| try present.put(gpa, try gpa.dupe(u8, e.name), {});
        }
        // Names there from the start to the end of the listing.
        var kept: std.StringHashMapUnmanaged(void) = .empty;
        defer kept.deinit(gpa);
        {
            var it = present.keyIterator();
            while (it.next()) |key| try kept.put(gpa, key.*, {});
        }
        var prng = std.Random.DefaultPrng.init(stage + 7);
        const random = prng.random();
        var made: usize = 0;
        var calls: usize = 0;
        while (true) : (calls += 1) {
            try expect(calls < 10_000);
            var batch: Listed = .{ .left = 7 };
            defer batch.deinit();
            var l: vfs.List = .{ .ctx = &batch, .take = Listed.take, .name_buf = &buf, .stage = stage_buf[0..stage] };
            vfs.listIn(&k.state.fs, "/d", &cookie, &l);
            for (0..batch.afters.items.len) |i| {
                const name = batch.nameAt(i);
                try expect(present.contains(name));
                const gop = try listed.getOrPut(gpa, name);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try gpa.dupe(u8, name);
                    gop.value_ptr.* = 0;
                }
                gop.value_ptr.* += 1;
            }
            if (!l.full) break;
            // Between batches: the last name listed removed (the cookie
            // stands past it), another one removed, and a new one made.
            const last = batch.nameAt(batch.afters.items.len - 1);
            try vol.unlink(dir, last);
            if (present.fetchRemove(last)) |kv| {
                _ = kept.remove(kv.key);
                gpa.free(kv.key);
            }
            var it = present.keyIterator();
            var skip = random.uintLessThan(usize, present.count());
            while (it.next()) |key| {
                if (skip == 0) {
                    const victim = key.*;
                    try vol.unlink(dir, victim);
                    _ = kept.remove(victim);
                    _ = present.remove(victim);
                    gpa.free(victim);
                    break;
                }
                skip -= 1;
            }
            const fresh = try std.fmt.allocPrint(gpa, "m{d}-{d}", .{ stage, made });
            made += 1;
            _ = try vol.create(dir, fresh, .{});
            try present.put(gpa, fresh, {});
        }
        // Every name there all along listed once; none twice.
        var it = kept.keyIterator();
        while (it.next()) |key| try expectEqual(@as(?u32, 1), listed.get(key.*));
        var counts = listed.valueIterator();
        while (counts.next()) |n| try expectEqual(@as(u32, 1), n.*);
        // At the end, the end it stays.
        var t: Listed = .{};
        defer t.deinit();
        var l: vfs.List = .{ .ctx = &t, .take = Listed.take, .name_buf = &buf, .stage = stage_buf[0..stage] };
        vfs.listIn(&k.state.fs, "/d", &cookie, &l);
        try expect(!l.full and t.afters.items.len == 0);
    }
    // A directory emptied between batches: the listing ends there.
    for (stage_sizes) |stage| {
        var cookie: u64 = 0;
        var buf: [vfs.NAME_MAX]u8 = undefined;
        var stage_buf: [stage_sizes[stage_sizes.len - 1]]u8 = undefined;
        var first: Listed = .{ .left = 5 };
        defer first.deinit();
        var l: vfs.List = .{ .ctx = &first, .take = Listed.take, .name_buf = &buf, .stage = stage_buf[0..stage] };
        vfs.listIn(&k.state.fs, "/d", &cookie, &l);
        try expect(l.full and first.afters.items.len == 5);
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        {
            var c: u64 = 0;
            var nb: [myfs.format.NAME_MAX]u8 = undefined;
            while (try vol.readDir(dir, &c, &nb)) |e| try names.append(gpa, try gpa.dupe(u8, e.name));
        }
        for (names.items) |n| try vol.unlink(dir, n);
        var rest: Listed = .{};
        defer rest.deinit();
        l = .{ .ctx = &rest, .take = Listed.take, .name_buf = &buf, .stage = stage_buf[0..stage] };
        vfs.listIn(&k.state.fs, "/d", &cookie, &l);
        try expect(!l.full and rest.afters.items.len == 0);
        // Filled again for the next round.
        for (0..40) |i| _ = try vol.create(dir, bigName(&b, i), .{});
    }
}

test "which layers apply under a directory is kept until a change: the image's directory taken away and made again hides its names" {
    const k = try Stack.make();
    defer k.deinit();
    // Asked twice: the second time from what was kept (the state has no
    // `/usr`, so it is not asked).
    for (0..2) |_| {
        try expect(k.kind("/usr/lib/libc.so") == .file);
        try expect(k.kind("/usr/lib/myos/init") == .file);
        try expect(k.kind("/usr/share/doc/deep/file") == .file);
    }
    try expectListing(k, "/usr/lib", "libc.so|myos");
    // `/usr/lib` taken away whole and made again: opaque, the state's
    // alone, and nothing of the image's is under it any more.
    try k.fs.unlink.?(k.fs.ctx, &nameOf(k.fs, "/usr/lib/libc.so"));
    try k.fs.unlink.?(k.fs.ctx, &nameOf(k.fs, "/usr/lib/myos/init"));
    try k.fs.rmdir.?(k.fs.ctx, &nameOf(k.fs, "/usr/lib/myos"));
    try k.fs.rmdir.?(k.fs.ctx, &nameOf(k.fs, "/usr/lib"));
    try k.fs.mkdir.?(k.fs.ctx, &nameOf(k.fs, "/usr/lib"), 0o755, 0, 0);
    try expect(k.kind("/usr/lib/libc.so") == .none);
    try expect(k.kind("/usr/lib/myos") == .none);
    try k.put("/usr/lib/new", "n");
    try expect(k.kind("/usr/lib/new") == .file);
    try expectListing(k, "/usr/lib", "new");
    // And a directory of the image, never changed, as it was.
    try expect(k.kind("/usr/share/doc/deep/file") == .file);
    // `/usr/share/doc` taken away: what was kept under it is not used.
    try k.fs.unlink.?(k.fs.ctx, &nameOf(k.fs, "/usr/share/doc/deep/file"));
    try k.fs.rmdir.?(k.fs.ctx, &nameOf(k.fs, "/usr/share/doc/deep"));
    try k.fs.rmdir.?(k.fs.ctx, &nameOf(k.fs, "/usr/share/doc"));
    try expect(k.kind("/usr/share/doc/deep/file") == .none);
    try expect(k.kind("/usr/share/doc/deep") == .none);
    try expectListing(k, "/usr/share", "");
    try expect(k.untouched());
}

/// The top layer's `what`, counted where it is asked about `watch`, and
/// with `once` run (once) right after it answered there: a change made
/// in the middle of a walk of the layers.
const Hook = struct {
    var watch: []const u8 = "";
    var asked: usize = 0;
    var once: ?*const fn () anyerror!void = null;
    var failed: ?anyerror = null;

    fn what(ctx: *anyopaque, path: []const u8, out: *vfs.What, target: []u8) void {
        State.what(ctx, path, out, target);
        if (!std.mem.eql(u8, path, watch)) return;
        asked += 1;
        const f = once orelse return;
        once = null;
        f() catch |e| {
            failed = e;
        };
    }

    fn reset(w: []const u8) void {
        watch = w;
        asked = 0;
        once = null;
        failed = null;
    }
};

/// An overlay of a state whose `what` is `Hook`'s over the image.
const HookedStack = struct {
    image: *Image,
    state: *State,
    top: vfs.Fs,
    fs: vfs.Fs = undefined,

    fn make() !*HookedStack {
        const h = try gpa.create(HookedStack);
        errdefer gpa.destroy(h);
        const image = try Image.make(&image_tree);
        errdefer image.deinit();
        const state = try State.make();
        h.* = .{ .image = image, .state = state, .top = state.fs };
        h.top.what = Hook.what;
        if (!overlay.make(gpa, &.{ &h.top, &image.fs }, .{}, &h.fs)) return error.OutOfMemory;
        return h;
    }

    fn deinit(h: *HookedStack) void {
        overlay.destroy(h.fs);
        h.state.deinit();
        h.image.deinit();
        gpa.destroy(h);
    }

    fn kind(h: *HookedStack, path: []const u8) vfs.names_core.Kind {
        var w: vfs.What = undefined;
        h.fs.what.?(h.fs.ctx, path, &w, &.{});
        return w.kind;
    }

    fn put(h: *HookedStack, path: []const u8) vfs.ChangeError!void {
        const node = try h.fs.create.?(h.fs.ctx, &nameOf(h.fs, path));
        vfs.release(&node);
    }
};

test "which layers apply under a directory is kept across files made, renamed, linked and taken away, and dropped at and below a directory changed" {
    const h = try HookedStack.make();
    defer h.deinit();
    const fs = &h.fs;
    // `/usr` is asked of the top only by a walk of the layers from the
    // root (`reach`), for a name below `/usr/lib` or `/usr/share/doc`.
    Hook.reset("/usr");
    try h.put("/usr/lib/a"); // (`/usr` and `/usr/lib` copied up)
    try expect(h.kind("/usr/lib/libc.so") == .file);
    try expect(h.kind("/usr/share/doc/deep/file") == .file);
    // The handle of `/usr/lib`, copied up, asked for once: which lower
    // directory the top's is merged with is found out then (a walk of the
    // layers), and kept.
    _ = nameOf(fs, "/usr/lib/x");
    try expect(h.kind("/usr/share/doc/deep/file") == .file);
    const walked = Hook.asked;
    try expect(walked > 0);
    // Files made, renamed (one of the image's: copied up, a whiteout
    // left), linked, taken away: no walk again.
    try h.put("/usr/lib/b");
    try fs.rename.?(fs.ctx, &nameOf(fs, "/usr/lib/b"), &nameOf(fs, "/usr/lib/c"));
    try fs.link.?(fs.ctx, &nameOf(fs, "/usr/lib/c"), &nameOf(fs, "/usr/lib/d"));
    try fs.unlink.?(fs.ctx, &nameOf(fs, "/usr/lib/c"));
    try fs.rename.?(fs.ctx, &nameOf(fs, "/usr/lib/libc.so"), &nameOf(fs, "/usr/lib/libc.so.6"));
    try fs.symlink.?(fs.ctx, &nameOf(fs, "/usr/lib/libc.so"), "libc.so.6", 0, 0);
    try fs.rename.?(fs.ctx, &nameOf(fs, "/usr/lib/d"), &nameOf(fs, "/usr/lib/libc.so"));
    try fs.unlink.?(fs.ctx, &nameOf(fs, "/usr/lib/a"));
    try expect(h.kind("/usr/lib/libc.so.6") == .file);
    try expect(h.kind("/usr/lib/libc.so") == .file);
    try expect(h.kind("/usr/lib/c") == .none);
    try expect(h.kind("/usr/share/doc/deep/file") == .file);
    try expectEqual(walked, Hook.asked);
    try expect(overlay.keptAgrees(h.fs));
    // A directory made: what is kept elsewhere stays.
    try fs.mkdir.?(fs.ctx, &nameOf(fs, "/usr/lib/new"), 0o755, 0, 0);
    try h.put("/usr/lib/new/f");
    try expect(h.kind("/usr/lib/libc.so.6") == .file);
    try expect(h.kind("/usr/share/doc/deep/file") == .file);
    try expect(overlay.keptAgrees(h.fs));
    const after_mkdir = Hook.asked;
    try expect(h.kind("/usr/lib/new/f") == .file);
    try expectEqual(after_mkdir, Hook.asked);
    // The image's `/usr/share/doc` taken away (a whiteout), then made
    // again (opaque): what was kept under it is not used.
    try fs.unlink.?(fs.ctx, &nameOf(fs, "/usr/share/doc/deep/file"));
    try fs.rmdir.?(fs.ctx, &nameOf(fs, "/usr/share/doc/deep"));
    try expect(h.kind("/usr/share/doc/deep/file") == .none);
    try fs.rmdir.?(fs.ctx, &nameOf(fs, "/usr/share/doc"));
    try expect(h.kind("/usr/share/doc/deep") == .none);
    try expect(overlay.keptAgrees(h.fs));
    try fs.mkdir.?(fs.ctx, &nameOf(fs, "/usr/share/doc"), 0o755, 0, 0);
    try expect(h.kind("/usr/share/doc/deep") == .none);
    try h.put("/usr/share/doc/x");
    try expect(h.kind("/usr/share/doc/x") == .file);
    // A directory of the top's renamed: kept at the old name is dropped.
    try expect(h.kind("/usr/lib/new/f") == .file);
    try fs.rename.?(fs.ctx, &nameOf(fs, "/usr/lib/new"), &nameOf(fs, "/usr/share/doc/new"));
    try expect(h.kind("/usr/lib/new/f") == .none);
    try expect(h.kind("/usr/share/doc/new/f") == .file);
    try expect(overlay.keptAgrees(h.fs));
    try expect(overlay.keptNow(h.fs) > 0);
}

fn takeAwayMyos() anyerror!void {
    const fs = &hooked.?.fs;
    try fs.unlink.?(fs.ctx, &nameOf(fs, "/usr/lib/myos/init"));
    try fs.rmdir.?(fs.ctx, &nameOf(fs, "/usr/lib/myos"));
    try fs.mkdir.?(fs.ctx, &nameOf(fs, "/usr/lib/myos"), 0o755, 0, 0);
    try hooked.?.put("/usr/lib/myos/mine");
}

fn putInEtc() anyerror!void {
    try hooked.?.put("/etc/new");
}

var hooked: ?*HookedStack = null;

test "a walk of the layers that a change of a directory overtakes keeps nothing; one a change of a file overtakes keeps what it found" {
    const h = try HookedStack.make();
    defer h.deinit();
    hooked = h;
    defer hooked = null;
    // The walk for `/usr/lib/myos` asks the top about `/usr` (nothing);
    // then, before it goes on, the image's `/usr/lib/myos` is taken away
    // and made again on the top: opaque, the top's alone.
    Hook.reset("/usr");
    Hook.once = takeAwayMyos;
    _ = h.kind("/usr/lib/myos/init"); // (what it found before the change)
    if (Hook.failed) |e| return e;
    try expect(overlay.keptAgrees(h.fs));
    try expect(h.kind("/usr/lib/myos/init") == .none);
    try expect(h.kind("/usr/lib/myos/mine") == .file);
    // The same over a file made elsewhere (in a directory the top has):
    // what the walk found is kept, and used.
    try h.put("/etc/old");
    Hook.reset("/usr");
    Hook.once = putInEtc;
    try expect(h.kind("/usr/bin/ls") == .file);
    if (Hook.failed) |e| return e;
    try expect(h.kind("/etc/new") == .file);
    const asked = Hook.asked;
    try expect(h.kind("/usr/bin/busybox") == .file);
    try expectEqual(asked, Hook.asked);
    try expect(overlay.keptAgrees(h.fs));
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
    try mf.mkdir.?(middle, &nameOf(mf, "/etc"), 0o755, 0, 0);
    try mf.whiteout.?(middle, &nameOf(mf, "/etc/motd"));
    const n = try mf.create.?(middle, &nameOf(mf, "/etc/middle"));
    vfs.release(&n);
    try mf.mkdir.?(middle, &nameOf(mf, "/usr"), 0o755, 0, 0);
    try mf.mkdir.?(middle, &nameOf(mf, "/usr/lib"), 0o755, 0, 0);
    try mf.mkdir_opaque.?(middle, &nameOf(mf, "/usr/lib/myos"), 0o755, 0, 0);
    try mf.mkdir.?(middle, &nameOf(mf, "/usr/bin"), 0o755, 0, 0);
    const ls = try mf.create.?(middle, &nameOf(mf, "/usr/bin/ls"));
    _ = try vfs.write(&ls, 0, "middle ls");
    vfs.release(&ls);
    var fs: vfs.Fs = undefined;
    try expect(overlay.make(gpa, &.{ &top.fs, &middle.fs, &image.fs }, .{}, &fs));
    defer overlay.destroy(fs);
    var w: vfs.What = undefined;
    fs.what.?(fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.kind == .none);
    fs.what.?(fs.ctx, "/usr/lib/myos/init", &w, &.{});
    try expect(w.kind == .none);
    fs.what.?(fs.ctx, "/usr/lib/libc.so", &w, &.{});
    try expect(w.kind == .file and w.handle >> overlay.HANDLE_SHIFT == 2);
    fs.what.?(fs.ctx, "/usr/bin/ls", &w, &.{});
    try expect(w.kind == .file and w.handle >> overlay.HANDLE_SHIFT == 1);
    // Each layer's numbers marked with it: the middle's and the top's
    // (both myfs, counting from 1) are never the same.
    const libc = fs.lookup(fs.ctx, "/usr/lib/libc.so").?;
    defer vfs.release(&libc);
    try expect(vfs.inoOf(&libc) >> 56 == 2);
    const middle_ls = fs.lookup(fs.ctx, "/usr/bin/ls").?;
    defer vfs.release(&middle_ls);
    try expect(vfs.inoOf(&middle_ls) >> 56 == 1);
    const top_ls = try top.fs.create.?(top, &nameOf(top.fs, "/ls"));
    defer vfs.release(&top_ls);
    var lm: vfs.Meta = undefined;
    try expect(fs.meta_of.?(fs.ctx, "/ls", &lm) and lm.ino >> 56 == 0 and lm.ino != vfs.inoOf(&middle_ls));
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
    const m = try mf.create.?(middle, &nameOf(mf, "/usr/lib/myos/m"));
    vfs.release(&m);
    try expectError(error.NotEmpty, fs.rmdir.?(fs.ctx, &nameOf(fs, "/usr/lib/myos")));
    try mf.unlink.?(middle, &nameOf(mf, "/usr/lib/myos/m"));
    // Made on the top over the middle's whiteout; taken away again, with
    // no whiteout of the top's (the middle's still hides the image's).
    const made = try fs.create.?(fs.ctx, &nameOf(fs, "/etc/motd"));
    vfs.release(&made);
    fs.what.?(fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.kind == .file and w.handle >> overlay.HANDLE_SHIFT == 0);
    try fs.unlink.?(fs.ctx, &nameOf(fs, "/etc/motd"));
    fs.what.?(fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.kind == .none);
    top.fs.what.?(top, "/etc/motd", &w, &.{});
    try expect(w.kind == .none and !w.whiteout);
    // The middle's file taken away on the top: a whiteout there.
    try fs.unlink.?(fs.ctx, &nameOf(fs, "/usr/bin/ls"));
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
    const up = k.fs.node_of.?(k.fs.ctx, w.handle, &nameOf(k.fs, "/etc/hostname")).?;
    defer vfs.release(&up);
    try expectEqual(@as(u64, 5), up.size);
    k.fs.what.?(k.fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.handle >> overlay.HANDLE_SHIFT == 1);
    // The image's layer has no `node_of`: the VFS then looks the path up.
    try expect(k.fs.node_of.?(k.fs.ctx, w.handle, &nameOf(k.fs, "/etc/motd")) == null);
    // A whiteout is nothing to the VFS.
    try k.fs.unlink.?(k.fs.ctx, &nameOf(k.fs, "/etc/motd"));
    k.fs.what.?(k.fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.kind == .none);
    try expect(!w.whiteout);
}

/// The handle the overlay gives the directory `path`.
fn dirHandle(fs: *const vfs.Fs, path: []const u8) !u64 {
    var w: vfs.What = undefined;
    fs.what.?(fs.ctx, path, &w, &.{});
    try expect(w.kind == .directory);
    return w.handle;
}

test "a directory has one handle for as long as it is there: the image's before its copy-up and after, the state's if the state alone has it, another once it is made again" {
    const k = try Stack.make();
    defer k.deinit();
    const ov = &k.fs;
    try expect(ov.dirs_last);
    const layer = overlay.HANDLE_SHIFT;

    // Directories only the image has: its handles, which fit what the
    // VFS makes the cache's id of a directory from (40 bits).
    const etc = try dirHandle(ov, "/etc");
    const conf = try dirHandle(ov, "/etc/conf.d");
    const lib = try dirHandle(ov, "/usr/lib");
    const myos = try dirHandle(ov, "/usr/lib/myos");
    for ([_]u64{ etc, conf, lib, myos }) |h| try expect(h >> layer == 1 and h >> 40 == 0);
    try expect(etc != conf and lib != myos);

    // Copied up (a file made in one, a mode given to another): the top
    // has each now, and the handle is what it was.
    try k.put("/usr/lib/myos/note", "n\n");
    try ov.set_mode.?(ov.ctx, &nameFound(k, "/etc/conf.d"), 0o700);
    var w: vfs.What = undefined;
    for ([_][]const u8{ "/etc", "/etc/conf.d", "/usr/lib", "/usr/lib/myos" }) |path| {
        k.state.fs.what.?(k.state.fs.ctx, path, &w, &.{});
        try expect(w.kind == .directory and !w.opaque_dir);
    }
    try expectEqual(etc, try dirHandle(ov, "/etc"));
    try expectEqual(conf, try dirHandle(ov, "/etc/conf.d"));
    try expectEqual(lib, try dirHandle(ov, "/usr/lib"));
    try expectEqual(myos, try dirHandle(ov, "/usr/lib/myos"));
    // And over the volume opened again.
    try k.reopen();
    try expectEqual(conf, try dirHandle(ov, "/etc/conf.d"));
    try expectEqual(myos, try dirHandle(ov, "/usr/lib/myos"));

    // A change by what was found before the copy-up is of the same
    // directory: made, not refused.
    var at = nameFound(k, "/usr/lib/myos/second");
    try expectEqual(myos, at.dir);
    const made = try ov.create.?(ov.ctx, &at);
    vfs.release(&made);

    // A directory of the state alone: the state's handle, which it keeps
    // where it is renamed to, below a directory the image has too.
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/srv"), 0o755, 0, 0);
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/srv/d"), 0o755, 0, 0);
    const d = try dirHandle(ov, "/srv/d");
    try expect(d >> layer == 0);
    k.state.fs.what.?(k.state.fs.ctx, "/srv/d", &w, &.{});
    try expectEqual(w.handle, d);
    try ov.rename.?(ov.ctx, &nameFound(k, "/srv/d"), &nameFound(k, "/etc/d"));
    try expectEqual(d, try dirHandle(ov, "/etc/d"));
    try ov.rename.?(ov.ctx, &nameFound(k, "/srv"), &nameFound(k, "/usr/lib/srv"));
    try ov.rename.?(ov.ctx, &nameFound(k, "/etc/d"), &nameFound(k, "/usr/lib/srv/d"));
    try expectEqual(d, try dirHandle(ov, "/usr/lib/srv/d"));

    // The image's directory taken away and one made in its place:
    // another directory, the state's alone (opaque), by another handle;
    // and what is made below it is the state's, though the image has a
    // directory of that path.
    try ov.unlink.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep/file"));
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep"));
    const doc = try dirHandle(ov, "/usr/share/doc");
    try expect(doc >> layer == 1);
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/usr/share/doc"));
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/usr/share/doc"), 0o755, 0, 0);
    const doc2 = try dirHandle(ov, "/usr/share/doc");
    try expect(doc2 != doc and doc2 >> layer == 0);
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep"), 0o755, 0, 0);
    const deep2 = try dirHandle(ov, "/usr/share/doc/deep");
    try expect(deep2 >> layer == 0);
    k.state.fs.what.?(k.state.fs.ctx, "/usr/share/doc/deep", &w, &.{});
    try expect(!w.opaque_dir and w.handle == deep2);
    // A change by the handle of the directory that is no more: refused
    // (`ENOENT`, as Linux says of a name in a directory removed), nothing
    // made in the one at its path.
    at = .{ .dir = doc, .name = "x" };
    try expectError(error.NotFound, ov.mkdir.?(ov.ctx, &at, 0o755, 0, 0));
    try expect(k.kind("/usr/share/doc/x") == .none);
    // The directory made again, renamed away (it is the state's alone):
    // the same handle wherever it is, and so the one below it.
    try ov.rename.?(ov.ctx, &nameFound(k, "/usr/share/doc"), &nameFound(k, "/moved"));
    try expectEqual(doc2, try dirHandle(ov, "/moved"));
    try expectEqual(deep2, try dirHandle(ov, "/moved/deep"));
    try expect(k.untouched());
}

test "three layers: a directory's handle is the topmost lower layer's that applies, and the top's under what hides the layers below" {
    const image = try Image.make(&image_tree);
    defer image.deinit();
    const middle = try State.make();
    defer middle.deinit();
    const top = try State.make();
    defer top.deinit();
    // The middle has /usr and /usr/lib (merged with the image's), an
    // opaque /usr/lib/myos, a whiteout at /etc/conf.d, and a file where
    // the image has the directory /usr/share.
    const mf = &middle.fs;
    try mf.mkdir.?(middle, &nameOf(mf, "/usr"), 0o755, 0, 0);
    try mf.mkdir.?(middle, &nameOf(mf, "/usr/lib"), 0o755, 0, 0);
    try mf.mkdir_opaque.?(middle, &nameOf(mf, "/usr/lib/myos"), 0o755, 0, 0);
    try mf.mkdir.?(middle, &nameOf(mf, "/etc"), 0o755, 0, 0);
    try mf.whiteout.?(middle, &nameOf(mf, "/etc/conf.d"));
    const file = try mf.create.?(middle, &nameOf(mf, "/usr/share"));
    vfs.release(&file);
    var fs: vfs.Fs = undefined;
    try expect(overlay.make(gpa, &.{ &top.fs, &middle.fs, &image.fs }, .{}, &fs));
    defer overlay.destroy(fs);
    const layer = overlay.HANDLE_SHIFT;
    var w: vfs.What = undefined;

    // The middle's and the image's: the middle's handle. The image's
    // alone: the image's.
    const lib = try dirHandle(&fs, "/usr/lib");
    const myos = try dirHandle(&fs, "/usr/lib/myos");
    const bin = try dirHandle(&fs, "/usr/bin");
    try expect(lib >> layer == 1 and myos >> layer == 1 and bin >> layer == 2);
    // Copied up to the top: as they were.
    for ([_][]const u8{ "/usr/lib/myos/a", "/usr/bin/a" }) |path| {
        const n = try fs.create.?(fs.ctx, &nameFoundIn(&fs, path));
        vfs.release(&n);
    }
    top.fs.what.?(top, "/usr/lib/myos", &w, &.{});
    try expect(w.kind == .directory);
    top.fs.what.?(top, "/usr/bin", &w, &.{});
    try expect(w.kind == .directory);
    try expectEqual(lib, try dirHandle(&fs, "/usr/lib"));
    try expectEqual(myos, try dirHandle(&fs, "/usr/lib/myos"));
    try expectEqual(bin, try dirHandle(&fs, "/usr/bin"));

    // Made on the top where the middle's whiteout hides the image's
    // directory: the top's alone, though the image has a directory at
    // that path, and nothing of the image's is under it.
    try fs.mkdir.?(fs.ctx, &nameFoundIn(&fs, "/etc/conf.d"), 0o755, 0, 0);
    const conf = try dirHandle(&fs, "/etc/conf.d");
    try expect(conf >> layer == 0);
    fs.what.?(fs.ctx, "/etc/conf.d/a.conf", &w, &.{});
    try expect(w.kind == .none);
    // (Renamed, a directory below it keeps its handle.)
    try fs.mkdir.?(fs.ctx, &nameFoundIn(&fs, "/etc/conf.d/sub"), 0o755, 0, 0);
    const sub = try dirHandle(&fs, "/etc/conf.d/sub");
    try fs.rename.?(fs.ctx, &nameFoundIn(&fs, "/etc/conf.d/sub"), &nameFoundIn(&fs, "/sub"));
    try expectEqual(sub, try dirHandle(&fs, "/sub"));
}

test "an overlay is made only of layers whose directory handles last, over a top that finds a name by its directory's" {
    const k = try Stack.make();
    defer k.deinit();
    try expect(k.fs.dirs_last);
    var fs: vfs.Fs = undefined;
    // A layer whose handles of directories do not last: refused, as a
    // change in a directory is given it by its handle.
    var image_fs = k.image.fs;
    image_fs.dirs_last = false;
    try expect(!overlay.make(gpa, &.{ &k.state.fs, &image_fs }, .{}, &fs));
    var state_fs = k.state.fs;
    state_fs.dirs_last = false;
    try expect(!overlay.make(gpa, &.{ &state_fs, &k.image.fs }, .{}, &fs));
    // A top that can be changed and has no `what_in`: refused (a change
    // in a directory of the top alone asks it so).
    state_fs = k.state.fs;
    state_fs.what_in = null;
    try expect(!overlay.make(gpa, &.{ &state_fs, &k.image.fs }, .{}, &fs));
    // One that cannot be changed needs none.
    var image_top = k.image.fs;
    image_top.what_in = null;
    try expect(overlay.make(gpa, &.{ &image_top, &k.image.fs }, .{}, &fs));
    overlay.destroy(fs);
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
    try expect(overlay.make(gpa, &.{ &top, &k.image.fs }, .{}, &fs));
    defer overlay.destroy(fs);
    try expect(fs.busy.?(fs.ctx));
    overlay.loosen(fs);
    try expect(!fs.busy.?(fs.ctx));
}

/// The image with a file of `BIG` bytes besides (several pieces of a
/// copy: `COPY_CHUNK` in overlay.zig is 64 KiB), at `/big`.
const BIG = 200_003;

fn bigData() ![]u8 {
    const data = try gpa.alloc(u8, BIG);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 131 +% i / 251);
    return data;
}

fn bigTree(data: []const u8) [image_tree.len + 1]mkerofs.Node {
    var tree: [image_tree.len + 1]mkerofs.Node = undefined;
    @memcpy(tree[0..image_tree.len], &image_tree);
    tree[image_tree.len] = .{ .name = "big", .data = data, .mode = 0o640, .uid = 2, .gid = 3 };
    return tree;
}

/// The whole of the file at `path`, on the heap.
fn wholeOf(k: *Stack, path: []const u8) ![]u8 {
    const node = k.fs.lookup(k.fs.ctx, path) orelse return error.NotFound;
    defer vfs.release(&node);
    const buf = try gpa.alloc(u8, @intCast(vfs.sizeOf(&node)));
    errdefer gpa.free(buf);
    if (vfs.read(&node, 0, buf) != buf.len) return error.ShortRead;
    return buf;
}

test "a file of the image copied up: its data, mode, owner and times, written, truncated, linked to and renamed" {
    const data = try bigData();
    defer gpa.free(data);
    const tree = bigTree(data);
    const k = try Stack.makeWith(&tree);
    defer k.deinit();
    const ov = &k.fs;
    var buf: [64]u8 = undefined;
    const image_ns: i64 = IMAGE_TIME * std.time.ns_per_s;
    // Given a mode: copied, its owner and times the image's.
    try ov.set_mode.?(ov.ctx, &nameOf(ov, "/etc/secret"), 0o640);
    var m: vfs.Meta = undefined;
    try expect(k.state.fs.meta_of.?(k.state.fs.ctx, "/etc/secret", &m));
    try expectEqual(@as(u16, 0o640), m.mode);
    try expectEqual(@as(u32, 1000), m.uid);
    try expectEqual(@as(u32, 1000), m.gid);
    try expectEqual(image_ns, m.mtime);
    try expectEqualStrings("s\n", k.contents("/etc/secret", &buf).?);
    // The overlay says it is not the image's any more.
    var w: vfs.What = undefined;
    ov.what.?(ov.ctx, "/etc/secret", &w, &.{});
    try expect(w.kind == .file and !w.lower and w.handle >> 56 == 0);
    ov.what.?(ov.ctx, "/etc/motd", &w, &.{});
    try expect(w.kind == .file and w.lower);
    // A file of several pieces, written in its middle: copied whole first.
    try k.prepare("/big", true);
    {
        const node = ov.lookup(ov.ctx, "/big").?;
        defer vfs.release(&node);
        _ = try vfs.write(&node, 100_000, "XYZ");
    }
    const big = try wholeOf(k, "/big");
    defer gpa.free(big);
    try expectEqual(@as(usize, BIG), big.len);
    try expectEqualSlices(u8, data[0..100_000], big[0..100_000]);
    try expectEqualStrings("XYZ", big[100_000..100_003]);
    try expectEqualSlices(u8, data[100_003..], big[100_003..]);
    try expectEqual([2]u32{ 2, 3 }, ov.owner_of.?(ov.ctx, "/big").?);
    try expectEqual(@as(u16, 0o640), ov.mode_of.?(ov.ctx, "/big").?);
    // Opened to be emptied (`O_TRUNC`): copied without its data.
    try k.rewrite("/etc/motd", "new motd\n");
    try expectEqualStrings("new motd\n", k.contents("/etc/motd", &buf).?);
    // Truncated by path, to a part of it.
    try k.truncateTo("/etc/passwd", 4);
    try expectEqualStrings("root", k.contents("/etc/passwd", &buf).?);
    // Linked to: copied, and both names the copy.
    try ov.link.?(ov.ctx, &nameOf(ov, "/usr/bin/ls"), &nameOf(ov, "/usr/bin/ls2"));
    try ov.set_owner.?(ov.ctx, &nameOf(ov, "/usr/bin/ls2"), 9, 9, true);
    try expectEqual([2]u32{ 9, 9 }, ov.owner_of.?(ov.ctx, "/usr/bin/ls").?);
    try expectEqualStrings("ls program", k.contents("/usr/bin/ls2", &buf).?);
    // Renamed where the state has nothing: copied and renamed in one (a
    // whiteout at the old name), its times the image's.
    try ov.rename.?(ov.ctx, &nameOf(ov, "/usr/lib/libc.so"), &nameOf(ov, "/usr/lib/libc.so.6"));
    try expectEqualStrings("libc", k.contents("/usr/lib/libc.so.6", &buf).?);
    try expect(k.kind("/usr/lib/libc.so") == .none);
    k.state.fs.what.?(k.state.fs.ctx, "/usr/lib/libc.so", &w, &.{});
    try expect(w.whiteout);
    try expectEqual(image_ns, k.mtimeOf("/usr/lib/libc.so.6").?);
    // Renamed over a file of the state's: copied in place first.
    try k.put("/etc/hostname", "myos\n");
    try ov.rename.?(ov.ctx, &nameOf(ov, "/usr/lib/myos/init"), &nameOf(ov, "/etc/hostname"));
    try expectEqualStrings("init program", k.contents("/etc/hostname", &buf).?);
    try expect(k.kind("/usr/lib/myos/init") == .none);
    // Times set by path: a file's, a link's and a directory's of the
    // image, each copied up.
    const t: i64 = 1_600_000_000 * std.time.ns_per_s;
    try ov.set_times.?(ov.ctx, &nameOf(ov, "/usr/share/doc/deep/file"), t, t);
    try ov.set_times.?(ov.ctx, &nameOf(ov, "/usr/sbin/init"), t, t);
    try ov.set_times.?(ov.ctx, &nameOf(ov, "/usr/share"), t, t);
    try expectEqual(t, k.mtimeOf("/usr/share/doc/deep/file").?);
    try expectEqual(t, k.mtimeOf("/usr/sbin/init").?);
    try expectEqual(t, k.mtimeOf("/usr/share").?);
    try expectEqualStrings("../lib/myos/init", k.linkTarget("/usr/sbin/init", &buf).?);
    try expectEqualStrings("deep down\n", k.contents("/usr/share/doc/deep/file", &buf).?);
    // Every copy named, none left on the orphan list; all of it kept.
    try k.reopen();
    const big2 = try wholeOf(k, "/big");
    defer gpa.free(big2);
    try expectEqualSlices(u8, big, big2);
    try expectEqualStrings("new motd\n", k.contents("/etc/motd", &buf).?);
    try expectEqualStrings("root", k.contents("/etc/passwd", &buf).?);
    try expectEqualStrings("init program", k.contents("/etc/hostname", &buf).?);
    try expectEqual(t, k.mtimeOf("/usr/share/doc/deep/file").?);
    try expectListing(k, "/usr/lib", "libc.so.6|myos");
    try expect(k.untouched());
}

test "a chown of a set-user-ID program of the image: the copy-up keeps the image's owner and bits, and the new owner comes with the bits cleared in one change of the state, by path and by node" {
    var tree: [image_tree.len + 2]mkerofs.Node = undefined;
    @memcpy(tree[0..image_tree.len], &image_tree);
    tree[image_tree.len] = .{ .name = "su", .data = "su program", .mode = 0o6755, .uid = 0, .gid = 0 };
    tree[image_tree.len + 1] = .{ .name = "passwd", .data = "passwd program", .mode = 0o4755, .uid = 0, .gid = 0 };
    const k = try Stack.makeWith(&tree);
    defer k.deinit();
    const ov = &k.fs;
    var m: vfs.Meta = undefined;
    // By path (`chown`).
    try ov.set_owner.?(ov.ctx, &nameOf(ov, "/su"), 1000, 100, true);
    try expect(k.state.fs.meta_of.?(k.state.fs.ctx, "/su", &m));
    try expect(m.uid == 1000 and m.gid == 100 and m.mode == 0o755);
    // By node (`fchown`), the copy-up first.
    const node = ov.lookup(ov.ctx, "/passwd").?;
    defer vfs.release(&node);
    try vfs.setNodeOwner(&node, 1000, null, true);
    try expect(k.state.fs.meta_of.?(k.state.fs.ctx, "/passwd", &m));
    try expect(m.uid == 1000 and m.gid == 0 and m.mode == 0o755);
    // Without the clearing (a copy-up's own owner): the bits stay.
    try ov.set_mode.?(ov.ctx, &nameOf(ov, "/su"), 0o4755);
    try ov.set_owner.?(ov.ctx, &nameOf(ov, "/su"), 0, 0, false);
    try expect(k.state.fs.meta_of.?(k.state.fs.ctx, "/su", &m));
    try expect(m.uid == 0 and m.mode == 0o4755);
}

test "a file of the image open before its copy-up reads what was written after; a mapping stays on the image's" {
    const k = try Stack.make();
    defer k.deinit();
    const ov = &k.fs;
    var buf: [64]u8 = undefined;
    // Opened (read-only, as a descriptor would be), and mapped.
    const open = ov.lookup(ov.ctx, "/etc/motd").?;
    defer vfs.release(&open);
    const mapped = vfs.nodeNow(&open);
    defer vfs.release(&mapped);
    // A second open of it is the same record's.
    const again = ov.lookup(ov.ctx, "/etc/motd").?;
    try expectEqual(open.ctx, again.ctx);
    vfs.release(&again);
    // Written through another descriptor: copied up, and the open one
    // reads what was written; the mapping the image's.
    try k.rewrite("/etc/motd", "changed\n");
    try expectEqual(@as(u64, 8), vfs.sizeOf(&open));
    try expectEqualStrings("changed\n", buf[0..vfs.read(&open, 0, &buf)]);
    try expectEqualStrings("Welcome!\n", buf[0..vfs.read(&mapped, 0, &buf)]);
    // Opened again now: the state's file itself, not a record.
    const after = ov.lookup(ov.ctx, "/etc/motd").?;
    try expect(after.ops != open.ops);
    vfs.release(&after);
    // Its mode, owner and times changed through a descriptor open on it
    // (`fchmod`, `fchown`, `futimens`): copied up first.
    const passwd = ov.lookup(ov.ctx, "/etc/passwd").?;
    defer vfs.release(&passwd);
    try vfs.setNodeMode(&passwd, 0o600);
    try vfs.setNodeOwner(&passwd, 4, 5, true);
    try vfs.setTimes(&passwd, 7, 7);
    try expectEqual(@as(u16, 0o600), ov.mode_of.?(ov.ctx, "/etc/passwd").?);
    try expectEqual([2]u32{ 4, 5 }, ov.owner_of.?(ov.ctx, "/etc/passwd").?);
    try expectEqual(@as(i64, 7), k.mtimeOf("/etc/passwd").?);
    try expectEqual(@as(u16, 0o600), vfs.modeOfNode(&passwd).?);
    try expectEqualStrings("root:x:0:0::/root:/bin/sh\n", buf[0..vfs.read(&passwd, 0, &buf)]);
    // One whose name was taken away is not copied (`EROFS`), and reads
    // the image's still.
    const busybox = ov.lookup(ov.ctx, "/usr/bin/busybox").?;
    defer vfs.release(&busybox);
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/usr/bin/busybox"));
    try expectError(error.ReadOnly, vfs.setNodeMode(&busybox, 0o700));
    try expectEqualStrings("busybox program", buf[0..vfs.read(&busybox, 0, &buf)]);
    // Copied up, then its name taken away: the open one reads the copy.
    const ls = ov.lookup(ov.ctx, "/usr/bin/ls").?;
    defer vfs.release(&ls);
    try k.prepare("/usr/bin/ls", true);
    {
        const node = ov.lookup(ov.ctx, "/usr/bin/ls").?;
        defer vfs.release(&node);
        _ = try vfs.write(&node, 0, "LS");
    }
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/usr/bin/ls"));
    try expectEqualStrings("LS program", buf[0..vfs.read(&ls, 0, &buf)]);
    try expect(k.untouched());
}

test "a lower layer's open file is kept by its directory's handle and its name, and copied up there" {
    // A lower layer that hands out a file's node by its handle (a state
    // under a state): the overlay's record is made with no path.
    const lower = try State.make();
    defer lower.deinit();
    try lower.fs.mkdir.?(lower.fs.ctx, &nameOf(lower.fs, "/d"), 0o755, 0, 0);
    try lower.fs.mkdir.?(lower.fs.ctx, &nameOf(lower.fs, "/d/e"), 0o755, 0, 0);
    for ([_][]const u8{ "/top", "/d/e/f", "/d/e/g" }) |path| {
        const node = try lower.fs.create.?(lower.fs.ctx, &nameOf(lower.fs, path));
        defer vfs.release(&node);
        _ = try vfs.write(&node, 0, "lower\n");
    }
    const top = try State.make();
    defer top.deinit();
    var ov: vfs.Fs = undefined;
    try expect(overlay.make(gpa, &.{ &top.fs, &lower.fs }, .{}, &ov));
    defer overlay.destroy(ov);
    var buf: [16]u8 = undefined;
    var dir: vfs.What = undefined;
    ov.what.?(ov.ctx, "/d/e", &dir, &.{});
    try expect(dir.kind == .directory and dir.handle != 0);
    var w: vfs.What = undefined;
    ov.what.?(ov.ctx, "/d/e/f", &w, &.{});
    try expect(w.kind == .file and w.lower);
    // Without the directory it was found in there is no record to make:
    // the caller asks by the path.
    try expect(ov.node_of.?(ov.ctx, w.handle, &.{ .name = "f", .was = w.handle }) == null);
    const open = ov.node_of.?(ov.ctx, w.handle, &.{ .dir = dir.handle, .name = "f", .was = w.handle }).?;
    defer vfs.release(&open);
    // By the path, the same record.
    const again = ov.lookup(ov.ctx, "/d/e/f").?;
    try expectEqual(open.ctx, again.ctx);
    vfs.release(&again);
    // A change through it copies the file up where it was found, and
    // the directories above it with it.
    var t: vfs.What = undefined;
    top.fs.what.?(top.fs.ctx, "/d", &t, &.{});
    try expect(t.kind == .none);
    try vfs.setNodeMode(&open, 0o600);
    top.fs.what.?(top.fs.ctx, "/d/e/f", &t, &.{});
    try expect(t.kind == .file);
    try expectEqual(@as(u16, 0o600), ov.mode_of.?(ov.ctx, "/d/e/f").?);
    try expectEqualStrings("lower\n", buf[0..vfs.read(&open, 0, &buf)]);
    // One in the overlay's own directory, by the handle of that.
    ov.what.?(ov.ctx, "/top", &w, &.{});
    try expect(w.lower);
    const in_root = ov.node_of.?(ov.ctx, w.handle, &.{ .dir = ov.root, .name = "top", .was = w.handle }).?;
    defer vfs.release(&in_root);
    try vfs.setNodeMode(&in_root, 0o640);
    top.fs.what.?(top.fs.ctx, "/top", &t, &.{});
    try expect(t.kind == .file);
    // One whose name was taken away since is not copied.
    ov.what.?(ov.ctx, "/d/e/g", &w, &.{});
    const gone = ov.node_of.?(ov.ctx, w.handle, &.{ .dir = dir.handle, .name = "g", .was = w.handle }).?;
    defer vfs.release(&gone);
    try ov.unlink.?(ov.ctx, &nameOf(ov, "/d/e/g"));
    try expectError(error.ReadOnly, vfs.setNodeMode(&gone, 0o700));
    try expectEqualStrings("lower\n", buf[0..vfs.read(&gone, 0, &buf)]);
}

test "a crash at any point of a copy-up leaves the image's file or the whole copy" {
    const data = try bigData();
    defer gpa.free(data);
    const tree = bigTree(data);
    const k = try Stack.makeWith(&tree);
    defer k.deinit();
    var crashes: std.ArrayList(*Disk) = .empty;
    defer {
        for (crashes.items) |d| d.deinit();
        crashes.deinit(gpa);
    }
    // A crash state after each change the copy makes: the file made,
    // each piece of its data, its times, its name; and the mode after.
    k.state.crashes = &crashes;
    try k.fs.set_mode.?(k.fs.ctx, &nameOf(k.fs, "/big"), 0o600);
    k.state.crashes = null;
    try expect(crashes.items.len >= 6);
    var whole: usize = 0;
    for (crashes.items) |d| {
        // Taken over by a state of its own, opened as after a crash, under
        // an overlay of its own.
        try myfs_test.expectClean(d);
        const disk = try d.copy();
        const state = try State.adopt(disk);
        defer state.deinit();
        var fs: vfs.Fs = undefined;
        try expect(overlay.make(gpa, &.{ &state.fs, &k.image.fs }, .{}, &fs));
        defer overlay.destroy(fs);
        var w: vfs.What = undefined;
        state.fs.what.?(state.fs.ctx, "/big", &w, &.{});
        if (w.kind == .file) whole += 1 else try expect(w.kind == .none);
        // Either way, what is seen there is the whole file, with the
        // image's times.
        const node = fs.lookup(fs.ctx, "/big").?;
        defer vfs.release(&node);
        const got = try gpa.alloc(u8, @intCast(vfs.sizeOf(&node)));
        defer gpa.free(got);
        try expectEqual(@as(usize, BIG), vfs.read(&node, 0, got));
        try expectEqualSlices(u8, data, got);
        var m: vfs.Meta = undefined;
        try expect(fs.meta_of.?(fs.ctx, "/big", &m));
        try expectEqual(@as(i64, IMAGE_TIME * std.time.ns_per_s), m.mtime);
    }
    // The states after the copy was named have it; those before, not.
    try expect(whole >= 1 and whole < crashes.items.len);
}

test "a directory moved below itself is refused before the overlay is asked, into a directory of the state alone too (EINVAL)" {
    var u: @import("names_test.zig").Using = undefined;
    try u.start();
    defer u.done();
    const k = try Stack.make();
    defer k.deinit();
    vfs.mountRoot(k.fs);
    try vfs.mkdir("/etc/mine");
    try vfs.mkdir("/etc/mine/sub");
    // The image's `/etc` into a directory the state alone has below it:
    // the overlay knows that one by its handle, not where it is.
    try expectError(error.Invalid, vfs.rename("/etc", "/etc/mine/sub/etc"));
    try expectError(error.Invalid, vfs.rename("/etc/mine", "/etc/mine/sub/x"));
    try expect(k.kind("/etc/mine/sub") == .directory and k.kind("/etc/conf.d") == .directory);
    // Beside it, not below: the overlay's own answer.
    try expectError(error.CrossDevice, vfs.rename("/etc", "/etcx"));
}

test "the VFS copies a file of the image up before it is changed, by the mark the cache of names keeps" {
    var u: @import("names_test.zig").Using = undefined;
    try u.start();
    defer u.done();
    const k = try Stack.make();
    defer k.deinit();
    vfs.mountRoot(k.fs);
    var buf: [64]u8 = undefined;
    // Asked twice: the second time from the cache, marked still.
    var walked: vfs.Walked = undefined;
    var out: [256]u8 = undefined;
    var scratch: [256]u8 = undefined;
    for (0..2) |_| {
        _ = try vfs.walk(&out, &scratch, "/etc/motd", true, null, &walked, false, null);
        try expect(walked.kind == .file and walked.lower);
    }
    const open = vfs.lookupWalked("/etc/motd", &walked).?;
    defer vfs.release(&open);
    // Opened for writing: copied up, and what the cache kept forgotten.
    try vfs.prepareWrite("/etc/motd", &walked, true);
    _ = try vfs.walk(&out, &scratch, "/etc/motd", true, null, &walked, false, null);
    try expect(walked.kind == .file and !walked.lower);
    {
        const node = vfs.lookupWalked("/etc/motd", &walked).?;
        defer vfs.release(&node);
        try expect(vfs.isWritable(&node));
        _ = try vfs.write(&node, 0, "X");
    }
    // The descriptor open before reads it.
    try expectEqualStrings("Xelcome!\n", buf[0..vfs.read(&open, 0, &buf)]);
    // A file of the state: nothing to do.
    try vfs.prepareWrite("/etc/motd", null, true);
    // `chmod`, `chown`, `link` and times by path through the VFS.
    try vfs.setMode("/etc/passwd", 0o600);
    try expectEqual(@as(u16, 0o600), vfs.modeOf("/etc/passwd").?);
    try vfs.link("/usr/bin/ls", "/usr/bin/ls.again");
    _ = try vfs.walk(&out, &scratch, "/usr/bin/ls", true, null, &walked, false, null);
    try expect(!walked.lower);
    try vfs.setTimesAt("/usr/lib", 5, 5);
    var m: vfs.Meta = undefined;
    try expect(vfs.metaAt("/usr/lib", &m));
    try expectEqual(@as(i64, 5), m.mtime);
    // A `chmod` decided by what the object has now, of a file and of a
    // directory the image alone has: read of the image, then copied up
    // and changed, by the path and by a walk's answer.
    const Decided = struct {
        fn all(_: *const anyopaque, now: vfs.Attrs) vfs.Error!u16 {
            return (now.mode & 0o7000) | 0o711;
        }
        const by_what_it_has: vfs.ModeDecision = .{ .ctx = undefined, .f = all };
    };
    try vfs.setModeChecked("/usr/lib/libc.so", null, Decided.by_what_it_has);
    try expectEqual(@as(?u16, 0o711), vfs.modeOf("/usr/lib/libc.so"));
    _ = try vfs.walk(&out, &scratch, "/usr/share/doc/deep/file", true, null, &walked, false, null);
    try expect(walked.kind == .file and walked.lower);
    try vfs.setModeChecked("/usr/share/doc/deep/file", &walked, Decided.by_what_it_has);
    try expectEqual(@as(?u16, 0o711), vfs.modeOf("/usr/share/doc/deep/file"));
    _ = try vfs.walk(&out, &scratch, "/usr/share/doc", true, null, &walked, false, null);
    try expect(walked.kind == .directory);
    try vfs.setModeChecked("/usr/share/doc", &walked, Decided.by_what_it_has);
    try expect(vfs.metaAt("/usr/share/doc", &m));
    try expectEqual(@as(u16, 0o711), m.mode & 0o777);
    vfs.unmountAll();
    try expect(k.untouched());
}

test "a file of the image opened for writing: what the walk found is copied up, or nothing" {
    var u: @import("names_test.zig").Using = undefined;
    try u.start();
    defer u.done();
    const k = try Stack.make();
    defer k.deinit();
    vfs.mountRoot(k.fs);
    var out: [256]u8 = undefined;
    var scratch: [256]u8 = undefined;
    var walked: vfs.Walked = undefined;
    var buf: [64]u8 = undefined;

    // The image's file the walk found is taken away and another put at
    // its name before the copy: the overlay refuses it under its lock,
    // and neither the new file nor the image's is copied for it.
    _ = try vfs.walk(&out, &scratch, "/etc/motd", true, null, &walked, false, null);
    try expect(walked.kind == .file and walked.lower);
    {
        const n = try vfs.create("/etc/new");
        defer vfs.release(&n);
        _ = try vfs.write(&n, 0, "new\n");
    }
    try vfs.rename("/etc/new", "/etc/motd");
    try expectError(error.Stale, vfs.prepareWrite("/etc/motd", &walked, true));
    // A file renamed over another of the image the same way: refused.
    _ = try vfs.walk(&out, &scratch, "/etc/passwd", true, null, &walked, false, null);
    try expect(walked.kind == .file and walked.lower);
    try vfs.rename("/etc/motd", "/etc/passwd");
    try expectError(error.Stale, vfs.prepareWrite("/etc/passwd", &walked, true));
    try expectError(error.Stale, vfs.truncateWalked("/etc/passwd", &walked, 0));
    {
        const n = vfs.lookup("/etc/passwd").?;
        defer vfs.release(&n);
        try expectEqualStrings("new\n", buf[0..vfs.read(&n, 0, &buf)]);
    }
    // Walked again: what the walk finds is the state's, nothing to copy.
    _ = try vfs.walk(&out, &scratch, "/etc/passwd", true, null, &walked, false, null);
    try expect(walked.kind == .file and !walked.lower);
    try vfs.prepareWrite("/etc/passwd", &walked, true);

    // What the walk found, still there: copied up, its data kept, and
    // cut by its walk's answer.
    _ = try vfs.walk(&out, &scratch, "/usr/lib/libc.so", true, null, &walked, false, null);
    try expect(walked.kind == .file and walked.lower);
    try vfs.prepareWrite("/usr/lib/libc.so", &walked, true);
    _ = try vfs.walk(&out, &scratch, "/usr/lib/libc.so", true, null, &walked, false, null);
    try expect(!walked.lower);
    _ = try vfs.walk(&out, &scratch, "/usr/bin/ls", true, null, &walked, false, null);
    try expect(walked.lower);
    try vfs.truncateWalked("/usr/bin/ls", &walked, 2);
    {
        const n = vfs.lookup("/usr/bin/ls").?;
        defer vfs.release(&n);
        try expectEqualStrings("ls", buf[0..vfs.read(&n, 0, &buf)]);
    }
    vfs.unmountAll();
    try expect(k.untouched());
}

/// `path` as the VFS gives it to the overlay after a walk: the handle of
/// the directory the name is in and of what the name names (0: nothing),
/// both as the overlay says them now.
fn nameFound(k: *Stack, path: []const u8) vfs.Name {
    return nameFoundIn(&k.fs, path);
}

/// The name `path` is as a change of `fs` is given it by a walk, with
/// nothing expected there: its directory's handle, as `what` gives it (0
/// if there is no directory), and its last part.
fn nameOf(fs: anytype, path: []const u8) vfs.Name {
    const f: *const vfs.Fs = if (@typeInfo(@TypeOf(fs)) == .pointer) fs else &fs;
    const cut = std.mem.lastIndexOfScalar(u8, path, '/') orelse return .{ .name = path };
    if (path.len == 1) return .{ .was = f.root };
    if (cut == 0) return .{ .dir = f.root, .name = path[1..] };
    var w: vfs.What = undefined;
    f.what.?(f.ctx, path[0..cut], &w, &.{});
    return .{ .dir = if (w.kind == .directory) w.handle else 0, .name = path[cut + 1 ..] };
}

/// The same of any filesystem.
fn nameFoundIn(fs: *const vfs.Fs, path: []const u8) vfs.Name {
    var at = nameOf(fs, path);
    var w: vfs.What = undefined;
    const cut = std.mem.lastIndexOfScalar(u8, path, '/').?;
    if (cut == 0) {
        at.dir = fs.root;
    } else {
        fs.what.?(fs.ctx, path[0..cut], &w, &.{});
        at.dir = w.handle;
    }
    fs.what.?(fs.ctx, path, &w, &.{});
    at.was = if (w.kind == .none) 0 else w.handle;
    return at;
}

test "a change is given the directory and the name its caller found: looked at under the overlay's lock, and refused if the layers have another there" {
    const k = try Stack.make();
    defer k.deinit();
    const ov = &k.fs;
    var buf: [64]u8 = undefined;
    try expect(ov.root != 0);

    // A file of the image given a mode, by what was found: one call,
    // which copies it up, and its directory with it: the directory is
    // the same one after, by the same handle (the image's of it), so a
    // caller that found it before the copy is not refused.
    const before = nameFound(k, "/etc/new");
    var at = nameFound(k, "/etc/secret");
    try expect(at.dir != 0 and at.was != 0);
    try ov.set_mode.?(ov.ctx, &at, 0o640);
    var m: vfs.Meta = undefined;
    try expect(k.state.fs.meta_of.?(k.state.fs.ctx, "/etc/secret", &m));
    try expectEqual(@as(u16, 0o640), m.mode);
    try expect(before.dir != 0 and nameFound(k, "/etc/new").dir == before.dir);
    const made = try ov.create.?(ov.ctx, &before);
    vfs.release(&made);
    try expect(k.kind("/etc/new") == .file);
    // The file found before its copy is another by its handle now: a
    // caller with the old one walks again.
    try expectError(error.Stale, ov.set_mode.?(ov.ctx, &at, 0o600));
    at = nameFound(k, "/etc/secret");
    try ov.set_mode.?(ov.ctx, &at, 0o600);

    // A name taken away and made again between: refused, and the new
    // file stays. So for the image's file and for one of the top.
    for ([_][]const u8{ "/etc/motd", "/etc/new" }) |path| {
        at = nameFound(k, path);
        try ov.unlink.?(ov.ctx, &nameOf(ov, path));
        try k.put(path, "another\n");
        try expectError(error.Stale, ov.unlink.?(ov.ctx, &at));
        try expectError(error.Stale, ov.rename.?(ov.ctx, &at, &nameFound(k, "/etc/moved")));
        try expectEqualStrings("another\n", k.contents(path, &buf).?);
        try ov.unlink.?(ov.ctx, &nameFound(k, path));
        try expect(k.kind(path) == .none);
    }

    // A directory of the top alone moved away and another made at its
    // path between: what was to be made in the first is made in it, where
    // it is now (it is asked of the top by its handle), not in the second.
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/srv"), 0o755, 0, 0);
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/srv/d"), 0o755, 0, 0);
    at = nameFound(k, "/srv/d/x");
    try expect(at.was == 0);
    try ov.rename.?(ov.ctx, &nameFound(k, "/srv"), &nameFound(k, "/gone"));
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/srv"), 0o755, 0, 0);
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/srv/d"), 0o755, 0, 0);
    try ov.mkdir.?(ov.ctx, &at, 0o755, 0, 0);
    try expect(k.kind("/srv/d/x") == .none and k.kind("/gone/d/x") == .directory);
    // And with that directory taken away: nothing is made (`ENOENT`, as
    // Linux says of a name in a directory removed).
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/gone/d/x"));
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/gone/d"));
    try expectError(error.NotFound, ov.mkdir.?(ov.ctx, &at, 0o755, 0, 0));
    try expect(k.kind("/srv/d/x") == .none and k.kind("/gone/d") == .none);
    // The image's directory: taken away, another made at its path (the
    // top's alone): nothing is made in the second.
    at = nameFound(k, "/etc/conf.d/b.conf");
    try ov.unlink.?(ov.ctx, &nameFound(k, "/etc/conf.d/a.conf"));
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/etc/conf.d"));
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/etc/conf.d"), 0o755, 0, 0);
    try expectError(error.NotFound, ov.mkdir.?(ov.ctx, &at, 0o755, 0, 0));
    try expect(k.kind("/etc/conf.d/b.conf") == .none);
    // One the image has and the top has a copy of: the same.
    at = nameFound(k, "/usr/lib/myos/x");
    try k.put("/usr/lib/myos/y", "y\n");
    try expect(nameFound(k, "/usr/lib/myos/x").dir == at.dir);
    try ov.unlink.?(ov.ctx, &nameFound(k, "/usr/lib/myos/y"));
    try ov.unlink.?(ov.ctx, &nameFound(k, "/usr/lib/myos/init"));
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/usr/lib/myos"));
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/usr/lib/myos"), 0o755, 0, 0);
    try expect(nameFound(k, "/usr/lib/myos/x").dir != at.dir);
    try expectError(error.NotFound, ov.mkdir.?(ov.ctx, &at, 0o755, 0, 0));
    try expect(k.kind("/usr/lib/myos/x") == .none);
    try expect(k.untouched());
}

/// How many questions the state was asked by a path and by a directory's
/// handle, and the image by a path, during a change.
const Asked = struct { by_path: usize = 0, by_handle: usize = 0, image: usize = 0 };

fn askedFrom(k: *Stack, before: Asked) Asked {
    const now = askedNow(k);
    return .{ .by_path = now.by_path - before.by_path, .by_handle = now.by_handle - before.by_handle, .image = now.image - before.image };
}

/// Asked of the state by a directory's handle only: no path, nothing of
/// the image.
fn expectByHandle(a: Asked) !void {
    try expectEqual(@as(usize, 0), a.by_path);
    try expectEqual(@as(usize, 0), a.image);
    try expect(a.by_handle > 0);
}

fn askedNow(k: *Stack) Asked {
    return .{ .by_path = k.state.by_path, .by_handle = k.state.by_handle, .image = k.image.asked };
}

test "a change in a directory of the top alone asks the top by the directory's handle, and no layer by a path" {
    const k = try Stack.make();
    defer k.deinit();
    const ov = &k.fs;
    var buf: [64]u8 = undefined;
    const layer = overlay.HANDLE_SHIFT;

    // A directory of the state alone, inside one the image has.
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/etc/own"), 0o755, 0, 0);
    try expect((try dirHandle(ov, "/etc/own")) >> layer == 0);
    try k.put("/etc/own/a", "a\n");

    // A name of the top: made, linked, renamed, given a mode and taken
    // away, each by what the caller found, with no path asked of the
    // state and nothing asked of the image.
    var at = nameFound(k, "/etc/own/b");
    var was = askedNow(k);
    const made = try ov.create.?(ov.ctx, &at);
    vfs.release(&made);
    try expectByHandle(askedFrom(k, was));
    try expectError(error.Exists, ov.create.?(ov.ctx, &at));

    const old = nameFound(k, "/etc/own/a");
    at = nameFound(k, "/etc/own/c");
    was = askedNow(k);
    try ov.link.?(ov.ctx, &old, &at);
    try expectByHandle(askedFrom(k, was));
    try expectEqualStrings("a\n", k.contents("/etc/own/c", &buf).?);
    try expectError(error.Exists, ov.link.?(ov.ctx, &old, &nameFound(k, "/etc/own/b")));

    // Renamed over a name there, and to a new one.
    var from = nameFound(k, "/etc/own/c");
    at = nameFound(k, "/etc/own/b");
    was = askedNow(k);
    try ov.rename.?(ov.ctx, &from, &at);
    try expectByHandle(askedFrom(k, was));
    try expectEqualStrings("a\n", k.contents("/etc/own/b", &buf).?);
    try expect(k.kind("/etc/own/c") == .none);
    from = nameFound(k, "/etc/own/b");
    at = nameFound(k, "/etc/own/d");
    was = askedNow(k);
    try ov.rename.?(ov.ctx, &from, &at);
    try expectByHandle(askedFrom(k, was));
    try expect(k.kind("/etc/own/b") == .none and k.kind("/etc/own/d") == .file);
    // What was found there is gone: refused, as by the path.
    try expectError(error.Stale, ov.rename.?(ov.ctx, &from, &nameFound(k, "/etc/own/e")));
    try expectError(error.Stale, ov.unlink.?(ov.ctx, &from));
    try expectError(error.NotFound, ov.unlink.?(ov.ctx, &nameFound(k, "/etc/own/none")));

    at = nameFound(k, "/etc/own/d");
    was = askedNow(k);
    try ov.set_mode.?(ov.ctx, &at, 0o600);
    try expectByHandle(askedFrom(k, was));
    var m: vfs.Meta = undefined;
    try expect(k.state.fs.meta_of.?(k.state.fs.ctx, "/etc/own/d", &m) and m.mode == 0o600);

    was = askedNow(k);
    try ov.unlink.?(ov.ctx, &at);
    try expectByHandle(askedFrom(k, was));
    try expect(k.kind("/etc/own/d") == .none);
    // No whiteout left (no layer below has the name).
    var w: vfs.What = undefined;
    k.state.fs.what.?(k.state.fs.ctx, "/etc/own/d", &w, &.{});
    try expect(w.kind == .none and !w.whiteout);
    // A directory there is not unlinked, nor linked, nor renamed over by
    // what is none.
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/etc/own/sub"), 0o755, 0, 0);
    try expectError(error.IsDirectory, ov.unlink.?(ov.ctx, &nameFound(k, "/etc/own/sub")));
    try expectError(error.Invalid, ov.link.?(ov.ctx, &nameFound(k, "/etc/own/sub"), &nameFound(k, "/etc/own/f")));
    try expectError(error.IsDirectory, ov.rename.?(ov.ctx, &nameFound(k, "/etc/own/a"), &nameFound(k, "/etc/own/sub")));

    // A name only the image has, in a directory it has (merged with the
    // state's): by the path, copied up, as before.
    from = nameFound(k, "/etc/motd");
    at = nameFound(k, "/etc/own/motd");
    was = askedNow(k);
    try ov.rename.?(ov.ctx, &from, &at);
    try expect(askedFrom(k, was).by_path > 0 and askedFrom(k, was).image > 0);
    try expectEqualStrings("Welcome!\n", k.contents("/etc/own/motd", &buf).?);
    k.state.fs.what.?(k.state.fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.whiteout);
    try ov.link.?(ov.ctx, &nameFound(k, "/etc/passwd"), &nameFound(k, "/etc/own/passwd"));
    try expectEqualStrings("root:x:0:0::/root:/bin/sh\n", k.contents("/etc/own/passwd", &buf).?);
    // And back into the image's directory, over its whiteout: by the path.
    try ov.rename.?(ov.ctx, &nameFound(k, "/etc/own/motd"), &nameFound(k, "/etc/motd"));
    try expectEqualStrings("Welcome!\n", k.contents("/etc/motd", &buf).?);
    try ov.unlink.?(ov.ctx, &nameFound(k, "/etc/motd"));
    k.state.fs.what.?(k.state.fs.ctx, "/etc/motd", &w, &.{});
    try expect(w.whiteout);
    try expect(k.kind("/etc/motd") == .none);

    // An opaque directory of the state where the image has one: what the
    // image has under it is not there, by the handle either.
    try ov.unlink.?(ov.ctx, &nameFound(k, "/etc/conf.d/a.conf"));
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/etc/conf.d"));
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/etc/conf.d"), 0o755, 0, 0);
    k.state.fs.what.?(k.state.fs.ctx, "/etc/conf.d", &w, &.{});
    try expect(w.opaque_dir);
    try expect((try dirHandle(ov, "/etc/conf.d")) >> layer == 0);
    at = nameFound(k, "/etc/conf.d/a.conf");
    try expect(at.was == 0);
    was = askedNow(k);
    try expectError(error.NotFound, ov.unlink.?(ov.ctx, &at));
    const again = try ov.create.?(ov.ctx, &at);
    vfs.release(&again);
    try expectByHandle(askedFrom(k, was));
    from = nameFound(k, "/etc/conf.d/a.conf");
    at = nameFound(k, "/etc/conf.d/b.conf");
    was = askedNow(k);
    try ov.rename.?(ov.ctx, &from, &at);
    try expectByHandle(askedFrom(k, was));
    at = nameFound(k, "/etc/conf.d/b.conf");
    was = askedNow(k);
    try ov.unlink.?(ov.ctx, &at);
    try expectByHandle(askedFrom(k, was));
    try expect(k.kind("/etc/conf.d/a.conf") == .none and k.kind("/etc/conf.d/b.conf") == .none);
    // (No whiteout left under it: nothing below shows through.)
    k.state.fs.what.?(k.state.fs.ctx, "/etc/conf.d/a.conf", &w, &.{});
    try expect(w.kind == .none and !w.whiteout);

    // A directory of the state alone renamed after the caller found a name
    // in it: the change is made in the directory it found, at its new
    // path, as on the state mounted alone; what is kept of the layers
    // agrees with them.
    at = nameFound(k, "/etc/own/late");
    from = nameFound(k, "/etc/own/a");
    try ov.rename.?(ov.ctx, &nameFound(k, "/etc/own"), &nameFound(k, "/srv"));
    const late = try ov.create.?(ov.ctx, &at);
    vfs.release(&late);
    try expect(k.kind("/srv/late") == .file and k.kind("/etc/own/late") == .none);
    try ov.rename.?(ov.ctx, &from, &at);
    try expectEqualStrings("a\n", k.contents("/srv/late", &buf).?);
    try expect(k.kind("/srv/a") == .none);
    try expect(overlay.keptAgrees(k.fs));

    // A directory of the state alone taken away: a change in it is refused.
    at = nameFound(k, "/srv/sub/x");
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/srv/sub"));
    try expectError(error.NotFound, ov.create.?(ov.ctx, &at));
    try expect(k.kind("/srv/sub") == .none);

    // And all of it is there after the volume is opened again.
    try k.reopen();
    try expectEqualStrings("a\n", k.contents("/srv/late", &buf).?);
    try expect(k.kind("/etc/conf.d/a.conf") == .none and k.kind("/etc/motd") == .none);
    try expectEqualStrings("root:x:0:0::/root:/bin/sh\n", k.contents("/srv/passwd", &buf).?);
    try expect(k.untouched());
}

/// What the overlay says of `name` in the directory at `dir`, asked by
/// the directory's handle (`vfs.Fs.what_in`): the same as by the path.
fn sameByHandle(k: *Stack, dir: []const u8, name: []const u8) !vfs.What {
    const ov = &k.fs;
    const handle = if (dir.len == 1) ov.root else try dirHandle(ov, dir);
    const path = try join(gpa, dir, name);
    defer gpa.free(path);
    var by_path: vfs.What = undefined;
    var target: [64]u8 = undefined;
    ov.what.?(ov.ctx, path, &by_path, &target);
    var by_handle: vfs.What = undefined;
    var target_in: [64]u8 = undefined;
    ov.what_in.?(ov.ctx, handle, name, &by_handle, &target_in);
    errdefer std.debug.print("{s} in {s}\n", .{ name, dir });
    try expectEqual(by_path, by_handle);
    if (by_path.kind == .symlink) try expectEqualStrings(target[0..@min(by_path.target_len, target.len)], target_in[0..@min(by_handle.target_len, target_in.len)]);
    return by_handle;
}

test "a name asked by its directory's handle is what it is by the path; in a directory of the top alone the top is asked by the handle and no layer by a path, in one the image has too the top by the handle of its copy" {
    const k = try Stack.make();
    defer k.deinit();
    const ov = &k.fs;
    const layer = overlay.HANDLE_SHIFT;
    var w: vfs.What = undefined;

    // A directory of the state alone, inside one the image has.
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/etc/own"), 0o755, 0, 0);
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/etc/own/sub"), 0o755, 0, 0);
    try ov.symlink.?(ov.ctx, &nameFound(k, "/etc/own/l"), "a", 0, 0);
    try k.put("/etc/own/a", "a\n");
    const own = try dirHandle(ov, "/etc/own");
    try expect(own >> layer == 0);
    for ([_][]const u8{ "a", "sub", "l", "none" }) |name| {
        const was = askedNow(k);
        ov.what_in.?(ov.ctx, own, name, &w, &.{});
        const a = askedFrom(k, was);
        try expectEqual(@as(usize, 0), a.by_path);
        try expectEqual(@as(usize, 0), a.image);
        try expectEqual(@as(usize, 1), a.by_handle);
        _ = try sameByHandle(k, "/etc/own", name);
    }
    try expect((try sameByHandle(k, "/etc/own", "a")).kind == .file);
    try expect((try sameByHandle(k, "/etc/own", "sub")).kind == .directory);
    try expect((try sameByHandle(k, "/etc/own", "l")).kind == .symlink);
    try expect((try sameByHandle(k, "/etc/own", "none")).kind == .none);

    // The image's directory, with its copy on the state (made for the
    // directory above): the state is asked by the copy's handle, the image
    // by the path, where the state has nothing there.
    const etc = try dirHandle(ov, "/etc");
    try expect(etc >> layer != 0);
    var was = askedNow(k);
    ov.what_in.?(ov.ctx, etc, "motd", &w, &.{});
    var a = askedFrom(k, was);
    try expect(w.kind == .file and w.lower);
    try expectEqual(@as(usize, 0), a.by_path);
    try expectEqual(@as(usize, 1), a.by_handle);
    try expectEqual(@as(usize, 1), a.image);
    // What the state has there: the image is not asked.
    try k.put("/etc/mine", "m\n");
    was = askedNow(k);
    ov.what_in.?(ov.ctx, etc, "mine", &w, &.{});
    a = askedFrom(k, was);
    try expect(w.kind == .file and !w.lower);
    try expectEqual(@as(usize, 0), a.by_path);
    try expectEqual(@as(usize, 1), a.by_handle);
    try expectEqual(@as(usize, 0), a.image);
    // A name taken away there: the state's whiteout, the image not asked.
    try ov.unlink.?(ov.ctx, &nameFound(k, "/etc/passwd"));
    was = askedNow(k);
    ov.what_in.?(ov.ctx, etc, "passwd", &w, &.{});
    a = askedFrom(k, was);
    try expect(w.kind == .none and !w.whiteout);
    try expectEqual(@as(usize, 0), a.by_path);
    try expectEqual(@as(usize, 0), a.image);
    // The overlay's own directory: the state's root.
    was = askedNow(k);
    ov.what_in.?(ov.ctx, ov.root, "README", &w, &.{});
    a = askedFrom(k, was);
    try expect(w.kind == .file and w.lower);
    try expectEqual(@as(usize, 0), a.by_path);
    try expectEqual(@as(usize, 1), a.by_handle);

    // Every name the same by the handle as by the path: in the root, in
    // directories both have, in one only the image has, one the state
    // made opaque, and names that are nowhere.
    try ov.unlink.?(ov.ctx, &nameFound(k, "/etc/conf.d/a.conf"));
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/etc/conf.d"));
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/etc/conf.d"), 0o755, 0, 0);
    for ([_][2][]const u8{
        .{ "/", "README" },                 .{ "/", "bin" },                    .{ "/", "etc" },              .{ "/", "none" },
        .{ "/etc", "motd" },                .{ "/etc", "mine" },                .{ "/etc", "passwd" },        .{ "/etc", "own" },
        .{ "/etc", "conf.d" },              .{ "/etc", "none" },                .{ "/etc/conf.d", "a.conf" }, .{ "/usr", "bin" },
        .{ "/usr/bin", "sh" },              .{ "/usr/bin", "ls" },              .{ "/usr/sbin", "init" },     .{ "/usr/share/doc", "deep" },
        .{ "/usr/share/doc/deep", "file" }, .{ "/usr/share/doc/deep", "none" }, .{ "/var", "none" },
    }) |at| _ = try sameByHandle(k, at[0], at[1]);
    try expect((try sameByHandle(k, "/etc/conf.d", "a.conf")).kind == .none);

    // A directory of the image taken away: by its handle, nothing; nor in
    // another made at its path, which has a handle of its own.
    const deep = try dirHandle(ov, "/usr/share/doc/deep");
    try ov.unlink.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep/file"));
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep"));
    ov.what_in.?(ov.ctx, deep, "file", &w, &.{});
    try expect(w.kind == .none);
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep"), 0o755, 0, 0);
    try k.put("/usr/share/doc/deep/file", "new\n");
    ov.what_in.?(ov.ctx, deep, "file", &w, &.{});
    try expect(w.kind == .none);
    try expect((try sameByHandle(k, "/usr/share/doc/deep", "file")).kind == .file);
    try expect(overlay.keptAgrees(k.fs));
    try expect(k.untouched());
}

test "a change in a directory the image has too, once its copy on the top is known: the top asked and changed by the copy's handle, no path asked of it" {
    const k = try Stack.make();
    defer k.deinit();
    const ov = &k.fs;
    var buf: [64]u8 = undefined;
    var w: vfs.What = undefined;

    // The image's directory, not on the state yet: the first file made
    // in it copies the directory up, by the path.
    var at = nameFound(k, "/usr/share/doc/one");
    var was = askedNow(k);
    const one = try ov.create.?(ov.ctx, &at);
    vfs.release(&one);
    try expect(askedFrom(k, was).by_path > 0);
    // From then on the state is asked by the copy's handle: a file made,
    // linked, renamed to a new name and over one, given a mode, taken
    // away; a directory and a link made and taken away.
    at = nameFound(k, "/usr/share/doc/two");
    was = askedNow(k);
    const two = try ov.create.?(ov.ctx, &at);
    vfs.release(&two);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    try expect(askedFrom(k, was).by_handle > 0);
    try expectError(error.Exists, ov.create.?(ov.ctx, &at));
    try k.rewrite("/usr/share/doc/two", "2\n");

    var from = nameFound(k, "/usr/share/doc/two");
    at = nameFound(k, "/usr/share/doc/three");
    was = askedNow(k);
    try ov.link.?(ov.ctx, &from, &at);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    try expectEqualStrings("2\n", k.contents("/usr/share/doc/three", &buf).?);

    from = nameFound(k, "/usr/share/doc/three");
    at = nameFound(k, "/usr/share/doc/four");
    was = askedNow(k);
    try ov.rename.?(ov.ctx, &from, &at);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    try expect(k.kind("/usr/share/doc/three") == .none);
    from = nameFound(k, "/usr/share/doc/four");
    at = nameFound(k, "/usr/share/doc/one");
    was = askedNow(k);
    try ov.rename.?(ov.ctx, &from, &at);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    try expectEqualStrings("2\n", k.contents("/usr/share/doc/one", &buf).?);
    try expect(k.kind("/usr/share/doc/four") == .none);
    // What was found there is gone: refused.
    try expectError(error.Stale, ov.unlink.?(ov.ctx, &from));

    at = nameFound(k, "/usr/share/doc/one");
    was = askedNow(k);
    try ov.set_mode.?(ov.ctx, &at, 0o600);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    try expectEqual(@as(u16, 0o600), ov.mode_of.?(ov.ctx, "/usr/share/doc/one").?);
    was = askedNow(k);
    try ov.unlink.?(ov.ctx, &at);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    try expect(k.kind("/usr/share/doc/one") == .none);
    // No whiteout left: the image has no such name.
    k.state.fs.what.?(k.state.fs.ctx, "/usr/share/doc/one", &w, &.{});
    try expect(w.kind == .none and !w.whiteout);

    at = nameFound(k, "/usr/share/doc/dir");
    was = askedNow(k);
    try ov.mkdir.?(ov.ctx, &at, 0o750, 1, 2);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    try expect(k.kind("/usr/share/doc/dir") == .directory);
    at = nameFound(k, "/usr/share/doc/dir");
    try ov.rmdir.?(ov.ctx, &at);
    try expect(k.kind("/usr/share/doc/dir") == .none);
    at = nameFound(k, "/usr/share/doc/l");
    was = askedNow(k);
    try ov.symlink.?(ov.ctx, &at, "two", 0, 0);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    try expectEqualStrings("two", k.linkTarget("/usr/share/doc/l", &buf).?);

    // The image's own names there, by the same handle of the directory:
    // a directory of the image is not made over, and what is made over a
    // name taken away hides what the image has.
    try expectError(error.Exists, ov.mkdir.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep"), 0o755, 0, 0));
    try expectError(error.NotEmpty, ov.rmdir.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep")));
    // In the overlay's own directory: the image's file taken away leaves
    // the state's whiteout, made by the root's handle, and a file made
    // over it is the state's.
    at = nameFound(k, "/README");
    was = askedNow(k);
    try ov.unlink.?(ov.ctx, &at);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    k.state.fs.what.?(k.state.fs.ctx, "/README", &w, &.{});
    try expect(w.whiteout);
    try expect(k.kind("/README") == .none);
    at = nameFound(k, "/README");
    was = askedNow(k);
    const again = try ov.create.?(ov.ctx, &at);
    vfs.release(&again);
    try expectEqual(@as(usize, 0), askedFrom(k, was).by_path);
    try expectEqualStrings("", k.contents("/README", &buf).?);
    // A directory renamed over a name the image had is refused, by the
    // whiteout found by the handle.
    try ov.unlink.?(ov.ctx, &nameFound(k, "/README"));
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/mine"), 0o755, 0, 0);
    try expectError(error.CrossDevice, ov.rename.?(ov.ctx, &nameFound(k, "/mine"), &nameFound(k, "/README")));

    // The directory taken away: a name found in it before is refused,
    // and nothing is made in another made at its path.
    at = nameFound(k, "/usr/share/doc/late");
    try ov.unlink.?(ov.ctx, &nameFound(k, "/usr/share/doc/two"));
    try ov.unlink.?(ov.ctx, &nameFound(k, "/usr/share/doc/l"));
    try ov.unlink.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep/file"));
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/usr/share/doc/deep"));
    try ov.rmdir.?(ov.ctx, &nameFound(k, "/usr/share/doc"));
    try expectError(error.NotFound, ov.create.?(ov.ctx, &at));
    try ov.mkdir.?(ov.ctx, &nameFound(k, "/usr/share/doc"), 0o755, 0, 0);
    try expectError(error.NotFound, ov.create.?(ov.ctx, &at));
    try expect(k.kind("/usr/share/doc/late") == .none);
    try expect(overlay.keptAgrees(k.fs));

    try k.reopen();
    try expect(k.kind("/README") == .none and k.kind("/usr/share/doc/deep") == .none and k.kind("/mine") == .directory);
    try expect(k.untouched());
}

test "inode numbers: none twice over the layers, a listing's as stat's, a directory's kept when copied up" {
    const k = try Stack.make();
    defer k.deinit();
    const ov = &k.fs;
    try k.put("/etc/hostname", "myos\n");
    // The state's numbers as they are, the image's with its layer in the
    // top byte.
    try expect(k.statIno("/etc/hostname").?.ino >> 56 == 0);
    try expect(k.statIno("/etc/motd").?.ino >> 56 == 1);
    try expect(k.statIno("/usr/sbin/init").?.ino >> 56 == 1); // a link
    // A directory copied up keeps the image's number; merged over the
    // layers, it has a link count of 1.
    const lib = k.statIno("/usr/lib").?;
    try expect(lib.ino >> 56 == 1);
    try k.put("/usr/lib/myos/note", "n\n");
    try expect(k.kind("/usr/lib") == .directory);
    var w: vfs.What = undefined;
    k.state.fs.what.?(k.state.fs.ctx, "/usr/lib", &w, &.{});
    try expect(w.kind == .directory); // (on the state now)
    try expectEqual(lib.ino, k.statIno("/usr/lib").?.ino);
    try expectEqual(@as(u32, 1), k.statIno("/usr/lib").?.nlink);
    // A directory of the state's alone has its own number and count.
    try ov.mkdir.?(ov.ctx, &nameOf(ov, "/srv"), 0o755, 0, 0);
    const srv = k.statIno("/srv").?;
    try expect(srv.ino >> 56 == 0 and srv.nlink == 2);
    // A file replaced on the state has a number of the state's: a file's
    // number changes when it is copied up, as Linux's across two
    // filesystems.
    const motd = k.statIno("/etc/motd").?.ino;
    try k.put("/etc/motd.new", "new\n");
    try ov.rename.?(ov.ctx, &nameOf(ov, "/etc/motd.new"), &nameOf(ov, "/etc/motd"));
    const replaced = k.statIno("/etc/motd").?.ino;
    try expect(replaced != motd and replaced >> 56 == 0);
    // By the handle the cache of names keeps, as by the path.
    ov.what.?(ov.ctx, "/etc/hostname", &w, &.{});
    const by_handle = ov.node_of.?(ov.ctx, w.handle, &nameOf(ov, "/etc/hostname")).?;
    defer vfs.release(&by_handle);
    try expectEqual(k.statIno("/etc/hostname").?.ino, vfs.inoOf(&by_handle));
    // The whole tree: each name listed with the number `stat` gives it,
    // and no two with the same; again once the state is opened again.
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer seen.deinit(gpa);
    try k.walkNumbers("/", &seen);
    try expect(seen.count() > 20);
    try k.reopen();
    seen.clearRetainingCapacity();
    try k.walkNumbers("/", &seen);
    try expectEqual(lib.ino, k.statIno("/usr/lib").?.ino);
    // `statfs`: overlayfs's type, the top's numbers (none: this one keeps
    // none).
    var sp: vfs.Space = undefined;
    ov.statfs.?(ov.ctx, &sp);
    try expectEqual(overlay.MAGIC, sp.magic);
    try expect(!sp.read_only);
    try expect(k.untouched());
}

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
    /// A file's modification time, where it is known: the image's, kept
    /// by a copy-up, or one set; null once it is written.
    mtime: ?i64 = null,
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
            }, .mode = ino.permissions(), .uid = ino.uid, .gid = ino.gid, .image = true, .mtime = if (e.kind == .file) ino.mtime else null };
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
    fn room(m: *Model, path: []const u8) vfs.ChangeError!*MNode {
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

    fn create(m: *Model, path: []const u8, data: []const u8) vfs.ChangeError!void {
        const dir = try m.room(path);
        m.add(dir, path, .file, data);
    }

    fn mkdir(m: *Model, path: []const u8) vfs.ChangeError!void {
        const dir = try m.room(path);
        m.add(dir, path, .dir, "");
    }

    fn symlink(m: *Model, path: []const u8, target: []const u8) vfs.ChangeError!void {
        const dir = try m.room(path);
        m.add(dir, path, .link, target);
    }

    /// A file of the image changed: copied up (it is the state's now).
    fn rewrite(m: *Model, path: []const u8, data: []const u8) vfs.ChangeError!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind != .file) return error.NotFound; // (no node for it)
        n.image = false;
        n.mtime = null;
        n.data.clearRetainingCapacity();
        n.data.appendSlice(m.arena.allocator(), data) catch @panic("out of memory");
    }

    fn truncate(m: *Model, path: []const u8, size: usize) vfs.ChangeError!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind != .file) return error.NotFound;
        n.image = false;
        n.mtime = null;
        const was = n.data.items.len;
        n.data.resize(m.arena.allocator(), size) catch @panic("out of memory");
        if (size > was) @memset(n.data.items[was..], 0);
    }

    /// Times set (by path, a link not followed): a link of the image is
    /// copied up for it, a file keeps the time.
    fn setTimes(m: *Model, path: []const u8, t: i64) vfs.ChangeError!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind == .file) n.mtime = t;
        if (n.kind != .dir) n.image = false;
    }

    /// What the VFS's walk says before a filesystem is asked to change
    /// `path`: its directory not there, or not a directory.
    fn walkTo(m: *Model, path: []const u8) vfs.ChangeError!void {
        const dir = m.get(parentOf(path)) orelse return error.NotFound;
        if (dir.kind != .dir) return error.NotDirectory;
    }

    /// The same of two paths, as `rename` and `link` walk both first.
    fn walkBoth(m: *Model, one: []const u8, other: []const u8) vfs.ChangeError!void {
        try m.walkTo(one);
        try m.walkTo(other);
    }

    fn unlink(m: *Model, path: []const u8) vfs.ChangeError!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind == .dir) return error.IsDirectory;
        _ = m.get(parentOf(path)).?.children.orderedRemove(baseName(path));
    }

    fn rmdir(m: *Model, path: []const u8) vfs.ChangeError!void {
        const n = m.get(path) orelse return error.NotFound;
        if (n.kind != .dir) return error.NotDirectory;
        if (n.children.count() != 0) return error.NotEmpty;
        _ = m.get(parentOf(path)).?.children.orderedRemove(baseName(path));
    }

    fn rename(m: *Model, old: []const u8, new: []const u8) vfs.ChangeError!void {
        const o = m.get(old) orelse return error.NotFound;
        if (std.mem.eql(u8, old, new)) return;
        if (o.kind == .dir) {
            if (within(new, old)) return error.Invalid;
            if (o.image) return error.CrossDevice;
        }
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
        o.image = false; // (a file or link of the image: copied up)
        m.put(dir, new, o);
    }

    fn link(m: *Model, old: []const u8, new: []const u8) vfs.ChangeError!void {
        const o = m.get(old) orelse return error.NotFound;
        if (o.kind == .dir) return error.Invalid;
        const dir = try m.room(new);
        o.image = false;
        m.put(dir, new, o);
    }

    fn setMode(m: *Model, path: []const u8, mode: u16) vfs.ChangeError!void {
        const n = m.get(path) orelse return error.NotFound;
        n.mode = mode;
        if (n.kind != .dir) n.image = false;
    }

    fn setOwner(m: *Model, path: []const u8, uid: u32, gid: u32) vfs.ChangeError!void {
        const n = m.get(path) orelse return error.NotFound;
        n.uid = uid;
        n.gid = gid;
        if (n.kind != .dir) n.image = false;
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
/// name's type, mode and owner, every file's bytes, every link's target;
/// and every name what it is by the path when asked by its directory's
/// handle, as a walk asks (`sameByHandle`).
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
    // A name that is not there, and below every name that is: the same
    // asked by the directory's handle as by the path.
    try expect((try sameByHandle(k, path, "no-such-name")).kind == .none);
    for (node.children.keys(), node.children.values()) |name, c| {
        const p = try join(gpa, path, name);
        defer gpa.free(p);
        errdefer std.debug.print("at {s}\n", .{p});
        _ = try sameByHandle(k, path, name);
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
                if (c.mtime) |t| try expectEqual(t, k.mtimeOf(p).?);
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
    // Files of the image open meanwhile, as a descriptor holds them: what
    // they read must be what the model says their file holds, wherever
    // its name went and whether it was copied up.
    var held: std.ArrayList(Held) = .empty;
    defer {
        for (held.items) |h| vfs.release(&h.node);
        held.deinit(gpa);
    }
    try holdSome(k, m, r, image_paths.items, &held);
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
        // What the overlay keeps of which layers apply, kept across the
        // changes that do not touch it, is what a walk finds now.
        if (!overlay.keptAgrees(k.fs)) {
            std.debug.print("kept wrong after step {d} of seed {d} on {s} ({s})\n", .{ i, seed, one, other });
            return error.TestUnexpectedResult;
        }
        tally.kept += overlay.keptNow(k.fs);
        if ((i + 1) % reopen_every == 0) {
            try compare(k, m, "/", m.root);
            try checkHeld(&held);
            try k.reopen();
            try holdSome(k, m, r, image_paths.items, &held);
            try compare(k, m, "/", m.root);
            const rep = try myfs_test.report(k.state.disk);
            tally.whiteouts = @max(tally.whiteouts, rep.whiteouts);
            tally.opaque_dirs = @max(tally.opaque_dirs, rep.opaque_dirs);
        }
    }
    try compare(k, m, "/", m.root);
    try checkHeld(&held);
    tally.by_handle += k.state.by_handle;
}

/// A file of the image open (its node from the overlay, which follows its
/// copy), and the model's node of it.
const Held = struct { node: vfs.Node, model: *MNode };

/// Up to eight files of the image, as the model has them still, opened.
fn holdSome(k: *Stack, m: *Model, r: std.Random, image_paths: []const []const u8, held: *std.ArrayList(Held)) !void {
    for (0..8) |_| {
        const p = pick(r, []const u8, image_paths);
        const n = m.get(p) orelse continue;
        if (n.kind != .file or !n.image) continue;
        const node = k.fs.lookup(k.fs.ctx, p) orelse return error.TestUnexpectedResult;
        try held.append(gpa, .{ .node = node, .model = n });
    }
}

/// Each open file reads what the model's node holds; then let go of (the
/// state is to be opened again, which no file may be open across).
fn checkHeld(held: *std.ArrayList(Held)) !void {
    var buf: [256]u8 = undefined;
    for (held.items) |h| {
        const n = vfs.read(&h.node, 0, &buf);
        try expectEqual(h.model.data.items.len, vfs.sizeOf(&h.node));
        try expectEqualStrings(h.model.data.items, buf[0..n]);
        if (!h.model.image) tally.followed += 1;
    }
    for (held.items) |h| vfs.release(&h.node);
    held.clearRetainingCapacity();
}

/// One random operation on `one` (and `other`), applied to both; their
/// results must agree.
/// Whether `step` gives the overlay each name as a walk finds it (the
/// handle of its directory and of what is there, `nameFound`), or with
/// nothing expected there (`nameOf`, as a call by the path alone).
var as_walked = false;

/// `Stack.put` of the name `at`.
fn putAt(k: *Stack, at: vfs.Name, data: []const u8) vfs.ChangeError!void {
    const node = try k.fs.create.?(k.fs.ctx, &at);
    defer vfs.release(&node);
    _ = try vfs.write(&node, 0, data);
}

fn step(k: *Stack, m: *Model, r: std.Random, one: []const u8, other: []const u8, data: []const u8) !void {
    const ov = &k.fs;
    if (std.mem.eql(u8, one, "/")) return;
    const op = r.uintLessThan(u8, OPS);
    errdefer std.debug.print("operation {d} on {s} ({s})\n", .{ op, one, other });
    // A file of the image this operation copies up, if it does.
    const image_file = if (m.get(one)) |n| n.kind == .file and n.image else false;
    defer if (image_file) if (m.get(one)) |n| {
        if (!n.image) tally.copied += 1;
    };
    // The names as the VFS's walk gives them, or what it says before the
    // overlay is asked (`Name.dir` is always a directory's handle).
    const at_one = walkedName(m, ov, one);
    const at_other = walkedName(m, ov, other);
    switch (op) {
        0 => if (as_walked) {
            try agreeAs(op, thenModel(m.walkTo(one), m.create(one, data)), if (at_one) |name| putAt(k, name, data) else |e| e);
        } else try agreeAs(op, m.create(one, data), k.put(one, data)),
        1 => try agreeAs(op, thenModel(m.walkTo(one), m.mkdir(one)), if (at_one) |name| ov.mkdir.?(ov.ctx, &name, 0o755, 0, 0) else |e| e),
        2 => try agreeAs(op, thenModel(m.walkTo(one), m.symlink(one, other)), if (at_one) |name| ov.symlink.?(ov.ctx, &name, other, 0, 0) else |e| e),
        3 => {
            const n = m.get(one) orelse return;
            if (n.kind != .file) return;
            try agreeAs(op, m.rewrite(one, data), k.rewrite(one, data));
        },
        4 => try agreeAs(op, thenModel(m.walkTo(one), m.unlink(one)), if (at_one) |name| ov.unlink.?(ov.ctx, &name) else |e| e),
        5 => try agreeAs(op, thenModel(m.walkTo(one), m.rmdir(one)), if (at_one) |name| ov.rmdir.?(ov.ctx, &name) else |e| e),
        6 => {
            if (std.mem.eql(u8, other, "/") or within(one, other)) return; // (over a directory it is in: myfs's own rule)
            if (m.get(one)) |a| if (m.get(other)) |b| if (a == b) return; // (two names of one file)
            // A directory moved below itself is refused by the VFS before
            // the overlay is asked (`vfs.rename`, as Linux's).
            const below = if (m.get(one)) |n| n.kind == .dir and within(other, one) else false;
            try agreeAs(op, thenModel(m.walkBoth(one, other), m.rename(one, other)), if (at_one) |name| if (at_other) |t| (if (below) error.Invalid else ov.rename.?(ov.ctx, &name, &t)) else |e| e else |e| e);
        },
        7 => {
            const n = m.get(one) orelse return;
            if (n.kind != .file) return;
            try agreeAs(op, thenModel(m.walkBoth(one, other), m.link(one, other)), if (at_one) |from| if (at_other) |t| ov.link.?(ov.ctx, &from, &t) else |e| e else |e| e);
        },
        8 => {
            const n = m.get(one) orelse return;
            if (n.kind == .link) return; // (`chmod` follows links)
            const mode: u16 = pick(r, u16, &.{ 0o700, 0o755, 0o640, 0o600 });
            try agreeAs(op, thenModel(m.walkTo(one), m.setMode(one, mode)), if (at_one) |name| ov.set_mode.?(ov.ctx, &name, mode) else |e| e);
        },
        9 => {
            const uid = r.uintLessThan(u32, 3);
            const gid = r.uintLessThan(u32, 3);
            try agreeAs(op, thenModel(m.walkTo(one), m.setOwner(one, uid, gid)), if (at_one) |name| ov.set_owner.?(ov.ctx, &name, uid, gid, false) else |e| e);
        },
        10 => {
            const n = m.get(one) orelse return;
            if (n.kind != .file) return;
            const size = r.uintLessThan(usize, 48);
            try agreeAs(op, m.truncate(one, size), k.truncateTo(one, size));
        },
        11 => {
            const t: i64 = (1_700_000_000 + @as(i64, r.uintLessThan(u32, 1000))) * std.time.ns_per_s;
            try agreeAs(op, thenModel(m.walkTo(one), m.setTimes(one, t)), if (at_one) |name| ov.set_times.?(ov.ctx, &name, t, t) else |e| e);
        },
        else => unreachable,
    }
}

/// How many kinds of operation `step` makes.
const OPS = 12;

/// What `want` says, if the walk before it (`walk`) found the way.
fn thenModel(walk: vfs.ChangeError!void, want: vfs.ChangeError!void) vfs.ChangeError!void {
    try walk;
    return want;
}

/// `nameOf` once the model says the walk to `path` finds its directory:
/// what the VFS says otherwise, the overlay not asked.
fn walkedName(m: *Model, ov: *const vfs.Fs, path: []const u8) vfs.ChangeError!vfs.Name {
    try m.walkTo(path);
    return if (as_walked) nameFoundIn(ov, path) else nameOf(ov, path);
}

fn agree(want: vfs.ChangeError!void, got: vfs.ChangeError!void) !void {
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
    done: [OPS]u32 = @splat(0),
    cross_device: u32 = 0,
    read_only: u32 = 0,
    /// Files of the image copied up, and descriptors open on one that
    /// read what was written after their file was copied.
    copied: u32 = 0,
    followed: u32 = 0,
    whiteouts: u64 = 0,
    opaque_dirs: u64 = 0,
    /// Directories kept good by the overlay (`reach`) after each step.
    kept: u64 = 0,
    /// Questions the state was asked by a directory's handle.
    by_handle: u64 = 0,
};

var tally: Tally = .{};

/// `agree`, counted in `tally` as operation `op`.
fn agreeAs(op: u8, want: vfs.ChangeError!void, got: vfs.ChangeError!void) !void {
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
    as_walked = false;
    for (1..5) |seed| try randomRun(seed, 300, 25);
    // Every operation was done, and refused for the overlay's reasons;
    // files of the image were copied up, under descriptors open on them.
    for (tally.done) |n| try expect(n > 0);
    try expect(tally.cross_device > 0);
    try expect(tally.whiteouts > 0 and tally.opaque_dirs > 0);
    try expect(tally.copied > 0 and tally.followed > 0);
    // And what is kept of the layers was there to be checked.
    try expect(tally.kept > 1200);
}

test "random operations agree with a model of one tree, each name given as a walk finds it (seeds 5 to 8, 300 each)" {
    tally = .{};
    as_walked = true;
    defer as_walked = false;
    for (5..9) |seed| try randomRun(seed, 300, 25);
    for (tally.done) |n| try expect(n > 0);
    try expect(tally.cross_device > 0);
    try expect(tally.whiteouts > 0 and tally.opaque_dirs > 0);
    try expect(tally.copied > 0);
    // Changes in directories of the state alone were asked of it by the
    // directory's handle.
    try expect(tally.by_handle > 20);
}

// A directory of the state as the top layer (`fs/subtree.zig`), as a
// userland tree is laid over the image (`sysdisk.zig`)

const TREE = "/var/lib/myos/userlands/debian";

fn kindIn(fs: *const vfs.Fs, path: []const u8) vfs.names_core.Kind {
    var w: vfs.What = undefined;
    fs.what.?(fs.ctx, path, &w, &.{});
    return w.kind;
}

fn putIn(fs: *const vfs.Fs, path: []const u8, data: []const u8) vfs.ChangeError!void {
    const node = try fs.create.?(fs.ctx, &nameOf(fs, path));
    defer vfs.release(&node);
    _ = try vfs.write(&node, 0, data);
}

/// The state with the tree's directories, a file outside the tree and one
/// in `/root`; the tree as a filesystem of its own, and the overlay of it
/// over the image.
const Userland = struct {
    image: *Image,
    state: *State,
    tree: vfs.Fs = undefined,
    fs: vfs.Fs = undefined,

    fn make() !*Userland {
        const u = try gpa.create(Userland);
        errdefer gpa.destroy(u);
        u.* = .{ .image = try Image.make(&image_tree), .state = try State.make() };
        const st = &u.state.fs;
        for ([_][]const u8{ "/var", "/var/lib", "/var/lib/myos", "/var/lib/myos/userlands", TREE, "/root" }) |d| try st.mkdir.?(st.ctx, &nameOf(st, d), 0o755, 0, 0);
        try putIn(st, "/var/lib/myos/outside", "the volume's own\n");
        try putIn(st, "/root/.profile", "home\n");
        try expect(vfs.subtree.make(gpa, st, TREE, &u.tree));
        try expect(overlay.make(gpa, &.{ &u.tree, &u.image.fs }, .{}, &u.fs));
        return u;
    }

    fn deinit(u: *Userland) void {
        overlay.destroy(u.fs);
        vfs.subtree.destroy(u.tree);
        u.state.deinit();
        u.image.deinit();
        gpa.destroy(u);
    }
};

test "a userland tree over the image: what is written goes into the tree on the volume" {
    const u = try Userland.make();
    defer u.deinit();
    const st = &u.state.fs;
    // The image is seen through it, the volume's other files are not.
    try expect(kindIn(&u.fs, "/etc/motd") == .file);
    try expect(kindIn(&u.fs, "/var/lib/myos/outside") == .none);
    try expect(kindIn(&u.fs, "/root/.profile") == .none);
    try expect(kindIn(&u.tree, "/") == .directory);
    // Made through the overlay: in the tree, and in the tree alone.
    try putIn(&u.fs, "/etc/hostname", "debian\n");
    try expect(kindIn(st, TREE ++ "/etc/hostname") == .file);
    try expect(kindIn(st, "/etc/hostname") == .none);
    // A name of the image taken away: the whiteout is the tree's.
    try u.fs.unlink.?(u.fs.ctx, &nameOf(u.fs, "/etc/motd"));
    try expect(kindIn(&u.fs, "/etc/motd") == .none);
    var w: vfs.What = undefined;
    st.what.?(st.ctx, TREE ++ "/etc/motd", &w, &.{});
    try expect(w.whiteout);
    // A directory made, a file renamed and linked: all in the tree.
    try u.fs.mkdir.?(u.fs.ctx, &nameOf(u.fs, "/srv"), 0o755, 0, 0);
    try u.fs.rename.?(u.fs.ctx, &nameOf(u.fs, "/etc/hostname"), &nameOf(u.fs, "/srv/hostname"));
    try u.fs.link.?(u.fs.ctx, &nameOf(u.fs, "/srv/hostname"), &nameOf(u.fs, "/srv/again"));
    try expect(kindIn(st, TREE ++ "/srv/again") == .file);
    try expect(kindIn(st, "/srv") == .none);
    // Listed in batches, the tree's directory (`subtree.zig`'s `list`,
    // its path joined once) and the overlay's over it: as `next` lists
    // them, entry for entry.
    for ([_]*const vfs.Fs{ &u.tree, &u.fs }) |fs| {
        for ([_][]const u8{ "/", "/srv", "/etc" }) |dir| {
            var want: std.ArrayList(u8) = .empty;
            defer want.deinit(gpa);
            var cookie: u64 = 0;
            var buf: [vfs.NAME_MAX]u8 = undefined;
            while (fs.next.?(fs.ctx, dir, &cookie, &buf)) |e| try want.print(gpa, "{s}:{d}:{d}|", .{ e.name, e.ino, cookie });
            var got: Listed = .{};
            defer got.deinit();
            cookie = 0;
            while (true) {
                got.left = 1;
                var l: vfs.List = .{ .ctx = &got, .take = Listed.take, .name_buf = &buf };
                vfs.listIn(fs, dir, &cookie, &l);
                if (!l.full) break;
            }
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            for (got.afters.items, 0..) |after, i| {
                const rest = got.text.items[got.starts.items[i]..];
                var parts = std.mem.splitScalar(u8, rest, ':');
                const name = parts.next().?;
                _ = parts.next();
                try text.print(gpa, "{s}:{s}:{d}|", .{ name, parts.next().?, after });
            }
            if (fs == &u.fs) try expect(want.items.len != 0);
            try expectEqualStrings(want.items, text.items);
        }
    }
    // The volume's own file is as it was.
    var buf: [32]u8 = undefined;
    const node = st.lookup(st.ctx, "/var/lib/myos/outside").?;
    defer vfs.release(&node);
    try expectEqualStrings("the volume's own\n", buf[0..vfs.read(&node, 0, &buf)]);
}

test "a userland tree over the image, by directories: the tree's root is the volume's handle of its directory, and a change is made by the handles found" {
    const u = try Userland.make();
    defer u.deinit();
    const st = &u.state.fs;
    const ov = &u.fs;
    // The volume goes by directories; the tree's root is the volume's
    // handle of the tree's directory, not the volume's own root, and the
    // overlay's is its top's.
    var w: vfs.What = undefined;
    st.what.?(st.ctx, TREE, &w, &.{});
    try expect(st.root != 0 and w.handle != 0 and w.handle != st.root);
    try expectEqual(w.handle, u.tree.root);
    try expectEqual(u.tree.root, ov.root);
    // A name at the top, by the overlay's root: in the tree's directory.
    var at = nameFoundIn(ov, "/srv");
    try expectEqual(ov.root, at.dir);
    try ov.mkdir.?(ov.ctx, &at, 0o755, 0, 0);
    try expect(kindIn(st, TREE ++ "/srv") == .directory and kindIn(st, "/srv") == .none);
    // Below a directory only the image has, and below one of the tree.
    const made = try ov.create.?(ov.ctx, &nameFoundIn(ov, "/etc/hostname"));
    vfs.release(&made);
    try expect(kindIn(st, TREE ++ "/etc/hostname") == .file and kindIn(st, "/etc") == .none);
    const other = try ov.create.?(ov.ctx, &nameFoundIn(ov, "/srv/a"));
    vfs.release(&other);
    // The image's file given a mode (copied up into the tree), renamed
    // and linked, each by what was found.
    try ov.set_mode.?(ov.ctx, &nameFoundIn(ov, "/etc/secret"), 0o640);
    var m: vfs.Meta = undefined;
    try expect(st.meta_of.?(st.ctx, TREE ++ "/etc/secret", &m) and m.mode == 0o640);
    try ov.rename.?(ov.ctx, &nameFoundIn(ov, "/etc/hostname"), &nameFoundIn(ov, "/srv/hostname"));
    try ov.link.?(ov.ctx, &nameFoundIn(ov, "/srv/hostname"), &nameFoundIn(ov, "/srv/again"));
    try expect(kindIn(st, TREE ++ "/srv/again") == .file and kindIn(ov, "/etc/hostname") == .none);
    // A name that is another's by the time of the change: refused.
    at = nameFoundIn(ov, "/srv/a");
    try ov.unlink.?(ov.ctx, &nameFoundIn(ov, "/srv/a"));
    try putIn(ov, "/srv/a", "another\n");
    try expectError(error.Stale, ov.unlink.?(ov.ctx, &at));
    try expect(kindIn(st, TREE ++ "/srv/a") == .file);
    // A name of the image taken away: the whiteout is the tree's.
    try ov.unlink.?(ov.ctx, &nameFoundIn(ov, "/etc/motd"));
    st.what.?(st.ctx, TREE ++ "/etc/motd", &w, &.{});
    try expect(w.whiteout and kindIn(ov, "/etc/motd") == .none);
    // The tree by itself: its own directory is given by its handle, and
    // a name in it by the directory's.
    const t = &u.tree;
    try t.set_mode.?(t.ctx, &.{ .was = t.root }, 0o700);
    try expect(st.meta_of.?(st.ctx, TREE, &m) and m.mode == 0o700);
    try expectError(error.NotFound, t.rmdir.?(t.ctx, &nameFoundIn(t, "/srv/none")));
    at = nameFoundIn(t, "/srv/again");
    try expectEqual(nameFoundIn(st, TREE ++ "/srv/again").dir, at.dir);
    try t.unlink.?(t.ctx, &at);
    try expect(kindIn(st, TREE ++ "/srv/again") == .none);
    // A name that is not its path's last part is refused.
    at = nameFoundIn(t, "/srv/hostname");
    at.name = "..";
    try expectError(error.NotFound, t.unlink.?(t.ctx, &at));
    try expect(kindIn(st, "/var/lib/myos/outside") == .file and kindIn(t, "/srv/hostname") == .file);
}

test "a path given to a subtree does not reach above it" {
    const u = try Userland.make();
    defer u.deinit();
    const t = &u.tree;
    // Not plain: refused, whatever is there on the volume above.
    for ([_][]const u8{ "/..", "/../outside", "/../../../../var/lib/myos/outside", "/./x", "//x", "/etc/..", "", "relative" }) |p| {
        try expect(t.lookup(t.ctx, p) == null);
        try expect(kindIn(t, p) == .none);
    }
    // A change is given a directory's handle and one name in it: one that
    // is not one name is refused, in the tree's own directory too.
    try t.mkdir.?(t.ctx, &nameOf(t, "/etc"), 0o755, 0, 0);
    try putIn(t, "/etc/hostname", "tree\n");
    for ([_][]const u8{ "..", ".", "../outside", "x/..", "a/b", "/x" }) |n| {
        for ([_]u64{ t.root, (try dirHandle(t, "/etc")) }) |dir| {
            const at: vfs.Name = .{ .dir = dir, .name = n };
            try expectError(error.NotFound, t.mkdir.?(t.ctx, &at, 0o755, 0, 0));
            try expectError(error.NotFound, t.create.?(t.ctx, &at));
            try expectError(error.NotFound, t.symlink.?(t.ctx, &at, "x", 0, 0));
            try expectError(error.NotFound, t.rename.?(t.ctx, &nameOf(t, "/etc/hostname"), &at));
            try expectError(error.NotFound, t.link.?(t.ctx, &nameOf(t, "/etc/hostname"), &at));
            try expectError(error.NotFound, t.rename.?(t.ctx, &at, &nameOf(t, "/stolen")));
            try expectError(error.NotFound, t.unlink.?(t.ctx, &at));
        }
    }
    try expect(kindIn(t, "/stolen") == .none);
    try expect(kindIn(&u.state.fs, "/var/lib/myos/outside") == .file);
    // A link out of the tree is kept as it was written: the VFS walks
    // it from the root it sees, and the filesystem follows no link.
    try t.symlink.?(t.ctx, &nameOf(t, "/up"), "../../../../..", 0, 0);
    try t.symlink.?(t.ctx, &nameOf(t, "/abs"), "/var/lib/myos/outside", 0, 0);
    var buf: [64]u8 = undefined;
    try expectEqualStrings("../../../../..", buf[0..t.readlink.?(t.ctx, "/up", &buf).?]);
    try expectEqualStrings("/var/lib/myos/outside", buf[0..t.readlink.?(t.ctx, "/abs", &buf).?]);
    try expect(t.lookup(t.ctx, "/up/var/lib/myos/outside") == null);
    try expect(kindIn(t, "/up/var/lib/myos/outside") == .none);
    // The volume's root as a subtree is the whole volume.
    var whole: vfs.Fs = undefined;
    try expect(vfs.subtree.make(gpa, &u.state.fs, "/", &whole));
    defer vfs.subtree.destroy(whole);
    try expect(kindIn(&whole, "/var/lib/myos/outside") == .file);
    try expect(kindIn(&whole, TREE ++ "/up") == .symlink);
    // A directory that is not plain is no subtree.
    var bad: vfs.Fs = undefined;
    try expect(!vfs.subtree.make(gpa, &u.state.fs, "/var/../etc", &bad));
    try expect(!vfs.subtree.make(gpa, &u.state.fs, "var", &bad));
}

test "the homes: the volume's /root as a subtree of its own" {
    const u = try Userland.make();
    defer u.deinit();
    var home: vfs.Fs = undefined;
    try expect(vfs.subtree.make(gpa, &u.state.fs, "/root", &home));
    defer vfs.subtree.destroy(home);
    try expect(kindIn(&home, "/.profile") == .file);
    try putIn(&home, "/notes", "kept\n");
    try expect(kindIn(&u.state.fs, "/root/notes") == .file);
    try expect(kindIn(&u.state.fs, TREE ++ "/root/notes") == .none);
}

// What the VFS keeps of directories' permission bits (`dirattrs.zig`),
// through the mounts a userland's tree is seen by.

test "a directory's bits and owner changed through the volume, its tree or the overlay over it: the next checked walk through each is decided by them" {
    const Searching = @import("walk_test.zig").Searching;
    const u = try Userland.make();
    defer u.deinit();
    var names: @import("names_test.zig").Using = undefined;
    try names.start();
    defer names.done();
    defer vfs.useChecks(null);
    // A directory and a file made through the overlay: in the tree, on
    // the volume. And one of the image's, which only the overlay shows.
    try u.fs.mkdir.?(u.fs.ctx, &nameOf(u.fs, "/srv"), 0o755, 0, 0);
    try putIn(&u.fs, "/srv/x", "x\n");
    // The overlay at the root, the tree and the whole volume beside it:
    // `/srv` is one directory of the volume, seen through all three.
    vfs.mountRoot(u.fs);
    try vfs.mount("/tree", u.tree);
    try vfs.mount("/state", u.state.fs);
    const dirs = [_][]const u8{ "/srv", "/tree/srv", "/state" ++ TREE ++ "/srv" };
    const files = [_][]const u8{ "/srv/x", "/tree/srv/x", "/state" ++ TREE ++ "/srv/x" };
    var out: [256]u8 = undefined;
    var scratch: [256]u8 = undefined;
    var w: vfs.Walked = undefined;

    Searching.as(2);
    for (0..2) |_| for (files) |f| {
        _ = try vfs.walk(&out, &scratch, f, true, null, &w, false, null);
        try expect(w.kind == .file);
    };
    // Closed and opened again through each mount in turn, by its bits
    // and by its owner: every walk after it, through every mount, is
    // decided by what it is then (twice: what the first kept says the
    // same).
    for (dirs) |by| {
        for ([_]bool{ false, true, false, true }, 0..) |open, i| {
            switch (i) {
                0 => try vfs.setMode(by, 0o700), // user 0's, 0700
                1 => try vfs.setOwner(by, 2, null), // user 2's
                2 => try vfs.setMode(by, 0o070), // user 2's, without its bits
                else => {
                    try vfs.setOwner(by, 0, null);
                    try vfs.setMode(by, 0o755);
                },
            }
            for (0..2) |_| for (files) |f| {
                if (open) {
                    _ = try vfs.walk(&out, &scratch, f, true, null, &w, false, null);
                    try expect(w.kind == .file);
                } else try expectError(error.AccessDenied, vfs.walk(&out, &scratch, f, true, null, &w, false, null));
            };
        }
    }

    // A directory of the image, kept open by a walk, then closed through
    // the overlay (which makes it in the tree with the new bits): seen
    // through the overlay and through the tree, which has it now.
    for (0..2) |_| _ = try vfs.walk(&out, &scratch, "/etc/motd", true, null, &w, false, null);
    try vfs.setMode("/etc", 0o700);
    for (0..2) |_| try expectError(error.AccessDenied, vfs.walk(&out, &scratch, "/etc/motd", true, null, &w, false, null));
    _ = try vfs.walk(&out, &scratch, "/tree/etc", true, null, &w, false, null);
    try expect(w.kind == .directory);
    try expectError(error.AccessDenied, vfs.walk(&out, &scratch, "/tree/etc/anything", true, null, &w, false, null));
    // And opened again through the tree, under the overlay: the overlay
    // shows the image's file again.
    try vfs.setMode("/tree/etc", 0o755);
    for (0..2) |_| {
        _ = try vfs.walk(&out, &scratch, "/etc/motd", true, null, &w, false, null);
        try expect(w.kind == .file);
    }
}

test "a file made with its mode and owner through the overlay: what is kept of directories' bits stays right, and a checked walk after it asks nothing again" {
    const Searching = @import("walk_test.zig").Searching;
    const u = try Userland.make();
    defer u.deinit();
    var names: @import("names_test.zig").Using = undefined;
    try names.start();
    defer names.done();
    defer vfs.useChecks(null);
    // A directory anyone writes, made through the overlay (the tree's
    // alone), and `/var` of the image, opened to all (which makes it in
    // the tree) with `/var/spool` in it.
    try u.fs.mkdir.?(u.fs.ctx, &nameOf(u.fs, "/srv"), 0o777, 0, 0);
    try u.fs.set_mode.?(u.fs.ctx, &nameOf(u.fs, "/var"), 0o777);
    try u.fs.mkdir.?(u.fs.ctx, &nameOf(u.fs, "/var/spool"), 0o777, 0, 0);
    vfs.mountRoot(u.fs);
    var out: [256]u8 = undefined;
    var scratch: [256]u8 = undefined;
    var w: vfs.Walked = undefined;

    Searching.as(1000);
    const Case = struct { path: []const u8, mode: u16, uid: u32, gid: u32, walked: bool };
    const cases = [_]Case{
        .{ .path = "/srv/mine", .mode = 0o640, .uid = 1000, .gid = 1000, .walked = true },
        .{ .path = "/srv/by-path", .mode = 0o600, .uid = 1000, .gid = 1000, .walked = false },
        .{ .path = "/var/spool/job", .mode = 0o4750, .uid = 1000, .gid = 50, .walked = true },
        // The group alone another's (a directory with its set-group-ID
        // bit), and user 0's file with a mode of its own.
        .{ .path = "/var/shared", .mode = 0o664, .uid = 0, .gid = 7, .walked = true },
        .{ .path = "/srv/roots", .mode = 0o400, .uid = 0, .gid = 0, .walked = true },
    };
    for (cases) |c| {
        // The walk `open` with `O_CREAT` makes: every directory of the
        // path asked once and kept.
        for (0..2) |_| _ = try vfs.walk(&out, &scratch, c.path, true, null, &w, false, null);
        try expect(w.kind == .none);
        const count = vfs.dirattrs.genNow();
        const node = try vfs.createAs(c.path, if (c.walked) &w else null, .{ .mode = c.mode, .uid = c.uid, .gid = c.gid });
        defer vfs.release(&node);
        // No change of a directory's bits was counted: what every walk
        // kept is as right as it was.
        try expectEqual(count, vfs.dirattrs.genNow());
        const m = vfs.metaOf(&node).?;
        try expectEqual(c.mode, m.mode & 0o7777);
        try expectEqual(c.uid, m.uid);
        try expectEqual(c.gid, m.gid);
        // By its name too, and in the tree on the volume.
        var by_name: vfs.Meta = undefined;
        try expect(vfs.metaAt(c.path, &by_name));
        try expectEqual(c.mode, by_name.mode & 0o7777);
        try expectEqual(c.uid, by_name.uid);
        try expectEqual(c.gid, by_name.gid);
        var in_tree: vfs.Meta = undefined;
        var buf: [128]u8 = undefined;
        const st = &u.state.fs;
        try expect(st.meta_of.?(st.ctx, try std.fmt.bufPrint(&buf, TREE ++ "{s}", .{c.path}), &in_tree));
        try expectEqual(c.uid, in_tree.uid);
        try expectEqual(c.gid, in_tree.gid);
        try expectEqual(c.mode, in_tree.mode & 0o7777);
        // The next checked walk goes by what was kept: no directory's
        // bits asked of a filesystem (`may_search` is asked of each
        // directory, with the kept bits).
        _ = try vfs.walk(&out, &scratch, c.path, true, null, &w, false, null);
        try expect(w.kind == .file);
        try expectEqual(count, vfs.dirattrs.genNow());
    }
    // A name that is there is not made again, and keeps what it has.
    const count = vfs.dirattrs.genNow();
    try expectError(error.Exists, vfs.createAs("/srv/mine", null, .{ .mode = 0o777, .uid = 5, .gid = 5 }));
    try expectEqual(count, vfs.dirattrs.genNow());
    var kept: vfs.Meta = undefined;
    try expect(vfs.metaAt("/srv/mine", &kept));
    try expectEqual(@as(u16, 0o640), kept.mode & 0o7777);
    try expectEqual(@as(u32, 1000), kept.uid);
}
