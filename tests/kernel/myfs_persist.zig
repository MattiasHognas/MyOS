//! What the "persist" scenario's ring-3 program (`tests/user/myfs_persist.zig`)
//! does to the test disk's myfs volume in the first boot, and the promises
//! checked of what is on it after: in the second boot by the same program,
//! and on every crash state of the first boot's block writes by
//! `tools/crash-replay --myfs`. One file, so the three agree.
//!
//! The program, in `DIR` on the volume: directories three deep; a file
//! written and `fsync`ed (`synced`), and one at the bottom of the deep
//! directories (`deep`); a file replaced three times by writing a
//! temporary file and renaming it over (`state`), `fsync`ed after the
//! first two renames only; a file written and never synced (`unsynced`);
//! and a file written and synced, then removed without a sync (`gone`);
//! and a file made its size with `ftruncate`, written through a shared
//! mapping and synced with `msync(MS_SYNC)` (`mapped`, `filemap.zig`).
//! After each `fsync` (or `msync`) returns it prints `MYOS_MYFS_REC S
//! <mark>`, so the replay knows from where on the promise holds.
//!
//! The promises: once its mark is printed, a synced file is there and
//! whole (`mapped` too); `state` is always one whole version (never
//! torn, never a mix, never missing once the first rename is synced, and
//! at least the last one synced); `unsynced` is missing or a prefix of
//! what was written (the writes are in order, and a commit is whole);
//! `gone` is missing or whole. No dependencies beyond the standard
//! library.

const std = @import("std");

pub const DIR = "/p";
pub const DEEP_DIRS = [_][]const u8{ "/p/a", "/p/a/b", "/p/a/b/c" };

pub const File = struct { path: []const u8, seed: u64, len: usize };

pub const synced: File = .{ .path = "/p/synced", .seed = 1, .len = 40000 };
pub const deep: File = .{ .path = "/p/a/b/c/deep", .seed = 2, .len = 5000 };
pub const unsynced: File = .{ .path = "/p/unsynced", .seed = 7, .len = 20000 };
pub const gone: File = .{ .path = "/p/gone", .seed = 9, .len = 3000 };
pub const mapped: File = .{ .path = "/p/mapped", .seed = 11, .len = 10000 };
pub const STATE = "/p/state";
pub const STATE_TMP = "/p/state.tmp";
/// Versions of `state`; the first `STATE_SYNCED` are synced after their rename.
pub const STATE_VERSIONS = 3;
pub const STATE_SYNCED = 2;

pub fn stateFile(version: u64) File {
    return .{ .path = STATE, .seed = 100 + version, .len = 6000 + 1000 * @as(usize, @intCast(version)) };
}

/// Byte `i` of a file written with `seed`: never 0, so a hole or a block
/// that never got there is told apart.
pub fn byte(seed: u64, i: usize) u8 {
    const x = (@as(u64, i) +% seed *% 0x9E37_79B9) *% 0x2545_F491;
    return @as(u8, @truncate(x >> 24)) | 1;
}

pub fn fill(f: File, buf: []u8) void {
    for (buf[0..f.len], 0..) |*b, i| b.* = byte(f.seed, i);
}

/// Whether `data` is the first `data.len` bytes of `f`.
pub fn isPrefix(f: File, data: []const u8) bool {
    if (data.len > f.len) return false;
    for (data, 0..) |b, i| if (b != byte(f.seed, i)) return false;
    return true;
}

/// Which `fsync`s have returned (the marks printed).
pub const Marks = struct {
    synced: bool = false,
    deep: bool = false,
    /// The last version of `state` synced (0: none).
    state: u64 = 0,
    gone: bool = false,
    mapped: bool = false,

    /// All of them: what the second boot knows.
    pub const all: Marks = .{ .synced = true, .deep = true, .state = STATE_SYNCED, .gone = true, .mapped = true };

    /// Take the mark named `name` (`MYOS_MYFS_REC S <name>`); false for
    /// one that is not.
    pub fn take(m: *Marks, name: []const u8) bool {
        if (std.mem.eql(u8, name, "synced")) {
            m.synced = true;
        } else if (std.mem.eql(u8, name, "deep")) {
            m.deep = true;
        } else if (std.mem.eql(u8, name, "gone")) {
            m.gone = true;
        } else if (std.mem.eql(u8, name, "mapped")) {
            m.mapped = true;
        } else if (std.mem.startsWith(u8, name, "state")) {
            m.state = std.fmt.parseInt(u64, name["state".len..], 10) catch return false;
        } else return false;
        return true;
    }
};

/// The largest file of the plan, and a byte more: the size of the buffer
/// `check` reads into, so that a file too large is never taken for one.
pub const MAX_LEN = 40000;
pub const BUF_LEN = MAX_LEN + 1;

/// Check the promises on a volume, read through `reader`, which has
/// `fn contents(reader, path: []const u8, buf: []u8) ?[]const u8`: the
/// file's bytes, as many as `buf` (`BUF_LEN` long) holds, or null if
/// there is none or it cannot be read. Returns 0, or the number of the
/// promise broken.
pub fn check(reader: anytype, marks: Marks, buf: []u8) u32 {
    // Synced files: there and whole.
    if (marks.synced and !whole(reader, synced, buf)) return 1;
    if (marks.deep and !whole(reader, deep, buf)) return 2;
    // Written through a shared mapping, `msync`ed: there and whole.
    if (marks.mapped and !whole(reader, mapped, buf)) return 8;
    // `state`: one whole version, at least the last synced.
    if (reader.contents(STATE, buf)) |data| {
        var version: u64 = 1;
        const ok = while (version <= STATE_VERSIONS) : (version += 1) {
            const f = stateFile(version);
            if (data.len == f.len and isPrefix(f, data)) break true;
        } else false;
        if (!ok) return 3;
        if (version < marks.state) return 4;
    } else if (marks.state != 0) return 5;
    // `unsynced`: missing, or a prefix.
    if (reader.contents(unsynced.path, buf)) |data| {
        if (!isPrefix(unsynced, data)) return 6;
    }
    // `gone`: missing, or whole.
    if (reader.contents(gone.path, buf)) |data| {
        if (data.len != gone.len or !isPrefix(gone, data)) return 7;
    }
    return 0;
}

fn whole(reader: anytype, f: File, buf: []u8) bool {
    const data = reader.contents(f.path, buf) orelse return false;
    return data.len == f.len and isPrefix(f, data);
}
