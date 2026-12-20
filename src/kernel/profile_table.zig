//! The table of profiles as the loader gives it to the kernel
//! (`myos_profiles`), and the rules a profile is applied by, with no
//! kernel dependencies: the kernel (`profiles.zig`), the loader
//! (`app/bin/profiles.zig`) and the host tests (`tests/host/profiles_test.zig`)
//! use the same code.
//!
//! The table is bytes, little-endian: a header (`MAGIC`, `VERSION`) and
//! then records, each a kind (`u32`), the length of its body (`u32`) and
//! the body:
//!
//! - `PROGRAM`: a program's profile. The program's path (`u16` length and
//!   the bytes), the counts of its read paths, write paths, abstract names
//!   and network rules (`u16` each), its limits (`u64` each: descriptors,
//!   memory in bytes, processes, the GPU's memory in bytes; 0: as they
//!   are), then the paths and the
//!   names (`u16` length and the bytes each) and the rules (16 bytes
//!   each, as `myos_net` takes them).
//! - `HOME`: a person's home: the user ID (`u32`) and the path.
//! - `SYSTEM`: a path of the system's tree, as a person's programs with
//!   no profile see it (the default; `docs/decisions.md`, "Profiles").
//!
//! A path is absolute and plain (no `.` or `..` part, no empty one, no
//! slash at its end but `/` itself). In a profile's read and write paths,
//! `~` is the home of the user the program runs as, and `$XDG_RUNTIME_DIR`
//! its runtime directory (`/run/user/<uid>`), each alone or before a
//! slash and more.

const std = @import("std");

pub const MAGIC: u32 = 0x4650_594d; // "MYPF"
pub const VERSION: u32 = 2;

pub const PROGRAM: u32 = 1;
pub const HOME: u32 = 2;
pub const SYSTEM: u32 = 3;

/// The largest table taken: about four thousand ordinary profiles.
pub const MAX_BYTES: usize = 1 << 20;
/// The most read and write paths of one profile together: what
/// `myos_view` takes.
pub const MAX_PATHS: usize = 64;
/// The most abstract names and network rules of one profile, as
/// `myos_names` and `myos_net` take them.
pub const MAX_NAMES: usize = 16;
pub const MAX_RULES: usize = 16;
/// The most paths of the system's tree, and of homes.
pub const MAX_SYSTEM: usize = 48;
pub const MAX_HOMES: usize = 1024;
/// The longest path, as Linux's `PATH_MAX` less its NUL.
pub const PATH_MAX: usize = 4095;
pub const NAME_MAX: usize = 107;

/// A person's user IDs: the range Debian and most distributions give the
/// people of a machine (`UID_MIN` and `UID_MAX` of `login.defs`), as a
/// constant: the kernel reads no file to know it. User 0 and the system's
/// users (below 1000, `nobody` at 65534) are not persons.
pub const PERSON_MIN: u32 = 1000;
pub const PERSON_MAX: u32 = 59999;

pub fn isPerson(uid: u32) bool {
    return uid >= PERSON_MIN and uid <= PERSON_MAX;
}

/// A network rule, as `myos_net` takes it (`netgrant.Rule`).
pub const RULE_BYTES = 16;

pub const Limits = struct {
    /// 0: as it is.
    files: u64 = 0,
    memory: u64 = 0,
    processes: u64 = 0,
    /// Bytes of the GPU's memory its buffers may hold.
    gpu: u64 = 0,
};

pub const Error = error{Invalid};

/// Whether `p` is a plain absolute path.
pub fn isPlain(p: []const u8) bool {
    if (p.len == 0 or p.len > PATH_MAX or p[0] != '/') return false;
    if (p.len == 1) return true;
    if (p[p.len - 1] == '/') return false;
    var parts = std.mem.splitScalar(u8, p[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part.len > 255) return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (std.mem.indexOfScalar(u8, part, 0) != null) return false;
    }
    return true;
}

/// The word a profile names the runtime directory of the user the
/// program runs as by (`/run/user/<uid>`, as a login makes it), alone or
/// before a slash and more.
pub const RUNTIME = "$XDG_RUNTIME_DIR";
/// The longest runtime directory: `/run/user/` and a user ID.
pub const RUNTIME_MAX = "/run/user/".len + 10;

