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

// ---------------------------------------------------------------------------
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
    writes: usize = 0,
    flushes: usize = 0,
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
        return .{ .name = "disk", .block_size = d.sector, .blocks = d.bytes.len / d.sector, .ctx = d, .ops = &ops };
    }

    const ops: block.Ops = .{ .read = read, .write = write, .flush = flush };

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block.Error!void {
        const d: *Disk = @ptrCast(@alignCast(ctx));
        _ = count;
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

// ---------------------------------------------------------------------------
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
    h.update(std.mem.asBytes(&[_]u64{ i.mode, i.uid, i.gid, i.nlink, i.size, i.blocks, i.rdev }));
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

// ---------------------------------------------------------------------------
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
        const p = try m.parentOf(path);
        if (m.node(p.dir).entries.contains(p.name)) return error.Exists;
        var n: MNode = .{ .type = t, .mode = mode, .nlink = if (t == .directory) 2 else 1, .atime = now, .mtime = now, .ctime = now, .parent = p.dir };
        try n.data.appendSlice(gpa, target);
        try m.nodes.append(gpa, n);
        const id = m.nodes.items.len - 1;
        try m.node(p.dir).entries.put(gpa, try gpa.dupe(u8, p.name), id);
        if (t == .directory) m.node(p.dir).nlink += 1;
        m.touchDir(p.dir, now);
        return id;
    }

    fn link(m: *Model, old: []const u8, new: []const u8, now: Time) E!void {
        const p = try m.parentOf(new);
        const id = try m.resolve(old);
        if (m.node(p.dir).entries.contains(p.name)) return error.Exists;
        if (m.node(id).type == .directory) return error.Invalid;
        m.node(id).nlink += 1;
        m.node(id).ctime = now;
        try m.node(p.dir).entries.put(gpa, try gpa.dupe(u8, p.name), id);
        m.touchDir(p.dir, now);
    }

    fn removeEntry(m: *Model, dir: usize, name: []const u8) void {
        const kv = m.node(dir).entries.fetchOrderedRemove(name).?;
        gpa.free(kv.key);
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
        const op = try m.parentOf(old);
        const np = try m.parentOf(new);
        const id = m.node(op.dir).entries.get(op.name) orelse return error.NotFound;
        const is_dir = m.node(id).type == .directory;
        if (is_dir and op.dir != np.dir and m.within(np.dir, id)) return error.Invalid;
        const dst = m.node(np.dir).entries.get(np.name);
        if (dst) |t| {
            if (t == id) return;
            const tn = m.node(t);
            if (is_dir) {
                if (tn.type != .directory) return error.NotDirectory;
                if (tn.entries.count() != 0) return error.NotEmpty;
            } else if (tn.type == .directory) return error.IsDirectory;
            m.removeEntry(np.dir, np.name);
            if (tn.type == .directory) m.node(np.dir).nlink -= 1;
            m.dropLink(t, now);
        }
        m.removeEntry(op.dir, op.name);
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
        if (a.mode) |x| n.mode = x & 0o7777;
        if (a.uid) |x| n.uid = x;
        if (a.gid) |x| n.gid = x;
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
        // The same model node is always the same inode, and back.
        const got = try ids.getOrPut(gpa, cid);
        if (got.found_existing) try expectEqual(got.value_ptr.*, e.ino) else got.value_ptr.* = e.ino;
        if (c.type == .directory) try compareDir(v, m, cid, e.ino, ids, depth + 1) else try compareNode(v, c, e.ino);
        // `lookup` finds what `readDir` lists.
        try expectEqual(e.ino, (try v.lookup(ino, e.name)).?.ino);
    }
    try expectEqual(n.entries.count(), listed);
}

// ---------------------------------------------------------------------------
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

    fn time(r: *Run) Time {
        return .{ .sec = r.clock, .nsec = @intCast(@mod(r.clock * 7919, 1_000_000_000)) };
    }

    fn deinit(r: *Run) void {
        for (r.paths.items) |p| gpa.free(p);
        r.paths.deinit(gpa);
        r.m.deinit();
        gpa.free(r.data);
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
        const op = rand.uintLessThan(u8, 100);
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
                const target = r.pick();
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

    fn noSpace(r: *Run) !void {
        r.no_space += 1;
        try expect(!r.v.failed);
    }
};

// ---------------------------------------------------------------------------
// The crash property

/// What a crash at a flush must find, and what was found.
const Crash = struct {
    prev: u64,
    cur: u64,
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
        const want = if (whole) c.cur else c.prev;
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
/// of every commit is swept for crash states.
fn randomRun(seed: u64, size: usize, sector: u32, ops: usize, crash: bool) !void {
    const d = try Disk.init(size, sector);
    defer d.deinit();
    var r: Run = .{
        .rng = .init(seed),
        .v = try makeOn(d),
        .d = d,
        .m = try Model.init(.{}),
        .data = try gpa.alloc(u8, 3 * BS),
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
}

/// Commit, sweeping the crash states of the commit's flushes with
/// `crash`; then compare with the model and check the volume whole.
fn commitAndCheck(r: *Run, cr: *Crash, crash: bool) !void {
    if (crash) {
        cr.cur = try digest(r.v);
        cr.sb_lba = fmt.SB_BLOCK[(r.v.generation() + 1) % 2] * (BS / r.d.sector);
    }
    try r.v.commit();
    if (cr.failure) |e| return e;
    try compare(r.v, &r.m);
    cr.prev = try digest(r.v);
    r.d.recording = false;
    try expectClean(r.d);
    r.d.recording = crash;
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

test "myfs: random operations match the model, across commits and reopens (seeds 1 to 6, 400 operations each)" {
    for (1..7) |seed| try randomRun(seed, 4 << 20, if (seed % 2 == 0) 4096 else 512, 400, false);
}

test "myfs: random operations on a small volume, often full (seed 99, 600 operations)" {
    try randomRun(99, 256 * BS, 512, 600, false);
}

test "myfs: every crash state of every commit is the last commit or the new one (seeds 11 to 13, 120 operations each)" {
    for (11..14) |seed| try randomRun(seed, 1 << 20, 512, 120, true);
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

// ---------------------------------------------------------------------------
// Readers in parallel (`Volume.shared_readers`: the kernel's locking,
// `docs/filesystem.md`, "Locking in the kernel")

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
