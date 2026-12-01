//! Host tests for FAT32 writing (`src/kernel/fs/fat32.zig`, its "Writing"
//! part): volumes made by `fat32.format` in memory, written through the
//! module and read back by it, after it is opened again, and by Linux's
//! `fsck.fat` and mtools where the host has them; short names, long names
//! and their checksums; free clusters counted and kept; a full volume; a
//! disk that fails; a random workload against a model with a fixed seed;
//! and every crash state of each kind of change replayed
//! (`tools/crash-replay/replay.zig`), each checked for what the write
//! order promises: no cluster in two files, no file shorter on the disk
//! than its size says, every file other than the one changed as it was,
//! and the changed one old or new.

const std = @import("std");
const fat32 = @import("fat32");
const replay = @import("crash_replay");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;
const gpa = std.testing.allocator;

const MIB = 1024 * 1024;
/// A little more than FAT32 needs with 512-byte clusters (65525 of them).
const SIZE = 36 * MIB;

/// A disk in memory that can fail on command and record its writes and
/// flushes as the crash replay wants them (512-byte blocks).
const Mem = struct {
    bytes: []u8,
    block_size: u32 = 512,
    fail: bool = false,
    record: ?*std.ArrayList(replay.Event) = null,
    arena: ?std.mem.Allocator = null,
    flushes: u32 = 0,

    fn disk(m: *Mem) fat32.Disk {
        return .{ .ctx = m, .block_size = m.block_size, .blocks = m.bytes.len / m.block_size, .read = read, .write = write, .flush = flush };
    }

    fn of(ctx: *const anyopaque) *Mem {
        return @ptrCast(@alignCast(@constCast(ctx)));
    }

    fn read(ctx: *const anyopaque, lba: u64, count: u32, buf: []u8) error{Io}!void {
        const m = of(ctx);
        const at: usize = @intCast(lba * m.block_size);
        if (at + buf.len > m.bytes.len or buf.len != @as(usize, count) * m.block_size) return error.Io;
        @memcpy(buf, m.bytes[at..][0..buf.len]);
    }

    fn write(ctx: *const anyopaque, lba: u64, count: u32, data: []const u8) error{Io}!void {
        const m = of(ctx);
        if (m.fail) return error.Io;
        const at: usize = @intCast(lba * m.block_size);
        if (at + data.len > m.bytes.len or data.len != @as(usize, count) * m.block_size) return error.Io;
        @memcpy(m.bytes[at..][0..data.len], data);
        if (m.record) |r| {
            var i: usize = 0;
            while (i < data.len) : (i += replay.BLOCK) {
                const b = m.arena.?.create([replay.BLOCK]u8) catch return error.Io;
                @memcpy(b, data[i..][0..replay.BLOCK]);
                r.append(m.arena.?, .{ .write = .{ .lba = (at + i) / replay.BLOCK, .data = b } }) catch return error.Io;
            }
        }
    }

    fn flush(ctx: *const anyopaque) error{Io}!void {
        const m = of(ctx);
        if (m.fail) return error.Io;
        m.flushes += 1;
        if (m.record) |r| r.append(m.arena.?, .flush) catch return error.Io;
    }
};

/// A volume on a disk in memory, being written, and the files a test holds
/// (one `fat32.File` per file, as the kernel keeps them).
const T = struct {
    mem: Mem,
    v: *fat32.Volume,
    opened: bool = false,
    /// The fewest slots of a directory indexed (`Volume.index_min`).
    index_min: u32 = fat32.INDEX_MIN_SLOTS,

    fn make(size: usize, ss: u32, cs: u32) !*T {
        const t = try gpa.create(T);
        errdefer gpa.destroy(t);
        const bytes = try gpa.alloc(u8, size);
        errdefer gpa.free(bytes);
        @memset(bytes, 0);
        t.mem = .{ .bytes = bytes };
        t.opened = false;
        t.index_min = fat32.INDEX_MIN_SLOTS;
        var scratch: [fat32.MAX_SECTOR]u8 = undefined;
        try fat32.format(t.mem.disk(), .{ .sector_size = ss, .cluster_size = cs, .label = "WRITTEN    ".*, .volume_id = 0x1234_5678, .zeroed = true }, &scratch);
        t.v = try gpa.create(fat32.Volume);
        errdefer gpa.destroy(t.v);
        try t.open();
        return t;
    }

    fn deinit(t: *T) void {
        t.v.deinit();
        gpa.destroy(t.v);
        gpa.free(t.mem.bytes);
        gpa.destroy(t);
    }

    fn open(t: *T) !void {
        // (What it held of the volume opened before given back.)
        if (t.opened) t.v.deinit();
        t.opened = true;
        try t.v.open(t.mem.disk());
        t.v.now = 1_796_042_096 * std.time.ns_per_s + 250 * std.time.ns_per_ms;
        // Large directories indexed, as in the kernel.
        t.v.index_alloc = gpa;
        t.v.index_min = t.index_min;
        try t.v.startWriting();
    }

    /// Cleanly unmounted and opened again: what is read now is the disk's.
    fn reopen(t: *T) !void {
        try t.v.finish();
        try t.open();
    }

    fn entry(t: *T, path: []const u8) !fat32.Entry {
        var e: fat32.Entry = undefined;
        try t.v.lookupInto(path, &e);
        return e;
    }

    fn mkdir(t: *T, path: []const u8) !void {
        var dir: fat32.Entry = undefined;
        const name = try t.v.parentOf(path, &dir);
        var out: fat32.Entry = undefined;
        try t.v.create(&dir, name, .directory, &out);
    }

    /// The file at `path` made (or emptied) and `data` written to it in
    /// pieces of `piece`, then committed.
    fn put(t: *T, path: []const u8, data: []const u8, piece: usize) !void {
        var f = try t.openTrunc(path);
        var at: usize = 0;
        while (at < data.len) {
            const n = try t.v.writeFile(&f, at, data[at..@min(data.len, at + piece)]);
            at += n;
        }
        try t.v.commitFile(&f);
    }

    fn openTrunc(t: *T, path: []const u8) !fat32.File {
        var dir: fat32.Entry = undefined;
        const name = try t.v.parentOf(path, &dir);
        var e: fat32.Entry = undefined;
        t.v.create(&dir, name, .file, &e) catch |err| {
            if (err != error.Exists) return err;
            e = try t.entry(path);
            var f = fat32.File.of(&e);
            try t.v.truncateFile(&f, 0);
            return f;
        };
        return fat32.File.of(&e);
    }

    fn file(t: *T, path: []const u8) !fat32.File {
        const e = try t.entry(path);
        return fat32.File.of(&e);
    }

    /// The whole file at `path` (the caller frees it).
    fn get(t: *T, path: []const u8) ![]u8 {
        const e = try t.entry(path);
        if (e.kind != .file) return error.IsDirectory;
        const out = try gpa.alloc(u8, e.size);
        errdefer gpa.free(out);
        if (try t.v.read(e.first_cluster, e.size, 0, out) != out.len) return error.Short;
        return out;
    }

    fn expectFile(t: *T, path: []const u8, want: []const u8) !void {
        const got = try t.get(path);
        defer gpa.free(got);
        try std.testing.expectEqualSlices(u8, want, got);
    }

    fn remove(t: *T, path: []const u8) !void {
        const e = try t.entry(path);
        if (e.kind == .directory) try t.v.removeDir(&e) else try t.v.removeFile(&e, true);
    }

    fn rename(t: *T, old: []const u8, new: []const u8) !void {
        const src = try t.entry(old);
        var dir: fat32.Entry = undefined;
        const name = try t.v.parentOf(new, &dir);
        var r: fat32.Volume.Renamed = undefined;
        try t.v.rename(&src, &dir, name, &r);
        if (r.replaced_first != 0) try t.v.freeChain(r.replaced_first);
    }

    /// The names in the directory at `path`, joined with '|'.
    fn listing(t: *T, path: []const u8, buf: []u8) ![]const u8 {
        const d = try t.entry(path);
        var cookie: u64 = 0;
        var names: [fat32.MAX_NAME_UTF8]u8 = undefined;
        var len: usize = 0;
        var e: fat32.Entry = undefined;
        while (try t.v.nextEntryInto(d.first_cluster, &cookie, &names, &e)) {
            if (len != 0) {
                buf[len] = '|';
                len += 1;
            }
            @memcpy(buf[len..][0..e.name.len], e.name);
            len += e.name.len;
        }
        return buf[0..len];
    }
};

