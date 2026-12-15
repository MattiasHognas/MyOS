//! Host tests for myfs (`src/kernel/fs/myfs/`) and `tools/mkfs-myfs`:
//!
//! - a seeded random sequence of operations applied both to a volume on a
//!   disk in memory and to a model (a tree of files in memory, with POSIX's
//!   rules), the two compared after every commit and every reopen, and the
//!   volume checked whole (`check`, what `fsck` runs) after every commit;
//! - the crash property: every write and flush the volume makes is
//!   recorded, and at every flush the disk is rebuilt as it may be after a
//!   power cut there (each prefix of the writes since the last flush, each
//!   with its last write torn, and subsets of them: a device may persist
//!   any of them), opened, checked and compared: it must be the last
//!   commit, or the one being made when the superblock got through whole;
//! - damage, field by field (both superblocks, tree nodes, pointers'
//!   checksums, entries, extents, data), and a seeded mutation loop that
//!   must never crash, hang or reach outside the device;
//! - limits: a full volume, names of 255 bytes, many entries in one
//!   directory, deep trees, files with many extents, sparse files.
//!
//! Seeds and bounds are fixed, and said where they are used.

const std = @import("std");
const block = @import("block");
const myfs = @import("myfs");
const mkfs = @import("mkfs_myfs");
const fmt = myfs.format;
const Memory = block.memory.Memory;
const Volume = myfs.Volume;
const FileType = myfs.FileType;
const Time = myfs.Time;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;

const gpa = std.testing.allocator;
const ROOT = myfs.ROOT_INO;
const BS = fmt.BLOCK;

// Disks

/// A disk in memory that can record what is written to it and run a
/// check at each flush.
pub const Disk = struct {
    bytes: []u8,
    sector: u32,
    /// The contents as of the last flush, and the writes since then.
    base: []u8,
    pending: std.ArrayList(Write) = .empty,
    recording: bool = false,
    on_flush: ?*Crash = null,
    /// Requests to read, of any length.
    reads: usize = 0,
    writes: usize = 0,
    flushes: usize = 0,
    /// It writes with Force Unit Access (`Ops.write_fua`): such writes.
    fua: bool = false,
    fua_writes: usize = 0,
    /// Requests the block layer refused (outside the device): the volume
    /// must never make one.
    refused: usize = 0,

    const Write = struct { lba: u64, data: []u8 };

    pub fn init(size: usize, sector: u32) !*Disk {
        const d = try gpa.create(Disk);
        d.* = .{ .bytes = try gpa.alloc(u8, size), .sector = sector, .base = try gpa.alloc(u8, size) };
        @memset(d.bytes, 0);
        @memset(d.base, 0);
        return d;
    }

    pub fn deinit(d: *Disk) void {
        d.clearPending();
        d.pending.deinit(gpa);
        gpa.free(d.bytes);
        gpa.free(d.base);
        gpa.destroy(d);
    }

    fn clearPending(d: *Disk) void {
        for (d.pending.items) |w| gpa.free(w.data);
        d.pending.clearRetainingCapacity();
    }

    pub fn device(d: *Disk) block.Device {
        return .{ .name = "disk", .block_size = d.sector, .blocks = d.bytes.len / d.sector, .ctx = d, .ops = if (d.fua) &fua_ops else &ops };
    }

    const ops: block.Ops = .{ .read = read, .write = write, .flush = flush };
    const fua_ops: block.Ops = .{ .read = read, .write = write, .flush = flush, .write_fua = writeFua };

    /// A write with Force Unit Access: until it returns, a crash finds it
    /// there or not (or torn), with any of the writes since the last
    /// flush; once it has, it is there, and the others still in question.
    fn writeFua(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        try write(ctx, lba, count, data);
        d.fua_writes += 1;
        if (!d.recording) {
            @memcpy(d.base[@intCast(lba * d.sector)..][0..data.len], data);
            return;
        }
        if (d.on_flush) |c| c.atFlush(d);
        const w = d.pending.pop().?;
        defer gpa.free(w.data);
        @memcpy(d.base[@intCast(w.lba * d.sector)..][0..w.data.len], w.data);
    }

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        _ = count;
        d.reads += 1;
        @memcpy(buf, d.bytes[@intCast(lba * d.sector)..][0..buf.len]);
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        _ = count;
        d.writes += 1;
        @memcpy(d.bytes[@intCast(lba * d.sector)..][0..data.len], data);
        if (d.recording) {
            const dup = gpa.dupe(u8, data) catch return error.Io;
            d.pending.append(gpa, .{ .lba = lba, .data = dup }) catch return error.Io;
        }
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        d.flushes += 1;
        if (d.recording) {
            if (d.on_flush) |c| c.atFlush(d);
            d.clearPending();
        }
        @memcpy(d.base, d.bytes);
    }

    pub fn copy(d: *const Disk) !*Disk {
        const n = try Disk.init(d.bytes.len, d.sector);
        @memcpy(n.bytes, d.bytes);
        return n;
    }
};

/// A volume on a disk of `size` bytes in sectors of `sector` bytes.
pub fn makeOn(d: *Disk) !*Volume {
    const dev = d.device();
    return Volume.make(gpa, &dev, .{ .uuid = @splat(0x11), .hash_key = @splat(0x22) });
}

pub fn openOn(d: *Disk) !*Volume {
    const dev = d.device();
    return Volume.open(gpa, &dev, .{});
}

pub fn report(d: *Disk) !myfs.check.Report {
    const dev = d.device();
    var r: myfs.check.Report = undefined;
    try myfs.check.check(gpa, &dev, &r);
    return r;
}

pub fn printReport(r: *const myfs.check.Report) void {
    var text: [160]u8 = undefined;
    if (r.refused) |rf| std.debug.print("fsck: not checked: {s}\n", .{rf.describe(&text)});
    for (r.counts, 0..) |c, i| if (c != 0) {
        const p: myfs.check.Problem = @fromBackingInt(@intCast(i));
        std.debug.print("fsck: {s} ({d}): {s}\n", .{ p.message(), c, r.first(p) });
    };
}

pub fn expectClean(d: *Disk) !void {
    const r = try report(d);
    if (!r.ok()) {
        printReport(&r);
        return error.TestUnexpectedResult;
    }
}

// What a volume holds, as one number: every name, type, mode, owner, link
// count, size, time and byte, walked from the root in a fixed order.

pub fn digest(v: *Volume) !u64 {
    var h = std.hash.Wyhash.init(0);
    // A damaged volume can name a directory from below it: no more
    // directories are walked than there are inodes.
    var budget: u64 = v.stats().inodes;
    try digestDir(v, ROOT, &h, 0, &budget);
    return h.final();
}

fn digestInode(v: *Volume, ino: u64, h: *std.hash.Wyhash) !void {
    const i = try v.stat(ino);
    h.update(std.mem.asBytes(&[_]u64{ i.mode, i.uid, i.gid, i.nlink, i.size, i.blocks, i.rdev, i.flags }));
    for ([_]Time{ i.atime, i.mtime, i.ctime }) |t| h.update(std.mem.asBytes(&[_]i64{ t.sec, t.nsec }));
}

fn digestDir(v: *Volume, dir: u64, h: *std.hash.Wyhash, depth: usize, budget: *u64) !void {
    if (depth > 64 or budget.* == 0) return error.TooDeep;
    budget.* -= 1;
    try digestInode(v, dir, h);
    var cookie: u64 = 0;
    var name: [255]u8 = undefined;
    var buf: [BS]u8 = undefined;
    while (try v.readDir(dir, &cookie, &name)) |e| {
        h.update(e.name);
        h.update(&.{@backingInt(e.type)});
        // A whiteout names no inode.
        if (e.whiteout) {
            h.update("whiteout");
            continue;
        }
        try digestInode(v, e.ino, h);
        switch (e.type) {
            .directory => try digestDir(v, e.ino, h, depth + 1, budget),
            .file => {
                var off: u64 = 0;
                while (true) {
                    // The tests' files are smaller; a damaged size is not read to its end.
                    if (off >= 16 << 20) return error.TooLarge;
                    const n = try v.read(e.ino, off, &buf);
                    if (n == 0) break;
                    h.update(buf[0..n]);
                    off += n;
                }
            },
            .symlink => {
                const n = try v.readlink(e.ino, &buf);
                h.update(buf[0..n]);
            },
            else => {},
        }
    }
}

// The model: a tree of nodes in memory with POSIX's rules, and the same
// times as the volume stamps.

