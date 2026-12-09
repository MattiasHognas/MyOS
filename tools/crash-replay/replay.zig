//! The crash states of a recorded run (ALICE's method, Pillai et al.,
//! OSDI 2014), and a check of each.
//!
//! A run's record (`kernel/block/recorder.zig`, printed by the test kernel
//! as `MYOS_REC` lines) is its block writes and flushes in order, each
//! write request's blocks together (`R <blocks>` before them). A flush
//! that returned means every write before it is on the medium; the writes
//! since the last flush may have reached it in any order, a block at a
//! time, or not at all: requests in flight together end in any order, and
//! a request of many blocks is not atomic (NVMe promises nothing across
//! blocks). So the crash states are, for each stretch of writes between
//! two flushes (an epoch): the image with every earlier epoch applied
//! (what was durable), plus some of this epoch's block writes. For an
//! epoch of at most `MAX_SUBSET` block writes every subset is tried (in
//! the order they were written, a later write of a block over an earlier
//! one); for a longer one, every prefix, and every prefix with one write
//! missing; and, by requests: every subset of whole requests (when there
//! are at most `MAX_SUBSET`: a later request done before an earlier one),
//! and each request of several blocks torn from the other end (every
//! suffix of it, with the rest of the epoch there or not: the end of a
//! request landed, its start not). Each state is given to a check with
//! the durable image beside it. A write with Force Unit Access (`D` after
//! its request) ends an epoch too, but makes only itself durable: the
//! writes before it that no flush followed are carried into the next
//! epoch, still there or not.
//!
//! No dependencies beyond the standard library; tested on the host
//! (`tests/host/crash_replay_test.zig`).

const std = @import("std");

pub const BLOCK = 512;

/// One block written, by request `req` (blocks of one request have the
/// same number, and are next to each other in the record).
pub const Unit = struct { lba: u64, data: *const [BLOCK]u8, req: u32 = 0 };

/// A run's events: a block written, a flush returned, a write with Force
/// Unit Access returned (`durable`: the request of the writes just before
/// it is on the medium, and nothing else that was not already), and a
/// mark the program printed (`S <name>`: that an `fsync` of its had
/// returned, so that the check knows from where on its promise holds).
pub const Event = union(enum) { write: Unit, flush, durable, mark: []const u8 };

/// Epochs this long or shorter are tried in every subset: 2^12 states.
pub const MAX_SUBSET = 12;

pub const ParseError = error{ BadLine, OutOfMemory, NoRecord };

/// The events of the `MYOS_REC` lines in `log` between `MYOS_REC BEGIN`
/// and `MYOS_REC END`: `MYOS_REC W <lba> <block in hex>`, `MYOS_REC F`,
/// `MYOS_REC D` (after the lines of a request written with Force Unit
/// Access), and `MYOS_REC R <blocks>`, which makes the next `<blocks>` `W` lines
/// one request (a `W` line outside one is a request of its own). The data
/// is kept in `arena`.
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
    // The request the next `W` line is in, and how many of its lines are
    // still to come (0: the next is a request of its own).
    var req: u32 = 0;
    var left: u64 = 0;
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
            if (left != 0) return error.BadLine; // a request cut short
            try events.append(arena, .flush);
            continue;
        }
        if (std.mem.eql(u8, rest, "D")) {
            // After a request's lines, whole, and only after a write.
            if (left != 0 or events.items.len == 0 or events.items[events.items.len - 1] != .write) return error.BadLine;
            try events.append(arena, .durable);
            continue;
        }
        if (std.mem.startsWith(u8, rest, "R ")) {
            if (left != 0) return error.BadLine;
            left = std.fmt.parseInt(u64, rest[2..], 10) catch return error.BadLine;
            if (left == 0) return error.BadLine;
            req += 1;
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
        if (left == 0) req += 1 else left -= 1;
        try events.append(arena, .{ .write = .{ .lba = lba, .data = data, .req = req } });
    }
    if (left != 0) return error.BadLine;
    if (!seen) return error.NoRecord;
    return events.toOwnedSlice(arena);
}