fn pattern(buf: []u8, seed: u64) void {
    for (buf, 0..) |*b, i| b.* = @truncate((i +% seed) *% 0x9E37_79B1 >> 13);
}

// ---------------------------------------------------------------------
// A checker of the whole volume: what `fsck.fat` would complain of that
// the write order must prevent.

const Report = struct {
    files: u32 = 0,
    dirs: u32 = 0,
    /// Clusters in use that no file has (lost: harmless, `fsck.fat` frees them).
    lost: u32 = 0,
    /// Files whose chain is longer than their size says.
    long_chains: u32 = 0,
    used: u32 = 0,
};

const CheckError = error{ CrossLinked, ShortChain, BadChain, BadDirectory, OutOfMemory, BadEntry } || fat32.Error || fat32.OpenError;

const Checker = struct {
    v: *fat32.Volume,
    seen: std.DynamicBitSet,
    /// First clusters seen, and that the chain from them was walked: two
    /// entries with the same first cluster are one file under two names
    /// (rule 5's window), not a cross-link.
    starts: std.AutoHashMapUnmanaged(u32, void) = .empty,
    r: Report = .{},
    names: [fat32.MAX_NAME_UTF8]u8 = undefined,

    fn chain(c: *Checker, first: u32, size: ?u32) CheckError!void {
        if (first == 0) return if (size orelse 0 == 0) {} else error.ShortChain;
        if ((try c.starts.getOrPut(gpa, first)).found_existing) return;
        const v = c.v;
        var at = first;
        var n: u32 = 0;
        while (true) {
            if (!v.validCluster(at)) return error.BadChain;
            if (c.seen.isSet(at)) return error.CrossLinked;
            c.seen.set(at);
            n += 1;
            const next = try v.fatEntry(at);
            if (next >= fat32.EOC) break;
            if (next == 0 or next == fat32.BAD or !v.validCluster(next)) return error.BadChain;
            at = next;
            if (n > v.cluster_count) return error.BadChain;
        }
        if (size) |s| {
            const need: u32 = @intCast(@max(1, (@as(u64, s) + v.cluster_bytes - 1) / v.cluster_bytes));
            if (n < need) return error.ShortChain;
            if (n > need) c.r.long_chains += 1;
        }
    }

    fn dir(c: *Checker, cluster: u32, depth: u32) CheckError!void {
        if (depth > 64) return error.BadDirectory;
        try c.chain(cluster, null);
        var cookie: u64 = 0;
        var e: fat32.Entry = undefined;
        while (try c.v.nextEntryInto(cluster, &cookie, &c.names, &e)) {
            if (e.kind == .directory) {
                c.r.dirs += 1;
                if (!c.v.validCluster(e.first_cluster)) return error.BadEntry;
                if (c.starts.contains(e.first_cluster)) continue;
                const first = e.first_cluster;
                try c.dir(first, depth + 1);
            } else {
                c.r.files += 1;
                try c.chain(e.first_cluster, e.size);
            }
        }
    }
};

/// Check the volume on `bytes` (opened read-only): every directory and
/// file reachable, no cluster in two of them, no chain into a free or bad
/// cluster or shorter than its file. What else is in use is counted lost.
fn checkVolume(bytes: []u8) CheckError!Report {
    var m: Mem = .{ .bytes = bytes };
    const v = try gpa.create(fat32.Volume);
    defer gpa.destroy(v);
    try v.open(m.disk());
    var c: Checker = .{ .v = v, .seen = try std.DynamicBitSet.initEmpty(gpa, v.cluster_count + 2) };
    defer c.seen.deinit();
    defer c.starts.deinit(gpa);
    try c.dir(v.root_cluster, 0);
    var used: u32 = 0;
    var cl: u32 = 2;
    while (cl <= v.cluster_count + 1) : (cl += 1) {
        if (try v.fatEntry(cl) != 0) {
            used += 1;
            if (!c.seen.isSet(cl)) c.r.lost += 1;
        }
    }
    c.r.used = used;
    return c.r;
}

// ---------------------------------------------------------------------

test "format: an empty volume, cleanly unmounted, that opens and counts its free clusters" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    const v = t.v;
    try expect(!v.dirty);
    try expectEqual(v.cluster_count - 1, try v.freeClusters());
    var buf: [64]u8 = undefined;
    try expectEqualStrings("", try t.listing("/", &buf));
    var small: Mem = .{ .bytes = t.mem.bytes[0 .. 20 * MIB] };
    var scratch: [fat32.MAX_SECTOR]u8 = undefined;
    try expectError(error.TooSmall, fat32.format(small.disk(), .{}, &scratch));
}

test "writing: files made, written in pieces of every size, read back before and after the volume is opened again" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    const data = try gpa.alloc(u8, 70_000);
    defer gpa.free(data);
    pattern(data, 7);
    const pieces = [_]usize{ 1, 7, 511, 512, 513, 4096, 70_000 };
    var names: [pieces.len][16]u8 = undefined;
    for (pieces, 0..) |p, i| {
        const path = try std.fmt.bufPrint(&names[i], "/f{d}.bin", .{p});
        try t.put(path, data, p);
        try t.expectFile(path, data);
    }
    try t.put("/empty", "", 1);
    try t.reopen();
    for (pieces, 0..) |p, i| try t.expectFile(try std.fmt.bufPrint(&names[i], "/f{d}.bin", .{p}), data);
    try t.expectFile("/EMPTY", "");
    // Every cluster in use belongs to a file, and the free count says so.
    const r = try checkVolume(t.mem.bytes);
    try expectEqual(@as(u32, 0), r.lost);
    try expectEqual(@as(u32, 0), r.long_chains);
    try expectEqual(t.v.cluster_count - r.used, try t.v.freeClusters());
}

test "an entry read again by its place, without a walk: as a lookup gave it, until its name goes" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    try t.mkdir("/dir");
    try t.put("/dir/A Long Name.txt", "contents", 3);
    const e = try t.entry("/dir/a long name.TXT");
    var again: fat32.Entry = undefined;
    try t.v.entryInto(e.location, &again);
    try expectEqual(e.kind, again.kind);
    try expectEqual(e.size, again.size);
    try expectEqual(e.first_cluster, again.first_cluster);
    try expectEqual(e.attributes, again.attributes);
    try expectEqual(e.mtime, again.mtime);
    try expectEqual(e.location, again.location);
    // A directory's, too.
    const d = try t.entry("/dir");
    try t.v.entryInto(d.location, &again);
    try expectEqual(fat32.Kind.directory, again.kind);
    // Removed: nothing there.
    try t.remove("/dir/A Long Name.txt");
    try std.testing.expectError(error.NotFound, t.v.entryInto(e.location, &again));
    // The place of a long name's piece is no entry of a file either.
    try std.testing.expectError(error.NotFound, t.v.entryInto(e.location - 1, &again));
}