const Model = struct {
    nodes: std.ArrayList(?MNode) = .empty,

    const MNode = struct {
        type: FileType,
        mode: u32,
        uid: u32 = 0,
        gid: u32 = 0,
        nlink: u32,
        atime: Time,
        mtime: Time,
        ctime: Time,
        data: std.ArrayList(u8) = .empty,
        /// A directory's entries, by name (owned), and its parent.
        entries: std.StringArrayHashMapUnmanaged(usize) = .empty,
        parent: usize = 0,
        /// A whiteout (an entry with no inode), and an opaque directory.
        whiteout: bool = false,
        opaque_dir: bool = false,
    };

    fn init(now: Time) !Model {
        var m: Model = .{};
        try m.nodes.append(gpa, .{ .type = .directory, .mode = 0o755, .nlink = 2, .atime = now, .mtime = now, .ctime = now });
        return m;
    }

    fn deinit(m: *Model) void {
        for (m.nodes.items) |*n| if (n.*) |*x| freeNode(x);
        m.nodes.deinit(gpa);
    }

    fn freeNode(x: *MNode) void {
        x.data.deinit(gpa);
        for (x.entries.keys()) |k| gpa.free(k);
        x.entries.deinit(gpa);
    }

    fn clone(m: *const Model) !Model {
        var c: Model = .{};
        errdefer c.deinit();
        for (m.nodes.items) |n| {
            if (n) |x| {
                var y = x;
                y.data = .empty;
                y.entries = .empty;
                try c.nodes.append(gpa, y);
                const z = &c.nodes.items[c.nodes.items.len - 1].?;
                try z.data.appendSlice(gpa, x.data.items);
                var it = x.entries.iterator();
                while (it.next()) |e| try z.entries.put(gpa, try gpa.dupe(u8, e.key_ptr.*), e.value_ptr.*);
            } else try c.nodes.append(gpa, null);
        }
        return c;
    }

    fn node(m: *Model, id: usize) *MNode {
        return &m.nodes.items[id].?;
    }

    const E = myfs.Error;

    /// The node `path` names, as the volume's `resolve` finds it.
    fn resolve(m: *Model, path: []const u8) E!usize {
        var id: usize = 0;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |part| {
            const n = m.node(id);
            if (n.type != .directory) return error.NotDirectory;
            if (part.len > 255) return error.NameTooLong;
            id = n.entries.get(part) orelse return error.NotFound;
        }
        return id;
    }

    const Parent = struct { dir: usize, name: []const u8 };

    fn parentOf(m: *Model, path: []const u8) E!Parent {
        const cut = std.mem.lastIndexOfScalar(u8, path, '/').?;
        const dir = try m.resolve(if (cut == 0) "/" else path[0..cut]);
        if (m.node(dir).type != .directory) return error.NotDirectory;
        return .{ .dir = dir, .name = path[cut + 1 ..] };
    }

    fn touchDir(m: *Model, dir: usize, now: Time) void {
        m.node(dir).mtime = now;
        m.node(dir).ctime = now;
    }

    fn add(m: *Model, path: []const u8, t: FileType, mode: u32, target: []const u8, now: Time) E!usize {
        return m.addNode(path, .{ .type = t, .mode = mode, .nlink = if (t == .directory) 2 else 1, .atime = now, .mtime = now, .ctime = now }, target, now);
    }

    /// `n` (its parent set here) named `path`, where nothing or a
    /// whiteout is.
    fn addNode(m: *Model, path: []const u8, n_in: MNode, data: []const u8, now: Time) E!usize {
        const p = try m.parentOf(path);
        try m.mayName(p);
        var n = n_in;
        n.parent = p.dir;
        try n.data.appendSlice(gpa, data);
        try m.nodes.append(gpa, n);
        const id = m.nodes.items.len - 1;
        try m.putEntry(p.dir, p.name, id);
        if (n.type == .directory) m.node(p.dir).nlink += 1;
        m.touchDir(p.dir, now);
        return id;
    }

    /// A new name may go at `p`: nothing is there, or a whiteout.
    fn mayName(m: *Model, p: Parent) E!void {
        const id = m.node(p.dir).entries.get(p.name) orelse return;
        if (!m.node(id).whiteout) return error.Exists;
    }

    /// `name` in `dir` names `id`, in place of a whiteout if one is there.
    fn putEntry(m: *Model, dir: usize, name: []const u8, id: usize) !void {
        if (m.node(dir).entries.getPtr(name)) |at| {
            const old = at.*;
            std.debug.assert(m.node(old).whiteout);
            at.* = id;
            freeNode(m.node(old));
            m.nodes.items[old] = null;
            return;
        }
        try m.node(dir).entries.put(gpa, try gpa.dupe(u8, name), id);
    }

    fn link(m: *Model, old: []const u8, new: []const u8, now: Time) E!void {
        const p = try m.parentOf(new);
        const id = try m.resolve(old);
        try m.mayName(p);
        // A whiteout has no inode to link.
        if (m.node(id).whiteout) return error.NotFound;
        if (m.node(id).type == .directory) return error.Invalid;
        m.node(id).nlink += 1;
        m.node(id).ctime = now;
        try m.putEntry(p.dir, p.name, id);
        m.touchDir(p.dir, now);
    }

    fn removeEntry(m: *Model, dir: usize, name: []const u8) void {
        const kv = m.node(dir).entries.fetchOrderedRemove(name).?;
        gpa.free(kv.key);
    }

    /// Whether directory `id` holds nothing but whiteouts.
    fn onlyWhiteouts(m: *Model, id: usize) bool {
        for (m.node(id).entries.values()) |c| if (!m.node(c).whiteout) return false;
        return true;
    }

    /// What a whiteout at `p` would replace: nothing (null), a whiteout,
    /// a name of anything but a directory, or a directory of whiteouts
    /// only (not `keep`).
    fn mayCover(m: *Model, p: Parent, keep: ?usize) E!?usize {
        const id = m.node(p.dir).entries.get(p.name) orelse return null;
        if (m.node(id).type == .directory) {
            if (keep != null and keep.? == id) return error.Invalid;
            if (!m.onlyWhiteouts(id)) return error.NotEmpty;
        }
        return id;
    }

    /// The whiteout `mayCover` allowed put at `p`.
    fn cover(m: *Model, p: Parent, there: ?usize, now: Time) !void {
        if (there) |id| {
            const n = m.node(id);
            if (n.whiteout) return;
            m.removeEntry(p.dir, p.name);
            if (n.type == .directory) {
                for (n.entries.values()) |c| {
                    freeNode(m.node(c));
                    m.nodes.items[c] = null;
                }
                m.node(p.dir).nlink -= 1;
                freeNode(n);
                m.nodes.items[id] = null;
            } else m.dropLink(id, now);
        }
        try m.putWhiteout(p.dir, p.name);
        m.touchDir(p.dir, now);
    }

    fn putWhiteout(m: *Model, dir: usize, name: []const u8) !void {
        try m.nodes.append(gpa, .{ .type = fmt.Dirent.WHITEOUT_TYPE, .mode = 0, .nlink = 1, .atime = .{}, .mtime = .{}, .ctime = .{}, .whiteout = true, .parent = dir });
        try m.node(dir).entries.put(gpa, try gpa.dupe(u8, name), m.nodes.items.len - 1);
    }

    fn whiteout(m: *Model, path: []const u8, now: Time) E!void {
        const p = try m.parentOf(path);
        const there = try m.mayCover(p, null);
        try m.cover(p, there, now);
    }

    fn rmdirWhiteout(m: *Model, path: []const u8, now: Time) E!void {
        const p = try m.parentOf(path);
        const id = m.node(p.dir).entries.get(p.name) orelse return error.NotFound;
        if (m.node(id).type != .directory) return error.NotDirectory;
        const there = try m.mayCover(p, null);
        try m.cover(p, there, now);
    }

    fn mkdirOpaque(m: *Model, path: []const u8, now: Time) E!void {
        _ = try m.addNode(path, .{ .type = .directory, .mode = 0o755, .nlink = 2, .atime = now, .mtime = now, .ctime = now, .opaque_dir = true }, "", now);
    }

    /// The file with no name `n` (its mode and times, its data `data`)
    /// named `path`, and a whiteout put at `wh` with it.
    fn linkUnnamed(m: *Model, path: []const u8, wh: ?[]const u8, n: MNode, data: []const u8, now: Time) E!void {
        const p = try m.parentOf(path);
        try m.mayName(p);
        var q: Parent = undefined;
        var there: ?usize = null;
        if (wh) |w| {
            q = try m.parentOf(w);
            if (q.dir == p.dir and std.mem.eql(u8, q.name, p.name)) return error.Invalid;
            there = try m.mayCover(q, p.dir);
        }
        var file = n;
        file.ctime = now;
        _ = try m.addNode(path, file, data, now);
        if (wh != null) try m.cover(q, there, now);
    }

    fn dropLink(m: *Model, id: usize, now: Time) void {
        const n = m.node(id);
        if (n.nlink > 1 and n.type != .directory) {
            n.nlink -= 1;
            n.ctime = now;
            return;
        }
        freeNode(n);
        m.nodes.items[id] = null;
    }

    fn unlink(m: *Model, path: []const u8, now: Time) E!void {
        const p = try m.parentOf(path);
        const id = m.node(p.dir).entries.get(p.name) orelse return error.NotFound;
        if (m.node(id).type == .directory) return error.IsDirectory;
        m.removeEntry(p.dir, p.name);
        m.touchDir(p.dir, now);
        m.dropLink(id, now);
    }

    fn rmdir(m: *Model, path: []const u8, now: Time) E!void {
        const p = try m.parentOf(path);
        const id = m.node(p.dir).entries.get(p.name) orelse return error.NotFound;
        if (m.node(id).type != .directory) return error.NotDirectory;
        if (m.node(id).entries.count() != 0) return error.NotEmpty;
        m.removeEntry(p.dir, p.name);
        m.node(p.dir).nlink -= 1;
        m.touchDir(p.dir, now);
        m.dropLink(id, now);
    }

    fn within(m: *Model, dir: usize, id: usize) bool {
        var at = dir;
        while (true) {
            if (at == id) return true;
            if (at == 0) return false;
            at = m.node(at).parent;
        }
    }

    fn rename(m: *Model, old: []const u8, new: []const u8, now: Time) E!void {
        return m.renameLeaving(old, new, false, now);
    }

    /// `rename`, with a whiteout left at `old` if `leave`.
    fn renameLeaving(m: *Model, old: []const u8, new: []const u8, leave: bool, now: Time) E!void {
        const op = try m.parentOf(old);
        const np = try m.parentOf(new);
        const id = m.node(op.dir).entries.get(op.name) orelse return error.NotFound;
        const is_dir = m.node(id).type == .directory;
        if (is_dir and op.dir != np.dir and m.within(np.dir, id)) return error.Invalid;
        const dst = m.node(np.dir).entries.get(np.name);
        if (dst) |t| {
            if (t == id) return;
            const tn = m.node(t);
            // A whiteout is replaced by anything.
            if (!tn.whiteout) {
                if (is_dir) {
                    if (tn.type != .directory) return error.NotDirectory;
                    if (tn.entries.count() != 0) return error.NotEmpty;
                } else if (tn.type == .directory) return error.IsDirectory;
            }
            m.removeEntry(np.dir, np.name);
            if (tn.type == .directory) m.node(np.dir).nlink -= 1;
            m.dropLink(t, now);
        }
        m.removeEntry(op.dir, op.name);
        if (leave) try m.putWhiteout(op.dir, op.name);
        try m.node(np.dir).entries.put(gpa, try gpa.dupe(u8, np.name), id);
        m.node(id).ctime = now;
        if (is_dir and op.dir != np.dir) {
            m.node(id).parent = np.dir;
            m.node(op.dir).nlink -= 1;
            m.node(np.dir).nlink += 1;
        }
        m.touchDir(op.dir, now);
        m.touchDir(np.dir, now);
    }

    fn fileAt(m: *Model, path: []const u8) E!*MNode {
        const id = try m.resolve(path);
        const n = m.node(id);
        // A whiteout has no inode: a call by its number (0) finds none.
        if (n.whiteout) return error.NotFound;
        return switch (n.type) {
            .file => n,
            .directory => error.IsDirectory,
            else => error.Invalid,
        };
    }

    fn write(m: *Model, path: []const u8, off: u64, data: []const u8, now: Time) E!void {
        const n = try m.fileAt(path);
        if (data.len == 0) return;
        const end: usize = @intCast(off + data.len);
        if (n.data.items.len < end) {
            const old = n.data.items.len;
            try n.data.resize(gpa, end);
            @memset(n.data.items[old..], 0);
        }
        @memcpy(n.data.items[@intCast(off)..end], data);
        n.mtime = now;
        n.ctime = now;
    }

    fn truncate(m: *Model, path: []const u8, size: u64, now: Time) E!void {
        const n = try m.fileAt(path);
        const old = n.data.items.len;
        try n.data.resize(gpa, @intCast(size));
        if (size > old) @memset(n.data.items[old..], 0);
        n.mtime = now;
        n.ctime = now;
    }

    fn setAttr(m: *Model, path: []const u8, a: myfs.volume.Attr, now: Time) E!void {
        const n = m.node(try m.resolve(path));
        if (n.whiteout) return error.NotFound;
        if (a.mode) |x| n.mode = x & 0o7777;
        if (a.uid) |x| n.uid = x;
        if (a.gid) |x| n.gid = x;
        if (a.clear_setid and n.type != .directory) {
            if (n.mode & 0o2010 == 0o2010) n.mode &= ~@as(u32, 0o2000);
            n.mode &= ~@as(u32, 0o4000);
        }
        if (a.atime) |x| n.atime = x;
        if (a.mtime) |x| n.mtime = x;
        n.ctime = now;
    }

    /// Every path, for choosing what to act on.
    fn paths(m: *Model, out: *std.ArrayList([]u8)) !void {
        for (out.items) |p| gpa.free(p);
        out.clearRetainingCapacity();
        try out.append(gpa, try gpa.dupe(u8, "/"));
        var stack: std.ArrayList(struct { id: usize, path: []u8 }) = .empty;
        defer stack.deinit(gpa);
        try stack.append(gpa, .{ .id = 0, .path = out.items[0] });
        while (stack.pop()) |top| {
            const n = m.node(top.id);
            var it = n.entries.iterator();
            while (it.next()) |e| {
                const p = if (top.path.len == 1)
                    try std.fmt.allocPrint(gpa, "/{s}", .{e.key_ptr.*})
                else
                    try std.fmt.allocPrint(gpa, "{s}/{s}", .{ top.path, e.key_ptr.* });
                try out.append(gpa, p);
                if (m.node(e.value_ptr.*).type == .directory) try stack.append(gpa, .{ .id = e.value_ptr.*, .path = p });
            }
        }
    }
};

/// Compare the volume with the model, from the root: the same names, the
/// same types, metadata and contents, hard links as one inode.
fn compare(v: *Volume, m: *Model) !void {
    var ids: std.AutoHashMapUnmanaged(usize, u64) = .empty;
    defer ids.deinit(gpa);
    try compareDir(v, m, 0, ROOT, &ids, 0);
}

