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
    /// The .NET program's: the last save of its settings known to be on
    /// the disk, and the lines of its log that are (0: none).
    net_state: u64 = 0,
    net_log: u64 = 0,
    /// The last step of the layer's operations synced (0: none).
    layers: u64 = 0,
    /// The last step of the syncs that commit nothing (0: none).
    skips: u64 = 0,

    /// All of them: what the second boot knows.
    pub const all: Marks = .{ .synced = true, .deep = true, .state = STATE_SYNCED, .gone = true, .mapped = true, .layers = LAYER_STEPS, .skips = SKIP_STEPS };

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
        } else if (std.mem.startsWith(u8, name, "nstate")) {
            m.net_state = std.fmt.parseInt(u64, name["nstate".len..], 10) catch return false;
        } else if (std.mem.startsWith(u8, name, "nlog")) {
            m.net_log = std.fmt.parseInt(u64, name["nlog".len..], 10) catch return false;
        } else if (std.mem.startsWith(u8, name, "skip")) {
            m.skips = std.fmt.parseInt(u64, name["skip".len..], 10) catch return false;
            if (m.skips == 0 or m.skips > SKIP_STEPS) return false;
        } else if (std.mem.startsWith(u8, name, "layer")) {
            m.layers = std.fmt.parseInt(u64, name["layer".len..], 10) catch return false;
            if (m.layers == 0 or m.layers > LAYER_STEPS) return false;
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
    return checkNet(reader, marks, buf);
}

// ---------------------------------------------------------------------
// The .NET program (`tests/fixtures/src/dotnet-persist/Program.cs`)
//
// In `NET_DIR` on the volume, as .NET programs save: `settings.json`
// written three times, each time to `settings.json.tmp`, synced
// (`FileStream.Flush(true)`: `fsync`) and moved over the old file
// (`File.Move`, then with `overwrite`, then `File.Replace` with a backup,
// `settings.bak`: `link` and `rename`); a line appended to `log.txt` and
// synced after each save, and one more; `cache.bin` written and never
// synced. .NET has no call that syncs a directory, so a save's mark
// (`nstate<n>`) is printed once the log's line after it is synced, which
// on myfs is a commit of everything before it (`docs/persistence.md`).
//
// The promises: `settings.json` is missing (before the first save is on
// the disk) or one whole version, never torn, empty or a mix, and at
// least the last one marked; `settings.bak` is missing or the second
// version whole; `log.txt` is missing or whole lines from the first on
// (a prefix of what was written), at least as many as were marked;
// `cache.bin` is missing or a prefix of what was written.

pub const NET_DIR = "/n";
pub const NET_STATE = "/n/settings.json";
pub const NET_BACKUP = "/n/settings.bak";
pub const NET_LOG = "/n/log.txt";
pub const NET_CACHE = "/n/cache.bin";
pub const NET_VERSIONS = 3;
pub const NET_LOG_LINES = 4;
pub const NET_LINE = 32;
pub const NET_CACHE_LEN = 20000;

pub fn netStateLen(version: u64) usize {
    return 5000 + 1000 * @as(usize, @intCast(version));
}

/// Byte `i` of what the program writes with `seed` (a version of the
/// settings, or 9 for the cache): never 0.
pub fn netByte(seed: u64, i: usize) u8 {
    return @intCast((i * 31 + @as(usize, @intCast(seed)) * 7) % 251 + 1);
}

fn netIsPrefix(seed: u64, data: []const u8) bool {
    for (data, 0..) |b, i| if (b != netByte(seed, i)) return false;
    return true;
}

/// Byte `j` of line `k` (from 1) of the log: 31 letters and a newline.
pub fn netLineByte(k: usize, j: usize) u8 {
    return if (j == NET_LINE - 1) '\n' else 'a' + @as(u8, @intCast((k + j) % 26));
}

