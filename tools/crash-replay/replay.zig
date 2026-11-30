//! The crash states of a recorded run (ALICE's method, Pillai et al.,
//! OSDI 2014), and a check of each.
//!
//! A run's record (`kernel/block/recorder.zig`, printed by the test kernel
//! as `MYOS_REC` lines) is its block writes and flushes in order. A flush
//! that returned means every write before it is on the medium; the writes
//! since the last flush may have reached it in any order, a block at a
//! time, or not at all. So the crash states are, for each stretch of
//! writes between two flushes (an epoch): the image with every earlier
//! epoch applied (what was durable), plus some of this epoch's block
//! writes. For an epoch of at most `MAX_SUBSET` block writes every subset
//! is tried (in the order they were written, a later write of a block
//! over an earlier one); for a longer one, every prefix, and every prefix
//! with one write missing. Each state is given to a check with the
//! durable image beside it.
//!
//! No dependencies beyond the standard library; tested on the host
//! (`tests/host/crash_replay_test.zig`).

const std = @import("std");

pub const BLOCK = 512;

/// One block written.
pub const Unit = struct { lba: u64, data: *const [BLOCK]u8 };

/// A run's events: a block written, a flush returned, and a mark the
/// program printed (`S <name>`: that an `fsync` of its had returned, so
/// that the check knows from where on its promise holds).
pub const Event = union(enum) { write: Unit, flush, mark: []const u8 };

/// Epochs this long or shorter are tried in every subset: 2^12 states.
pub const MAX_SUBSET = 12;

pub const ParseError = error{ BadLine, OutOfMemory, NoRecord };

/// The events of the `MYOS_REC` lines in `log` between `MYOS_REC BEGIN`
/// and `MYOS_REC END`: `MYOS_REC W <lba> <block in hex>` and `MYOS_REC F`.
/// The data is kept in `arena`.
pub fn parse(arena: std.mem.Allocator, log: []const u8) ParseError![]Event {
    return parseTagged(arena, log, "MYOS_REC");
}

/// `parse` of the lines that start with `tag` (and a space) instead, and
/// their marks too: `<tag> S <name>`.
pub fn parseTagged(arena: std.mem.Allocator, log: []const u8, tag: []const u8) ParseError![]Event {
    var events: std.ArrayList(Event) = .empty;
    var lines = std.mem.splitScalar(u8, log, '\n');
    var inside = false;
    var seen = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!std.mem.startsWith(u8, line, tag) or line.len <= tag.len or line[tag.len] != ' ') continue;
        const rest = line[tag.len + 1 ..];
        if (std.mem.eql(u8, rest, "BEGIN")) {
            inside = true;
            seen = true;
            continue;
        }
        if (!inside) continue;
        if (std.mem.eql(u8, rest, "END")) break;
        if (std.mem.eql(u8, rest, "F")) {
            try events.append(arena, .flush);
            continue;
        }
        if (std.mem.startsWith(u8, rest, "S ")) {
            try events.append(arena, .{ .mark = try arena.dupe(u8, rest[2..]) });
            continue;
        }
        if (!std.mem.startsWith(u8, rest, "W ")) return error.BadLine;
        var words = std.mem.tokenizeScalar(u8, rest[2..], ' ');
        const lba = std.fmt.parseInt(u64, words.next() orelse return error.BadLine, 10) catch return error.BadLine;
        const hex = words.next() orelse return error.BadLine;
        if (hex.len != 2 * BLOCK or words.next() != null) return error.BadLine;
        const data = try arena.create([BLOCK]u8);
        _ = std.fmt.hexToBytes(data, hex) catch return error.BadLine;
        try events.append(arena, .{ .write = .{ .lba = lba, .data = data } });
    }
    if (!seen) return error.NoRecord;
    return events.toOwnedSlice(arena);
}

pub const Result = struct {
    /// Crash states checked.
    states: usize = 0,
    /// Of them, the ones the check refused.
    failures: usize = 0,
    epochs: usize = 0,
    /// The first refused: its epoch, and which of its writes it had
    /// (a mask of the first 64).
    first_epoch: ?usize = null,
    first_mask: u64 = 0,
};

/// The check of one crash state: `state` is the image after the crash,
/// `durable` what was on the medium for sure. True if it is consistent.
pub const Check = *const fn (ctx: *anyopaque, state: []const u8, durable: []const u8) bool;