test "writing: at offsets, past the end (zeros between), overwriting in place" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    var f = try t.openTrunc("/gap");
    try expectEqual(@as(usize, 5), try t.v.writeFile(&f, 3000, "hello"));
    try expectEqual(@as(u32, 3005), f.size);
    try expectEqual(@as(usize, 3), try t.v.writeFile(&f, 1, "abc"));
    try expectEqual(@as(usize, 2), try t.v.writeFile(&f, 3004, "OO"));
    try t.v.commitFile(&f);
    const got = try t.get("/gap");
    defer gpa.free(got);
    try expectEqual(@as(usize, 3006), got.len);
    try expect(got[0] == 0 and std.mem.eql(u8, got[1..4], "abc") and std.mem.allEqual(u8, got[4..3000], 0));
    try expectEqualStrings("hellOO", got[3000..]);
    try expectError(error.TooLarge, t.v.writeFile(&f, fat32.MAX_FILE, "x"));
}

test "truncate: shorter frees clusters, longer reads zeros, to zero frees them all" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    const before = try t.v.freeClusters();
    var data: [10_000]u8 = undefined;
    pattern(&data, 3);
    try t.put("/t", &data, 4096);
    try expectEqual(before - 20, try t.v.freeClusters());
    var f = try t.file("/t");
    try t.v.truncateFile(&f, 1000);
    try expectEqual(before - 2, try t.v.freeClusters());
    try t.v.truncateFile(&f, 3000); // the bytes from 1000 on are zeros now
    try t.v.commitFile(&f);
    const got = try t.get("/t");
    defer gpa.free(got);
    try expect(std.mem.eql(u8, got[0..1000], data[0..1000]) and std.mem.allEqual(u8, got[1000..], 0));
    try t.v.truncateFile(&f, 0);
    try expectEqual(before, try t.v.freeClusters());
    try t.reopen();
    try t.expectFile("/t", "");
    try expectEqual((try t.entry("/t")).first_cluster, 0);
    const r = try checkVolume(t.mem.bytes);
    try expectEqual(@as(u32, 0), r.lost);
}

test "names: 8.3 names kept, others given ~N aliases with the right checksum, case bits, refused names" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    for ([_][]const u8{ "README.TXT", "notes.txt", "A file with a long name.txt", "A file with a longer name.txt", "MixedCase.Txt", "Ünïcödé ñame.txt", ".hidden", "a.b.c" }) |n| {
        var p: [64]u8 = undefined;
        try t.put(try std.fmt.bufPrint(&p, "/{s}", .{n}), n, 100);
    }
    try t.reopen();
    var buf: [512]u8 = undefined;
    try expectEqualStrings("README.TXT|notes.txt|A file with a long name.txt|A file with a longer name.txt|MixedCase.Txt|Ünïcödé ñame.txt|.hidden|a.b.c", try t.listing("/", &buf));
    // The aliases, as fatgen103 makes them; found by them too.
    try expectEqualStrings("AFILEW~1.TXT", (try t.entry("/A file with a long name.txt")).shortName());
    try expectEqualStrings("AFILEW~2.TXT", (try t.entry("/A file with a longer name.txt")).shortName());
    try expectEqualStrings("MIXEDC~1.TXT", (try t.entry("/MixedCase.Txt")).shortName());
    try expectEqualStrings("HIDDEN~1", (try t.entry("/.hidden")).shortName());
    try expectEqualStrings("AB~1.C", (try t.entry("/a.b.c")).shortName());
    try expectEqualStrings("notes.txt", (try t.entry("/NOTES.TXT")).name); // case bits
    try t.expectFile("/afilew~2.txt", "A file with a longer name.txt");
    try expectError(error.NotFound, t.entry("/ünïcödé ñame.txt")); // only ASCII letters fold
    // Already there (by either name, in any case), and names FAT refuses.
    var dir = try t.entry("/");
    var out: fat32.Entry = undefined;
    try expectError(error.Exists, t.v.create(&dir, "readme.txt", .file, &out));
    try expectError(error.Exists, t.v.create(&dir, "AFILEW~1.TXT", .file, &out));
    for ([_][]const u8{ "", ".", "..", "a:b", "what?", "tab\there", "dot.", "space ", "a\\b", "\xff" }) |bad| try expectError(error.Invalid, t.v.create(&dir, bad, .file, &out));
    try expectError(error.NameTooLong, t.v.create(&dir, &@as([256]u8, @splat('x')), .file, &out));
    try t.v.create(&dir, &@as([255]u8, @splat('y')), .file, &out);
    try expectEqual(@as(usize, 255), (try t.entry("/" ++ @as([255]u8, @splat('Y')))).name.len);
    // A hundred names alike: a hundred different aliases.
    for (0..100) |i| {
        var p: [64]u8 = undefined;
        try t.put(try std.fmt.bufPrint(&p, "/a long name number {d}.data", .{i}), "x", 1);
    }
    try expectEqualStrings("ALONGN~1.DAT", (try t.entry("/a long name number 0.data")).shortName());
    try expectEqualStrings("ALONG~10.DAT", (try t.entry("/a long name number 9.data")).shortName());
    try expectEqualStrings("ALON~100.DAT", (try t.entry("/a long name number 99.data")).shortName());
}

test "directories: made, nested, grown past a cluster, removed when empty" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    try t.mkdir("/d");
    try t.mkdir("/d/e");
    try expectError(error.Exists, t.mkdir("/D"));
    try t.put("/d/e/f", "deep", 10);
    try t.expectFile("/d/../d/./e/f", "deep");
    try expectEqual((try t.entry("/d")).first_cluster, (try t.entry("/d/e/..")).first_cluster);
    try expectEqual(t.v.root_cluster, (try t.entry("/d/..")).first_cluster);
    // 300 entries with long names: the directory takes many clusters.
    for (0..300) |i| {
        var p: [64]u8 = undefined;
        try t.put(try std.fmt.bufPrint(&p, "/d/entry with a long name {d}", .{i}), "", 1);
    }
    try t.reopen();
    var buf: [64]u8 = undefined;
    try t.expectFile(try std.fmt.bufPrint(&buf, "/d/entry with a long name {d}", .{299}), "");
    try expectError(error.NotEmpty, t.remove("/d"));
    try expectError(error.NotEmpty, t.remove("/d/e"));
    try t.remove("/d/e/f");
    try t.remove("/d/e");
    try expectError(error.NotFound, t.entry("/d/e"));
    for (0..300) |i| try t.remove(try std.fmt.bufPrint(&buf, "/d/entry with a long name {d}", .{i}));
    try t.remove("/d");
    try expectError(error.IsDirectory, t.v.removeFile(&(try t.entry("/")), true));
    var root = try t.entry("/");
    try expectError(error.Invalid, t.v.removeDir(&root));
    try t.reopen();
    try expectEqual(t.v.cluster_count - 1, try t.v.freeClusters());
    const r = try checkVolume(t.mem.bytes);
    try expectEqual(@as(u32, 1), r.used); // the root directory
}