/// The .NET program's promises (see above): 0, or the number of the one
/// broken (from 10).
pub fn checkNet(reader: anytype, marks: Marks, buf: []u8) u32 {
    if (reader.contents(NET_STATE, buf)) |data| {
        var version: u64 = 1;
        const ok = while (version <= NET_VERSIONS) : (version += 1) {
            if (data.len == netStateLen(version) and netIsPrefix(version, data)) break true;
        } else false;
        if (!ok) return 10;
        if (version < marks.net_state) return 11;
    } else if (marks.net_state != 0) return 12;
    if (reader.contents(NET_BACKUP, buf)) |data| {
        if (data.len != netStateLen(2) or !netIsPrefix(2, data)) return 13;
    }
    if (reader.contents(NET_LOG, buf)) |data| {
        if (data.len > NET_LOG_LINES * NET_LINE) return 14;
        for (data, 0..) |b, i| if (b != netLineByte(i / NET_LINE + 1, i % NET_LINE)) return 14;
        if (data.len < marks.net_log * NET_LINE) return 15;
    } else if (marks.net_log != 0) return 16;
    if (reader.contents(NET_CACHE, buf)) |data| {
        if (data.len > NET_CACHE_LEN or !netIsPrefix(9, data)) return 17;
    }
    return 0;
}

fn whole(reader: anytype, f: File, buf: []u8) bool {
    const data = reader.contents(f.path, buf) orelse return false;
    return data.len == f.len and isPrefix(f, data);
}

// ---------------------------------------------------------------------
// A layer's operations (`tests/kernel/myfs_cases.zig`'s `persistLayers`)
//
// After the programs, the kernel does in `LAYER_DIR` what an overlay
// does to its writable layer, through the calls it makes (`vfs.Fs`'s
// `whiteout`, `rename_whiteout`, `rmdir_whiteout`, `mkdir_opaque`,
// `create_unnamed` and `link_unnamed`), each one of myfs's operations:
// step 1 makes the names with ordinary calls; each later step is one of
// those calls. After each step it syncs and prints the mark `layer<n>`;
// in step 7 it also syncs between writing the file with no name and
// linking it (the file then on the orphan list).
//
// The promise: once a mark is printed, the names under `LAYER_DIR` are
// exactly as after that step or a later one, never between two steps
// (each call is whole or not there), and a file named is whole (the
// file with no name linked with all of its data). Before the first mark,
// nothing is promised.

pub const LAYER_DIR = "/l";
pub const LAYER_STEPS = 7;

/// What a name is, as the check sees it.
pub const LayerKind = enum { none, file, directory, opaque_dir, whiteout, other };

/// What a name must be after a step: for a file, which file's bytes.
pub const LayerWant = struct { kind: LayerKind, seed: u64 = 0, len: usize = 0 };

/// The files of the layer's steps.
pub const layer_a: File = .{ .path = "/l/a", .seed = 20, .len = 3000 };
pub const layer_m: File = .{ .path = "/l/m", .seed = 21, .len = 2000 };
pub const layer_x: File = .{ .path = "/l/d/x", .seed = 22, .len = 1000 };
/// The file made with no name and linked at `/l/a` (written in two
/// halves, a sync between them).
pub const layer_u: File = .{ .path = "/l/a", .seed = 23, .len = 7000 };

/// The names the check looks at.
pub const LAYER_PATHS = [_][]const u8{ "/l", "/l/a", "/l/m", "/l/n", "/l/d", "/l/d/x" };

fn wantFile(f: File) LayerWant {
    return .{ .kind = .file, .seed = f.seed, .len = f.len };
}

const L_NONE: LayerWant = .{ .kind = .none };
const L_WHITEOUT: LayerWant = .{ .kind = .whiteout };
const L_DIR: LayerWant = .{ .kind = .directory };
const L_OPAQUE: LayerWant = .{ .kind = .opaque_dir };