/// Whether `p` is a path a profile may list: plain, or `~` or `RUNTIME`
/// alone or followed by a plain path.
pub fn isProfilePath(p: []const u8) bool {
    if (p.len == 1 and p[0] == '~') return true;
    if (p.len > 1 and p[0] == '~') return isPlain(p[1..]);
    if (std.mem.eql(u8, p, RUNTIME)) return true;
    if (std.mem.startsWith(u8, p, RUNTIME)) return p.len > RUNTIME.len + 1 and isPlain(p[RUNTIME.len..]);
    return isPlain(p);
}

/// True if `path` is `prefix` or under it.
pub fn within(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, prefix, "/")) return true;
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    return path.len == prefix.len or path[prefix.len] == '/';
}

/// What is under both a path of `a` and a path of `b` (each a list of
/// prefixes: what is under one of them), as prefixes, into `out`; its
/// length. A path of one list under a path of the other is kept; none is
/// kept twice. `out` has room for `a.len + b.len` (no more is ever
/// needed: each kept path is one of `a`'s or `b`'s, and of a pair the
/// narrower).
pub fn intersect(a: []const []const u8, b: []const []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    for (a) |p| {
        for (b) |q| {
            const kept = if (within(p, q)) p else if (within(q, p)) q else continue;
            if (!has(out[0..n], kept)) {
                if (n == out.len) return n;
                out[n] = kept;
                n += 1;
            }
        }
    }
    return n;
}

fn has(list: []const []const u8, p: []const u8) bool {
    for (list) |q| if (std.mem.eql(u8, q, p)) return true;
    return false;
}

/// `p` of a profile with its `~` made `home` (null: there is no home, and
/// the path names nothing) and its `RUNTIME` the runtime directory of
/// user `uid`, into `out`; null if it does not fit or names nothing.
pub fn expand(p: []const u8, home: ?[]const u8, uid: u32, out: []u8) ?[]const u8 {
    if (std.mem.startsWith(u8, p, RUNTIME)) {
        const rest = p[RUNTIME.len..];
        const base = std.fmt.bufPrint(out, "/run/user/{d}", .{uid}) catch return null;
        if (base.len + rest.len > out.len) return null;
        @memcpy(out[base.len..][0..rest.len], rest);
        return out[0 .. base.len + rest.len];
    }
    if (p.len == 0 or p[0] != '~') return p;
    const h = home orelse return null;
    const rest = p[1..];
    // A home of `/` (a user whose home is the root) and a rest: the rest.
    const base = if (std.mem.eql(u8, h, "/") and rest.len != 0) "" else h;
    if (base.len + rest.len > out.len) return null;
    @memcpy(out[0..base.len], base);
    @memcpy(out[base.len..][0..rest.len], rest);
    return out[0 .. base.len + rest.len];
}

/// A program's profile, read from a table (its slices point into it).
pub const Program = struct {
    path: []const u8,
    reads: Strings,
    writes: Strings,
    names: Strings,
    rules: []const u8,
    limits: Limits,

    pub fn ruleCount(p: *const Program) usize {
        return p.rules.len / RULE_BYTES;
    }
};

/// A list of strings in a table: `count` of them, each a `u16` length and
/// its bytes.
pub const Strings = struct {
    bytes: []const u8,
    count: usize,

    pub fn iterator(s: Strings) Iter {
        return .{ .bytes = s.bytes };
    }

    pub const Iter = struct {
        bytes: []const u8,
        at: usize = 0,

        pub fn next(it: *Iter) ?[]const u8 {
            if (it.at >= it.bytes.len) return null;
            const len = std.mem.readInt(u16, it.bytes[it.at..][0..2], .little);
            const s = it.bytes[it.at + 2 ..][0..len];
            it.at += 2 + len;
            return s;
        }
    };
};

/// A record of a table.
pub const Record = struct {
    kind: u32,
    body: []const u8,
    /// Where the record begins in the table.
    offset: usize,
};

/// The records of a table checked by `validate`, in order.
pub const Records = struct {
    table: []const u8,
    at: usize = 8,

    pub fn next(r: *Records) ?Record {
        if (r.at + 8 > r.table.len) return null;
        const kind = std.mem.readInt(u32, r.table[r.at..][0..4], .little);
        const len = std.mem.readInt(u32, r.table[r.at + 4 ..][0..4], .little);
        const rec: Record = .{ .kind = kind, .body = r.table[r.at + 8 ..][0..len], .offset = r.at };
        r.at += 8 + len;
        return rec;
    }
};