/// What a replay found.
pub const Result = struct {
    /// Crash states checked.
    states: usize = 0,
    /// Of them, those made by requests (long epochs only): subsets of
    /// whole requests, and requests torn from the other end.
    request_subsets: usize = 0,
    torn_requests: usize = 0,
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

/// `explore`, with each mark given to `on_mark`.
pub fn exploreMarked(gpa: std.mem.Allocator, base: []u8, events: []const Event, ctx: *anyopaque, check: Check, on_mark: ?OnMark) error{ OutOfMemory, OutOfRange }!Result {
    const state = try gpa.dupe(u8, base);
    defer gpa.free(state);
    const durable = base;
    var r: Result = .{};
    // The writes not yet known to be on the medium: since the last flush,
    // less those written with Force Unit Access.
    var units: std.ArrayList(Unit) = .empty;
    defer units.deinit(gpa);
    var i: usize = 0;
    while (i <= events.len) : (i += 1) {
        const e: Event = if (i < events.len) events[i] else .flush;
        switch (e) {
            .write => |w| {
                if ((w.lba + 1) * BLOCK > base.len) return error.OutOfRange;
                try units.append(gpa, w);
                continue;
            },
            .mark => |name| {
                if (on_mark) |f| f(ctx, name);
                continue;
            },
            .flush, .durable => {},
        }
        // An epoch ends: every state up to here, with what is not yet on
        // the medium there or not.
        try tryEpoch(gpa, &r, state, durable, units.items, ctx, check);
        r.epochs += 1;
        if (e == .flush) {
            // All of it is on the medium now.
            for (units.items) |u| @memcpy(durable[@intCast(u.lba * BLOCK)..][0..BLOCK], u.data);
            units.clearRetainingCapacity();
        } else {
            // Only the request just written: on the medium, and out of the
            // writes still in question (with any earlier write of the same
            // blocks, which it is over). The rest carry on into the next
            // epoch, still there or not.
            const req = units.items[units.items.len - 1].req;
            var first = units.items.len - 1;
            while (first > 0 and units.items[first - 1].req == req) first -= 1;
            const done = units.items[first..];
            for (done) |u| @memcpy(durable[@intCast(u.lba * BLOCK)..][0..BLOCK], u.data);
            var keep: usize = 0;
            for (units.items[0..first]) |u| {
                const over = for (done) |d| {
                    if (d.lba == u.lba) break true;
                } else false;
                if (over) continue;
                units.items[keep] = u;
                keep += 1;
            }
            units.shrinkRetainingCapacity(keep);
        }
        @memcpy(state, durable); // (only its blocks differ; small images in tests)
    }
    return r;
}

fn tryEpoch(gpa: std.mem.Allocator, r: *Result, state: []u8, durable: []const u8, units: []const Unit, ctx: *anyopaque, check: Check) error{OutOfMemory}!void {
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
    try tryRequests(gpa, r, state, durable, units, ctx, check);
}

/// A request's blocks: `units[start..end]`.
const Request = struct { start: usize, end: usize };

/// The states of a long epoch made by its requests: every subset of whole
/// requests (if there are at most `MAX_SUBSET`; those that are prefixes
/// are tried already), and each request of several blocks with only a
/// suffix of it there (from its second block on, ...), with the rest of
/// the epoch there and without it.
fn tryRequests(gpa: std.mem.Allocator, r: *Result, state: []u8, durable: []const u8, units: []const Unit, ctx: *anyopaque, check: Check) error{OutOfMemory}!void {
    var reqs: std.ArrayList(Request) = .empty;
    defer reqs.deinit(gpa);
    var i: usize = 0;
    while (i < units.len) {
        var j = i + 1;
        while (j < units.len and units[j].req == units[i].req) j += 1;
        try reqs.append(gpa, .{ .start = i, .end = j });
        i = j;
    }
    const take = try gpa.alloc(bool, units.len);
    defer gpa.free(take);
    if (reqs.items.len > 1 and reqs.items.len <= MAX_SUBSET) {
        const all = @as(u64, 1) << @intCast(reqs.items.len);
        var mask: u64 = 1;
        while (mask < all) : (mask += 1) {
            if (mask & (mask + 1) == 0) continue; // the first k requests: a prefix
            for (reqs.items, 0..) |q, k| @memset(take[q.start..q.end], mask & (@as(u64, 1) << @intCast(k)) != 0);
            tryTaken(r, state, durable, units, take, ctx, check);
            r.request_subsets += 1;
        }
    }
    for (reqs.items) |q| {
        if (q.end - q.start < 2) continue;
        for (q.start + 1..q.end) |from| {
            for ([_]bool{ false, true }) |rest| {
                @memset(take, rest);
                @memset(take[q.start..from], false);
                @memset(take[from..q.end], true);
                tryTaken(r, state, durable, units, take, ctx, check);
                r.torn_requests += 1;
            }
        }
    }
}

/// The state with the units `take` says applied, in the order written.
fn tryTaken(r: *Result, state: []u8, durable: []const u8, units: []const Unit, take: []const bool, ctx: *anyopaque, check: Check) void {
    var mask: u64 = 0;
    for (units, take, 0..) |u, t, j| {
        if (!t) continue;
        @memcpy(state[@intCast(u.lba * BLOCK)..][0..BLOCK], u.data);
        if (j < 64) mask |= @as(u64, 1) << @intCast(j);
    }
    judge(r, state, durable, mask, ctx, check);
    for (units) |u| {
        const at: usize = @intCast(u.lba * BLOCK);
        @memcpy(state[at..][0..BLOCK], durable[at..][0..BLOCK]);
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