/// What each of `LAYER_PATHS` is after each step (0: before the first).
pub const layer_states = [LAYER_STEPS + 1][LAYER_PATHS.len]LayerWant{
    // Before.
    .{ L_NONE, L_NONE, L_NONE, L_NONE, L_NONE, L_NONE },
    // 1: `/l`, `/l/a`, `/l/m`, `/l/d` and `/l/d/x` made.
    .{ L_DIR, wantFile(layer_a), wantFile(layer_m), L_NONE, L_DIR, wantFile(layer_x) },
    // 2: a whiteout over `/l/a`.
    .{ L_DIR, L_WHITEOUT, wantFile(layer_m), L_NONE, L_DIR, wantFile(layer_x) },
    // 3: `/l/m` renamed to `/l/n`, a whiteout left.
    .{ L_DIR, L_WHITEOUT, L_WHITEOUT, wantFile(layer_m), L_DIR, wantFile(layer_x) },
    // 4: a whiteout over `/l/d/x`.
    .{ L_DIR, L_WHITEOUT, L_WHITEOUT, wantFile(layer_m), L_DIR, L_WHITEOUT },
    // 5: `/l/d`, empty but for the whiteout, removed, a whiteout left.
    .{ L_DIR, L_WHITEOUT, L_WHITEOUT, wantFile(layer_m), L_WHITEOUT, L_NONE },
    // 6: `/l/d` made again, opaque.
    .{ L_DIR, L_WHITEOUT, L_WHITEOUT, wantFile(layer_m), L_OPAQUE, L_NONE },
    // 7: the file with no name linked at `/l/a`, a whiteout put at `/l/n`.
    .{ L_DIR, wantFile(layer_u), L_WHITEOUT, L_WHITEOUT, L_OPAQUE, L_NONE },
};

/// Check the layer's promise (see above) on a volume read through
/// `reader`, which has `contents` (as `check` wants it) and `fn
/// entry(reader, path: []const u8) LayerKind`. Returns 0, or the number
/// of the promise broken: 30 and the last mark taken.
pub fn checkLayers(reader: anytype, marks: Marks, buf: []u8) u32 {
    if (marks.layers == 0) return 0;
    var step = marks.layers;
    while (step <= LAYER_STEPS) : (step += 1) {
        if (layerIs(reader, step, buf)) return 0;
    }
    return 30 + @as(u32, @intCast(marks.layers));
}

/// Whether the volume is as after step `step`.
pub fn layerIs(reader: anytype, step: u64, buf: []u8) bool {
    for (LAYER_PATHS, layer_states[@intCast(step)]) |path, want| {
        if (reader.entry(path) != want.kind) return false;
        if (want.kind != .file) continue;
        const data = reader.contents(path, buf) orelse return false;
        if (data.len != want.len or !isPrefix(.{ .path = path, .seed = want.seed, .len = want.len }, data)) return false;
    }
    return true;
}

// ---------------------------------------------------------------------
// `fsync`s that commit nothing (`tests/kernel/myfs_cases.zig`'s
// `persistSkips`, FS-102)
//
// An `fsync` of a file the last commit has as it is commits nothing
// (`myfs.Volume.changedSince`). In `SKIP_DIR`, the kernel: (1) writes
// `a` and `b`, and syncs `a` (a commit, with `b`); (2) renames another
// file, then syncs `b`, which commits nothing (the rename is not
// `b`'s); (3) writes `c` after that rename and syncs it (a commit);
// (4) writes `a` again, a second version over the first, and syncs it
// (a commit: its inode was in the last commit, its data is new); (5)
// cuts `b` short with `ftruncate` and syncs it (a commit); (6) writes
// `p` and syncs it, then makes `q`, whose inode number has the same bit
// as `p`'s among the inodes changed (`myfs.volume.Touched`), writes it,
// and syncs `p`: `p` is as the last commit has it, but its bit is set,
// so that `fsync` commits, and `q` is in that commit; (7) writes `f`
// and syncs it, and while that commit flushes, which lets changes in
// (`myfsfs.flight_hook`), writes `f` again (a second version, as long),
// makes and writes `g`, both into the volume, and renames the file of
// step 2 once more: those are the next commit's; (8) syncs `f` again,
// which commits (it changed after the commit that had it began). After
// each sync it prints the mark `skip<n>`. The committer's timer is held
// off throughout (`myfsfs.quietCommitter`): a commit of its own between
// a step's change and its sync would leave that sync nothing to commit.
//
// The promises, from a step's mark on: `a` is one whole version, the
// second from step 4; `b` is whole, or from step 5 its first
// `SKIP_B_CUT` bytes only (from step 2 to 4 either: the cut is not yet
// promised); `c` is whole from step 3, `p` and `q` from step 6; `f` is
// one whole version from step 7, the second from step 8; `g` is missing
// or whole, and whole from step 8.