/// What a table holds, once checked.
pub const Counts = struct {
    programs: usize = 0,
    homes: usize = 0,
    system: usize = 0,
};

/// Check all of `table`: its header, each record whole and well made,
/// every path plain, the counts within their limits. `error.Invalid` for
/// anything else; nothing of a table is taken unless all of it is.
pub fn validate(table: []const u8) Error!Counts {
    if (table.len < 8 or table.len > MAX_BYTES) return error.Invalid;
    if (std.mem.readInt(u32, table[0..4], .little) != MAGIC) return error.Invalid;
    if (std.mem.readInt(u32, table[4..8], .little) != VERSION) return error.Invalid;
    var counts: Counts = .{};
    var at: usize = 8;
    while (at < table.len) {
        if (table.len - at < 8) return error.Invalid;
        const kind = std.mem.readInt(u32, table[at..][0..4], .little);
        const len = std.mem.readInt(u32, table[at + 4 ..][0..4], .little);
        if (len > table.len - at - 8) return error.Invalid;
        const body = table[at + 8 ..][0..len];
        switch (kind) {
            PROGRAM => {
                _ = try programOf(body);
                counts.programs += 1;
            },
            HOME => {
                if (body.len < 4 or !isPlain(body[4..])) return error.Invalid;
                counts.homes += 1;
                if (counts.homes > MAX_HOMES) return error.Invalid;
            },
            SYSTEM => {
                if (!isPlain(body)) return error.Invalid;
                counts.system += 1;
                if (counts.system > MAX_SYSTEM) return error.Invalid;
            },
            else => return error.Invalid,
        }
        at += 8 + len;
    }
    return counts;
}

/// The program's profile in the body of a `PROGRAM` record, checked.
/// (In parts, each with a frame of its own: the kernel reads one at
/// every `execve` of a program with a profile.)
pub fn programOf(body: []const u8) Error!Program {
    var c: Cursor = .{ .bytes = body };
    var p: Program = undefined;
    const counts = try headOf(&c, &p);
    try listsOf(&c, &p, counts);
    if (c.at != body.len) return error.Invalid;
    return p;
}

/// The path, the counts of the lists and the limits of a program's
/// profile into `p`; the counts.
noinline fn headOf(c: *Cursor, p: *Program) Error![4]u16 {
    p.path = try c.string();
    if (!isPlain(p.path) or p.path.len == 1) return error.Invalid;
    var counts: [4]u16 = undefined;
    for (&counts) |*n| n.* = try c.int(u16);
    if (@as(usize, counts[0]) + counts[1] > MAX_PATHS or counts[2] > MAX_NAMES or counts[3] > MAX_RULES) return error.Invalid;
    p.limits = .{};
    p.limits.files = try c.int(u64);
    p.limits.memory = try c.int(u64);
    p.limits.processes = try c.int(u64);
    p.limits.gpu = try c.int(u64);
    return counts;
}

/// The lists of a program's profile into `p`, `counts` long.
noinline fn listsOf(c: *Cursor, p: *Program, counts: [4]u16) Error!void {
    p.reads = try c.strings(counts[0], isProfilePath, PATH_MAX);
    p.writes = try c.strings(counts[1], isProfilePath, PATH_MAX);
    p.names = try c.strings(counts[2], anyName, NAME_MAX);
    p.rules = try c.take(@as(usize, counts[3]) * RULE_BYTES);
}

fn anyName(_: []const u8) bool {
    return true;
}

const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(c: *Cursor, n: usize) Error![]const u8 {
        if (n > c.bytes.len - c.at) return error.Invalid;
        const s = c.bytes[c.at..][0..n];
        c.at += n;
        return s;
    }

    fn int(c: *Cursor, comptime T: type) Error!T {
        const s = try c.take(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }

    fn string(c: *Cursor) Error![]const u8 {
        const len = try c.int(u16);
        return c.take(len);
    }

    fn strings(c: *Cursor, count: usize, comptime ok: fn ([]const u8) bool, max: usize) Error!Strings {
        const start = c.at;
        for (0..count) |_| {
            const s = try c.string();
            if (s.len > max or !ok(s)) return error.Invalid;
        }
        return .{ .bytes = c.bytes[start..c.at], .count = count };
    }
};

