//! A profile as a person writes it: a short text file of plain lines,
//! one for each thing granted, in pledge's and unveil's spirit
//! (`docs/decisions.md`, "Profiles come before the first desktop"). The
//! loader (`app/bin/profiles.zig`) reads them with this and gives the
//! kernel the table (`profile_table.zig`). No system calls and no
//! allocation: tested on the host (`tests/host/profiles_test.zig`).
//!
//! The words:
//!
//! - `use NAME`: what the ready profile `NAME` grants is granted too.
//! - `read PATH...`: what is under each path may be read and run.
//! - `write PATH...`: and changed (made, written, removed, renamed).
//! - `net connect TARGET...`, `net listen TARGET...`: connecting and
//!   sending to, or binding and listening on, these; a target is `any`,
//!   or an address with its bits and ports (`10.0.2.0/24:80-443`,
//!   `127.0.0.1`, `:8080`). `net none`: no network, whatever `use` gives.
//! - `names PREFIX...`: the abstract Unix-domain names it may bind.
//! - `limit files N`, `limit memory N` (with `K`, `M` or `G`), `limit
//!   processes N`.
//!
//! A path is absolute, or `~` (the home of the user the program runs as)
//! or `$XDG_RUNTIME_DIR` (its runtime directory, `/run/user/<uid>`)
//! alone or before `/...`. Anything not granted is not: a profile with no
//! `net` line has no network, with no `names` line binds no abstract
//! name. `#` begins a comment; blank lines are nothing. A file with a
//! line that is wrong is refused whole, with the line said.

const std = @import("std");
const table = @import("profile_table");

pub const MAX_PATHS = table.MAX_PATHS;
pub const MAX_NAMES = table.MAX_NAMES;
pub const MAX_RULES = table.MAX_RULES;
/// How deep `use` may go: a ready profile may build on another.
pub const MAX_USE_DEPTH = 4;

pub const CONNECT: u32 = 1;
pub const LISTEN: u32 = 2;

pub const Problem = enum {
    unknown_word,
    bad_path,
    too_many_paths,
    too_many_names,
    bad_name,
    bad_target,
    too_many_rules,
    bad_net,
    bad_limit,
    bad_use,
    use_twice,
    too_long,

    pub fn text(p: Problem) []const u8 {
        return switch (p) {
            .unknown_word => "not a word of a profile (use, read, write, net, names, limit)",
            .bad_path => "not an absolute path, or ~ or $XDG_RUNTIME_DIR and one",
            .too_many_paths => "more than 64 paths to read and write",
            .too_many_names => "more than 16 names",
            .bad_name => "a name longer than 107 bytes, or none",
            .bad_target => "not a target: any, or an address, its bits and its ports",
            .too_many_rules => "more than 16 network targets",
            .bad_net => "net wants none, connect or listen, and targets",
            .bad_limit => "limit wants files, memory or processes and a number",
            .bad_use => "use wants the name of one ready profile",
            .use_twice => "a second use",
            .too_long => "a line longer than 4096 bytes",
        };
    }
};

pub const Wrong = struct { line: usize, problem: Problem };

/// A profile read from its text: slices of it.
pub const Profile = struct {
    use: ?[]const u8 = null,
    reads: [MAX_PATHS][]const u8 = undefined,
    nreads: usize = 0,
    writes: [MAX_PATHS][]const u8 = undefined,
    nwrites: usize = 0,
    names: [MAX_NAMES][]const u8 = undefined,
    nnames: usize = 0,
    rules: [MAX_RULES][table.RULE_BYTES]u8 = undefined,
    nrules: usize = 0,
    /// `net none` was said: the network `use` gives is not taken.
    no_net: bool = false,
    limits: table.Limits = .{},

    pub fn readList(p: *const Profile) []const []const u8 {
        return p.reads[0..p.nreads];
    }
    pub fn writeList(p: *const Profile) []const []const u8 {
        return p.writes[0..p.nwrites];
    }
    pub fn nameList(p: *const Profile) []const []const u8 {
        return p.names[0..p.nnames];
    }
    pub fn ruleList(p: *const Profile) []const [table.RULE_BYTES]u8 {
        return p.rules[0..p.nrules];
    }
};

pub const Result = union(enum) { ok: Profile, wrong: Wrong };