fn compareNode(v: *Volume, n: *const Model.MNode, ino: u64) !void {
    const i = try v.stat(ino);
    try expectEqual(n.type, i.fileType());
    try expectEqual(n.mode, i.mode & 0o7777);
    try expectEqual(n.uid, i.uid);
    try expectEqual(n.gid, i.gid);
    try expectEqual(n.nlink, i.nlink);
    try expect(n.atime.eql(i.atime));
    try expect(n.mtime.eql(i.mtime));
    try expect(n.ctime.eql(i.ctime));
    try expectEqual(n.opaque_dir, i.isOpaque());
    switch (n.type) {
        .directory => try expectEqual(n.entries.count(), i.size),
        .file => {
            try expectEqual(n.data.items.len, i.size);
            const got = try gpa.alloc(u8, n.data.items.len);
            defer gpa.free(got);
            try expectEqual(got.len, try v.read(ino, 0, got));
            try expectEqualSlices(u8, n.data.items, got);
            try expect(i.blocks <= fmt.blocksFor(i.size));
        },
        .symlink => {
            var buf: [fmt.SYMLINK_MAX]u8 = undefined;
            try expectEqualStrings(n.data.items, buf[0..try v.readlink(ino, &buf)]);
        },
        else => {},
    }
}

fn compareDir(v: *Volume, m: *Model, id: usize, ino: u64, ids: *std.AutoHashMapUnmanaged(usize, u64), depth: usize) !void {
    if (depth > 64) return error.TooDeep;
    const n = m.node(id);
    try compareNode(v, n, ino);
    var cookie: u64 = 0;
    var name: [255]u8 = undefined;
    var listed: usize = 0;
    while (try v.readDir(ino, &cookie, &name)) |e| {
        listed += 1;
        const cid = n.entries.get(e.name) orelse {
            std.debug.print("volume has {s}, model does not\n", .{e.name});
            return error.TestUnexpectedResult;
        };
        const c = m.node(cid);
        try expectEqual(c.type, e.type);
        try expectEqual(c.whiteout, e.whiteout);
        if (c.whiteout) {
            // No inode; `lookup` finds the whiteout too.
            try expectEqual(@as(u64, 0), e.ino);
            try expect((try v.lookup(ino, e.name)).?.whiteout);
            continue;
        }
        // The same model node is always the same inode, and back.
        const got = try ids.getOrPut(gpa, cid);
        if (got.found_existing) try expectEqual(got.value_ptr.*, e.ino) else got.value_ptr.* = e.ino;
        if (c.type == .directory) try compareDir(v, m, cid, e.ino, ids, depth + 1) else try compareNode(v, c, e.ino);
        // `lookup` finds what `readDir` lists.
        try expectEqual(e.ino, (try v.lookup(ino, e.name)).?.ino);
    }
    try expectEqual(n.entries.count(), listed);
}

// Random operations on both