/// The home of `uid` in `table` (checked), if it has one.
pub fn homeOf(table: []const u8, uid: u32) ?[]const u8 {
    var r: Records = .{ .table = table };
    while (r.next()) |rec| {
        if (rec.kind != HOME) continue;
        if (std.mem.readInt(u32, rec.body[0..4], .little) == uid) return rec.body[4..];
    }
    return null;
}

/// A table made in memory, record by record (the loader's, and the
/// tests'). `bytes()` is the table.
pub const Writer = struct {
    buf: []u8,
    len: usize = 8,

    pub const WriteError = error{NoSpace};

    pub fn init(buf: []u8) Writer {
        std.mem.writeInt(u32, buf[0..4], MAGIC, .little);
        std.mem.writeInt(u32, buf[4..8], VERSION, .little);
        return .{ .buf = buf };
    }

    pub fn bytes(w: *const Writer) []const u8 {
        return w.buf[0..w.len];
    }

    fn put(w: *Writer, data: []const u8) WriteError!void {
        if (data.len > w.buf.len - w.len) return error.NoSpace;
        @memcpy(w.buf[w.len..][0..data.len], data);
        w.len += data.len;
    }

    fn putInt(w: *Writer, comptime T: type, v: T) WriteError!void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .little);
        try w.put(&b);
    }

    fn putString(w: *Writer, s: []const u8) WriteError!void {
        try w.putInt(u16, @intCast(s.len));
        try w.put(s);
    }

    /// A record begun: its length is written by `end`.
    fn begin(w: *Writer, kind: u32) WriteError!usize {
        try w.putInt(u32, kind);
        const at = w.len;
        try w.putInt(u32, 0);
        return at;
    }

    fn end(w: *Writer, at: usize) void {
        std.mem.writeInt(u32, w.buf[at..][0..4], @intCast(w.len - at - 4), .little);
    }

    /// A program's profile: `rules` as `myos_net` takes them, 16 bytes each.
    pub fn program(w: *Writer, path: []const u8, reads: []const []const u8, writes: []const []const u8, names: []const []const u8, rules: []const [RULE_BYTES]u8, limits: Limits) WriteError!void {
        const at = try w.begin(PROGRAM);
        try w.putString(path);
        try w.putInt(u16, @intCast(reads.len));
        try w.putInt(u16, @intCast(writes.len));
        try w.putInt(u16, @intCast(names.len));
        try w.putInt(u16, @intCast(rules.len));
        try w.putInt(u64, limits.files);
        try w.putInt(u64, limits.memory);
        try w.putInt(u64, limits.processes);
        try w.putInt(u64, limits.gpu);
        for (reads) |s| try w.putString(s);
        for (writes) |s| try w.putString(s);
        for (names) |s| try w.putString(s);
        for (rules) |r| try w.put(&r);
        w.end(at);
    }

    pub fn home(w: *Writer, uid: u32, path: []const u8) WriteError!void {
        const at = try w.begin(HOME);
        try w.putInt(u32, uid);
        try w.put(path);
        w.end(at);
    }

    pub fn system(w: *Writer, path: []const u8) WriteError!void {
        const at = try w.begin(SYSTEM);
        try w.put(path);
        w.end(at);
    }
};

/// A network rule's 16 bytes: `actions` (`CONNECT` 1, `BIND` 2), an IPv4
/// address and how many of its first bits count, and a range of ports.
pub fn rule(actions: u32, addr: [4]u8, prefix: u8, port_min: u16, port_max: u16) [RULE_BYTES]u8 {
    var r: [RULE_BYTES]u8 = @splat(0);
    std.mem.writeInt(u32, r[0..4], actions, .native);
    r[4..8].* = addr;
    r[8] = prefix;
    std.mem.writeInt(u16, r[12..14], port_min, .native);
    std.mem.writeInt(u16, r[14..16], port_max, .native);
    return r;
}

/// What a person's program with no profile of its own may change besides
/// its home: its own runtime directory (no other person's), the places for
/// temporary files, and the kernel's own trees (`/dev`, `/proc`), where
/// Linux's permissions decide.
pub const PERSON_WRITES = [_][]const u8{ RUNTIME, "/tmp", "/var/tmp", "/dev", "/proc" };