test "rename: a new name, over a file, a directory moved (its .. follows), into itself refused" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    try t.put("/a", "contents of a", 100);
    try t.put("/b", "contents of b, longer", 100);
    try t.mkdir("/dir");
    try t.mkdir("/dir/sub");
    try t.put("/dir/sub/x", "x", 1);
    const free0 = try t.v.freeClusters();
    try t.rename("/a", "/renamed with a long name");
    try expectError(error.NotFound, t.entry("/a"));
    try t.expectFile("/renamed with a long name", "contents of a");
    try t.rename("/renamed with a long name", "/b"); // over b: b's cluster freed
    try t.expectFile("/b", "contents of a");
    try expectEqual(free0 + 1, try t.v.freeClusters());
    try t.rename("/b", "/B"); // the same file: nothing changes
    try t.rename("/b", "/Bee"); // the same directory, a case change too
    try t.expectFile("/bee", "contents of a");
    try t.rename("/dir/sub", "/sub");
    try expectEqual(t.v.root_cluster, (try t.entry("/sub/..")).first_cluster);
    try t.rename("/sub", "/dir/sub2");
    try expectEqual((try t.entry("/dir")).first_cluster, (try t.entry("/dir/sub2/..")).first_cluster);
    try t.expectFile("/dir/sub2/x", "x");
    try expectError(error.Invalid, t.rename("/dir", "/dir/sub2/inside"));
    try expectError(error.Invalid, t.rename("/dir", "/dir/again"));
    try expectError(error.IsDirectory, t.rename("/bee", "/dir"));
    try expectError(error.NotDirectory, t.rename("/dir", "/bee"));
    try t.mkdir("/empty");
    try expectError(error.NotEmpty, t.rename("/empty", "/dir"));
    try t.rename("/dir", "/empty"); // over an empty directory
    try t.expectFile("/empty/sub2/x", "x");
    try expectEqual((try t.entry("/empty")).first_cluster, (try t.entry("/empty/sub2/..")).first_cluster);
    try t.reopen();
    var buf: [128]u8 = undefined;
    try expectEqualStrings("empty|Bee", try t.listing("/", &buf)); // "empty" kept its place
    const r = try checkVolume(t.mem.bytes);
    try expectEqual(@as(u32, 0), r.lost);
}

test "a full volume: writes come back short, then NoSpace; removing gives the room back" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    const free0 = try t.v.freeClusters();
    var f = try t.openTrunc("/big");
    const chunk = try gpa.alloc(u8, 1 * MIB);
    defer gpa.free(chunk);
    pattern(chunk, 1);
    var total: u64 = 0;
    while (true) {
        const n = t.v.writeFile(&f, total, chunk) catch |e| {
            try expectEqual(error.NoSpace, e);
            break;
        };
        total += n;
        if (n < chunk.len) {
            try expectError(error.NoSpace, t.v.writeFile(&f, total, chunk));
            break;
        }
    }
    try expectEqual(@as(u64, free0) * 512, total);
    try expectEqual(@as(u32, 0), try t.v.freeClusters());
    try t.v.commitFile(&f);
    var dir = try t.entry("/");
    var out: fat32.Entry = undefined;
    try t.v.create(&dir, "small", .file, &out); // room in the root's cluster still
    try expectError(error.NoSpace, t.mkdir("/nodir"));
    try expectError(error.NotFound, t.entry("/nodir"));
    try t.reopen();
    try expectEqual(@as(u32, @intCast(total)), (try t.entry("/big")).size);
    try expectEqual(@as(u32, 0), try t.v.freeClusters());
    try t.remove("/big");
    try t.v.sync();
    try expectEqual(free0, try t.v.freeClusters());
    const r = try checkVolume(t.mem.bytes);
    try expectEqual(@as(u32, 0), r.lost);
}

test "the clean-unmount bit: cleared while written, set again after; a volume dirty before stays so" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    const v = t.v;
    const fat1 = v.reserved * 512 + 4;
    try expect(std.mem.readInt(u32, t.mem.bytes[fat1..][0..4], .little) & fat32.CLEAN_BIT == 0);
    try t.put("/x", "x", 1);
    try v.finish();
    try expect(std.mem.readInt(u32, t.mem.bytes[fat1..][0..4], .little) & fat32.CLEAN_BIT != 0);
    // FSInfo says what is free.
    const info = 512 + fat32.fsinfo.free;
    try expectEqual(v.cluster_count - 2, std.mem.readInt(u32, t.mem.bytes[info..][0..4], .little));
    // Not cleanly unmounted: its free clusters are counted, not believed,
    // and it is left as it was found.
    std.mem.writeInt(u32, t.mem.bytes[info..][0..4], 5, .little);
    std.mem.writeInt(u32, t.mem.bytes[fat1..][0..4], 0x07FF_FFFF, .little);
    try t.open();
    try expect(v.dirty);
    try expectEqual(v.cluster_count - 2, try v.freeClusters());
    try v.finish();
    try expect(std.mem.readInt(u32, t.mem.bytes[fat1..][0..4], .little) & fat32.CLEAN_BIT == 0);
    // Read-only: no changes.
    v.deinit();
    try v.open(t.mem.disk());
    var dir = try t.entry("/");
    var out: fat32.Entry = undefined;
    try expectError(error.ReadOnly, v.create(&dir, "new", .file, &out));
}

test "a disk that fails: the change says Io, and so does every change and sync after it" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    try t.put("/kept", "kept", 4);
    try t.v.sync();
    t.mem.fail = true;
    try expectError(error.Io, t.put("/new", "data", 4));
    t.mem.fail = false; // the disk works again: the volume still refuses
    try expectError(error.Io, t.put("/other", "data", 4));
    try expectError(error.Io, t.v.sync());
    try expectError(error.Io, t.v.finish());
    try t.expectFile("/kept", "kept"); // reads go on
    try t.open();
    try t.expectFile("/kept", "kept");
    _ = try checkVolume(t.mem.bytes);
}

test "4096-byte sectors and clusters of 4 KiB and 32 KiB" {
    for ([_]struct { u32, u32, usize }{ .{ 4096, 0, 300 * MIB }, .{ 512, 4096, 300 * MIB }, .{ 512, 32768, 2100 * MIB } }) |c| {
        const t = try T.make(c[2], c[0], c[1]);
        defer t.deinit();
        var data: [100_000]u8 = undefined;
        pattern(&data, c[0]);
        try t.mkdir("/a dir");
        try t.put("/a dir/a file with a long name", &data, 3333);
        try t.put("/a dir/short", data[0..10], 3);
        var f = try t.file("/a dir/a file with a long name");
        try t.v.truncateFile(&f, 5000);
        try t.v.commitFile(&f);
        try t.reopen();
        try t.expectFile("/a dir/a file with a long name", data[0..5000]);
        try t.expectFile("/A DIR/SHORT", data[0..10]);
        const r = try checkVolume(t.mem.bytes);
        try expectEqual(@as(u32, 0), r.lost);
    }
}

// ---------------------------------------------------------------------
// A random workload against a model.

const Model = struct {
    names: [8][]const u8 = .{ "one", "Two.txt", "a file with a long name", "x", "Ünï.dat", "sub/inner", "sub/a longer inner name", "sub/y" },
    data: [8]?std.ArrayList(u8) = @splat(null),
};