/// Told of a mark (`Event.mark`) before the states it holds for are tried.
pub const OnMark = *const fn (ctx: *anyopaque, name: []const u8) void;

/// Try every crash state of `events` from the image `base` (changed: it
/// ends as the run left it, every write applied). A mark is given to
/// `on_mark` before the states of the epoch it is in: it was printed after
/// the flush that began that epoch had returned, so what it promises is
/// durable in all of them.
pub fn explore(gpa: std.mem.Allocator, base: []u8, events: []const Event, ctx: *anyopaque, check: Check) error{ OutOfMemory, OutOfRange }!Result {
    return exploreMarked(gpa, base, events, ctx, check, null);
}

pub fn exploreMarked(gpa: std.mem.Allocator, base: []u8, events: []const Event, ctx: *anyopaque, check: Check, on_mark: ?OnMark) error{ OutOfMemory, OutOfRange }!Result {
    const state = try gpa.dupe(u8, base);
    defer gpa.free(state);
    const durable = base;
    var r: Result = .{};
    var start: usize = 0;
    var i: usize = 0;
    while (i <= events.len) : (i += 1) {
        if (i < events.len and events[i] != .flush) continue;
        // The writes of events[start..i]: one epoch.
        var units: std.ArrayList(Unit) = .empty;
        defer units.deinit(gpa);
        for (events[start..i]) |e| switch (e) {
            .write => |w| try units.append(gpa, w),
            .mark => |name| if (on_mark) |f| f(ctx, name),
            .flush => unreachable,
        };
        for (units.items) |u| if ((u.lba + 1) * BLOCK > base.len) return error.OutOfRange;
        try tryEpoch(&r, state, durable, units.items, ctx, check);
        // The epoch is durable now.
        for (units.items) |u| @memcpy(durable[@intCast(u.lba * BLOCK)..][0..BLOCK], u.data);
        @memcpy(state, durable); // (only its blocks differ; small images in tests)
        r.epochs += 1;
        start = i + 1;
    }
    return r;
}

fn tryEpoch(r: *Result, state: []u8, durable: []const u8, units: []const Unit, ctx: *anyopaque, check: Check) error{OutOfMemory}!void {
    const n = units.len;
    if (n <= MAX_SUBSET) {
        const all = @as(u64, 1) << @intCast(n);
        var mask: u64 = 0;
        while (mask < all) : (mask += 1) tryState(r, state, durable, units, mask, ctx, check);
        return;
    }
    // Prefixes, and prefixes with one write missing (masks of the first
    // 64; beyond that the units are counted by position alone).
    for (0..n + 1) |k| {
        tryPrefix(r, state, durable, units, k, null, ctx, check);
        for (0..k) |skip| tryPrefix(r, state, durable, units, k, skip, ctx, check);
    }
}

fn tryState(r: *Result, state: []u8, durable: []const u8, units: []const Unit, mask: u64, ctx: *anyopaque, check: Check) void {
    for (units, 0..) |u, j| {
        if (mask & (@as(u64, 1) << @intCast(j)) != 0) @memcpy(state[@intCast(u.lba * BLOCK)..][0..BLOCK], u.data);
    }
    judge(r, state, durable, mask, ctx, check);
    for (units) |u| {
        const at: usize = @intCast(u.lba * BLOCK);
        @memcpy(state[at..][0..BLOCK], durable[at..][0..BLOCK]);
    }
}

fn tryPrefix(r: *Result, state: []u8, durable: []const u8, units: []const Unit, k: usize, skip: ?usize, ctx: *anyopaque, check: Check) void {
    var mask: u64 = 0;
    for (units[0..k], 0..) |u, j| {
        if (skip == j) continue;
        @memcpy(state[@intCast(u.lba * BLOCK)..][0..BLOCK], u.data);
        if (j < 64) mask |= @as(u64, 1) << @intCast(j);
    }
    judge(r, state, durable, mask, ctx, check);
    for (units[0..k]) |u| {
        const at: usize = @intCast(u.lba * BLOCK);
        @memcpy(state[at..][0..BLOCK], durable[at..][0..BLOCK]);
    }
}

fn judge(r: *Result, state: []const u8, durable: []const u8, mask: u64, ctx: *anyopaque, check: Check) void {
    r.states += 1;
    if (check(ctx, state, durable)) return;
    r.failures += 1;
    if (r.first_epoch == null) {
        r.first_epoch = r.epochs;
        r.first_mask = mask;
    }
}
