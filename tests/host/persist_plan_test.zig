//! The promises the "persist" scenario's programs are held to
//! (`tests/kernel/myfs_persist.zig`), checked themselves: a volume that
//! keeps them passes, and one that breaks any is told so. The crash
//! replay runs the same check on every crash state; a check that passed
//! everything would find nothing.

const std = @import("std");
const plan = @import("myfs_persist");
const expectEqual = std.testing.expectEqual;

/// A volume as a list of files, for `plan.check`.
const Files = struct {
    names: [8][]const u8 = undefined,
    data: [8][]const u8 = undefined,
    n: usize = 0,

    fn put(f: *Files, name: []const u8, data: []const u8) void {
        for (f.names[0..f.n], 0..) |have, i| if (std.mem.eql(u8, have, name)) {
            f.data[i] = data;
            return;
        };
        f.names[f.n] = name;
        f.data[f.n] = data;
        f.n += 1;
    }

    fn remove(f: *Files, name: []const u8) void {
        for (f.names[0..f.n], 0..) |have, i| if (std.mem.eql(u8, have, name)) {
            f.names[i] = f.names[f.n - 1];
            f.data[i] = f.data[f.n - 1];
            f.n -= 1;
            return;
        };
    }

    pub fn contents(f: *const Files, path: []const u8, buf: []u8) ?[]const u8 {
        for (f.names[0..f.n], 0..) |have, i| if (std.mem.eql(u8, have, path)) {
            const n = @min(buf.len, f.data[i].len);
            @memcpy(buf[0..n], f.data[i][0..n]);
            return buf[0..n];
        };
        return null;
    }
};

var state_bytes: [plan.NET_VERSIONS + 1][8192]u8 = undefined;
var log_bytes: [plan.NET_LOG_LINES * plan.NET_LINE]u8 = undefined;
var cache_bytes: [plan.NET_CACHE_LEN]u8 = undefined;
var check_buf: [plan.BUF_LEN]u8 = undefined;

fn state(version: u64) []const u8 {
    const out = state_bytes[@intCast(version)][0..plan.netStateLen(version)];
    for (out, 0..) |*b, i| b.* = plan.netByte(version, i);
    return out;
}

fn log(lines: usize) []const u8 {
    for (&log_bytes, 0..) |*b, i| b.* = plan.netLineByte(i / plan.NET_LINE + 1, i % plan.NET_LINE);
    return log_bytes[0 .. lines * plan.NET_LINE];
}

fn cache(len: usize) []const u8 {
    for (&cache_bytes, 0..) |*b, i| b.* = plan.netByte(9, i);
    return cache_bytes[0..len];
}

fn broken(files: *const Files, marks: plan.Marks) u32 {
    return plan.checkNet(files, marks, &check_buf);
}

test "the .NET program's promises: what it wrote passes at every point of its run" {
    var files: Files = .{};
    // Nothing yet: nothing was promised.
    try expectEqual(@as(u32, 0), broken(&files, .{}));
    // A save on the disk before its mark, the log a line behind, the
    // cache in part: all allowed.
    files.put(plan.NET_STATE, state(1));
    try expectEqual(@as(u32, 0), broken(&files, .{}));
    files.put(plan.NET_LOG, log(1));
    try expectEqual(@as(u32, 0), broken(&files, .{ .net_state = 1, .net_log = 1 }));
    files.put(plan.NET_STATE, state(2));
    try expectEqual(@as(u32, 0), broken(&files, .{ .net_state = 1, .net_log = 1 }));
    // The end of the run.
    files.put(plan.NET_STATE, state(3));
    files.put(plan.NET_BACKUP, state(2));
    files.put(plan.NET_LOG, log(4));
    files.put(plan.NET_CACHE, cache(12345));
    try expectEqual(@as(u32, 0), broken(&files, .{ .net_state = 3, .net_log = 4 }));
    files.put(plan.NET_CACHE, cache(plan.NET_CACHE_LEN));
    try expectEqual(@as(u32, 0), broken(&files, .{ .net_state = 3, .net_log = 4 }));
}

test "the .NET program's promises: each one broken is told" {
    var files: Files = .{};
    const all: plan.Marks = .{ .net_state = 3, .net_log = 4 };
    files.put(plan.NET_STATE, state(3));
    files.put(plan.NET_BACKUP, state(2));
    files.put(plan.NET_LOG, log(4));
    try expectEqual(@as(u32, 0), broken(&files, all));
    // The settings torn (a version cut short), empty, or older than the
    // last save marked; or gone after a save was marked.
    files.put(plan.NET_STATE, state(3)[0..4096]);
    try expectEqual(@as(u32, 10), broken(&files, all));
    files.put(plan.NET_STATE, "");
    try expectEqual(@as(u32, 10), broken(&files, all));
    files.put(plan.NET_STATE, state(2));
    try expectEqual(@as(u32, 11), broken(&files, all));
    try expectEqual(@as(u32, 0), broken(&files, .{ .net_state = 2, .net_log = 4 }));
    files.remove(plan.NET_STATE);
    try expectEqual(@as(u32, 12), broken(&files, all));
    files.put(plan.NET_STATE, state(3));
    // The backup anything but the second version, whole.
    files.put(plan.NET_BACKUP, state(1));
    try expectEqual(@as(u32, 13), broken(&files, all));
    files.put(plan.NET_BACKUP, state(2)[0..100]);
    try expectEqual(@as(u32, 13), broken(&files, all));
    files.put(plan.NET_BACKUP, state(2));
    // The log with something else in it, shorter than was marked, or gone.
    var bad_log: [plan.NET_LOG_LINES * plan.NET_LINE]u8 = undefined;
    @memcpy(&bad_log, log(4));
    bad_log[40] = 0;
    files.put(plan.NET_LOG, &bad_log);
    try expectEqual(@as(u32, 14), broken(&files, all));
    files.put(plan.NET_LOG, log(3));
    try expectEqual(@as(u32, 15), broken(&files, all));
    try expectEqual(@as(u32, 0), broken(&files, .{ .net_state = 3, .net_log = 3 }));
    files.remove(plan.NET_LOG);
    try expectEqual(@as(u32, 16), broken(&files, all));
    files.put(plan.NET_LOG, log(4));
    // The cache with a byte that was never written.
    var bad_cache: [100]u8 = undefined;
    @memcpy(&bad_cache, cache(100));
    bad_cache[99] = 0;
    files.put(plan.NET_CACHE, &bad_cache);
    try expectEqual(@as(u32, 17), broken(&files, all));
}

