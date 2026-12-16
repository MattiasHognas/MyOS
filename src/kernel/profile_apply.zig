//! What a profile makes of a process at `execve`: the view, the network
//! grant and the limits it gives, made from those the process has
//! (`process.execve`, which puts them in once the new program is sure to
//! run). A profile only narrows: what it gives is the intersection of
//! what it lists with what the process had (`profile_table.intersect`,
//! `netgrant.intersect`), never more, whoever starts the program, user 0
//! too. It compiles to the same view (`view.applied`), grant and limits a
//! process can put on itself, applied by the kernel instead.
//!
//! A program with no profile of its own run as a person (an effective
//! user ID in `profile_table.isPerson`'s range) gets the default: the
//! system's tree as the loader listed it and the person's home to see,
//! the home, the person's runtime directory (`/run/user/<uid>`) and the
//! places for temporary files to change; its network,
//! names and limits stay as they are. User 0's programs and the
//! system's users' are not narrowed by default.

const std = @import("std");

const heap = @import("heap.zig");
const kview = @import("view.zig");
const netgrant = @import("netgrant.zig");
const profiles = @import("profiles.zig");
const table_fmt = @import("profile_table.zig");

/// What the profile gives; null where it leaves the process's as it is.
pub const Made = struct {
    view: ?*kview.View = null,
    net: ?*netgrant.Grant = null,
    limits: table_fmt.Limits = .{},

    pub fn drop(m: *Made) void {
        if (m.view) |v| kview.release(v);
        if (m.net) |g| netgrant.release(g, heap.allocator);
        m.* = .{};
    }
};

/// Whose rules apply: a program's profile (found in the table), or the
/// default for a person.
pub const Which = union(enum) {
    program: u32,
    person,
};

/// The key of what `which` of table `t` gives to user `uid`
/// (`view.View.key`).
pub fn keyOf(t: *const profiles.Table, which: *const Which, uid: u32) u64 {
    const low: u64 = switch (which.*) {
        .program => |index| index + 1,
        .person => 0x8000_0000 | @as(u64, uid),
    };
    return @as(u64, t.generation) << 32 | low;
}

/// What `which` of table `t` gives a process of user `uid` that has the
/// view `old_view` and the grant `old_net` (null: everything). The view
/// and the grant made hold the old ones (`parent`). What the same
/// profile gave already (`View.key`, `Grant.key`) is not made again.
pub noinline fn make(t: *const profiles.Table, which: *const Which, uid: u32, old_view: ?*kview.View, old_net: ?*netgrant.Grant) error{OutOfMemory}!Made {
    const key = keyOf(t, which, uid);
    var made: Made = .{};
    errdefer made.drop();
    const same_view = if (old_view) |v| v.key == key else false;
    const prog: ?table_fmt.Program = switch (which.*) {
        .program => |index| t.program(index),
        .person => null,
    };
    const of: ?*const table_fmt.Program = if (prog) |*p| p else null;
    if (!same_view) made.view = try viewOf(t, of, t.homeOf(uid), uid, old_view, key);
    if (of) |p| {
        const same_net = if (old_net) |g| g.key == key else false;
        if (!same_net) made.net = try grantOf(p, old_net, key);
        made.limits = p.limits;
    }
    return made;
}

/// Room for paths made the paths they are (`viewOf`).
const Room = struct {
    buf: []u8,
    at: usize = 0,
};

/// A list of paths made the paths they are, in a room.
const Paths = struct {
    room: *Room,
    /// Whose runtime directory `$XDG_RUNTIME_DIR` is.
    uid: u32,
    list: [][]const u8,
    n: usize = 0,

    /// `s` of a profile: its `~` made `home` (left out without a home) and
    /// its `$XDG_RUNTIME_DIR` the user's runtime directory, and in a view
    /// `v` with a root of its own, from that root.
    fn add(b: *Paths, s: []const u8, home: ?[]const u8, v: ?*const kview.View) void {
        const room = b.room.buf[b.room.at..];
        var out = table_fmt.expand(s, home, b.uid, room) orelse return;
        if (kview.isMoving(v)) out = kview.realOf(v, out, room) orelse return;
        if (out.len != 0 and out.ptr == room.ptr) b.room.at += out.len;
        b.put(out);
    }

    fn put(b: *Paths, s: []const u8) void {
        if (b.n == b.list.len) return;
        b.list[b.n] = s;
        b.n += 1;
    }

    /// The last one added, also in `to` (what is to be changed is to be
    /// seen too).
    fn alsoIn(b: *const Paths, before: usize, to: *Paths) void {
        if (b.n != before) to.put(b.list[before]);
    }

    fn items(b: *const Paths) []const []const u8 {
        return b.list[0..b.n];
    }
};