const Run = struct {
    rng: std.Random.DefaultPrng,
    v: *Volume,
    d: *Disk,
    m: Model,
    paths: std.ArrayList([]u8) = .empty,
    clock: i64 = 1_000,
    data: []u8,
    ops: usize = 0,
    no_space: usize = 0,
    /// The operations for a layer laid over others too: whiteouts, opaque
    /// directories, files made with no name and linked later.
    layers: bool = false,
    /// A file made with no name and not yet linked: what the model will
    /// have of it once it is.
    unnamed: ?Unnamed = null,
    /// The layer's operations that succeeded, by kind: whiteouts, rmdir
    /// and rename leaving one, opaque directories, files with no name
    /// linked.
    done: [5]usize = @splat(0),

    const Unnamed = struct {
        ino: u64,
        mode: u32,
        atime: Time,
        mtime: Time,
        data: std.ArrayList(u8) = .empty,
    };

    fn time(r: *Run) Time {
        return .{ .sec = r.clock, .nsec = @intCast(@mod(r.clock * 7919, 1_000_000_000)) };
    }

    fn deinit(r: *Run) void {
        for (r.paths.items) |p| gpa.free(p);
        r.paths.deinit(gpa);
        r.m.deinit();
        gpa.free(r.data);
        r.dropUnnamed();
    }

    fn count(r: *Run, kind: usize, got: myfs.Error!void) void {
        if (got) |_| r.done[kind] += 1 else |_| {}
    }

    fn dropUnnamed(r: *Run) void {
        if (r.unnamed) |*u| u.data.deinit(gpa);
        r.unnamed = null;
    }

    /// The volume was opened again: a file with no name it had is gone
    /// (freed as a crash would leave it).
    fn reopened(r: *Run) !void {
        const u = r.unnamed orelse return;
        try expectError(error.NotFound, r.v.stat(u.ino));
        r.dropUnnamed();
    }

    fn pick(r: *Run) []const u8 {
        const p = r.paths.items;
        return p[r.rng.random().uintLessThan(usize, p.len)];
    }

    /// A path for something new: in a directory that exists (mostly).
    fn fresh(r: *Run, buf: []u8) []const u8 {
        const rand = r.rng.random();
        const dir = r.pick();
        const names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "file", "dir", "x.tmp", "\xff\xfe" };
        var nb: [255]u8 = undefined;
        const name: []const u8 = if (rand.uintLessThan(u8, 20) == 0) blk: {
            @memset(&nb, 'n');
            nb[0] = 'a' + rand.uintLessThan(u8, 26);
            break :blk &nb;
        } else names[rand.uintLessThan(usize, names.len)];
        return if (dir.len == 1)
            std.fmt.bufPrint(buf, "/{s}", .{name}) catch unreachable
        else
            std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch unreachable;
    }

    fn same(want: myfs.Error!void, got: myfs.Error!void) !void {
        if (want) |_| {
            got catch |e| {
                std.debug.print("model: ok, volume: {s}\n", .{@errorName(e)});
                return error.TestUnexpectedResult;
            };
        } else |we| {
            if (got) |_| {
                std.debug.print("model: {s}, volume: ok\n", .{@errorName(we)});
                return error.TestUnexpectedResult;
            } else |ge| if (ge != we) {
                std.debug.print("model: {s}, volume: {s}\n", .{ @errorName(we), @errorName(ge) });
                return error.TestUnexpectedResult;
            }
        }
    }

    /// The volume's side of an operation by path.
    fn vAt(r: *Run, path: []const u8) myfs.Error!struct { dir: u64, name: []const u8 } {
        const p = try r.v.parentOf(path);
        return .{ .dir = p.dir, .name = p.name };
    }

    /// One random operation on both sides; their results must agree.
    /// `NoSpace` from the volume (which the model cannot foresee) means
    /// nothing changed: the model is left as it was too.
    fn step(r: *Run) !void {
        const rand = r.rng.random();
        r.clock += 1;
        const now = r.time();
        r.v.now = now;
        r.ops += 1;
        var pb: [1024]u8 = undefined;
        var pb2: [1024]u8 = undefined;
        try r.m.paths(&r.paths);
        const op = rand.uintLessThan(u8, if (r.layers) 130 else 100);
        if (op >= 100) return r.layerStep(op, now);
        switch (op) {
            0...14 => { // a file
                const path = r.fresh(&pb);
                const mode: u32 = 0o600 | rand.uintLessThan(u32, 0o200);
                const got = blk: {
                    const at = r.vAt(path) catch |e| break :blk e;
                    _ = r.v.create(at.dir, at.name, .{ .mode = mode }) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(if (r.m.add(path, .file, mode, "", now)) |_| {} else |e| e, got);
            },
            15...21 => { // a directory
                const path = r.fresh(&pb);
                const got = blk: {
                    const at = r.vAt(path) catch |e| break :blk e;
                    _ = r.v.mkdir(at.dir, at.name, 0o755, 0, 0) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(if (r.m.add(path, .directory, 0o755, "", now)) |_| {} else |e| e, got);
            },
            22...25 => { // a symbolic link
                const path = r.fresh(&pb);
                // Its target in the tree, mostly; one in eight too long
                // for that, and one in four of the others in a block
                // all the same, as a volume made before targets went
                // into the tree has them: the two kinds side by side.
                var long: [fmt.INLINE_LINK_MAX + 300]u8 = undefined;
                const short = r.pick();
                const target: []const u8 = if (rand.uintLessThan(u8, 8) == 0) blk: {
                    @memset(&long, 't');
                    @memcpy(long[0..short.len], short);
                    break :blk long[0 .. fmt.INLINE_LINK_MAX + 1 + rand.uintLessThan(usize, 300)];
                } else short;
                r.v.links_in_tree = rand.uintLessThan(u8, 4) != 0;
                defer r.v.links_in_tree = true;
                const got = blk: {
                    const at = r.vAt(path) catch |e| break :blk e;
                    _ = r.v.symlink(at.dir, at.name, target, 0, 0) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(if (r.m.add(path, .symlink, 0o777, target, now)) |_| {} else |e| e, got);
            },
            26...29 => { // a hard link
                const old = r.pick();
                const path = r.fresh(&pb);
                const got = blk: {
                    const ino = r.v.resolve(old) catch |e| break :blk e;
                    const at = r.vAt(path) catch |e| break :blk e;
                    r.v.link(ino, at.dir, at.name) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.link(old, path, now), got);
            },
            30...49 => { // write
                const path = r.pick();
                const len = switch (rand.uintLessThan(u8, 4)) {
                    0 => rand.uintLessThan(usize, 16),
                    1 => rand.uintLessThan(usize, 2 * BS),
                    else => rand.uintLessThan(usize, r.data.len),
                };
                const off: u64 = switch (rand.uintLessThan(u8, 5)) {
                    0 => 0,
                    1 => rand.uintLessThan(u64, 64 * BS), // far: a hole before it
                    else => rand.uintLessThan(u64, 3 * BS),
                };
                const data = r.data[0..len];
                rand.bytes(data);
                var n: usize = 0;
                const got = blk: {
                    const ino = r.v.resolve(path) catch |e| break :blk e;
                    n = r.v.write(ino, off, data) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.write(path, off, data[0..n], now), got);
                if (got) |_| {
                    if (n < len) r.no_space += 1;
                } else |_| {}
            },
            50...57 => { // truncate
                const path = r.pick();
                const size: u64 = switch (rand.uintLessThan(u8, 3)) {
                    0 => 0,
                    1 => rand.uintLessThan(u64, 3 * BS),
                    else => rand.uintLessThan(u64, 40 * BS),
                };
                const got = blk: {
                    const ino = r.v.resolve(path) catch |e| break :blk e;
                    r.v.truncate(ino, size) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.truncate(path, size, now), got);
            },
            58...67 => { // unlink
                const path = r.pick();
                if (path.len == 1) return;
                const got = blk: {
                    const at = r.vAt(path) catch |e| break :blk e;
                    r.v.unlink(at.dir, at.name) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.unlink(path, now), got);
            },
            68...72 => { // rmdir
                const path = r.pick();
                if (path.len == 1) return;
                const got = blk: {
                    const at = r.vAt(path) catch |e| break :blk e;
                    r.v.rmdir(at.dir, at.name) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.rmdir(path, now), got);
            },
            73...86 => { // rename, over what is there or not
                const old = r.pick();
                if (old.len == 1) return;
                const new = if (rand.boolean()) r.pick() else r.fresh(&pb2);
                if (new.len == 1) return;
                const got = blk: {
                    const a = r.vAt(old) catch |e| break :blk e;
                    const b = r.vAt(new) catch |e| break :blk e;
                    r.v.rename(a.dir, a.name, b.dir, b.name) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.rename(old, new, now), got);
            },
            else => { // modes, owners, times
                const path = r.pick();
                var a: myfs.volume.Attr = .{};
                switch (rand.uintLessThan(u8, 3)) {
                    0 => a.mode = rand.uintLessThan(u32, 0o10000),
                    1 => {
                        a.uid = rand.uintLessThan(u32, 5000);
                        a.gid = rand.uintLessThan(u32, 5000);
                        a.clear_setid = rand.boolean();
                    },
                    else => {
                        a.atime = .{ .sec = rand.intRangeLessThan(i64, -1 << 40, 1 << 40), .nsec = rand.uintLessThan(u32, 1_000_000_000) };
                        a.mtime = .{ .sec = rand.intRangeLessThan(i64, -1 << 40, 1 << 40), .nsec = rand.uintLessThan(u32, 1_000_000_000) };
                    },
                }
                const got = blk: {
                    const ino = r.v.resolve(path) catch |e| break :blk e;
                    r.v.setAttr(ino, a) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.setAttr(path, a, now), got);
            },
        }
    }

    /// One of the operations for a layer (`layers`), on both sides.
    fn layerStep(r: *Run, op: u8, now: Time) !void {
        const rand = r.rng.random();
        var pb: [1024]u8 = undefined;
        var pb2: [1024]u8 = undefined;
        switch (op) {
            100...104 => { // a whiteout, over what is there or where nothing is
                const path = if (rand.boolean()) r.pick() else r.fresh(&pb);
                if (path.len == 1) return;
                const got = blk: {
                    const at = r.vAt(path) catch |e| break :blk e;
                    r.v.whiteout(at.dir, at.name) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.whiteout(path, now), got);
                r.count(0, got);
            },
            105...108 => { // rmdir leaving a whiteout (of a directory it can take, mostly)
                var path = r.pick();
                for (0..8) |_| {
                    const id = r.m.resolve(path) catch break;
                    if (path.len != 1 and r.m.node(id).type == .directory and r.m.onlyWhiteouts(id)) break;
                    path = r.pick();
                }
                if (path.len == 1) return;
                const got = blk: {
                    const at = r.vAt(path) catch |e| break :blk e;
                    r.v.rmdirWhiteout(at.dir, at.name) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.rmdirWhiteout(path, now), got);
                r.count(1, got);
            },
            109...113 => { // rename leaving a whiteout
                const old = r.pick();
                if (old.len == 1) return;
                const new = if (rand.boolean()) r.pick() else r.fresh(&pb2);
                if (new.len == 1) return;
                const got = blk: {
                    const a = r.vAt(old) catch |e| break :blk e;
                    const b = r.vAt(new) catch |e| break :blk e;
                    r.v.renameWhiteout(a.dir, a.name, b.dir, b.name) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.renameLeaving(old, new, true, now), got);
                r.count(2, got);
            },
            114...117 => { // an opaque directory, over a whiteout or where nothing is
                const path = if (rand.boolean()) r.pick() else r.fresh(&pb);
                if (path.len == 1) return;
                const got = blk: {
                    const at = r.vAt(path) catch |e| break :blk e;
                    _ = r.v.mkdirOpaque(at.dir, at.name, 0o755, 0, 0) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                try same(r.m.mkdirOpaque(path, now), got);
                r.count(3, got);
            },
            118...122 => { // a file with no name made, or written
                if (r.unnamed == null) {
                    const mode: u32 = 0o600 | rand.uintLessThan(u32, 0o200);
                    const ino = r.v.createUnnamed(mode, 7, 8) catch |e| {
                        if (e == error.NoSpace) return r.noSpace();
                        return e;
                    };
                    try expect(try r.v.isOrphan(ino));
                    try expectEqual(@as(u32, 0), (try r.v.stat(ino)).nlink);
                    r.unnamed = .{ .ino = ino, .mode = mode, .atime = now, .mtime = now };
                    return;
                }
                const u = &r.unnamed.?;
                const len = rand.uintLessThan(usize, r.data.len);
                const off = rand.uintLessThan(u64, 3 * BS);
                const data = r.data[0..len];
                rand.bytes(data);
                const n = r.v.write(u.ino, off, data) catch |e| {
                    if (e == error.NoSpace) return r.noSpace();
                    return e;
                };
                if (n == 0) return;
                const end: usize = @intCast(off + n);
                if (u.data.items.len < end) {
                    const was = u.data.items.len;
                    try u.data.resize(gpa, end);
                    @memset(u.data.items[was..], 0);
                }
                @memcpy(u.data.items[@intCast(off)..end], data[0..n]);
                u.mtime = now;
            },
            else => { // the file with no name linked, a whiteout put with it or not
                const u = r.unnamed orelse return;
                const path = if (rand.uintLessThan(u8, 4) == 0) r.pick() else r.fresh(&pb);

                if (path.len == 1) return;
                const wh: ?[]const u8 = switch (rand.uintLessThan(u8, 3)) {
                    0 => null,
                    1 => r.pick(),
                    else => r.fresh(&pb2),
                };
                if (wh != null and wh.?.len == 1) return;
                const got = blk: {
                    const at = r.vAt(path) catch |e| break :blk e;
                    var w: ?myfs.volume.At = null;
                    if (wh) |p| {
                        const b = r.vAt(p) catch |e| break :blk e;
                        w = .{ .dir = b.dir, .name = b.name };
                    }
                    r.v.linkUnnamed(u.ino, at.dir, at.name, .{ .whiteout_at = w }) catch |e| break :blk e;
                };
                if (got == error.NoSpace) return r.noSpace();
                const node: Model.MNode = .{ .type = .file, .mode = u.mode, .uid = 7, .gid = 8, .nlink = 1, .atime = u.atime, .mtime = u.mtime, .ctime = now };
                try same(r.m.linkUnnamed(path, wh, node, u.data.items, now), got);
                r.count(4, got);
                if (got) |_| {
                    try expect(!try r.v.isOrphan(u.ino));
                    r.dropUnnamed();
                } else |_| {}
            },
        }
    }

    fn noSpace(r: *Run) !void {
        r.no_space += 1;
        try expect(!r.v.failed);
    }
};

// The crash property

/// What a crash at a flush must find, and what was found.
const Crash = struct {
    prev: u64,
    cur: u64,
    /// The generation before this commit.
    gen: u64 = 0,
    /// The device block of the superblock this commit writes.
    sb_lba: u64,
    rng: std.Random.DefaultPrng,
    /// All subsets of the writes since the last flush up to this many;
    /// above it, `samples` random ones.
    all_subsets_up_to: usize = 8,
    samples: usize = 12,
    states: usize = 0,
    newer: usize = 0,
    failure: ?anyerror = null,

    fn atFlush(c: *Crash, d: *Disk) void {
        c.sweep(d) catch |e| {
            if (c.failure == null) c.failure = e;
        };
    }

    fn sweep(c: *Crash, d: *Disk) !void {
        const w = d.pending.items;
        const n = w.len;
        // Every prefix, and every prefix with its last write torn (a
        // random part of its sectors through).
        var k: usize = 0;
        while (k <= n) : (k += 1) {
            try c.tryState(d, w[0..k], null);
            if (k > 0) try c.tryState(d, w[0..k], c.rng.random().int(u64));
        }
        // Subsets: any of the writes since the last flush may be lost.
        if (n <= c.all_subsets_up_to) {
            var mask: u64 = 0;
            while (mask < (@as(u64, 1) << @intCast(n))) : (mask += 1) try c.trySubset(d, w, mask);
        } else {
            for (0..c.samples) |_| try c.trySubset(d, w, c.rng.random().int(u64));
        }
    }

    fn trySubset(c: *Crash, d: *Disk, w: []const Disk.Write, mask: u64) !void {
        var chosen: [64]Disk.Write = undefined;
        var m: usize = 0;
        for (w, 0..) |x, i| {
            const bit = if (w.len <= 64) i else c.rng.random().uintLessThan(usize, 64);
            if (mask & (@as(u64, 1) << @intCast(bit)) != 0 and m < chosen.len) {
                chosen[m] = x;
                m += 1;
            }
        }
        try c.tryState(d, chosen[0..m], null);
    }

    /// The disk as of the last flush with `writes` on it (the last one torn
    /// by `tear`, a mask of its sectors), opened: it must be checked clean
    /// and hold the last commit, or this one if its superblock is whole.
    fn tryState(c: *Crash, d: *Disk, writes: []const Disk.Write, tear: ?u64) !void {
        c.states += 1;
        const img = try Disk.init(d.base.len, d.sector);
        defer img.deinit();
        @memcpy(img.bytes, d.base);
        for (writes, 0..) |x, i| {
            const at: usize = @intCast(x.lba * d.sector);
            if (tear != null and i + 1 == writes.len) {
                var s: usize = 0;
                while (s * d.sector < x.data.len) : (s += 1) {
                    if (tear.? & (@as(u64, 1) << @intCast(s % 64)) != 0)
                        @memcpy(img.bytes[at + s * d.sector ..][0..d.sector], x.data[s * d.sector ..][0..d.sector]);
                }
            } else @memcpy(img.bytes[at..][0..x.data.len], x.data);
        }
        // Whether this commit's superblock got there whole.
        const sb_at: usize = @intCast(c.sb_lba * d.sector);
        const whole = std.mem.eql(u8, img.bytes[sb_at..][0..BS], d.bytes[sb_at..][0..BS]) and
            !std.mem.eql(u8, d.base[sb_at..][0..BS], d.bytes[sb_at..][0..BS]);
        const r = try report(img);
        if (!r.ok()) {
            std.debug.print("crash state ({d} writes) fails the check:\n", .{writes.len});
            printReport(&r);
            return error.CrashStateDamaged;
        }
        const v = openOn(img) catch |e| {
            std.debug.print("crash state ({d} writes) does not open: {s}\n", .{ writes.len, @errorName(e) });
            return error.CrashStateDamaged;
        };
        defer v.close();
        const got = try digest(v);
        // A commit that sets an incompatible feature for the first time is
        // followed by a second of the same state: at its flushes the
        // first one's superblock is on the medium (the generation the
        // check found: opening may commit, freeing orphans).
        const want = if (whole or r.generation > c.gen) c.cur else c.prev;
        if (got != want) {
            std.debug.print("crash state ({d} writes, superblock whole: {}) is neither the last commit nor this one ({x} {x} {x}, generation {d})\n", .{ writes.len, whole, got, c.prev, c.cur, v.generation() });
            return error.CrashStateWrong;
        }
        if (whole) c.newer += 1;
    }
};

/// Run `ops` random operations on a volume of `size` bytes from `seed`,
/// committing every few, comparing with the model after each commit and
/// each reopen, and checking the volume whole. With `crash`, every flush
/// of every commit is swept for crash states. With `layers`, the
/// operations for a layer are among them (`Run.layerStep`).
fn randomRun(seed: u64, size: usize, sector: u32, ops: usize, crash: bool) !void {
    _ = try randomRunWith(seed, size, sector, ops, crash, false);
}

/// `randomRun`; returns how many of each of the layer's operations
/// succeeded (`Run.done`).
fn randomRunWith(seed: u64, size: usize, sector: u32, ops: usize, crash: bool, layers: bool) ![5]usize {
    return randomRunOn(seed, size, sector, ops, crash, layers, false);
}

/// `randomRunWith`, on a disk that writes with Force Unit Access if `fua`.
fn randomRunOn(seed: u64, size: usize, sector: u32, ops: usize, crash: bool, layers: bool, fua: bool) ![5]usize {
    const d = try Disk.init(size, sector);
    defer d.deinit();
    d.fua = fua;
    var r: Run = .{
        .rng = .init(seed),
        .v = try makeOn(d),
        .d = d,
        .m = try Model.init(.{}),
        .data = try gpa.alloc(u8, 3 * BS),
        .layers = layers,
    };
    defer r.deinit();
    defer r.v.close();
    var cr: Crash = .{ .prev = 0, .cur = 0, .sb_lba = 0, .rng = .init(seed ^ 0xC0FFEE) };
    cr.prev = try digest(r.v);
    if (crash) {
        d.on_flush = &cr;
        d.recording = true;
        d.clearPending();
        @memcpy(d.base, d.bytes);
    }
    var commits: usize = 0;
    while (r.ops < ops) {
        try r.step();
        const rand = r.rng.random();
        if (rand.uintLessThan(u8, 6) == 0) {
            try commitAndCheck(&r, &cr, crash);
            commits += 1;
            if (rand.uintLessThan(u8, 4) == 0) {
                r.v.close();
                r.v = try openOn(d);
                try r.reopened();
                try compare(r.v, &r.m);
            }
        }
    }
    try commitAndCheck(&r, &cr, crash);
    try expect(commits > 0);
    if (crash) {
        try expect(cr.states > 0);
        try expect(cr.newer > 0);
    }
    return r.done;
}

/// Commit, sweeping the crash states of the commit's flushes with
/// `crash`; then compare with the model and check the volume whole.
fn commitAndCheck(r: *Run, cr: *Crash, crash: bool) !void {
    if (crash) {
        cr.cur = try digest(r.v);
        cr.gen = r.v.generation();
        cr.sb_lba = fmt.SB_BLOCK[(r.v.generation() + 1) % 2] * (BS / r.d.sector);
    }
    try r.v.commit();
    if (cr.failure) |e| return e;
    try compare(r.v, &r.m);
    cr.prev = try digest(r.v);
    // Until the next commit (a reopen may commit, freeing orphans):
    // nothing newer than this one.
    cr.cur = cr.prev;
    cr.gen = r.v.generation();
    r.d.recording = false;
    try expectClean(r.d);
    r.d.recording = crash;
}

/// `randomRunOn` with commits in two halves, and random operations made
/// between them (`Volume.commitBegin` letting changes in): every crash
/// state of every flush is the last commit or the one being made, as it
/// was when it began (never what came in after), and the operations let
/// in are the next commit's. With `crash`, every flush is swept.
fn randomRunFlights(seed: u64, size: usize, sector: u32, ops: usize, crash: bool, fua: bool) !usize {
    const d = try Disk.init(size, sector);
    defer d.deinit();
    d.fua = fua;
    var r: Run = .{
        .rng = .init(seed),
        .v = try makeOn(d),
        .d = d,
        .m = try Model.init(.{}),
        .data = try gpa.alloc(u8, 3 * BS),
        .layers = true,
    };
    defer r.deinit();
    defer r.v.close();
    var cr: Crash = .{ .prev = 0, .cur = 0, .sb_lba = 0, .rng = .init(seed ^ 0xF1F1) };
    cr.prev = try digest(r.v);
    if (crash) {
        d.on_flush = &cr;
        d.recording = true;
        d.clearPending();
        @memcpy(d.base, d.bytes);
    }
    var let_in: usize = 0;
    while (r.ops < ops) {
        try r.step();
        const rand = r.rng.random();
        if (rand.uintLessThan(u8, 5) != 0) continue;
        cr.cur = try digest(r.v);
        cr.gen = r.v.generation();
        cr.sb_lba = fmt.SB_BLOCK[(r.v.generation() + 1) % 2] * (BS / r.d.sector);
        if (!try r.v.commitBegin(true)) continue;
        try expect(r.v.lettingIn());
        // What comes in now is the next commit's: up to 6 operations.
        // Blocks looked for from the start of the volume now and then,
        // where the ones this commit uses and the changes free are: none
        // of them may be handed out before it is on the medium.
        if (rand.boolean()) r.v.space.cursor = r.v.space.layout.dataStart();
        const before = r.ops;
        for (0..rand.uintLessThan(u8, 7)) |_| try r.step();
        let_in += r.ops - before;
        const flushed = r.v.commitFlush();
        r.v.commitEnd();
        try flushed;
        if (cr.failure) |e| return e;
        try compare(r.v, &r.m);
        // The medium has the commit as it began.
        cr.prev = cr.cur;
        cr.gen = r.v.generation();
        r.d.recording = false;
        try expectClean(r.d);
        {
            const copy = try r.d.copy();
            defer copy.deinit();
            const was = try openOn(copy);
            defer was.close();
            try expectEqual(cr.cur, try digest(was));
        }
        r.d.recording = crash;
        if (rand.uintLessThan(u8, 4) == 0) {
            // What came in is lost by a reopen: committed first.
            try commitAndCheck(&r, &cr, crash);
            r.v.close();
            r.v = try openOn(d);
            try r.reopened();
            try compare(r.v, &r.m);
        }
    }
    try commitAndCheck(&r, &cr, crash);
    if (crash) try expect(cr.newer > 0);
    return let_in;
}

test "myfs: changes let in while a commit flushes are the next commit's, and every crash state is the last commit or the one being made as it began (seeds 51 to 54, 160 operations each)" {
    var let_in: usize = 0;
    for (51..55) |seed| let_in += try randomRunFlights(seed, 1 << 20, 512, 160, true, seed % 2 == 0);
    try expect(let_in > 50);
}

test "myfs: the same without the crash sweep, longer and on a small volume, often full (seeds 55 to 57, 800 operations each)" {
    for (55..57) |seed| _ = try randomRunFlights(seed, 4 << 20, 4096, 800, false, true);
    _ = try randomRunFlights(57, 256 * BS, 512, 800, false, false);
}

test "myfs: a commit in two halves: the inodes it has stay changed until it is on the medium, those changed meanwhile are the next commit's, and the blocks it uses are not handed out before" {
    const d = try Disk.init(4 << 20, 512);
    defer d.deinit();
    const v = try makeOn(d);
    defer v.close();
    const dir = try v.mkdir(ROOT, "d", 0o755, 0, 0);
    const a = try v.create(dir, "a", .{});
    const b = try v.create(dir, "b", .{});
    var data: [3 * BS]u8 = undefined;
    @memset(&data, 'a');
    _ = try v.write(a, 0, &data);
    try v.commit();
    // `a` written again and `b` made: then the commit begins.
    @memset(&data, 'A');
    _ = try v.write(a, 0, &data);
    _ = try v.write(b, 0, "b, first");
    const x = try v.create(ROOT, "x", .{});
    _ = try v.write(x, 0, "x");
    // What is changed now is the next commit's: the one after the last.
    const gen0 = v.generation();
    try expectEqual(gen0 + 1, v.nextGeneration());
    try expect(try v.commitBegin(true));
    try expect(v.lettingIn() and !v.isChanged());
    // A change let in now is in the commit after this one.
    try expectEqual(gen0 + 2, v.nextGeneration());
    // Still changed: the commit that has them is not on the medium.
    try expect(v.changedSince(a) and v.changedSince(b) and v.changedSince(x));
    // Changes let in: `b` written again, `c` made, `a` removed (its blocks,
    // which the commit uses, freed), and new blocks written meanwhile.
    _ = try v.write(b, 0, "b, second");
    try v.unlink(dir, "a");
    const c = try v.create(dir, "c", .{});
    @memset(&data, 'c');
    // (Looked for from the start, where `a`'s first blocks were.)
    v.space.cursor = v.space.layout.dataStart();
    _ = try v.write(c, 0, &data);
    try expect(v.isChanged());
    // The blocks the commit uses are not handed out: what it wrote is
    // there whole on the device (`a`'s data among it), read below.
    const flushed = v.commitFlush();
    v.commitEnd();
    try flushed;
    try expect(!v.lettingIn());
    try expectEqual(gen0 + 1, v.generation());
    try expectEqual(gen0 + 2, v.nextGeneration());
    // On the medium now: `a` and `b` as the commit had them.
    try expect(v.changedSince(b) and v.changedSince(c) and v.changedSince(a));
    // `x`, in that commit and not changed since, is not (unless its bit
    // is one of those changed since).
    const shares = for ([_]u64{ a, b, c, dir }) |o| {
        if (myfs.volume.Touched.sameBit(x, o)) break true;
    } else false;
    try expect(!v.changedSince(x) or shares);
    {
        const copy = try d.copy();
        defer copy.deinit();
        try expectClean(copy);
        const was = try openOn(copy);
        defer was.close();
        try expect((try was.lookup(dir, "c")) == null);
        const ea = (try was.lookup(dir, "a")).?;
        var got: [3 * BS]u8 = undefined;
        try expectEqual(@as(usize, 3 * BS), try was.read(ea.ino, 0, &got));
        for (got) |byte| try expectEqual(@as(u8, 'A'), byte);
        const eb = (try was.lookup(dir, "b")).?;
        try expectEqual(@as(usize, 8), try was.read(eb.ino, 0, &got));
        try expectEqualStrings("b, first", got[0..8]);
    }
    try v.commit();
    try expect(!v.changedSince(b) and !v.changedSince(c) and !v.changedSince(dir));
    try expectClean(d);
    const again = try openOn(d);
    defer again.close();
    try expect((try again.lookup(dir, "a")) == null);
    try expect((try again.lookup(dir, "c")) != null);
    // Without letting in, nothing comes in: the commit is as before.
    _ = try v.create(dir, "e", .{});
    try expect(try v.commitBegin(false));
    try expect(!v.lettingIn() and v.changedSince(dir));
    const f2 = v.commitFlush();
    v.commitEnd();
    try f2;
    try expect(!v.changedSince(dir) and !v.isChanged());
}

test "myfs: of a tree larger than is kept in memory, the nodes used lately stay: a few names looked up again and again read nothing" {
    const d = try Disk.init(64 << 20, 512);
    defer d.deinit();
    {
        const v = try makeOn(d);
        defer v.close();
        const dir = try v.mkdir(ROOT, "many", 0o755, 0, 0);
        var name: [24]u8 = undefined;
        for (0..40_000) |i| {
            _ = try v.create(dir, try std.fmt.bufPrint(&name, "file-{d:0>6}", .{i}), .{});
            if (i % 2000 == 1999) try v.commit();
        }
        try v.commit();
    }
    const v = try openOn(d);
    defer v.close();
    const dir = (try v.lookup(ROOT, "many")).?.ino;
    var name: [24]u8 = undefined;
    // Every name once: more nodes than are kept go through memory, and
    // not many more than that are there at any time.
    var most: usize = 0;
    for (0..40_000) |i| {
        try expect((try v.lookup(dir, try std.fmt.bufPrint(&name, "file-{d:0>6}", .{i}))) != null);
        most = @max(most, v.tree.loaded);
    }
    try expect(v.tree.loads > 2 * myfs.tree.KEEP_NODES);
    try expect(most <= 2 * myfs.tree.KEEP_NODES);
    // Thirty names, two hundred times each, with a stranger now and then:
    // after the first round the thirty are in memory and stay there (all
    // of the tree's clean nodes used to go whenever there were too many,
    // and every lookup read its path again).
    for (0..30) |k| _ = try v.lookup(dir, try std.fmt.bufPrint(&name, "file-{d:0>6}", .{k * 1319}));
    const before = v.tree.loads;
    var strangers: u64 = 0;
    for (0..200) |round| {
        for (0..30) |k| try expect((try v.lookup(dir, try std.fmt.bufPrint(&name, "file-{d:0>6}", .{k * 1319}))) != null);
        if (round % 10 == 0) {
            _ = try v.lookup(dir, try std.fmt.bufPrint(&name, "file-{d:0>6}", .{round * 53 + 11}));
            strangers += 1;
        }
    }
    // (A stranger reads its own path: a few nodes each, no more.)
    try expect(v.tree.loads - before <= strangers * 4);
}

test "myfs: an inode changed since the last commit is said to be, by every change of it; one that is not, after a commit, is not" {
    // What an `fsync` that commits nothing relies on (`changedSince`).
    const d = try Disk.init(4 << 20, 512);
    defer d.deinit();
    const v = try makeOn(d);
    defer v.close();
    const dir = try v.mkdir(ROOT, "d", 0o755, 0, 0);
    const a = try v.create(dir, "a", .{});
    const b = try v.create(dir, "b", .{});
    _ = try v.write(a, 0, "data of a");
    _ = try v.write(b, 0, "data of b");
    try expect(v.changedSince(a) and v.changedSince(b) and v.changedSince(dir));
    try v.commit();
    try expect(!v.changedSince(a) and !v.changedSince(b) and !v.changedSince(dir) and !v.changedSince(ROOT));
    // A rename changes the inode renamed and the directory, not `b`.
    try v.rename(dir, "a", dir, "a2");
    try expect(v.changedSince(a) and v.changedSince(dir));
    try expect(!v.changedSince(b) or myfs.volume.Touched.sameBit(a, b) or myfs.volume.Touched.sameBit(dir, b));
    try v.commit();
    // Each kind of change of `b`: its data, its size, its attributes,
    // a name more, a name less.
    const changes = [_]*const fn (*Volume, u64, u64) anyerror!void{
        struct {
            fn f(w: *Volume, _: u64, i: u64) anyerror!void {
                _ = try w.write(i, 4, "!");
            }
        }.f,
        struct {
            fn f(w: *Volume, _: u64, i: u64) anyerror!void {
                try w.truncate(i, 2);
            }
        }.f,
        struct {
            fn f(w: *Volume, _: u64, i: u64) anyerror!void {
                try w.setAttr(i, .{ .mode = 0o600 });
            }
        }.f,
        struct {
            fn f(w: *Volume, p: u64, i: u64) anyerror!void {
                try w.link(i, p, "b-too");
            }
        }.f,
        struct {
            fn f(w: *Volume, p: u64, _: u64) anyerror!void {
                try w.unlink(p, "b-too");
            }
        }.f,
    };
    for (changes) |change| {
        try expect(!v.changedSince(b));
        try change(v, dir, b);
        try expect(v.changedSince(b));
        try v.commit();
    }
    // Its last name gone, it is changed (freed).
    try v.unlink(dir, "b");
    try expect(v.changedSince(b));
}

test "myfs: an inode number is never given again: not one freed by rmdir or unlink, not after a commit and a reopen" {
    // What `vfs.Fs.root` promises of a handle (myfsfs's are inode
    // numbers): for as long as the volume is mounted it names the same
    // thing, or nothing.
    const d = try Disk.init(4 << 20, 512);
    defer d.deinit();
    var highest: u64 = 0;
    {
        const v = try makeOn(d);
        defer v.close();
        var name: [16]u8 = undefined;
        for (0..200) |i| {
            // A directory, a file and a link made and taken away: every
            // number given is above every number given before.
            const dir = try v.mkdir(ROOT, try std.fmt.bufPrint(&name, "d{d}", .{i % 3}), 0o755, 0, 0);
            try expect(dir > highest);
            const file = try v.create(dir, "f", .{});
            try expect(file > dir);
            const link = try v.symlink(dir, "l", "f", 0, 0);
            try expect(link > file);
            highest = link;
            try v.unlink(dir, "l");
            try v.unlink(dir, "f");
            try v.rmdir(ROOT, name[0..2]);
            // A directory that went is nothing by its number: nothing is
            // found or made in it.
            try expectError(error.NotFound, v.lookup(dir, "f"));
            try expectError(error.NotFound, v.create(dir, "g", .{}));
            if (i % 50 == 49) try v.commit();
        }
        try v.commit();
    }
    // Mounted again, the numbers go on from where they were.
    const v = try openOn(d);
    defer v.close();
    try expect(try v.mkdir(ROOT, "again", 0o755, 0, 0) > highest);
}

test "myfs: random operations match the model, across commits and reopens (seeds 1 to 6, 400 operations each)" {
    for (1..7) |seed| try randomRun(seed, 4 << 20, if (seed % 2 == 0) 4096 else 512, 400, false);
}

test "myfs: random operations on a small volume, often full (seed 99, 600 operations)" {
    try randomRun(99, 256 * BS, 512, 600, false);
}

test "myfs: every crash state of every commit is the last commit or the new one (seeds 11 to 13, 120 operations each)" {
    for (11..14) |seed| try randomRun(seed, 1 << 20, 512, 120, true);
}

test "myfs: on a disk with Force Unit Access, a commit is one flush and the superblock written with it, and every crash state is still the last commit or the new one (seeds 41 to 43, 120 operations each)" {
    for (41..44) |seed| _ = try randomRunOn(seed, 1 << 20, 512, 120, true, seed == 43, true);
    // One commit counted: its tree, a flush, its superblock with Force
    // Unit Access, and no second flush.
    const d = try Disk.init(1 << 20, 512);
    defer d.deinit();
    d.fua = true;
    const v = try makeOn(d);
    defer v.close();
    _ = try v.mkdir(ROOT, "a", 0o755, 0, 0);
    const flushes = d.flushes;
    const fua = d.fua_writes;
    try v.commit();
    try expectEqual(flushes + 1, d.flushes);
    try expectEqual(fua + 1, d.fua_writes);
    // Without it: two flushes, as before.
    const p = try Disk.init(1 << 20, 512);
    defer p.deinit();
    const w = try makeOn(p);
    defer w.close();
    _ = try w.mkdir(ROOT, "a", 0o755, 0, 0);
    const before = p.flushes;
    try w.commit();
    try expectEqual(before + 2, p.flushes);
    try expectEqual(0, p.fua_writes);
}

test "myfs: whiteouts, opaque directories and files with no name among random operations match the model, across commits and reopens (seeds 31 to 34, 400 operations each)" {
    var done: [5]usize = @splat(0);
    for (31..35) |seed| {
        const d = try randomRunWith(seed, 4 << 20, if (seed % 2 == 0) 4096 else 512, 400, false, true);
        for (&done, d) |*t, n| t.* += n;
    }
    // Each of them, done whole, more than once.
    for (done) |n| try expect(n >= 3);
}

test "myfs: the same on a small volume, often full (seed 98, 600 operations)" {
    _ = try randomRunWith(98, 256 * BS, 512, 600, false, true);
}

test "myfs: the same, every crash state of every commit the last commit or the new one (seeds 21 and 22, 120 operations each)" {
    var done: [5]usize = @splat(0);
    for (21..23) |seed| {
        const d = try randomRunWith(seed, 1 << 20, 512, 120, true, true);
        for (&done, d) |*t, n| t.* += n;
    }
    // Each of them in a commit swept for crash states.
    for (done) |n| try expect(n >= 1);
}

/// The incompatible features of the newest superblock on `d`.
fn incompatOf(d: *Disk) !u64 {
    const dev = d.device();
    var buf: [BS]u8 = undefined;
    return (try Volume.newestSuperblock(&dev, &buf)).incompat;
}

test "myfs: whiteouts, opaque directories and files with no name, each one operation; the feature set by the first, and not before" {
    const d = try Disk.init(2 << 20, 512);
    defer d.deinit();
    var v = try makeOn(d);
    var open = true;
    defer if (open) v.close();
    const a = try v.create(ROOT, "a", .{});
    _ = try v.write(a, 0, "the image's a");
    const dir = try v.mkdir(ROOT, "d", 0o755, 0, 0);
    _ = try v.create(dir, "x", .{});
    try v.commit();
    // Nothing of a layer yet: the feature is not set, and code that does
    // not know it opens the volume.
    try expectEqual(@as(u64, 0), try incompatOf(d));

    // A whiteout over a file: the file goes; the name shows as a character
    // device with no inode, and nothing is under it.
    try v.whiteout(ROOT, "a");
    const w = (try v.lookup(ROOT, "a")).?;
    try expect(w.whiteout);
    try expectEqual(FileType.char_device, w.type);
    try expectEqual(@as(u64, 0), w.ino);
    try expectError(error.NotFound, v.stat(a));
    try expectEqual(@as(u64, 0), try v.resolve("/a"));
    try expectError(error.NotDirectory, v.resolve("/a/b"));
    try expectError(error.NotDirectory, v.create(0, "b", .{}));
    try v.whiteout(ROOT, "a"); // over a whiteout: nothing changes
    try v.commit();
    try expectEqual(fmt.INCOMPAT_WHITEOUTS, try incompatOf(d));
    try expectClean(d);

    // A directory of whiteouts only: `rmdir` finds it not empty (they are
    // entries, devices to a program); `rmdirWhiteout` takes it with them.
    try v.whiteout(dir, "x");
    try v.whiteout(dir, "y");
    try expectEqual(@as(u64, 2), (try v.stat(dir)).size);
    try expectError(error.NotEmpty, v.rmdir(ROOT, "d"));
    try expectError(error.NotDirectory, v.rmdirWhiteout(ROOT, "a"));
    try v.rmdirWhiteout(ROOT, "d");
    try expect((try v.lookup(ROOT, "d")).?.whiteout);
    try expectError(error.NotFound, v.stat(dir));

    // An opaque directory over the whiteout; a plain one is not opaque.
    const od = try v.mkdirOpaque(ROOT, "d", 0o700, 1, 2);
    try expect((try v.stat(od)).isOpaque());
    try expectError(error.Exists, v.mkdirOpaque(ROOT, "d", 0o700, 1, 2));
    const plain = try v.mkdir(od, "plain", 0o755, 0, 0);
    try expect(!(try v.stat(plain)).isOpaque());

    // A rename leaving a whiteout at the old name.
    const b = try v.create(ROOT, "b", .{});
    const root_size = (try v.stat(ROOT)).size;
    try v.renameWhiteout(ROOT, "b", od, "b");
    try expect((try v.lookup(ROOT, "b")).?.whiteout);
    try expectEqual(b, (try v.lookup(od, "b")).?.ino);
    try expectEqual(root_size, (try v.stat(ROOT)).size);

    // A file with no name, written, committed (on the orphan list, as
    // the check says), then linked over a whiteout with a whiteout put at
    // another name in the same operation.
    const u = try v.createUnnamed(0o640, 5, 6);
    try expect(try v.isOrphan(u));
    _ = try v.write(u, 0, "copied up");
    try v.commit();
    try expectClean(d);
    try expectEqual(@as(u64, 1), (try report(d)).orphans);
    try v.linkUnnamed(u, ROOT, "a", .{ .whiteout_at = .{ .dir = od, .name = "b" } });
    try expectEqual(u, (try v.lookup(ROOT, "a")).?.ino);
    try expect((try v.lookup(od, "b")).?.whiteout);
    try expectError(error.NotFound, v.stat(b));
    try expect(!try v.isOrphan(u));
    const ui = try v.stat(u);
    try expectEqual(@as(u32, 1), ui.nlink);
    try expectEqual(@as(u32, 0o100640), ui.mode);
    try expectEqual(@as(u32, 5), ui.uid);
    var buf: [16]u8 = undefined;
    try expectEqualStrings("copied up", buf[0..try v.read(u, 0, &buf)]);
    // Named: not again; and never over a name that is not a whiteout, nor
    // with the whiteout at the same name, nor over the directory linked into.
    try expectError(error.Invalid, v.linkUnnamed(u, ROOT, "c", .{}));
    const other = try v.createUnnamed(0o600, 0, 0);
    try expectError(error.Exists, v.linkUnnamed(other, ROOT, "a", .{}));
    try expectError(error.Invalid, v.linkUnnamed(other, ROOT, "n", .{ .whiteout_at = .{ .dir = ROOT, .name = "n" } }));
    const e = try v.mkdir(ROOT, "e", 0o755, 0, 0);
    try expectError(error.Invalid, v.linkUnnamed(other, e, "n", .{ .whiteout_at = .{ .dir = ROOT, .name = "e" } }));
    try expectError(error.NotEmpty, v.whiteout(ROOT, "d"));
    // A hard link is not how a nameless file gets its name.
    try expectError(error.Invalid, v.link(other, ROOT, "n"));

    // What the ordinary operations do with a whiteout: listed as a
    // character device, removed by `unlink`, replaced by what is made or
    // renamed over it.
    var cookie: u64 = 0;
    var name: [fmt.NAME_MAX]u8 = undefined;
    var whiteouts: usize = 0;
    while (try v.readDir(ROOT, &cookie, &name)) |x| {
        if (!x.whiteout) continue;
        whiteouts += 1;
        try expectEqual(FileType.char_device, x.type);
        try expectEqual(@as(u64, 0), x.ino);
    }
    try expectEqual(@as(usize, 1), whiteouts); // "b"
    const size = (try v.stat(ROOT)).size;
    try v.unlink(ROOT, "b");
    try expectEqual(size - 1, (try v.stat(ROOT)).size);
    try v.whiteout(ROOT, "f");
    try v.whiteout(ROOT, "g");
    try v.whiteout(ROOT, "h");
    try v.whiteout(ROOT, "s");
    try v.whiteout(ROOT, "m");
    const size2 = (try v.stat(ROOT)).size;
    _ = try v.create(ROOT, "f", .{});
    _ = try v.mkdir(ROOT, "g", 0o755, 0, 0);
    try v.link(u, ROOT, "h");
    _ = try v.symlink(ROOT, "s", "a", 0, 0);
    try v.rename(ROOT, "f", ROOT, "m");
    try expectEqual(size2 - 1, (try v.stat(ROOT)).size); // "f" moved onto "m"
    try expect(!(try v.lookup(ROOT, "g")).?.whiteout);
    try expect(!(try v.stat((try v.lookup(ROOT, "g")).?.ino)).isOpaque());
    try expectEqual(u, (try v.lookup(ROOT, "h")).?.ino);
    try expectError(error.NotFound, v.link(0, ROOT, "z"));
    // A directory renamed onto a whiteout, and a whiteout renamed.
    try v.whiteout(ROOT, "k");
    try v.rename(ROOT, "g", ROOT, "k");
    try v.whiteout(ROOT, "q");
    try v.rename(ROOT, "q", ROOT, "q2");
    try expect((try v.lookup(ROOT, "q2")).?.whiteout);
    try expectEqual(@as(?myfs.volume.Entry, null), try v.lookup(ROOT, "q"));
    try v.commit();
    try expectClean(d);
    const r = try report(d);
    try expectEqual(@as(u64, 1), r.opaque_dirs);
    try expectEqual(@as(u64, 2), r.whiteouts); // "d/b", "q2"
    try expectEqual(@as(u64, 1), r.orphans); // other

    // Opened again: all of it as it was, and the file never named freed.
    v.close();
    open = false;
    v = try openOn(d);
    open = true;
    try expectError(error.NotFound, v.stat(other));
    try expect((try v.stat(od)).isOpaque());
    try expect((try v.lookup(od, "b")).?.whiteout);
    try expectEqual(u, (try v.lookup(ROOT, "h")).?.ino);
    try expectClean(d);
}

test "myfs: where a file's blocks lie: one piece for a file written in one go, a piece a block for one written in turns with another" {
    const d = try Disk.init(8 << 20, 512);
    defer d.deinit();
    const v = try makeOn(d);
    defer v.close();
    const a = try v.create(ROOT, "a", .{});
    const b = try v.create(ROOT, "b", .{});
    const filled: [myfs.BLOCK]u8 = @splat(7);
    for (0..40) |i| {
        _ = try v.write(a, i * myfs.BLOCK, &filled);
        _ = try v.write(b, i * myfs.BLOCK, &filled);
    }
    const c = try v.create(ROOT, "c", .{});
    for (0..200) |i| _ = try v.write(c, i * myfs.BLOCK, &filled);
    // In one go: one piece, through its extents (64 blocks each), as
    // much of it as is asked for.
    const whole = (try v.pieceOf(c, 0, 150)).?;
    try expectEqual(@as(u64, 150), whole.count);
    const rest = (try v.pieceOf(c, 100, 500)).?;
    try expectEqual(@as(u64, 100), rest.count);
    try expectEqual(whole.start + 100, rest.start);
    // In turns: every other block of the volume, a piece each.
    const first = (try v.pieceOf(a, 0, 40)).?;
    const second = (try v.pieceOf(a, 1, 40)).?;
    try expectEqual(@as(u64, 1), first.count);
    try expectEqual(@as(u64, 1), second.count);
    try expectEqual(first.start + 2, second.start);
    // Past the file's last block, and with nothing asked for: nothing.
    try expectEqual(@as(?myfs.Volume.Piece, null), try v.pieceOf(a, 40, 8));
    try expectEqual(@as(?myfs.Volume.Piece, null), try v.pieceOf(a, 0, 0));
    // The same after a commit and with the volume opened again.
    try v.commit();
    try expectEqual(whole, (try v.pieceOf(c, 0, 150)).?);
}

// Readers in parallel (`Volume.shared_readers`: the kernel's locking,
// `docs/locking.md`, "The locks of a myfs volume")

/// The kernel's two locks, spinning: one change at a time (`change`), and
/// the tree shared by readers and the commit, a change's alone (`tree`;
/// a writer waiting keeps new readers out).
const HostLocks = struct {
    change: std.atomic.Value(bool) = .init(false),
    tree: std.atomic.Value(i32) = .init(0),
    writer_waits: std.atomic.Value(bool) = .init(false),

    fn changeBegin(l: *HostLocks) void {
        while (l.change.swap(true, .acquire)) std.atomic.spinLoopHint();
        l.writer_waits.store(true, .release);
        while (l.tree.cmpxchgWeak(0, -1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        l.writer_waits.store(false, .release);
    }
    fn changeEnd(l: *HostLocks) void {
        l.tree.store(0, .release);
        l.change.store(false, .release);
    }
    fn readBegin(l: *HostLocks) void {
        while (true) {
            if (l.writer_waits.load(.acquire)) {
                std.atomic.spinLoopHint();
                continue;
            }
            const s = l.tree.load(.acquire);
            if (s >= 0 and l.tree.cmpxchgWeak(s, s + 1, .acquire, .monotonic) == null) return;
            std.atomic.spinLoopHint();
        }
    }
    fn readEnd(l: *HostLocks) void {
        _ = l.tree.fetchSub(1, .release);
    }
};

const SHARED_KEPT = 1500;

/// The bytes of file `i`'s block `b` in the test below.
fn keptByte(i: usize, b: usize) u8 {
    return @truncate(i *% 31 +% b *% 7 +% 1);
}

const SharedReader = struct {
    vol: *Volume,
    locks: *HostLocks,
    dir: u64,
    seed: u64,
    stop: *std.atomic.Value(bool),
    wrong: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),

    fn run(s: *SharedReader) void {
        var r = std.Random.DefaultPrng.init(s.seed);
        var nb: [24]u8 = undefined;
        const buf = gpa.create([BS]u8) catch return;
        defer gpa.destroy(buf);
        const hint = gpa.create(myfs.volume.ExtentHint) catch return;
        defer gpa.destroy(hint);
        hint.* = .{};
        var rounds: usize = 0;
        while (!s.stop.load(.acquire) or rounds < 2000) : (rounds += 1) {
            const i = r.random().uintLessThan(usize, SHARED_KEPT);
            const b = r.random().uintLessThan(usize, 2);
            s.locks.readBegin();
            s.one(i, b, buf, hint, r.random().boolean(), r.random().uintLessThan(u64, 1 << 40), &nb);
            s.locks.readEnd();
            if (s.vol.wantsTrim()) {
                s.locks.changeBegin();
                s.vol.trim();
                s.locks.changeEnd();
            }
        }
    }

    fn one(s: *SharedReader, i: usize, b: usize, buf: *[BS]u8, hint: *myfs.volume.ExtentHint, quiet: bool, cookie_in: u64, nb: *[24]u8) void {
        const name = std.fmt.bufPrint(nb, "k{d:0>5}", .{i}) catch unreachable;
        const found = s.vol.lookup(s.dir, name) catch {
            _ = s.failed.fetchAdd(1, .monotonic);
            return;
        };
        const e = found orelse {
            _ = s.wrong.fetchAdd(1, .monotonic);
            return;
        };
        var inode: myfs.Inode = undefined;
        s.vol.statInto(e.ino, &inode) catch {
            _ = s.failed.fetchAdd(1, .monotonic);
            return;
        };
        if (inode.size != 2 * BS) _ = s.wrong.fetchAdd(1, .monotonic);
        const at = s.vol.readBlockOfFile(e.ino, b, buf, hint, quiet) catch {
            _ = s.failed.fetchAdd(1, .monotonic);
            return;
        };
        if (at == null) _ = s.wrong.fetchAdd(1, .monotonic);
        for (buf) |c| if (c != keptByte(i, b)) {
            _ = s.wrong.fetchAdd(1, .monotonic);
            break;
        };
        var cookie = cookie_in;
        var dn: [fmt.NAME_MAX]u8 = undefined;
        _ = s.vol.readDir(s.dir, &cookie, &dn) catch {
            _ = s.failed.fetchAdd(1, .monotonic);
        };
    }
};

test "myfs: readers in parallel with each other, with changes and with commits: what they find is whole" {
    const d = try Disk.init(32 << 20, 4096);
    defer d.deinit();
    const v = try makeOn(d);
    defer v.close();
    const kept = try v.mkdir(ROOT, "kept", 0o755, 0, 0);
    const churn = try v.mkdir(ROOT, "churn", 0o755, 0, 0);
    var name: [24]u8 = undefined;
    var data: [2 * BS]u8 = undefined;
    for (0..SHARED_KEPT) |i| {
        const ino = try v.create(kept, try std.fmt.bufPrint(&name, "k{d:0>5}", .{i}), .{});
        for (0..2) |b| @memset(data[b * BS ..][0..BS], keptByte(i, b));
        _ = try v.write(ino, 0, &data);
    }
    try v.commit();
    v.shareReaders();
    // Nothing of the tree in memory: the readers read it in, at once.
    v.tree.dropClean();

    var locks: HostLocks = .{};
    var stop: std.atomic.Value(bool) = .init(false);
    var readers: [3]SharedReader = undefined;
    var threads: [3]std.Thread = undefined;
    for (&readers, &threads, 0..) |*s, *t, k| {
        s.* = .{ .vol = v, .locks = &locks, .dir = kept, .seed = k + 1, .stop = &stop };
        t.* = try std.Thread.spawn(.{}, SharedReader.run, .{s});
    }
    // The writer: files made and removed beside them, and a commit now
    // and then, which the readers go on beside (it holds the tree shared).
    var r = std.Random.DefaultPrng.init(77);
    var live: [64]bool = @splat(false);
    var result: anyerror!void = {};
    for (0..3000) |n| {
        const slot = r.random().uintLessThan(usize, live.len);
        const nm = try std.fmt.bufPrint(&name, "c{d:0>3}", .{slot});
        locks.changeBegin();
        const changed = if (live[slot]) v.unlink(churn, nm) else if (v.create(churn, nm, .{})) |_| {} else |e| e;
        locks.changeEnd();
        changed catch |e| {
            result = e;
            break;
        };
        live[slot] = !live[slot];
        if (n % 100 == 99) {
            while (locks.change.swap(true, .acquire)) std.atomic.spinLoopHint();
            locks.readBegin();
            const c = v.commit();
            locks.readEnd();
            locks.change.store(false, .release);
            c catch |e| {
                result = e;
                break;
            };
        }
    }
    stop.store(true, .release);
    for (threads) |t| t.join();
    try result;
    for (&readers) |*s| {
        try expectEqual(@as(usize, 0), s.wrong.load(.acquire));
        try expectEqual(@as(usize, 0), s.failed.load(.acquire));
    }
    try v.commit();
    try expectClean(d);
    // And the same volume opened again has what was kept.
    const again = try openOn(d);
    defer again.close();
    try expect((try again.lookup(kept, "k01499")) != null);
}

test "myfs: a chown's new owner and the set-ID bits it clears are one change of the inode (every mode; a file, a FIFO, a device node, a socket; a directory keeps them)" {
    const d = try Disk.init(4 << 20, 512);
    defer d.deinit();
    const v = try makeOn(d);
    defer v.close();
    const dir = try v.mkdir(ROOT, "d", 0o755, 0, 0);
    const inos = [_]u64{
        try v.create(dir, "file", .{}),
        try v.create(dir, "fifo", .{ .type = .fifo }),
        try v.create(dir, "tty", .{ .type = .char_device, .rdev = 0x0405 }),
        try v.create(dir, "sock", .{ .type = .socket }),
        dir,
    };
    for (inos) |ino| {
        const kind = (try v.stat(ino)).mode & fmt.S_IFMT;
        var mode: u32 = 0;
        while (mode < 0o10000) : (mode += 1) {
            try v.setAttr(ino, .{ .mode = mode, .uid = 0, .gid = 0 });
            try v.setAttr(ino, .{ .uid = 1000, .gid = 100, .clear_setid = true });
            const i = try v.stat(ino);
            try expect(i.uid == 1000 and i.gid == 100);
            var kept = mode;
            if (ino != dir) {
                kept &= ~@as(u32, 0o4000);
                if (mode & 0o2010 == 0o2010) kept &= ~@as(u32, 0o2000);
            }
            try expectEqual(kept, i.mode & 0o7777);
            // The type stays.
            try expectEqual(kind, i.mode & fmt.S_IFMT);
        }
    }
    // Without `clear_setid` (a copy-up's owner, `lchown` of what keeps
    // them), they stay.
    try v.setAttr(inos[0], .{ .mode = 0o6755 });
    try v.setAttr(inos[0], .{ .uid = 5, .gid = 5 });
    try expectEqual(@as(u32, 0o6755), (try v.stat(inos[0])).mode & 0o7777);
}

// The kernel's cache of inodes (`myfs.icache`)

const Icache = myfs.icache.Icache;

test "myfs: the inode cache is a slot for every 16 pages of memory, for all volumes together, from 1024 to 65536" {
    const slotsFor = myfs.icache.slotsFor;
    try expectEqual(@as(usize, 120), @sizeOf(myfs.icache.Slot));
    const mib = (1 << 20) / 4096;
    try expectEqual(@as(usize, 4096), slotsFor(256 * mib)); // 480 KiB
    try expectEqual(@as(usize, 16384), slotsFor(1024 * mib)); // 1.875 MiB
    try expectEqual(@as(usize, 65536), slotsFor(4096 * mib)); // 7.5 MiB, the most
    try expectEqual(@as(usize, 65536), slotsFor(16384 * mib));
    try expectEqual(@as(usize, myfs.icache.MOST_SLOTS), slotsFor(1 << 30));
    // Rounded up to a power of two: just below 1 GiB is 1 GiB's, just
    // past it twice that.
    try expectEqual(@as(usize, 16384), slotsFor(1024 * mib - 300));
    try expectEqual(@as(usize, 32768), slotsFor(1100 * mib));
    // The floor, however little memory.
    try expectEqual(@as(usize, myfs.icache.FEWEST_SLOTS), slotsFor(1));
    try expectEqual(@as(usize, 1024), slotsFor(16 * mib));
    // Always a power of two (the slot is found by a mask), within the
    // bounds, never fewer with more memory, and never above a slot for
    // every 8 pages past the floor.
    var last: usize = 0;
    var pages: usize = 1;
    while (pages <= 1 << 26) : (pages = pages * 3 / 2 + 1) {
        const n = slotsFor(pages);
        try expect(std.math.isPowerOfTwo(n));
        try expect(n >= myfs.icache.FEWEST_SLOTS and n <= myfs.icache.MOST_SLOTS);
        try expect(n >= last);
        try expect(n == myfs.icache.FEWEST_SLOTS or n <= pages / 8);
        last = n;
    }
}

test "myfs: the inode cache is one for every volume: two volumes share its slots and keep their inodes apart" {
    var c = try Icache.init(gpa, myfs.icache.slotsFor(1 << 18));
    defer c.deinit(gpa);
    const n = c.slots.len;
    const a = c.newVolume();
    const b = c.newVolume();
    try expect(a.id != b.id and a.id != 0 and b.id != 0 and a.start != b.start);
    var ia: myfs.Inode = .{ .mode = 0o100644, .nlink = 1, .size = 11 };
    var ib: myfs.Inode = .{ .mode = 0o040755, .nlink = 2, .size = 22, .parent = 1 };
    // The same inode number in each: each finds its own.
    for (2..200) |ino| {
        ia.size = ino;
        ib.size = ino * 2;
        c.put(a, ino, &ia, false);
        c.put(b, ino, &ib, true);
    }
    var out: myfs.Inode = undefined;
    var found_a: usize = 0;
    var found_b: usize = 0;
    for (2..200) |ino| {
        if (c.get(a, ino, &out)) {
            try expectEqual(@as(u64, ino), out.size);
            try expectEqual(@as(u32, 0o100644), out.mode);
            found_a += 1;
        }
        if (c.get(b, ino, &out)) {
            try expectEqual(@as(u64, ino * 2), out.size);
            try expectEqual(@as(u32, 0o040755), out.mode);
            found_b += 1;
        }
    }
    // The volumes' numbers set them apart in the table: neither pushed
    // the other out (198 each in 16384 slots).
    try expectEqual(@as(usize, 198), found_a);
    try expectEqual(@as(usize, 198), found_b);
    try expectEqual(n, c.slots.len);
    // A volume that goes leaves nothing behind, and the other keeps all.
    c.forget(a);
    try expectEqual(@as(usize, 0), c.countOf(a));
    try expectEqual(@as(usize, 198), c.countOf(b));
    for (2..200) |ino| {
        try expect(!c.get(a, ino, &out));
        try expect(c.get(b, ino, &out));
    }
    // An inode removed is not found again; one of another volume with
    // the same number stays.
    const d = c.newVolume();
    c.put(d, 7, &ia, true);
    c.put(b, 7, null, true);
    try expect(!c.get(b, 7, &out));
    try expect(c.get(d, 7, &out));
}

/// A volume's inodes as the kernel reads them (`myfsfs.inodeOf`): from
/// the cache, else from the tree, and then kept; the volume tells the
/// cache of every inode it writes or removes.
const Cached = struct {
    c: *Icache,
    vol: myfs.icache.Vol,
    v: *Volume,
    hits: usize = 0,
    misses: usize = 0,

    fn changed(ctx: *anyopaque, ino: u64, inode: ?*const myfs.Inode) void {
        const s: *Cached = @ptrCast(@alignCast(ctx));
        s.c.put(s.vol, ino, inode, true);
    }

    fn hook(s: *Cached) void {
        s.v.inode_hook = .{ .ctx = s, .changed = changed };
    }

    fn inodeOf(s: *Cached, ino: u64, out: *myfs.Inode) !void {
        if (s.c.get(s.vol, ino, out)) {
            s.hits += 1;
            return;
        }
        s.misses += 1;
        try s.v.statInto(ino, out);
        s.c.put(s.vol, ino, out, false);
    }
};

fn sameInode(a: *const myfs.Inode, b: *const myfs.Inode) !void {
    var x: [myfs.Inode.SIZE]u8 = undefined;
    var y: [myfs.Inode.SIZE]u8 = undefined;
    a.encode(&x);
    b.encode(&y);
    try expectEqualSlices(u8, &x, &y);
}

test "myfs: a volume with more files than the inode cache holds reads every one right after they push one another out" {
    const d = try Disk.init(32 << 20, 512);
    defer d.deinit();
    // 1024 slots (the floor), shared with a second volume's inodes, for
    // 3000 files.
    var c = try Icache.init(gpa, myfs.icache.slotsFor(1));
    defer c.deinit(gpa);
    try expectEqual(@as(usize, 1024), c.slots.len);
    const other = c.newVolume();
    const FILES = 3000;
    var inos: [FILES]u64 = undefined;
    {
        const v = try makeOn(d);
        defer v.close();
        var s: Cached = .{ .c = &c, .vol = c.newVolume(), .v = v };
        s.hook();
        const dir = try v.mkdir(ROOT, "many", 0o755, 0, 0);
        var name: [24]u8 = undefined;
        for (&inos, 0..) |*ino, i| {
            ino.* = try v.create(dir, try std.fmt.bufPrint(&name, "f{d}", .{i}), .{ .mode = @intCast(0o600 + i % 64), .uid = @intCast(i), .gid = @intCast(i / 3) });
            try v.truncate(ino.*, i * 7);
            // The other volume's inodes into the same slots now and then.
            if (i % 5 == 0) c.put(other, ino.*, &.{ .mode = 0o100000, .nlink = 9, .size = 1 << 40 }, true);
        }
        try v.commit();
        c.forget(s.vol);
    }
    const v = try openOn(d);
    defer v.close();
    var s: Cached = .{ .c = &c, .vol = c.newVolume(), .v = v };
    s.hook();
    var got: myfs.Inode = undefined;
    var want: myfs.Inode = undefined;
    // Every file, three times, in turn and in an order that sends each to
    // a slot another just took: each as the tree has it.
    for (0..3) |round| {
        for (0..FILES) |k| {
            const i = if (round == 1) (k * 37) % FILES else if (round == 2) FILES - 1 - k else k;
            try s.inodeOf(inos[i], &got);
            try v.statInto(inos[i], &want);
            try sameInode(&got, &want);
            try expectEqual(@as(u64, i * 7), got.size);
            try expectEqual(@as(u32, @intCast(i)), got.uid);
            try expectEqual(@as(u32, @intCast(0o100000 | (0o600 + i % 64))), got.mode);
            // Read again at once: from the cache, the same.
            const hits = s.hits;
            try s.inodeOf(inos[i], &got);
            try expectEqual(hits + 1, s.hits);
            try sameInode(&got, &want);
        }
    }
    // Most were pushed out before they were read again, and read from
    // the tree.
    try expect(s.misses > 2 * FILES);
    try expect(s.hits >= 3 * FILES);
    try expect(c.countOf(s.vol) <= c.slots.len);
    // Changed after they were pushed out, and while in the cache: each
    // read is the change.
    for (0..FILES) |i| {
        if (i % 3 == 0) try v.truncate(inos[i], i * 11);
        if (i % 7 == 0) try v.setAttr(inos[i], .{ .mode = 0o640 });
    }
    for (0..FILES) |i| {
        try s.inodeOf(inos[i], &got);
        try v.statInto(inos[i], &want);
        try sameInode(&got, &want);
        if (i % 3 == 0) try expectEqual(@as(u64, i * 11), got.size);
        if (i % 7 == 0) try expectEqual(@as(u32, 0o640), got.mode & 0o7777);
    }
    // Removed: not found in the cache, nor in the tree.
    const dir = (try v.lookup(ROOT, "many")).?.ino;
    var name: [24]u8 = undefined;
    for (0..FILES) |i| {
        if (i % 2 == 0) try v.unlink(dir, try std.fmt.bufPrint(&name, "f{d}", .{i}));
    }
    for (0..FILES) |i| {
        if (i % 2 == 0) {
            try expect(!c.get(s.vol, inos[i], &got));
            try expectError(error.NotFound, s.inodeOf(inos[i], &got));
        } else {
            try s.inodeOf(inos[i], &got);
            try v.statInto(inos[i], &want);
            try sameInode(&got, &want);
        }
    }
    // The other volume's inodes that are still there are its own.
    for (inos) |ino| {
        if (c.get(other, ino, &got)) try expectEqual(@as(u64, 1 << 40), got.size);
    }
}