test "random changes with a fixed seed against a model: the same after every reopen, and checked" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    // Every directory indexed, however small.
    t.index_min = 0;
    t.v.index_min = 0;
    try t.mkdir("/sub");
    var m: Model = .{};
    defer for (&m.data) |*d| if (d.*) |*l| l.deinit(gpa);
    var prng = std.Random.DefaultPrng.init(0x5eed_fa7);
    const rnd = prng.random();
    var buf: [20_000]u8 = undefined;
    var path_buf: [64]u8 = undefined;
    for (0..1500) |step| {
        const i = rnd.uintLessThan(usize, m.names.len);
        const path = try std.fmt.bufPrint(&path_buf, "/{s}", .{m.names[i]});
        switch (rnd.uintLessThan(u8, 6)) {
            0, 1 => { // write somewhere
                const off = rnd.uintLessThan(usize, 12_000);
                const len = rnd.uintLessThan(usize, 6000) + 1;
                pattern(buf[0..len], step);
                var f = if (m.data[i] == null) try t.openTrunc(path) else try t.file(path);
                if (m.data[i] == null) m.data[i] = .empty;
                try expectEqual(len, try t.v.writeFile(&f, off, buf[0..len]));
                try t.v.commitFile(&f);
                const l = &m.data[i].?;
                if (l.items.len < off + len) {
                    const old = l.items.len;
                    try l.resize(gpa, off + len);
                    @memset(l.items[old..], 0);
                }
                @memcpy(l.items[off..][0..len], buf[0..len]);
            },
            2 => if (m.data[i]) |*l| { // truncate
                const size = rnd.uintLessThan(usize, 15_000);
                var f = try t.file(path);
                try t.v.truncateFile(&f, size);
                try t.v.commitFile(&f);
                const old = l.items.len;
                try l.resize(gpa, size);
                if (size > old) @memset(l.items[old..], 0);
            },
            3 => if (m.data[i]) |*l| { // remove
                try t.remove(path);
                l.deinit(gpa);
                m.data[i] = null;
            } else try expectError(error.NotFound, t.remove(path)),
            4 => { // rename to another name, over it if it is there
                const j = rnd.uintLessThan(usize, m.names.len);
                if (m.data[i] == null or i == j) continue;
                var to_buf: [64]u8 = undefined;
                try t.rename(path, try std.fmt.bufPrint(&to_buf, "/{s}", .{m.names[j]}));
                if (m.data[j]) |*l| l.deinit(gpa);
                m.data[j] = m.data[i];
                m.data[i] = null;
            },
            else => if (step % 50 == 0) try t.reopen(),
        }
        if (step % 100 == 99) {
            for (m.names, m.data) |n, d| {
                const p = try std.fmt.bufPrint(&path_buf, "/{s}", .{n});
                if (d) |l| try t.expectFile(p, l.items) else try expectError(error.NotFound, t.entry(p));
            }
            try t.v.sync();
            const r = try checkVolume(t.mem.bytes);
            try expectEqual(@as(u32, 0), r.lost);
            try expectEqual(@as(u32, 0), r.long_chains);
            try expectEqual(t.v.cluster_count - r.used, try t.v.freeClusters());
        }
    }
}

// ---------------------------------------------------------------------
// Every crash state of a change.

/// What a crash state must show for one path: one of these contents
/// (null: not there; "<dir>": a directory).
const Want = struct { path: []const u8, any: []const ?[]const u8 };

/// What must be under at least one of `paths` in every crash state (a
/// renamed file under its old name or its new one: rule 5, never neither).
const Keep = struct { paths: []const []const u8, data: []const u8 };

const Replay = struct {
    wants: []const Want,
    keep: ?Keep,
    first_failure: ?[]const u8 = null,
    buf: []u8,

    fn check(ctx: *anyopaque, state: []const u8, _: []const u8) bool {
        const r: *Replay = @ptrCast(@alignCast(ctx));
        r.judge(@constCast(state)) catch |e| {
            if (r.first_failure == null) r.first_failure = @errorName(e);
            return false;
        };
        return true;
    }

    /// The file at `path` on `v`, as far as its size says (a chain longer
    /// than the size is the changed file's own damage, rule 4); null if
    /// it is not there, "<dir>" for a directory.
    fn contents(r: *Replay, v: *fat32.Volume, path: []const u8) !?[]const u8 {
        var e: fat32.Entry = undefined;
        v.lookupInto(path, &e) catch |err| return if (err == error.NotFound) null else err;
        if (e.kind == .directory) return "<dir>";
        const got = r.buf[0..e.size];
        var at: usize = 0;
        while (at < got.len) {
            const n = v.read(e.first_cluster, e.size, at, got[at..@min(got.len, at + 512)]) catch |err| {
                if (err == error.Damaged and at + 512 >= got.len) break;
                return err;
            };
            at += n;
        }
        return got;
    }

    fn judge(r: *Replay, state: []u8) !void {
        _ = try checkVolume(state);
        var m: Mem = .{ .bytes = state };
        const v = try gpa.create(fat32.Volume);
        defer gpa.destroy(v);
        try v.open(m.disk());
        for (r.wants) |w| {
            const got = try r.contents(v, w.path);
            for (w.any) |a| {
                if (a == null and got == null) break;
                if (a != null and got != null and std.mem.eql(u8, a.?, got.?)) break;
            } else return error.WrongContents;
        }
        if (r.keep) |k| {
            for (k.paths) |p| {
                if (try r.contents(v, p)) |got| if (std.mem.eql(u8, got, k.data)) break;
            } else return error.Lost;
        }
    }
};

/// Run `change` on a volume that holds what `setup` made (synced), with
/// its writes and flushes recorded; then try every crash state.
fn crashTest(comptime setup: fn (t: *T) anyerror!void, comptime change: fn (t: *T) anyerror!void, wants: []const Want, keep: ?Keep) !replay.Result {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    try setup(t);
    try t.reopen(); // all on the medium, clean
    const base = try gpa.dupe(u8, t.mem.bytes);
    defer gpa.free(base);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var events: std.ArrayList(replay.Event) = .empty;
    t.mem.record = &events;
    t.mem.arena = arena.allocator();
    try change(t);
    try t.v.finish();
    t.mem.record = null;
    const buf = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(buf);
    var r: Replay = .{ .wants = wants, .keep = keep, .buf = buf };
    const res = try replay.explore(gpa, base, events.items, &r, Replay.check);
    if (res.failures != 0) std.debug.print("crash states refused: {d} of {d} (epoch {?d}, mask {x}): {s}\n", .{ res.failures, res.states, res.first_epoch, res.first_mask, r.first_failure orelse "?" });
    return res;
}

const old_data = "the old contents of the file, which a crash must not lose";
var new_data: [6000]u8 = undefined;
var big_data: [3000]u8 = undefined;

/// A few files and a directory; and the clusters after them hold what a
/// removed file left there, so that a cluster used before it is zeroed
/// shows (rule 3).
fn setupTwo(t: *T) anyerror!void {
    var junk: [40_000]u8 = undefined;
    pattern(&junk, 99);
    try t.put("/scratch", &junk, 40_000);
    try t.put("/keep.txt", "another file, never touched", 100);
    try t.put("/file with a long name", old_data, 100);
    try t.put("/big file", &big_data, 1000);
    try t.mkdir("/dir");
    try t.put("/dir/inner", "inner", 100);
    try t.remove("/scratch");
}

const keep_txt: Want = .{ .path = "/keep.txt", .any = &.{"another file, never touched"} };
const inner: Want = .{ .path = "/dir/inner", .any = &.{"inner"} };
const old_file: Want = .{ .path = "/file with a long name", .any = &.{old_data} };
const big_file: Want = .{ .path = "/big file", .any = &.{&big_data} };

fn grow(t: *T) anyerror!void {
    var f = try t.file("/file with a long name");
    _ = try t.v.writeFile(&f, old_data.len, &new_data);
    try t.v.commitFile(&f);
}

fn shrink(t: *T) anyerror!void {
    var f = try t.file("/big file");
    try t.v.truncateFile(&f, 5);
    try t.v.commitFile(&f);
}

fn makeNew(t: *T) anyerror!void {
    try t.put("/a new file with a long name", &new_data, 1000);
    try t.mkdir("/dir/new dir");
}

fn unlinkOne(t: *T) anyerror!void {
    try t.remove("/big file");
}

fn setupRename(t: *T) anyerror!void {
    try setupTwo(t);
    try t.put("/dir/temporary", &new_data, 6000);
}

fn renameOver(t: *T) anyerror!void {
    try t.rename("/dir/temporary", "/file with a long name");
}

fn moveDir(t: *T) anyerror!void {
    try t.rename("/dir", "/moved");
}

fn manyEntries(t: *T) anyerror!void {
    // The root grows past its first cluster, into one used before: rule 3.
    for (0..12) |i| {
        var p: [64]u8 = undefined;
        try t.put(try std.fmt.bufPrint(&p, "/entry with a long name {d}", .{i}), "e", 1);
    }
}