/// The view program profile `of` gives (`view.applied`), or with none a
/// person's default; made from `old`.
noinline fn viewOf(t: *const profiles.Table, of: ?*const table_fmt.Program, home: ?[]const u8, uid: u32, old: ?*kview.View, key: u64) error{OutOfMemory}!*kview.View {
    const extra = (if (home) |h| h.len else 0) + table_fmt.RUNTIME_MAX + kview.rootOf(old).len;
    // How many paths, and how much room they take made what they are.
    var count: usize = 0;
    var bytes: usize = 0;
    if (of) |p| {
        count = p.reads.count + p.writes.count;
        bytes = p.reads.bytes.len + p.writes.bytes.len;
    } else {
        count = t.system.len + 1 + table_fmt.PERSON_WRITES.len;
        for (t.system) |s| bytes += s.len;
        for (table_fmt.PERSON_WRITES) |s| bytes += s.len;
        if (home) |h| bytes += h.len;
    }
    bytes += count * extra;
    const seen: []const []const u8 = if (old) |v| v.prefixes else &.{"/"};
    const could: []const []const u8 = if (old) |v| v.writes orelse &.{"/"} else &.{"/"};
    const slots = try heap.allocator.alloc([]const u8, 2 * count + (seen.len + count) + (could.len + count) + kview.NAMES_MAX);
    defer heap.allocator.free(slots);
    const buf = try heap.allocator.alloc(u8, bytes);
    defer heap.allocator.free(buf);
    var room: Room = .{ .buf = buf };
    var reads: Paths = .{ .room = &room, .uid = uid, .list = slots[0..count] };
    var writes: Paths = .{ .room = &room, .uid = uid, .list = slots[count .. 2 * count] };
    if (of) |p| {
        var it = p.reads.iterator();
        while (it.next()) |s| reads.add(s, home, old);
        it = p.writes.iterator();
        while (it.next()) |s| {
            const before = writes.n;
            writes.add(s, home, old);
            writes.alsoIn(before, &reads);
        }
    } else {
        for (t.system) |s| reads.add(s, null, old);
        if (home) |h| {
            const before = writes.n;
            writes.add(h, null, old);
            writes.alsoIn(before, &reads);
        }
        for (table_fmt.PERSON_WRITES) |s| {
            const before = writes.n;
            writes.add(s, null, old);
            // The runtime directory is to be seen too: it is not of the
            // system's tree when `/run` is left out of it.
            if (s.len != 0 and s[0] == '$') writes.alsoIn(before, &reads);
        }
    }
    var at = 2 * count;
    const paths = slots[at..][0 .. seen.len + count];
    at += paths.len;
    const np = table_fmt.intersect(seen, reads.items(), paths);
    const wr = slots[at..][0 .. could.len + count];
    at += wr.len;
    const nw = table_fmt.intersect(could, writes.items(), wr);
    const names: ?[]const []const u8 = if (of) |p| namesOf(p.names, old, slots[at..][0..kview.NAMES_MAX]) else null;
    return kview.applied(old, paths[0..np], wr[0..nw], names, key);
}

/// The abstract names a profile's `names` give in view `v`, into `out`:
/// those of them `v` allows, and of `v`'s those under one of them; all of
/// the profile's where `v` allows any.
fn namesOf(listed: table_fmt.Strings, v: ?*const kview.View, out: [][]const u8) []const []const u8 {
    var n: usize = 0;
    const had: ?[]const []const u8 = if (v) |view| view.names else null;
    var it = listed.iterator();
    while (it.next()) |p| {
        const list = had orelse &.{p};
        for (list) |q| {
            const kept = if (std.mem.startsWith(u8, p, q)) p else if (std.mem.startsWith(u8, q, p)) q else continue;
            if (n == out.len) return out[0..n];
            out[n] = kept;
            n += 1;
        }
    }
    return out[0..n];
}

/// The network grant a program's profile gives, made from `old`.
noinline fn grantOf(p: *const table_fmt.Program, old: ?*netgrant.Grant, key: u64) error{OutOfMemory}!*netgrant.Grant {
    const g = try heap.allocator.create(netgrant.Grant);
    g.* = .{ .key = key };
    for (0..p.ruleCount()) |i| {
        const r = std.mem.bytesToValue(netgrant.Rule, p.rules[i * table_fmt.RULE_BYTES ..][0..table_fmt.RULE_BYTES]);
        g.count += netgrant.intersect(old, &.{r}, g.rules[g.count..]);
    }
    if (old) |o| _ = o.refs.fetchAdd(1, .monotonic);
    g.parent = old;
    return g;
}