pub const SKIP_DIR = "/s";
pub const SKIP_STEPS = 8;
pub const skip_a1: File = .{ .path = "/s/a", .seed = 40, .len = 4000 };
pub const skip_a2: File = .{ .path = "/s/a", .seed = 43, .len = 4000 };
pub const skip_b: File = .{ .path = "/s/b", .seed = 41, .len = 5000 };
pub const SKIP_B_CUT = 1000;
pub const skip_c: File = .{ .path = "/s/c", .seed = 42, .len = 3000 };
pub const skip_p: File = .{ .path = "/s/p", .seed = 44, .len = 2000 };
pub const skip_q: File = .{ .path = "/s/q", .seed = 45, .len = 2500 };
pub const skip_f1: File = .{ .path = "/s/f", .seed = 46, .len = 3000 };
pub const skip_f2: File = .{ .path = "/s/f", .seed = 47, .len = 3000 };
pub const skip_g: File = .{ .path = "/s/g", .seed = 48, .len = 2500 };
/// The file renamed in step 2, and its new name.
pub const SKIP_OTHER = "/s/u0";
pub const SKIP_OTHER_TO = "/s/u1";
/// Its name after step 7.
pub const SKIP_OTHER_LAST = "/s/u2";

/// Check the promises above, on a volume read through `reader` (as
/// `check` wants it). Returns 0, or the number of the promise broken
/// (from 40).
pub fn checkSkips(reader: anytype, marks: Marks, buf: []u8) u32 {
    const step = marks.skips;
    if (step == 0) return 0;
    const a = reader.contents(skip_a1.path, buf) orelse return 40;
    const a2 = a.len == skip_a2.len and isPrefix(skip_a2, a);
    if (!a2 and (step >= 4 or a.len != skip_a1.len or !isPrefix(skip_a1, a))) return 41;
    if (step >= 2) {
        const b = reader.contents(skip_b.path, buf) orelse return 42;
        if (!isPrefix(skip_b, b)) return 43;
        if (b.len != SKIP_B_CUT and (step >= 5 or b.len != skip_b.len)) return 44;
    }
    if (step >= 3 and !whole(reader, skip_c, buf)) return 45;
    if (step >= 6 and !whole(reader, skip_p, buf)) return 46;
    if (step >= 6 and !whole(reader, skip_q, buf)) return 47;
    if (step >= 7) return checkFlight(reader, step, buf);
    return 0;
}

/// `checkSkips` from step 7 (a function of its own: each reader's call
/// takes room in the frame).
noinline fn checkFlight(reader: anytype, step: u64, buf: []u8) u32 {
    const f = reader.contents(skip_f1.path, buf) orelse return 48;
    const f2 = f.len == skip_f2.len and isPrefix(skip_f2, f);
    if (!f2 and (step >= 8 or f.len != skip_f1.len or !isPrefix(skip_f1, f))) return 49;
    if (reader.contents(skip_g.path, buf)) |g| {
        if (g.len != skip_g.len or !isPrefix(skip_g, g)) return 50;
    } else if (step >= 8) return 51;
    return 0;
}
