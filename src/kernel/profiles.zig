//! The kernel's table of profiles: what a program is narrowed to at
//! `execve`, by its path (`docs/decisions.md`, "Profiles come before the
//! first desktop"). The loader in user space (`app/bin/profiles.zig`)
//! reads the profile files and gives the whole table at once
//! (`myos_profiles`); the format and the rules are `profile_table.zig`'s.
//!
//! A table given replaces the one there whole, or nothing changes: it is
//! checked all through first (`profile_table.validate`), then put in with
//! one store. An `execve` holds the table it looked at until it has made
//! what it applies; a program started before the change keeps what it
//! got. Until a table is loaded, nothing is applied (profiles are off).

const std = @import("std");

const heap = @import("heap.zig");
const table_fmt = @import("profile_table.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;

pub const Program = table_fmt.Program;

/// A table, as the kernel keeps it: its bytes, its programs sorted by
/// path (for a binary search at every `execve`), and the paths of the
/// system's tree for a person's programs.
pub const Table = struct {
    refs: std.atomic.Value(u32) = .init(1),
    bytes: []u8,
    /// Where each program's record body is, sorted by its path.
    programs: []Entry,
    system: [][]const u8,
    /// Which load it was, from 1: part of the key of what it applies
    /// (`view.View.key`).
    generation: u32,

    pub const Entry = struct { path: []const u8, body: []const u8 };

    /// The index of the profile of the program at `path` (the path it is,
    /// links followed); null if it has none.
    pub fn find(t: *const Table, path: []const u8) ?u32 {
        var lo: usize = 0;
        var hi: usize = t.programs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, t.programs[mid].path, path)) {
                .eq => return @intCast(mid),
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }

    /// The profile at `index` (`find`); the table was checked whole when
    /// it was loaded.
    pub fn program(t: *const Table, index: u32) Program {
        return table_fmt.programOf(t.programs[index].body) catch unreachable;
    }

    /// The home of user `uid`, as the loader gave it.
    pub fn homeOf(t: *const Table, uid: u32) ?[]const u8 {
        return table_fmt.homeOf(t.bytes, uid);
    }
};

var lock: SpinLock = .{ .rank = .condition };
var current: ?*Table = null;
var generations: u32 = 0;

/// The table now, held (`release`); null: none is loaded.
pub fn acquire() ?*Table {
    // (Most `execve`s, with none loaded, look no further.)
    if (@atomicLoad(?*Table, &current, .acquire) == null) return null;
    const held = lock.acquire();
    defer lock.release(held);
    const t = current orelse return null;
    _ = t.refs.fetchAdd(1, .monotonic);
    return t;
}

pub fn release(t: *Table) void {
    if (t.refs.fetchSub(1, .acq_rel) != 1) return;
    heap.allocator.free(t.bytes);
    heap.allocator.free(t.programs);
    heap.allocator.free(t.system);
    heap.allocator.destroy(t);
}

pub const LoadError = error{ Invalid, OutOfMemory };

/// Put in `bytes` (a copy the kernel owns, which it takes) as the table,
/// in place of the one there; on an error nothing changes and `bytes`
/// is freed. The number of programs it has.
pub fn load(bytes: []u8) LoadError!usize {
    errdefer heap.allocator.free(bytes);
    const counts = table_fmt.validate(bytes) catch return error.Invalid;
    const programs = try heap.allocator.alloc(Table.Entry, counts.programs);
    errdefer heap.allocator.free(programs);
    const system = try heap.allocator.alloc([]const u8, counts.system);
    errdefer heap.allocator.free(system);
    var np: usize = 0;
    var ns: usize = 0;
    var records: table_fmt.Records = .{ .table = bytes };
    while (records.next()) |rec| switch (rec.kind) {
        table_fmt.PROGRAM => {
            const prog = table_fmt.programOf(rec.body) catch unreachable;
            programs[np] = .{ .path = prog.path, .body = rec.body };
            np += 1;
        },
        table_fmt.SYSTEM => {
            system[ns] = rec.body;
            ns += 1;
        },
        else => {},
    };
    // (In place, with a small frame: `std.mem.sort` keeps a buffer on the
    // kernel stack.)
    std.sort.heap(Table.Entry, programs, {}, struct {
        fn less(_: void, a: Table.Entry, b: Table.Entry) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.less);
    // One profile for a program: the loader chose it already.
    for (programs[0..np -| 1], 0..) |e, i| {
        if (std.mem.eql(u8, e.path, programs[i + 1].path)) return error.Invalid;
    }
    const t = try heap.allocator.create(Table);
    const old = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        generations +%= 1;
        if (generations == 0) generations = 1;
        t.* = .{ .bytes = bytes, .programs = programs, .system = system, .generation = generations };
        const old = current;
        @atomicStore(?*Table, &current, t, .release);
        break :blk old;
    };
    if (old) |o| release(o);
    return np;
}

/// The number of programs of the table loaded now; null: none is.
pub fn count() ?usize {
    const t = acquire() orelse return null;
    defer release(t);
    return t.programs.len;
}

/// No table any more: profiles off, as before the first load (the
/// kernel's tests, so that what they loaded is not left to the others).
pub fn unload() void {
    const old = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        const old = current;
        @atomicStore(?*Table, &current, null, .release);
        break :blk old;
    };
    if (old) |o| release(o);
}