test "crash states: a file grown, shrunk; files and a directory made; removed; renamed over; a directory moved; a directory grown" {
    pattern(&new_data, 42);
    pattern(&big_data, 43);
    var grown_full: [old_data.len + new_data.len]u8 = undefined;
    @memcpy(grown_full[0..old_data.len], old_data);
    @memcpy(grown_full[old_data.len..], &new_data);
    const cases = .{
        .{ setupTwo, grow, &[_]Want{ keep_txt, inner, big_file, .{ .path = "/file with a long name", .any = &.{ old_data, &grown_full } } }, null },
        .{ setupTwo, shrink, &[_]Want{ keep_txt, inner, old_file, .{ .path = "/big file", .any = &.{ &big_data, big_data[0..5] } } }, null },
        .{ setupTwo, makeNew, &[_]Want{ keep_txt, inner, old_file, big_file, .{ .path = "/a new file with a long name", .any = &.{ null, "", &new_data } }, .{ .path = "/dir/new dir", .any = &.{ null, "<dir>" } } }, null },
        .{ setupTwo, unlinkOne, &[_]Want{ keep_txt, inner, old_file, .{ .path = "/big file", .any = &.{ null, &big_data } } }, null },
        .{ setupRename, renameOver, &[_]Want{ keep_txt, inner, big_file, .{ .path = "/file with a long name", .any = &.{ old_data, &new_data } }, .{ .path = "/dir/temporary", .any = &.{ null, &new_data } } }, Keep{ .paths = &.{ "/dir/temporary", "/file with a long name" }, .data = &new_data } },
        .{ setupTwo, moveDir, &[_]Want{ keep_txt, old_file, big_file, .{ .path = "/dir/inner", .any = &.{ null, "inner" } }, .{ .path = "/moved/inner", .any = &.{ null, "inner" } } }, Keep{ .paths = &.{ "/dir/inner", "/moved/inner" }, .data = "inner" } },
        .{ setupTwo, manyEntries, &[_]Want{ keep_txt, inner, old_file, big_file }, null },
    };
    var states: usize = 0;
    inline for (cases) |c| {
        const r = try crashTest(c[0], c[1], c[2], c[3]);
        try expectEqual(@as(usize, 0), r.failures);
        try expect(r.states > 1);
        states += r.states;
    }
    std.debug.print("fat32 crash states tried: {d}\n", .{states});
}

/// Files removed and others written between, so that the clusters of the
/// first removed, freed once a barrier has passed (`freeChain`), are taken
/// by the file written after the second.
/// What `setupTwo` makes but the scratch file, so that the first free
/// clusters are past the last file's, and those of a file removed are
/// the first.
fn setupPacked(t: *T) anyerror!void {
    try t.put("/keep.txt", "another file, never touched", 100);
    try t.put("/file with a long name", old_data, 100);
    try t.put("/big file", &big_data, 1000);
    try t.mkdir("/dir");
    try t.put("/dir/inner", "inner", 100);
}

fn removeAndReuse(t: *T) anyerror!void {
    try t.remove("/big file");
    try t.put("/new one", new_data[0..1000], 1000);
    try t.remove("/keep.txt");
    const freed = t.v.next_free;
    try t.put("/new two", &new_data, 6000);
    // (It has the removed file's clusters.)
    if ((try t.entry("/new two")).first_cluster != freed) return error.NotTaken;
}

test "crash states: files removed, their clusters taken by files written after" {
    pattern(&new_data, 42);
    pattern(&big_data, 43);
    const r = try crashTest(setupPacked, removeAndReuse, &[_]Want{
        inner,
        old_file,
        .{ .path = "/big file", .any = &.{ null, &big_data } },
        .{ .path = "/keep.txt", .any = &.{ null, "another file, never touched" } },
        .{ .path = "/new one", .any = &.{ null, "", new_data[0..1000] } },
        .{ .path = "/new two", .any = &.{ null, "", &new_data } },
    }, null);
    try expectEqual(@as(usize, 0), r.failures);
    try expect(r.states > 1);
    std.debug.print("fat32 crash states tried (removed, then taken): {d}\n", .{r.states});
}

// ---------------------------------------------------------------------
// Linux's tools on what this writes, and this on what they write.

fn run(dir: std.Io.Dir, argv: []const []const u8) !?std.process.RunResult {
    return std.process.run(gpa, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } }) catch |e| switch (e) {
        error.FileNotFound => null,
        else => e,
    };
}

test "Linux's tools: fsck.fat finds nothing wrong with what this wrote, mtools reads it, and this reads what mcopy adds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    var data: [50_000]u8 = undefined;
    pattern(&data, 9);
    try t.mkdir("/Sub Dir");
    try t.mkdir("/Sub Dir/deeper");
    try t.put("/Sub Dir/deeper/A rather long file name.data", &data, 4000);
    try t.put("/README.TXT", "written by MyOS\n", 5);
    try t.put("/notes.txt", "lower case\n", 5);
    try t.put("/Ünïcödé.txt", "utf-8\n", 5);
    for (0..40) |i| {
        var p: [64]u8 = undefined;
        try t.put(try std.fmt.bufPrint(&p, "/Sub Dir/file number {d}.bin", .{i}), data[0 .. i * 700], 512);
    }
    for (0..40) |i| if (i % 3 == 0) {
        var p: [64]u8 = undefined;
        try t.remove(try std.fmt.bufPrint(&p, "/Sub Dir/file number {d}.bin", .{i}));
    };
    try t.rename("/notes.txt", "/Sub Dir/renamed notes.txt");
    var f = try t.file("/Sub Dir/file number 5.bin");
    try t.v.truncateFile(&f, 100);
    try t.v.commitFile(&f);
    try t.v.finish();
    try tmp.dir.writeFile(io, .{ .sub_path = "mine.img", .data = t.mem.bytes });
    const r = (try run(tmp.dir, &.{ "fsck.fat", "-n", "-v", "mine.img" })) orelse {
        std.debug.print("skipped: fsck.fat is not installed\n", .{});
        return error.SkipZigTest;
    };
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (!r.term.success() or std.mem.indexOf(u8, r.stdout, "differ") != null) {
        std.debug.print("fsck.fat on what was written:\n{s}{s}\n", .{ r.stdout, r.stderr });
        return error.TestUnexpectedResult;
    }
    if (try run(tmp.dir, &.{ "mtype", "-i", "mine.img", "::/Sub Dir/renamed notes.txt" })) |l| {
        defer gpa.free(l.stdout);
        defer gpa.free(l.stderr);
        try expect(l.term.success());
        try expectEqualStrings("lower case\n", l.stdout);
    }
    if (try run(tmp.dir, &.{ "mdir", "-i", "mine.img", "-/", "::/" })) |l| {
        defer gpa.free(l.stdout);
        defer gpa.free(l.stderr);
        try expect(l.term.success());
        try expect(std.mem.indexOf(u8, l.stdout, "A rather long file name.data") != null);
        try expect(std.mem.indexOf(u8, l.stdout, "file number 38.bin") != null);
        try expect(std.mem.indexOf(u8, l.stdout, "file number 3.bin") == null);
    }
    // mcopy adds a file; this reads it, and writes on.
    try tmp.dir.writeFile(io, .{ .sub_path = "from linux.txt", .data = "added by mcopy\n" });
    if (try run(tmp.dir, &.{ "mcopy", "-i", "mine.img", "from linux.txt", "::/Sub Dir/" })) |l| {
        defer gpa.free(l.stdout);
        defer gpa.free(l.stderr);
        try expect(l.term.success());
        const bytes = try tmp.dir.readFileAlloc(io, "mine.img", gpa, .unlimited);
        defer gpa.free(bytes);
        @memcpy(t.mem.bytes, bytes);
        try t.open();
        try t.expectFile("/Sub Dir/from linux.txt", "added by mcopy\n");
        try t.put("/Sub Dir/after linux", "and more", 3);
        try t.v.finish();
        try tmp.dir.writeFile(io, .{ .sub_path = "mine.img", .data = t.mem.bytes });
        const again = (try run(tmp.dir, &.{ "fsck.fat", "-n", "mine.img" })).?;
        defer gpa.free(again.stdout);
        defer gpa.free(again.stderr);
        if (!again.term.success()) {
            std.debug.print("fsck.fat after mcopy and more:\n{s}{s}\n", .{ again.stdout, again.stderr });
            return error.TestUnexpectedResult;
        }
    } else std.debug.print("skipped: mcopy is not installed\n", .{});
}