test "the marks of both programs are taken by their names, and nothing else is" {
    var m: plan.Marks = .{};
    try std.testing.expect(m.take("nstate2") and m.take("nlog3") and m.take("state1") and m.take("synced"));
    try expectEqual(@as(u64, 2), m.net_state);
    try expectEqual(@as(u64, 3), m.net_log);
    try expectEqual(@as(u64, 1), m.state);
    try std.testing.expect(!m.take("nstate") and !m.take("nlogx") and !m.take("other"));
}

/// A volume as names of the layer's kinds, and files' bytes, for
/// `plan.checkLayers`.
const Layer = struct {
    kinds: [plan.LAYER_PATHS.len]plan.LayerKind = @splat(.none),
    files: Files = .{},

    /// The volume as after `step`, as the kernel leaves it.
    fn at(step: u64) Layer {
        var l: Layer = .{};
        for (plan.LAYER_PATHS, plan.layer_states[@intCast(step)], 0..) |path, want, i| {
            l.kinds[i] = want.kind;
            if (want.kind == .file) l.files.put(path, bytesOf(want.seed, want.len));
        }
        return l;
    }

    pub fn entry(l: *const Layer, path: []const u8) plan.LayerKind {
        for (plan.LAYER_PATHS, 0..) |p, i| if (std.mem.eql(u8, p, path)) return l.kinds[i];
        return .none;
    }

    pub fn contents(l: *const Layer, path: []const u8, buf: []u8) ?[]const u8 {
        return l.files.contents(path, buf);
    }

    fn set(l: *Layer, path: []const u8, kind: plan.LayerKind) void {
        for (plan.LAYER_PATHS, 0..) |p, i| if (std.mem.eql(u8, p, path)) {
            l.kinds[i] = kind;
        };
    }
};

var layer_bytes: [4][8192]u8 = undefined;

/// A file of the layer's steps: its bytes, by its seed.
fn bytesOf(seed: u64, len: usize) []const u8 {
    const out = layer_bytes[@intCast(seed - 20)][0..len];
    for (out, 0..) |*b, i| b.* = plan.byte(seed, i);
    return out;
}

test "a layer's operations: the volume as after each step passes from that step's mark on, and not before it" {
    var step: u64 = 0;
    while (step <= plan.LAYER_STEPS) : (step += 1) {
        const l = Layer.at(step);
        // Nothing marked: nothing promised.
        try expectEqual(@as(u32, 0), plan.checkLayers(&l, .{}, &check_buf));
        var mark: u64 = 1;
        while (mark <= plan.LAYER_STEPS) : (mark += 1) {
            const want: u32 = if (step >= mark) 0 else 30 + @as(u32, @intCast(mark));
            try expectEqual(want, plan.checkLayers(&l, .{ .layers = mark }, &check_buf));
        }
    }
}

test "a layer's operations: a volume between two steps, or with a file named not whole, is told so" {
    // Step 3 half done: the file at its new name, the old name not yet a
    // whiteout (a rename and its whiteout are one operation).
    var l = Layer.at(2);
    l.set("/l/n", .file);
    l.files.put("/l/n", bytesOf(21, 2000));
    try expectEqual(@as(u32, 32), plan.checkLayers(&l, .{ .layers = 2 }, &check_buf));
    // Step 5 half done: the directory gone, no whiteout in its place.
    l = Layer.at(4);
    l.set("/l/d", .none);
    l.set("/l/d/x", .none);
    try expectEqual(@as(u32, 34), plan.checkLayers(&l, .{ .layers = 4 }, &check_buf));
    // Step 6 made a plain directory, not an opaque one.
    l = Layer.at(6);
    l.set("/l/d", .directory);
    try expectEqual(@as(u32, 36), plan.checkLayers(&l, .{ .layers = 6 }, &check_buf));
    // Step 7: linked, but without the whiteout put with it; or linked
    // with the first half of its data only.
    l = Layer.at(7);
    l.set("/l/n", .file);
    try expectEqual(@as(u32, 37), plan.checkLayers(&l, .{ .layers = 7 }, &check_buf));
    l = Layer.at(7);
    l.files.put("/l/a", bytesOf(23, 3500));
    try expectEqual(@as(u32, 37), plan.checkLayers(&l, .{ .layers = 7 }, &check_buf));
    // A whiteout where a file is to be (and the file not moved).
    l = Layer.at(1);
    l.set("/l/m", .whiteout);

    try expectEqual(@as(u32, 31), plan.checkLayers(&l, .{ .layers = 1 }, &check_buf));
}

test "the layer's marks are taken by their numbers, within the steps" {
    var m: plan.Marks = .{};
    try std.testing.expect(m.take("layer3"));
    try expectEqual(@as(u64, 3), m.layers);
    try std.testing.expect(!m.take("layer0") and !m.take("layer8") and !m.take("layerx"));
}
