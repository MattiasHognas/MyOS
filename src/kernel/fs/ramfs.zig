//! A filesystem in memory: files and directories that can be made,
//! written, renamed and removed, and are gone at power-off.
//!
//! `RamFs(Blocks)` keeps a table of entries, one for each file and
//! directory, by path. A file's contents are blocks of 4 KiB, which
//! `Blocks` hands out and takes back (pages in the kernel, the host's
//! allocator in the host tests); a block that was never written does not
//! exist and reads as zeroes. A file that is removed while it is open
//! lives on, nameless, until the last one who has it open lets go
//! (`retain`, `release`).
//!
//! Nothing here locks: whoever uses it lets one thread in at a time
//! (`tmpfs.zig` in the kernel). No kernel dependencies, so it is tested on
//! the host. Paths are normalized, absolute within the filesystem, and
//! the root is "/".

const std = @import("std");

pub const BLOCK = 4096;

pub const Error = error{
    NotFound,
    /// A part of the path that has to be a directory is a file.
    NotDirectory,
    IsDirectory,
    Exists,
    /// A directory that still holds something.
    NotEmpty,
    /// No memory, or the filesystem has reached the size it may have.
    NoSpace,
    /// A directory moved into itself, or the root renamed or removed.
    Invalid,
    /// Larger than a file can be.
    TooLarge,
    /// A name in a directory (`pathIn`) is not what its caller found it
    /// to be.
    Stale,
};

/// The handle of the filesystem's own directory (`handleAt`); every
/// entry's is its `seq`, counted from the next.
pub const ROOT: u64 = 1;

/// What an entry is.
pub const Kind = enum { file, directory, fifo, symlink };

/// What a path names: the kind, and for a file its size.
pub const Info = struct { kind: Kind, size: u64 };

/// `mode` without the set-user-ID bit and, where the group may run it,
/// the set-group-ID bit (`vfs.withoutSetid`; this file stands alone).
pub fn withoutSetid(mode: u16) u16 {
    var kill: u16 = mode & 0o4000;
    if (mode & 0o2010 == 0o2010) kill |= 0o2000;
    return mode & ~kill;
}