test "where a chain goes: one piece for a file written in one go, pieces for one written in turns with another; the reader's place in the chain is kept" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    const cb = t.v.cluster_bytes;
    const data = try gpa.alloc(u8, 8 * cb);
    defer gpa.free(data);
    pattern(data, 3);
    // In turns, eight clusters each time: `a` has pieces of eight
    // clusters with eight of `b` between them.
    var a = try t.openTrunc("/a.bin");
    var b = try t.openTrunc("/b.bin");
    for (0..4) |i| {
        try expectEqual(data.len, try t.v.writeFile(&a, i * data.len, data));
        try expectEqual(data.len, try t.v.writeFile(&b, i * data.len, data));
    }
    var c = try t.openTrunc("/c.bin");
    for (0..4) |i| try expectEqual(data.len, try t.v.writeFile(&c, i * data.len, data));
    // In one go: one piece, as much of it as is asked for.
    const whole = (try t.v.pieceOf(c.first_cluster, 0, 20)).?;
    try expectEqual(@as(u32, 20), whole.clusters);
    const rest = (try t.v.pieceOf(c.first_cluster, 20, 100)).?;
    try expectEqual(@as(u32, 12), rest.clusters);
    try expectEqual(whole.sector + 20 * t.v.sectors_per_cluster, rest.sector);
    // In turns: eight clusters, then eight of the other file's skipped.
    const p0 = (try t.v.pieceOf(a.first_cluster, 0, 100)).?;
    const p1 = (try t.v.pieceOf(a.first_cluster, 8, 100)).?;
    try expectEqual(@as(u32, 8), p0.clusters);
    try expectEqual(@as(u32, 8), p1.clusters);
    try expectEqual(p0.sector + 16 * t.v.sectors_per_cluster, p1.sector);
    // Past the chain's end, and with nothing asked for: nothing.
    try expectEqual(@as(?fat32.Volume.Piece, null), try t.v.pieceOf(a.first_cluster, 32, 4));
    try expectEqual(@as(?fat32.Volume.Piece, null), try t.v.pieceOf(a.first_cluster, 0, 0));
    // A reader in the middle of `a`, a walk ahead of it, and the reader
    // goes on from where it was: no step of the chain is walked twice.
    var buf: [512]u8 = undefined;
    _ = try t.v.read(a.first_cluster, a.size, 3 * cb, &buf);
    const place = t.v.walkNow();
    _ = try t.v.pieceOf(a.first_cluster, 8, 100);
    _ = try t.v.pieceOf(a.first_cluster, 16, 100);
    t.v.walkBack(place);
    const walked = t.v.walked;
    _ = try t.v.read(a.first_cluster, a.size, 4 * cb, &buf);
    try std.testing.expectEqualSlices(u8, data[4 * cb ..][0..512], &buf);
    try expect(t.v.walked - walked <= 1);
}

// ---------------------------------------------------------------------
// Large directories: their names indexed; and removed files' clusters
// freed after the next barrier.

/// The name of file `i` of a large directory: plain 8.3 names, long names,
/// and names a lookup folds the case of.
fn bigName(buf: []u8, i: usize) []const u8 {
    return switch (i % 3) {
        0 => std.fmt.bufPrint(buf, "F{d:0>7}.TXT", .{i}) catch unreachable,
        1 => std.fmt.bufPrint(buf, "a long name, number {d}.data", .{i}) catch unreachable,
        else => std.fmt.bufPrint(buf, "MiXeD {d}", .{i}) catch unreachable,
    };
}

/// A lookup of `path` on `t`'s volume (indexed) and on `plain`, a second
/// volume on the same disk that reads directories through: the same
/// entry, or the same error.
fn expectSameAsScan(t: *T, plain: *fat32.Volume, path: []const u8) !void {
    var a: fat32.Entry = undefined;
    var b: fat32.Entry = undefined;
    const ra = plain.lookupInto(path, &a);
    const rb = t.v.lookupInto(path, &b);
    if (ra) |_| {
        try rb;
    } else |ea| {
        try expectError(ea, rb);
        return;
    }
    try expectEqualStrings(a.name, b.name);
    try expectEqualStrings(a.shortName(), b.shortName());
    try expectEqual(a.location, b.location);
    try expectEqual(a.first_cluster, b.first_cluster);
    try expectEqual(a.size, b.size);
    try expectEqual(a.slot, b.slot);
    try expectEqual(a.long_slots, b.long_slots);
}

/// Every name `bigName` gives below `n` in "/big", and each found also in
/// other cases and by its short name, looked up as `expectSameAsScan`
/// does; how many were found.
fn expectBigSame(t: *T, n: usize) !usize {
    try t.v.sync();
    var m: Mem = .{ .bytes = t.mem.bytes };
    const plain = try gpa.create(fat32.Volume);
    defer gpa.destroy(plain);
    try plain.open(m.disk());
    var found: usize = 0;
    var nb: [64]u8 = undefined;
    var pb: [96]u8 = undefined;
    for (0..n) |i| {
        const name = bigName(&nb, i);
        const path = try std.fmt.bufPrint(&pb, "/big/{s}", .{name});
        try expectSameAsScan(t, plain, path);
        var e: fat32.Entry = undefined;
        plain.lookupInto(path, &e) catch continue;
        found += 1;
        var up: [64]u8 = undefined;
        try expectSameAsScan(t, plain, try std.fmt.bufPrint(&pb, "/big/{s}", .{std.ascii.upperString(&up, name)}));
        try expectSameAsScan(t, plain, try std.fmt.bufPrint(&pb, "/BIG/{s}", .{std.ascii.lowerString(&up, name)}));
        const short = e.shortName();
        @memcpy(up[0..short.len], short);
        try expectSameAsScan(t, plain, try std.fmt.bufPrint(&pb, "/big/{s}", .{up[0..short.len]}));
    }
    return found;
}