/// `text` read as a profile.
pub fn parse(text: []const u8) Result {
    var p: Profile = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        if (raw.len > 4096) return .{ .wrong = .{ .line = number, .problem = .too_long } };
        const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
        if (parseLine(&p, line)) |problem| return .{ .wrong = .{ .line = number, .problem = problem } };
    }
    return .{ .ok = p };
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn next(w: *Words) ?[]const u8 {
        while (w.at < w.text.len and isSpace(w.text[w.at])) w.at += 1;
        if (w.at == w.text.len) return null;
        const start = w.at;
        while (w.at < w.text.len and !isSpace(w.text[w.at])) w.at += 1;
        return w.text[start..w.at];
    }
};

fn parseLine(p: *Profile, line: []const u8) ?Problem {
    var words: Words = .{ .text = line };
    const word = words.next() orelse return null;
    if (eql(word, "use")) {
        if (p.use != null) return .use_twice;
        const name = words.next() orelse return .bad_use;
        if (words.next() != null or !isReadyName(name)) return .bad_use;
        p.use = name;
    } else if (eql(word, "read") or eql(word, "write")) {
        const list = if (eql(word, "read")) &p.reads else &p.writes;
        const n = if (eql(word, "read")) &p.nreads else &p.nwrites;
        var any = false;
        while (words.next()) |path| {
            any = true;
            if (!table.isProfilePath(path)) return .bad_path;
            if (has(list[0..n.*], path)) continue;
            if (p.nreads + p.nwrites == MAX_PATHS) return .too_many_paths;
            list[n.*] = path;
            n.* += 1;
        }
        if (!any) return .bad_path;
    } else if (eql(word, "net")) {
        const how = words.next() orelse return .bad_net;
        if (eql(how, "none")) {
            if (words.next() != null) return .bad_net;
            p.no_net = true;
            return null;
        }
        const actions: u32 = if (eql(how, "connect")) CONNECT else if (eql(how, "listen")) LISTEN else return .bad_net;
        var any = false;
        while (words.next()) |t| {
            any = true;
            const r = target(actions, t) orelse return .bad_target;
            if (p.nrules == MAX_RULES) return .too_many_rules;
            p.rules[p.nrules] = r;
            p.nrules += 1;
        }
        if (!any) return .bad_net;
    } else if (eql(word, "names")) {
        var any = false;
        while (words.next()) |name| {
            any = true;
            if (name.len == 0 or name.len > table.NAME_MAX) return .bad_name;
            if (has(p.names[0..p.nnames], name)) continue;
            if (p.nnames == MAX_NAMES) return .too_many_names;
            p.names[p.nnames] = name;
            p.nnames += 1;
        }
        if (!any) return .bad_name;
    } else if (eql(word, "limit")) {
        const what = words.next() orelse return .bad_limit;
        const value = words.next() orelse return .bad_limit;
        if (words.next() != null) return .bad_limit;
        if (eql(what, "memory")) {
            p.limits.memory = bytes(value) orelse return .bad_limit;
        } else if (eql(what, "gpu")) {
            p.limits.gpu = bytes(value) orelse return .bad_limit;
        } else {
            const n = std.fmt.parseInt(u64, value, 10) catch return .bad_limit;
            if (n == 0) return .bad_limit;
            if (eql(what, "files")) p.limits.files = n else if (eql(what, "processes")) p.limits.processes = n else return .bad_limit;
        }
    } else return .unknown_word;
    return null;
}

/// A number of bytes, with `K`, `M` or `G` after it; none is 0.
fn bytes(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    const unit: u64 = switch (s[s.len - 1]) {
        'K' => 1 << 10,
        'M' => 1 << 20,
        'G' => 1 << 30,
        else => 1,
    };
    const digits = if (unit == 1) s else s[0 .. s.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (n == 0) return null;
    return std.math.mul(u64, n, unit) catch null;
}

/// A ready profile's name, which is a file's: letters, digits, `-`, `_`
/// and `.`, not beginning with a dot.
pub fn isReadyName(s: []const u8) bool {
    if (s.len == 0 or s.len > 64 or s[0] == '.') return false;
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    }
    return true;
}