/// A filesystem in memory: a list of entries by path, files' data in
/// blocks that `Blocks` hands out.
pub fn RamFs(comptime Blocks: type) type {
    return struct {
        gpa: std.mem.Allocator,
        /// In the order they were made (`Entry.seq`): a name is only ever
        /// appended, and removed with the order kept, so that a listing
        /// (`next`) can go on from where it was while others change the
        /// directory.
        entries: std.ArrayListUnmanaged(Entry) = .empty,
        /// The `seq` the next entry gets (`ROOT` is the root's handle).
        next_seq: u64 = ROOT + 1,
        /// The inode number the next file gets (`File.ino`): given out in
        /// order, as Linux's tmpfs does; 1 would be the root's, as there.
        next_ino: u64 = 2,
        /// Blocks all files hold together, and how many they may.
        blocks_used: usize = 0,
        blocks_max: usize,
        /// The root directory's times (it has no entry).
        root_times: Times = .{},
        /// The root directory's permission bits, owner and group (it has
        /// no entry): what the mounter says, a mount point's as `/tmp`'s
        /// unless it says otherwise.
        root_mode: u16 = 0o1777,
        root_uid: u32 = 0,
        root_gid: u32 = 0,

        const Self = @This();

        /// Last access, change of contents and change of anything, in
        /// nanoseconds since 1970.
        pub const Times = struct { atime: i64 = 0, mtime: i64 = 0, ctime: i64 = 0 };

        /// The times of the directory, FIFO or link at `path`, to read
        /// and to set; null if nothing is there, or a file (`fileAt` has
        /// its own).
        pub fn timesAt(self: *Self, path: []const u8) ?*Times {
            if (path.len == 1) return &self.root_times;
            const e = &self.entries.items[self.find(path) orelse return null];
            return if (e.file == null) &e.times else null;
        }

        /// The times of the directory `path` is in.
        pub fn parentTimes(self: *Self, path: []const u8) ?*Times {
            if (path.len == 1) return null;
            return self.timesAt(parentOf(path));
        }

        /// Most a file can hold: what its block table can describe before
        /// the table itself becomes unreasonable (1 GiB).
        pub const MAX_FILE = 1 << 30;

        /// A file's data: its blocks and its size.
        pub const File = struct {
            /// The first `size` bytes are the file. A null block is zeroes.
            blocks: std.ArrayListUnmanaged(?*[BLOCK]u8) = .empty,
            size: u64 = 0,
            /// Who holds it: each of its names and everyone who has it open.
            refs: usize = 1,
            /// Its names (`link` adds one; `stat`'s `st_nlink`).
            nlink: u32 = 1,
            /// Last access, change of contents and change of anything, in
            /// nanoseconds since 1970: kept for the owner, who sets them.
            atime: i64 = 0,
            mtime: i64 = 0,
            ctime: i64 = 0,
            /// Its permission bits (`chmod`), shared by its names.
            mode: u16 = 0o644,
            /// Its owner and group (`chown`), shared by its names.
            uid: u32 = 0,
            gid: u32 = 0,
            /// Its inode number, shared by its names and kept for its
            /// life: what `stat` and a listing give (not where it is in
            /// memory, which would tell every program where the kernel
            /// is). Never 0 for a file `create` made.
            ino: u64 = 0,
        };

        const Entry = struct {
            /// Owned. Not "/": the root is not in the table.
            path: []u8,
            /// When it was made, counted from 1: what a listing's cookie
            /// says it has passed. Never reused; a rename keeps it.
            seq: u64 = 0,
            /// Null for a directory or a FIFO.
            file: ?*File,
            /// For a FIFO (a named pipe, `mkfifo`): the number its owner
            /// knows it by, never 0. Its pipe is not here: the kernel's.
            fifo: u64 = 0,
            /// For a symbolic link: what it points to. Owned.
            link: ?[]u8 = null,
            /// The permission bits of a directory or FIFO (a file keeps
            /// its own, `File.mode`; a link's are 0777), and its owner and
            /// group (a file's: `File.uid`, `File.gid`).
            mode: u16 = 0o755,
            uid: u32 = 0,
            gid: u32 = 0,
            /// The times of a directory, FIFO or link (a file keeps its
            /// own), for the owner, who sets them.
            times: Times = .{},

            fn isDir(e: Entry) bool {
                return e.file == null and e.fifo == 0 and e.link == null;
            }

            fn kind(e: Entry) Kind {
                return if (e.file != null) .file else if (e.fifo != 0) .fifo else if (e.link != null) .symlink else .directory;
            }
        };

        /// Free what an entry owns besides its path.
        fn dropEntry(self: *Self, e: Entry) void {
            if (e.file) |f| {
                f.nlink -= 1;
                self.release(f);
            }
            if (e.link) |l| self.gpa.free(l);
        }

        fn find(self: *const Self, path: []const u8) ?usize {
            for (self.entries.items, 0..) |e, i| {
                if (std.mem.eql(u8, e.path, path)) return i;
            }
            return null;
        }

        /// The handle of what `path` names: a number of its own, never
        /// given again, which a rename keeps (its entry's `seq`; `ROOT`
        /// for the root). 0: nothing is there. Each name of a file has
        /// its own.
        pub fn handleAt(self: *const Self, path: []const u8) u64 {
            if (path.len == 1) return ROOT;
            return self.entries.items[self.find(path) orelse return 0].seq;
        }

        /// The entry with the handle `handle`: the table is in the order
        /// of `seq`.
        fn byHandle(self: *const Self, handle: u64) ?*const Entry {
            const items = self.entries.items;
            var lo: usize = 0;
            var hi: usize = items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (items[mid].seq < handle) lo = mid + 1 else hi = mid;
            }
            return if (lo < items.len and items[lo].seq == handle) &items[lo] else null;
        }

        /// What `stat` says of the directory, FIFO or link whose handle
        /// is `handle`, by the handle with no path walked (null: none, or
        /// a file -- a file keeps its own, for its node). The root's are
        /// the mount point's. The entry's own, under the filesystem's
        /// lock.
        pub fn attrAt(self: *const Self, handle: u64) ?Attr {
            if (handle == ROOT) return .{ .times = &self.root_times, .mode = self.root_mode, .uid = self.root_uid, .gid = self.root_gid, .nlink = 2 };
            const e = self.byHandle(handle) orelse return null;
            if (e.file != null) return null;
            return .{
                .times = &e.times,
                .mode = if (e.link != null) 0o777 else e.mode,
                .uid = e.uid,
                .gid = e.gid,
                .nlink = if (e.isDir()) 2 else 1,
            };
        }

        /// What `stat` says of an entry by its handle (`attrAt`).
        pub const Attr = struct {
            times: *const Times,
            mode: u16,
            uid: u32,
            gid: u32,
            nlink: u32,
        };

        /// The target of the link whose handle is `handle`, by the
        /// handle with no path walked (`vfs.Fs.link_of`): null if there
        /// is no entry with that handle, or it is not a link. The memory
        /// is the filesystem's, valid while it keeps its lock.
        pub fn linkAt(self: *const Self, handle: u64) ?[]const u8 {
            const e = self.byHandle(handle) orelse return null;
            return e.link;
        }

        /// The path of `name` in the directory whose handle is `dir`, for
        /// the calls here, which go by paths: in memory of its own (the
        /// caller frees it, `self.gpa`). An empty `name` is the directory
        /// itself. `error.NotFound` if the directory has gone. With `was`
        /// not 0, the name must be the entry with that handle:
        /// `error.Stale` if it is another's or nobody's. No directory (0)
        /// and no name is the root itself, as the VFS names a mount's own
        /// directory (`vfs.Name`).
        pub fn pathIn(self: *const Self, dir: u64, name: []const u8, was: u64) Error![]u8 {
            if (dir == 0 and name.len == 0) {
                if (was != 0 and was != ROOT) return error.Stale;
                return self.gpa.dupe(u8, "/") catch error.NoSpace;
            }
            const base: []const u8 = if (dir == ROOT) "" else blk: {
                const e = self.byHandle(dir) orelse return error.NotFound;
                if (!e.isDir()) return error.NotDirectory;
                break :blk e.path;
            };
            if (name.len == 0) return self.gpa.dupe(u8, if (base.len == 0) "/" else base) catch error.NoSpace;
            const path = self.gpa.alloc(u8, base.len + 1 + name.len) catch return error.NoSpace;
            @memcpy(path[0..base.len], base);
            path[base.len] = '/';
            @memcpy(path[base.len + 1 ..], name);
            if (was != 0 and self.handleAt(path) != was) {
                self.gpa.free(path);
                return error.Stale;
            }
            return path;
        }

        /// What `name` in the directory whose handle is `dir` is, by the
        /// directory's handle and the name, with no path made or walked
        /// (`vfs.Fs.what_in`): its kind, the entry's number, a FIFO's
        /// number and a link's target. Null if the directory has gone or
        /// is not a directory, or the name is not in it.
        pub fn foundIn(self: *const Self, dir: u64, name: []const u8) ?Found {
            if (name.len == 0) return null;
            const base: []const u8 = if (dir == ROOT) "" else blk: {
                const e = self.byHandle(dir) orelse return null;
                if (!e.isDir()) return null;
                break :blk e.path;
            };
            const e = for (self.entries.items) |*e| {
                if (e.path.len != base.len + 1 + name.len) continue;
                if (base.len != 0 and !std.mem.eql(u8, e.path[0..base.len], base)) continue;
                if (e.path[base.len] != '/') continue;
                if (!std.mem.eql(u8, e.path[base.len + 1 ..], name)) continue;
                break e;
            } else return null;
            return .{ .kind = e.kind(), .handle = e.seq, .fifo = e.fifo, .link = e.link };
        }

        /// What `foundIn` found.
        pub const Found = struct {
            kind: Kind,
            /// The entry's number: never another's, and a rename keeps it.
            handle: u64,
            /// A FIFO's number (0: not a FIFO).
            fifo: u64 = 0,
            /// A link's target: the filesystem's memory, valid while it
            /// keeps its lock (null: not a link).
            link: ?[]const u8 = null,
        };

        fn parentOf(path: []const u8) []const u8 {
            const slash = std.mem.lastIndexOfScalar(u8, path, '/').?;
            return if (slash == 0) "/" else path[0..slash];
        }

        /// What `path` names, or null.
        pub fn info(self: *const Self, path: []const u8) ?Info {
            if (path.len == 1) return .{ .kind = .directory, .size = 0 };
            const e = self.entries.items[self.find(path) orelse return null];
            return if (e.file) |f| .{ .kind = .file, .size = f.size } else .{ .kind = e.kind(), .size = 0 };
        }

        /// The directory a new entry at `path` would go into must be one.
        fn checkParent(self: *const Self, path: []const u8) Error!void {
            const parent = self.info(parentOf(path)) orelse return error.NotFound;
            if (parent.kind != .directory) return error.NotDirectory;
        }

        fn addEntry(self: *Self, path: []const u8, file: ?*File) Error!void {
            const copy = self.gpa.dupe(u8, path) catch return error.NoSpace;
            self.entries.append(self.gpa, .{ .path = copy, .file = file, .seq = self.next_seq }) catch {
                self.gpa.free(copy);
                return error.NoSpace;
            };
            self.next_seq += 1;
        }

        /// The file at `path`, with one more holder (`release` it).
        pub fn open(self: *Self, path: []const u8) Error!*File {
            if (path.len == 1) return error.IsDirectory;
            const e = self.entries.items[self.find(path) orelse return error.NotFound];
            if (e.fifo != 0 or e.link != null) return error.Invalid; // opened through its owner, or followed
            const f = e.file orelse return error.IsDirectory;
            f.refs += 1;
            return f;
        }

        /// Make an empty file at `path` and return it with one more holder,
        /// as `open` does. `error.Exists` if anything has the name.
        pub fn create(self: *Self, path: []const u8) Error!*File {
            if (path.len == 1 or self.find(path) != null) return error.Exists;
            try self.checkParent(path);
            const f = self.gpa.create(File) catch return error.NoSpace;
            f.* = .{ .ino = self.next_ino };
            self.addEntry(path, f) catch |e| {
                self.gpa.destroy(f);
                return e;
            };
            self.next_ino += 1;
            f.refs += 1;
            return f;
        }

        /// Make the directory `path`, root's and `0o755`; its parent must
        /// be there.
        pub fn mkdir(self: *Self, path: []const u8) Error!void {
            return self.mkdirWith(path, 0o755, 0, 0);
        }

        /// Make the directory `path` with mode `mode` and owner `uid`,
        /// group `gid`, in the same change, as Linux makes an inode with
        /// them; its parent must be there.
        pub fn mkdirWith(self: *Self, path: []const u8, mode: u16, uid: u32, gid: u32) Error!void {
            if (path.len == 1 or self.find(path) != null) return error.Exists;
            try self.checkParent(path);
            try self.addEntry(path, null);
            const e = &self.entries.items[self.entries.items.len - 1];
            e.mode = mode;
            e.uid = uid;
            e.gid = gid;
        }

        /// Make a FIFO at `path`, known as `id` (not 0), root's and `0o644`.
        pub fn mkfifo(self: *Self, path: []const u8, id: u64) Error!void {
            return self.mkfifoWith(path, id, 0o644, 0, 0);
        }

        /// Make a FIFO at `path`, known as `id` (not 0), with mode `mode`
        /// and owner `uid`, group `gid`, in the same change.
        pub fn mkfifoWith(self: *Self, path: []const u8, id: u64, mode: u16, uid: u32, gid: u32) Error!void {
            if (path.len == 1 or self.find(path) != null) return error.Exists;
            try self.checkParent(path);
            try self.addEntry(path, null);
            const e = &self.entries.items[self.entries.items.len - 1];
            e.fifo = id;
            e.mode = mode;
            e.uid = uid;
            e.gid = gid;
        }

        /// Make a symbolic link at `path` to `target`, root's.
        pub fn symlink(self: *Self, path: []const u8, target: []const u8) Error!void {
            return self.symlinkWith(path, target, 0, 0);
        }

        /// Make a symbolic link at `path` to `target`, owned by `uid` and
        /// `gid` in the same change.
        pub fn symlinkWith(self: *Self, path: []const u8, target: []const u8, uid: u32, gid: u32) Error!void {
            if (path.len == 1 or self.find(path) != null) return error.Exists;
            try self.checkParent(path);
            const copy = self.gpa.dupe(u8, target) catch return error.NoSpace;
            self.addEntry(path, null) catch |e| {
                self.gpa.free(copy);
                return e;
            };
            const e = &self.entries.items[self.entries.items.len - 1];
            e.link = copy;
            e.uid = uid;
            e.gid = gid;
        }

        /// What the symbolic link `path` points to, or null if it is not one.
        /// The memory is the filesystem's, valid until the link changes.
        pub fn readlink(self: *const Self, path: []const u8) ?[]const u8 {
            if (path.len == 1) return null;
            return self.entries.items[self.find(path) orelse return null].link;
        }

        /// Give the file at `old` a second name, `new` (a hard link). Not a
        /// directory, FIFO or symbolic link (`error.Invalid`, the caller's
        /// `EPERM`).
        pub fn link(self: *Self, old: []const u8, new: []const u8) Error!*File {
            if (old.len == 1) return error.Invalid;
            const e = self.entries.items[self.find(old) orelse return error.NotFound];
            const f = e.file orelse return error.Invalid;
            if (new.len == 1 or self.find(new) != null) return error.Exists;
            try self.checkParent(new);
            try self.addEntry(new, f);
            f.refs += 1;
            f.nlink += 1;
            return f;
        }

        /// The file at `path` (no holder taken: the caller holds the
        /// filesystem's lock while using it), or null.
        pub fn fileAt(self: *const Self, path: []const u8) ?*File {
            if (path.len == 1) return null;
            return self.entries.items[self.find(path) orelse return null].file;
        }

        /// The permission bits of what `path` names (the root's are what
        /// the owner says), or null if nothing.
        pub fn modeOf(self: *const Self, path: []const u8) ?u16 {
            if (path.len == 1) return null;
            const e = self.entries.items[self.find(path) orelse return null];
            if (e.file) |f| return f.mode;
            if (e.link != null) return 0o777;
            return e.mode;
        }

        /// Give what `path` names the permission bits `mode` (`chmod`). A
        /// symbolic link's cannot change (`error.Invalid`), as on Linux.
        /// The root's are its own (`root_mode`).
        pub fn setMode(self: *Self, path: []const u8, mode: u16) Error!void {
            if (path.len == 1) {
                self.root_mode = mode & 0o7777;
                return;
            }
            const e = &self.entries.items[self.find(path) orelse return error.NotFound];
            if (e.file) |f| {
                f.mode = mode & 0o7777;
            } else if (e.link != null) {
                return error.Invalid;
            } else e.mode = mode & 0o7777;
        }

        /// The owner and group of what `path` names, or null if nothing
        /// (the root's are what the owner says).
        pub fn ownerOf(self: *const Self, path: []const u8) ?[2]u32 {
            if (path.len == 1) return null;
            const e = self.entries.items[self.find(path) orelse return null];
            if (e.file) |f| return .{ f.uid, f.gid };
            return .{ e.uid, e.gid };
        }

        /// Give what `path` names the owner `uid` and group `gid` (null:
        /// unchanged), `chown`. A symbolic link's own (`lchown`) too. With
        /// `clear_setid`, the set-user-ID bit and the set-group-ID bit
        /// (with the group's execute bit) of what is not a directory are
        /// cleared in the same change, as `chown` does on Linux. The
        /// root's are its own (`root_uid`, `root_gid`).
        pub fn setOwner(self: *Self, path: []const u8, uid: ?u32, gid: ?u32, clear_setid: bool) Error!void {
            if (path.len == 1) {
                if (uid) |u| self.root_uid = u;
                if (gid) |g| self.root_gid = g;
                return;
            }
            const e = &self.entries.items[self.find(path) orelse return error.NotFound];
            if (e.file) |f| {
                if (uid) |u| f.uid = u;
                if (gid) |g| f.gid = g;
                if (clear_setid) f.mode = withoutSetid(f.mode);
            } else {
                if (uid) |u| e.uid = u;
                if (gid) |g| e.gid = g;
                if (clear_setid and e.fifo != 0) e.mode = withoutSetid(e.mode);
            }
        }

        /// The number of the FIFO at `path`, or null if it is not one.
        pub fn fifoAt(self: *const Self, path: []const u8) ?u64 {
            if (path.len == 1) return null;
            const e = self.entries.items[self.find(path) orelse return null];
            return if (e.fifo != 0) e.fifo else null;
        }

        /// One more holder of `f`.
        pub fn retain(_: *Self, f: *File) void {
            f.refs += 1;
        }

        /// One holder of `f` less; its memory goes with the last.
        pub fn release(self: *Self, f: *File) void {
            f.refs -= 1;
            if (f.refs != 0) return;
            self.freeBlocks(f, 0);
            f.blocks.deinit(self.gpa);
            self.gpa.destroy(f);
        }

        /// Free the blocks of `f` from index `from` on.
        fn freeBlocks(self: *Self, f: *File, from: usize) void {
            if (from >= f.blocks.items.len) return;
            for (f.blocks.items[from..]) |slot| {
                if (slot) |block| {
                    Blocks.free(block);
                    self.blocks_used -= 1;
                }
            }
            f.blocks.shrinkRetainingCapacity(from);
        }

        /// Take the name `path` away from its file. The file itself goes
        /// when nobody has it open any more.
        pub fn unlink(self: *Self, path: []const u8) Error!void {
            if (path.len == 1) return error.IsDirectory;
            const i = self.find(path) orelse return error.NotFound;
            const e = self.entries.items[i];
            if (e.isDir()) return error.IsDirectory;
            _ = self.entries.orderedRemove(i); // the order is what `next` goes by
            self.gpa.free(e.path);
            self.dropEntry(e); // a FIFO's pipe is its owner's
            self.trim();
        }

        /// An empty filesystem holds no memory: the table goes with its
        /// last entry (and comes back with the next).
        fn trim(self: *Self) void {
            if (self.entries.items.len == 0) self.entries.clearAndFree(self.gpa);
        }

        /// Whether anything is inside the directory `path`.
        fn hasChildren(self: *const Self, path: []const u8) bool {
            for (self.entries.items) |e| {
                if (isBelow(e.path, path)) return true;
            }
            return false;
        }

        fn isBelow(path: []const u8, dir: []const u8) bool {
            if (dir.len == 1) return true;
            return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
        }

        /// Remove the empty directory `path`.
        pub fn rmdir(self: *Self, path: []const u8) Error!void {
            if (path.len == 1) return error.Invalid;
            const i = self.find(path) orelse return error.NotFound;
            if (!self.entries.items[i].isDir()) return error.NotDirectory;
            if (self.hasChildren(path)) return error.NotEmpty;
            self.gpa.free(self.entries.orderedRemove(i).path);
            self.trim();
        }

        /// Give what is at `old` the name `new`, with everything inside it
        /// if it is a directory. A file at `new` is replaced; so is an
        /// empty directory if `old` is a directory. Either all of it
        /// happens or nothing.
        pub fn rename(self: *Self, old: []const u8, new: []const u8) Error!void {
            if (old.len == 1 or new.len == 1) return error.Invalid;
            const from = self.find(old) orelse return error.NotFound;
            if (std.mem.eql(u8, old, new)) return;
            const moving_dir = self.entries.items[from].isDir();
            if (moving_dir and isBelow(new, old)) return error.Invalid;
            try self.checkParent(new);
            if (self.find(new)) |to| {
                const target_dir = self.entries.items[to].isDir();
                if (moving_dir and !target_dir) return error.NotDirectory;
                if (!moving_dir and target_dir) return error.IsDirectory;
                if (target_dir and self.hasChildren(new)) return error.NotEmpty;
            }
            // The new names first, all of them, so that running out of
            // memory half-way changes nothing.
            var renamed: std.ArrayListUnmanaged([]u8) = .empty;
            defer renamed.deinit(self.gpa);
            errdefer for (renamed.items) |path| self.gpa.free(path);
            for (self.entries.items) |e| {
                if (!std.mem.eql(u8, e.path, old) and !(moving_dir and isBelow(e.path, old))) continue;
                const path = self.gpa.alloc(u8, new.len + e.path.len - old.len) catch return error.NoSpace;
                @memcpy(path[0..new.len], new);
                @memcpy(path[new.len..], e.path[old.len..]);
                renamed.append(self.gpa, path) catch {
                    self.gpa.free(path);
                    return error.NoSpace;
                };
            }
            // From here nothing fails. What had the new name goes.
            if (self.find(new)) |to| {
                // (In order: the new names were made in the order the
                // entries have, and must be handed out in it.)
                const e = self.entries.orderedRemove(to);
                self.gpa.free(e.path);
                self.dropEntry(e);
            }
            var taken: usize = 0;
            for (self.entries.items) |*e| {
                if (!std.mem.eql(u8, e.path, old) and !(moving_dir and isBelow(e.path, old))) continue;
                self.gpa.free(e.path);
                e.path = renamed.items[taken];
                taken += 1;
            }
        }

        /// The entry of the directory `dir` after the place `cookie` stands
        /// for (0: the first), which is moved past it; null at the end.
        /// The name is in `name_buf`; a name that does not fit is left out.
        /// A file's entry has the file (whose place is its inode number).
        ///
        /// The cookie is the `seq` of the last entry passed, not a place in
        /// the table, so a listing that others change between its calls
        /// (as `getdents` is) lists every entry that is there throughout
        /// exactly once, as POSIX asks; one made or removed meanwhile may
        /// be listed or not (Linux's tmpfs keeps a cursor for the same).
        pub fn next(self: *const Self, dir: []const u8, cookie: *u64, name_buf: []u8) ?struct { name: []const u8, kind: Kind, file: ?*const File = null } {
            const items = self.entries.items;
            // The first entry made after the cookie: the table is in the
            // order of `seq`.
            var lo: usize = 0;
            var hi: usize = items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (items[mid].seq <= cookie.*) lo = mid + 1 else hi = mid;
            }
            for (items[lo..]) |e| {
                cookie.* = e.seq;
                if (!isBelow(e.path, dir)) continue;
                const name = e.path[(if (dir.len == 1) 1 else dir.len + 1)..];
                if (std.mem.indexOfScalar(u8, name, '/') != null or name.len > name_buf.len) continue;
                @memcpy(name_buf[0..name.len], name);
                return .{ .name = name_buf[0..name.len], .kind = e.kind(), .file = e.file };
            }
            return null;
        }

        /// Copy up to `buf.len` bytes of `f` from `offset` on; 0 at the end.
        pub fn read(_: *const Self, f: *const File, offset: u64, buf: []u8) usize {
            if (offset >= f.size) return 0;
            const n: usize = @intCast(@min(buf.len, f.size - offset));
            var done: usize = 0;
            while (done < n) {
                const at = offset + done;
                const index: usize = @intCast(at / BLOCK);
                const in_block: usize = @intCast(at % BLOCK);
                const part = @min(n - done, BLOCK - in_block);
                const block = if (index < f.blocks.items.len) f.blocks.items[index] else null;
                if (block) |b| @memcpy(buf[done..][0..part], b[in_block..][0..part]) else @memset(buf[done..][0..part], 0);
                done += part;
            }
            return n;
        }

        /// The block at `index` of `f`, made (zeroed) if there is none
        /// yet: for a mapping of the file, which writes it directly.
        pub fn blockAt(self: *Self, f: *File, index: usize) Error!*[BLOCK]u8 {
            try self.reach(f, index);
            if (f.blocks.items[index]) |b| return b;
            if (self.blocks_used >= self.blocks_max) return error.NoSpace;
            const new = Blocks.alloc() orelse return error.NoSpace;
            @memset(new, 0);
            self.blocks_used += 1;
            f.blocks.items[index] = new;
            return new;
        }

        /// Make sure the block table of `f` reaches block `index`.
        fn reach(self: *Self, f: *File, index: usize) Error!void {
            if (index < f.blocks.items.len) return;
            f.blocks.appendNTimes(self.gpa, null, index + 1 - f.blocks.items.len) catch return error.NoSpace;
        }

        /// Write `data` into `f` at `offset`, growing it as needed; a gap
        /// between the old end and `offset` reads as zeroes. Returns the
        /// bytes written, which is less than asked for only when the
        /// space runs out part-way; `error.NoSpace` if none could be.
        pub fn write(self: *Self, f: *File, offset: u64, data: []const u8) Error!usize {
            if (data.len == 0) return 0;
            const end = std.math.add(u64, offset, data.len) catch return error.TooLarge;
            if (end > MAX_FILE) return error.TooLarge;
            var done: usize = 0;
            while (done < data.len) {
                const at = offset + done;
                const index: usize = @intCast(at / BLOCK);
                const in_block: usize = @intCast(at % BLOCK);
                const part = @min(data.len - done, BLOCK - in_block);
                self.reach(f, index) catch break;
                const block = f.blocks.items[index] orelse blk: {
                    if (self.blocks_used >= self.blocks_max) break;
                    const new = Blocks.alloc() orelse break;
                    @memset(new, 0);
                    self.blocks_used += 1;
                    f.blocks.items[index] = new;
                    break :blk new;
                };
                @memcpy(block[in_block..][0..part], data[done..][0..part]);
                done += part;
                f.size = @max(f.size, at + part);
            }
            return if (done == 0) error.NoSpace else done;
        }

        /// Make `f` exactly `size` bytes: cut off what is beyond, or let
        /// it end in zeroes that take no memory.
        pub fn truncate(self: *Self, f: *File, size: u64) Error!void {
            if (size > MAX_FILE) return error.TooLarge;
            if (size < f.size) {
                const keep: usize = @intCast((size + BLOCK - 1) / BLOCK);
                self.freeBlocks(f, keep);
                // What is left of the last block past the new end is
                // zeroed, so that growing again does not bring it back.
                const tail: usize = @intCast(size % BLOCK);
                if (tail != 0 and keep - 1 < f.blocks.items.len) {
                    if (f.blocks.items[keep - 1]) |b| @memset(b[tail..], 0);
                }
            }
            f.size = size;
        }

        /// Remove everything. Files someone still has open stay theirs.
        pub fn deinit(self: *Self) void {
            for (self.entries.items) |e| {
                self.gpa.free(e.path);
                self.dropEntry(e);
            }
            self.entries.deinit(self.gpa);
            self.entries = .empty;
        }
    };
}