test "a large directory: names found through its index as a scan finds them, through creations, removals, renames and slots used again" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    try t.mkdir("/big");
    try t.mkdir("/other");
    const n = 900;
    var nb: [64]u8 = undefined;
    var pb: [96]u8 = undefined;
    for (0..n) |i| try t.put(try std.fmt.bufPrint(&pb, "/big/{s}", .{bigName(&nb, i)}), "x", 1);
    // Made as the directory grew past `INDEX_MIN_SLOTS`, by a lookup
    // that read it through (and again each time it grew too full); kept
    // since.
    const builds = t.v.index_builds;
    try expect(builds >= 1);
    try expectEqual(@as(usize, n), try expectBigSame(t, n));
    try expectEqual(builds, t.v.index_builds);
    try expect(t.v.index_lookups > 3 * n);
    // An entry or two read for each (the directory's slots are some 2100,
    // in 132 sectors).
    const reads = t.v.reads;
    for (0..n) |i| _ = try t.entry(try std.fmt.bufPrint(&pb, "/big/{s}", .{bigName(&nb, i)}));
    try expect(t.v.reads - reads <= 4 * n);
    try expectError(error.NotFound, t.entry("/big/not there"));
    try expectError(error.NotFound, t.entry("/big/F0000001.TXT")); // 1's name is long
    // Removed: not found, though the index still has their slots.
    for (0..n) |i| if (i % 4 == 0) try t.remove(try std.fmt.bufPrint(&pb, "/big/{s}", .{bigName(&nb, i)}));
    try expectEqual(@as(usize, n - n / 4), try expectBigSame(t, n));
    // Their slots used again, by the same names and by new ones.
    for (0..n) |i| if (i % 8 == 0) try t.put(try std.fmt.bufPrint(&pb, "/big/{s}", .{bigName(&nb, i)}), "again", 5);
    for (0..60) |i| try t.put(try std.fmt.bufPrint(&pb, "/big/new {d}", .{i}), "new", 3);
    try expectEqual(@as(usize, n - n / 4 + (n + 7) / 8), try expectBigSame(t, n));
    try t.expectFile("/big/NEW 59", "new");
    try t.expectFile("/big/f0000024.txt", "again");
    // Renamed within it, out of it, into it over a file there.
    try t.rename("/big/F0000003.TXT", "/big/renamed in place");
    try t.rename("/big/a long name, number 7.data", "/other/moved out");
    try t.put("/other/moved in", "in", 2);
    try t.rename("/other/moved in", "/big/MiXeD 5");
    try expectError(error.NotFound, t.entry("/big/F0000003.TXT"));
    try t.expectFile("/big/RENAMED IN PLACE", "x");
    try expectError(error.NotFound, t.entry("/big/a long name, number 7.data"));
    try t.expectFile("/other/moved out", "x");
    try t.expectFile("/big/mixed 5", "in");
    _ = try expectBigSame(t, n);
    // Made again once the volume is opened again, and the same.
    try t.reopen();
    try expectEqual(@as(u64, 0), t.v.index_builds);
    _ = try expectBigSame(t, n);
    try expectEqual(@as(u64, 1), t.v.index_builds);
    _ = try checkVolume(t.mem.bytes);
}

test "a large directory's index: let go of when full, when memory is short, with its directory, and the least used past the most kept" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    try t.mkdir("/big");
    var pb: [96]u8 = undefined;
    // 300 plain names (with "." and "..", 302 slots, 16 to a cluster):
    // made by the first lookup at 16 clusters (256 slots), a table of 512 with
    // room for 384 names.
    for (0..300) |i| try t.put(try std.fmt.bufPrint(&pb, "/big/F{d:0>7}.TXT", .{i * 3}), "x", 1);
    try expectEqual(@as(u64, 1), t.v.index_builds);
    // More names than it has room for: let go of, and made again (larger)
    // by the next lookup; every name found throughout.
    for (300..420) |i| try t.put(try std.fmt.bufPrint(&pb, "/big/F{d:0>7}.TXT", .{i * 3}), "x", 1);
    try expectEqual(@as(u64, 2), t.v.index_builds);
    for (0..420) |i| _ = try t.entry(try std.fmt.bufPrint(&pb, "/big/F{d:0>7}.TXT", .{i * 3}));
    try expectEqual(@as(u64, 2), t.v.index_builds);
    // Memory short: every index let go of, and lookups read directories
    // through.
    const Short = struct {
        var short = false;
        fn room() bool {
            return !short;
        }
    };
    t.v.index_room = Short.room;
    Short.short = true;
    try t.expectFile("/big/F0000003.TXT", "x");
    try expectEqual(@as(usize, 0), t.v.index_bytes);
    try expectError(error.NotFound, t.entry("/big/F0000001.TXT"));
    Short.short = false;
    try t.expectFile("/big/F0000003.TXT", "x");
    try expectEqual(@as(u64, 3), t.v.index_builds);
    try expect(t.v.index_bytes > 0);
    // Removed with its directory; a new directory in its clusters is
    // indexed anew.
    const first = (try t.entry("/big")).first_cluster;
    for (0..420) |i| try t.remove(try std.fmt.bufPrint(&pb, "/big/F{d:0>7}.TXT", .{i * 3}));
    try t.remove("/big");
    try expectEqual(@as(usize, 0), t.v.index_bytes);
    try t.v.sync();
    try t.mkdir("/again");
    try expectEqual(first, (try t.entry("/again")).first_cluster);
    for (0..300) |i| try t.put(try std.fmt.bufPrint(&pb, "/again/G{d}", .{i}), "y", 1);
    try expectError(error.NotFound, t.entry("/again/F0000003.TXT"));
    try t.expectFile("/again/g299", "y");
    // More directories than are kept: the least lately used let go of.
    t.index_min = 0;
    t.v.index_min = 0;
    var dirs: usize = 0;
    while (dirs < fat32.INDEXES + 2) : (dirs += 1) {
        try t.mkdir(try std.fmt.bufPrint(&pb, "/d{d}", .{dirs}));
        try t.put(try std.fmt.bufPrint(&pb, "/d{d}/one", .{dirs}), "1", 1);
        try expectError(error.NotFound, t.entry(try std.fmt.bufPrint(&pb, "/d{d}/none", .{dirs})));
        try expect(t.v.index_bytes <= fat32.INDEX_BYTES);
    }
    var kept: usize = 0;
    for (t.v.indexes) |ix| kept += @intFromBool(ix.table.len != 0);
    try expectEqual(@as(usize, fat32.INDEXES), kept);
    for (0..dirs) |d| try t.expectFile(try std.fmt.bufPrint(&pb, "/d{d}/one", .{d}), "1");
}

test "files removed: their clusters free at once, freed after the next barrier, not a flush each" {
    const t = try T.make(SIZE, 512, 0);
    defer t.deinit();
    var pb: [64]u8 = undefined;
    const n = 3 * fat32.PENDING;
    var data: [1500]u8 = undefined;
    pattern(&data, 5);
    for (0..n) |i| try t.put(try std.fmt.bufPrint(&pb, "/f{d}", .{i}), &data, 1500);
    try t.v.sync();
    const free0 = try t.v.freeClusters();
    const flushes = t.mem.flushes;
    for (0..n) |i| {
        try t.remove(try std.fmt.bufPrint(&pb, "/f{d}", .{i}));
        // Counted free as soon as the name is gone.
        try expectEqual(free0 + 3 * @as(u32, @intCast(i + 1)), try t.v.freeClusters());
    }
    // A flush for every `PENDING` removed, not one each.
    try expect(t.mem.flushes - flushes <= n / fat32.PENDING);
    try expect(t.v.pending_n > 0);
    try t.v.sync();
    try expectEqual(@as(u32, 0), t.v.pending_n);
    const r = try checkVolume(t.mem.bytes);
    try expectEqual(@as(u32, 0), r.lost);
    try expectEqual(t.v.cluster_count - r.used, try t.v.freeClusters());
    // A volume full but for what waits to be freed: that is freed and
    // taken, not `NoSpace`.
    const big = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(big);
    var k: usize = 0;
    while (true) : (k += 1) {
        var f = try t.openTrunc(try std.fmt.bufPrint(&pb, "/fill{d}", .{k}));
        const wrote = t.v.writeFile(&f, 0, big) catch |e| {
            try expectEqual(error.NoSpace, e);
            try t.v.commitFile(&f);
            break;
        };
        try t.v.commitFile(&f);
        if (wrote < big.len) break;
    }
    try t.remove("/fill0");
    try expectEqual(@as(u32, 1), t.v.pending_n);
    var f = try t.openTrunc("/after");
    try expectEqual(@as(usize, 32 * 1024), try t.v.writeFile(&f, 0, big[0 .. 32 * 1024]));
    try t.v.commitFile(&f);
    try expectEqual(@as(u32, 0), t.v.pending_n);
    try t.reopen();
    try t.expectFile("/after", big[0 .. 32 * 1024]);
    const r2 = try checkVolume(t.mem.bytes);
    try expectEqual(@as(u32, 0), r2.lost);
}