/// A target of `net`: `any`, or `[ADDR[/BITS]][:PORT[-PORT]]`.
pub fn target(actions: u32, t: []const u8) ?[table.RULE_BYTES]u8 {
    if (eql(t, "any")) return table.rule(actions, .{ 0, 0, 0, 0 }, 0, 0, 65535);
    const colon = std.mem.indexOfScalar(u8, t, ':');
    const addr_part = if (colon) |c| t[0..c] else t;
    const port_part: ?[]const u8 = if (colon) |c| t[c + 1 ..] else null;
    if (addr_part.len == 0 and port_part == null) return null;
    var addr: [4]u8 = .{ 0, 0, 0, 0 };
    var prefix: u8 = 0;
    if (addr_part.len != 0) {
        const slash = std.mem.indexOfScalar(u8, addr_part, '/');
        const ip = if (slash) |s| addr_part[0..s] else addr_part;
        var parts = std.mem.splitScalar(u8, ip, '.');
        var i: usize = 0;
        while (parts.next()) |part| : (i += 1) {
            if (i == 4) return null;
            addr[i] = std.fmt.parseInt(u8, part, 10) catch return null;
        }
        if (i != 4) return null;
        prefix = if (slash) |s| std.fmt.parseInt(u8, addr_part[s + 1 ..], 10) catch return null else 32;
        if (prefix > 32) return null;
    }
    var lo: u16 = 0;
    var hi: u16 = 65535;
    if (port_part) |ports| {
        const dash = std.mem.indexOfScalar(u8, ports, '-');
        lo = std.fmt.parseInt(u16, if (dash) |d| ports[0..d] else ports, 10) catch return null;
        hi = if (dash) |d| std.fmt.parseInt(u16, ports[d + 1 ..], 10) catch return null else lo;
        if (lo > hi) return null;
    }
    return table.rule(actions, addr, prefix, lo, hi);
}

/// `own` built on `base` (the ready profile it uses, already built on
/// what that uses): the paths, names and network of both, the network of
/// `own` alone where it says `net none`; the limits of `own` where it
/// sets them, else of `base`. Null where the lists are too long.
pub fn merge(base: *const Profile, own: *const Profile) ?Profile {
    var out = own.*;
    out.use = null;
    out.nreads = 0;
    out.nwrites = 0;
    out.nnames = 0;
    out.nrules = 0;
    for ([_][]const []const u8{ base.readList(), own.readList() }) |list| for (list) |p| {
        if (has(out.reads[0..out.nreads], p)) continue;
        if (out.nreads + out.nwrites == MAX_PATHS) return null;
        out.reads[out.nreads] = p;
        out.nreads += 1;
    };
    for ([_][]const []const u8{ base.writeList(), own.writeList() }) |list| for (list) |p| {
        if (has(out.writes[0..out.nwrites], p)) continue;
        if (out.nreads + out.nwrites == MAX_PATHS) return null;
        out.writes[out.nwrites] = p;
        out.nwrites += 1;
    };
    for ([_][]const []const u8{ base.nameList(), own.nameList() }) |list| for (list) |n| {
        if (has(out.names[0..out.nnames], n)) continue;
        if (out.nnames == MAX_NAMES) return null;
        out.names[out.nnames] = n;
        out.nnames += 1;
    };
    if (!own.no_net) for (base.ruleList()) |r| {
        if (out.nrules == MAX_RULES) return null;
        out.rules[out.nrules] = r;
        out.nrules += 1;
    };
    for (own.ruleList()) |r| {
        if (out.nrules == MAX_RULES) return null;
        out.rules[out.nrules] = r;
        out.nrules += 1;
    }
    out.no_net = own.no_net or base.no_net;
    if (out.limits.files == 0) out.limits.files = base.limits.files;
    if (out.limits.memory == 0) out.limits.memory = base.limits.memory;
    if (out.limits.processes == 0) out.limits.processes = base.limits.processes;
    if (out.limits.gpu == 0) out.limits.gpu = base.limits.gpu;
    return out;
}

/// The program a profile file is for, by where it is below its
/// directory: `usr/bin/curl` is `/usr/bin/curl`'s. Null for a ready
/// profile (a file at the top of the directory) and a name that is no
/// plain path.
pub fn programOf(rel: []const u8, out: []u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, rel, '/') == null) return null;
    if (rel.len + 1 > out.len) return null;
    out[0] = '/';
    @memcpy(out[1..][0..rel.len], rel);
    const path = out[0 .. rel.len + 1];
    return if (table.isPlain(path)) path else null;
}

fn has(list: []const []const u8, s: []const u8) bool {
    for (list) |q| if (eql(q, s)) return true;
    return false;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
