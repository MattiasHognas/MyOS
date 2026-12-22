//! What `desktop` (`app/bin/desktop.zig`) reads and works out, kept
//! apart from the program so the host's tests run it
//! (`tests/host/desktop_test.zig`): the list of a desktop, which packages
//! an install brought, the lines of `apt` shown while it runs, niri's
//! default configuration found in its binary (by its size and SHA-256,
//! or by how it begins and where its braces close) and given foot as
//! its terminal, a group's number in `/etc/group` and a person's name in
//! `/etc/passwd`, and for a removal: what a simulated one would take
//! away, which packages are marked as installed for others, and what a
//! package that stays needs.
//!
//! **The list** (`app/desktops/<name>.list`, built into the program) is
//! text, a line each, `#` beginning a comment:
//!
//!   desktop <name> <version>   the desktop, and the version of its
//!                              compositor
//!   binary <url> <size> <sha256>
//!                              where the compositor's binary is fetched
//!                              from, its size in bytes and its SHA-256
//!   config <size> <sha256>     the compositor's default configuration as
//!                              its binary carries it: its size, its
//!                              SHA-256
//!   backports <url>            the copy of Debian's archive trixie-backports
//!                              is taken from (a snapshot)
//!   package <name> [backports] a package from Debian's archive, from
//!                              trixie-backports where it says so

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const MAX_PACKAGES = 64;
/// The suite and component the backports' line names.
pub const BACKPORTS_SUITE = "trixie-backports";

pub const Package = struct {
    name: []const u8,
    backports: bool,
};

pub const ParseError = error{
    /// A line that is not one of the list's, or one given twice.
    BadLine,
    /// More packages than a list holds.
    TooMany,
    /// No desktop, binary, config or backports line, or no package.
    Incomplete,
};

/// A list read from its text, which it points into.
pub const List = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    url: []const u8 = "",
    size: u64 = 0,
    sha256: [32]u8 = undefined,
    config_size: u64 = 0,
    config_sha256: [32]u8 = undefined,
    backports: []const u8 = "",
    packages: [MAX_PACKAGES]Package = undefined,
    n_packages: usize = 0,
    /// The line a `ParseError` is about (from 1).
    bad_line: usize = 0,

    pub fn packageList(l: *const List) []const Package {
        return l.packages[0..l.n_packages];
    }
};

/// The list of `text` into `l`.
pub fn parse(text: []const u8, l: *List) ParseError!void {
    l.* = .{};
    var have_config = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        l.bad_line = number;
        const line = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, raw, '#')) |h| raw[0..h] else raw, " \t\r");
        if (line.len == 0) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const key = words.next().?;
        if (std.mem.eql(u8, key, "desktop")) {
            if (l.name.len != 0) return error.BadLine;
            l.name = words.next() orelse return error.BadLine;
            l.version = words.next() orelse return error.BadLine;
            if (!isName(l.name) or !isName(l.version)) return error.BadLine;
        } else if (std.mem.eql(u8, key, "binary")) {
            if (l.url.len != 0) return error.BadLine;
            l.url = words.next() orelse return error.BadLine;
            if (!isUrl(l.url)) return error.BadLine;
            l.size = std.fmt.parseInt(u64, words.next() orelse return error.BadLine, 10) catch return error.BadLine;
            l.sha256 = parseSha256(words.next() orelse return error.BadLine) orelse return error.BadLine;
            if (l.size == 0) return error.BadLine;
        } else if (std.mem.eql(u8, key, "config")) {
            if (have_config) return error.BadLine;
            l.config_size = std.fmt.parseInt(u64, words.next() orelse return error.BadLine, 10) catch return error.BadLine;
            l.config_sha256 = parseSha256(words.next() orelse return error.BadLine) orelse return error.BadLine;
            if (l.config_size == 0) return error.BadLine;
            have_config = true;
        } else if (std.mem.eql(u8, key, "backports")) {
            if (l.backports.len != 0) return error.BadLine;
            l.backports = words.next() orelse return error.BadLine;
            if (!isUrl(l.backports)) return error.BadLine;
        } else if (std.mem.eql(u8, key, "package")) {
            const name = words.next() orelse return error.BadLine;
            if (!isName(name)) return error.BadLine;
            var from_backports = false;
            if (words.next()) |w| {
                if (!std.mem.eql(u8, w, "backports")) return error.BadLine;
                from_backports = true;
            }
            for (l.packageList()) |p| if (std.mem.eql(u8, p.name, name)) return error.BadLine;
            if (l.n_packages == MAX_PACKAGES) return error.TooMany;
            l.packages[l.n_packages] = .{ .name = name, .backports = from_backports };
            l.n_packages += 1;
        } else return error.BadLine;
        if (words.next() != null) return error.BadLine;
    }
    l.bad_line = number;
    if (l.name.len == 0 or l.url.len == 0 or !have_config or l.backports.len == 0 or l.n_packages == 0) return error.Incomplete;
    l.bad_line = 0;
}

/// A package's or version's name as Debian has them: letters, digits
/// and `.+-~:`, not beginning with `-`.
fn isName(s: []const u8) bool {
    if (s.len == 0 or s.len > 128 or s[0] == '-') return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '+' or c == '-' or c == '~' or c == ':')) return false;
    return true;
}

/// An address that can be fetched, with no space or quote in it (it is
/// written into apt's sources).
pub fn isUrl(s: []const u8) bool {
    if (!std.mem.startsWith(u8, s, "http://") and !std.mem.startsWith(u8, s, "https://")) return false;
    if (s.len > 1024) return false;
    for (s) |c| if (c <= ' ' or c == '"' or c == '\'' or c == '\\' or c >= 0x7f) return false;
    return true;
}

/// 64 hexadecimal digits as the 32 bytes they are.
pub fn parseSha256(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

/// The line of apt's sources for trixie-backports at `archive`, into
/// `buf`: `Valid-Until` is not held to, since the archive is a snapshot.
pub fn backportsLine(buf: []u8, archive: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "deb [check-valid-until=no] {s} " ++ BACKPORTS_SUITE ++ " main\n", .{std.mem.trimEnd(u8, archive, "/")});
}

// Which packages an install brought.

/// The packages `dpkg-query -W -f '${Status} ${Package}\n'` says are
/// installed: a line each, its status `install ok installed`.
pub const Installed = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn of(text: []const u8) Installed {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn next(it: *Installed) ?[]const u8 {
        while (it.lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r");
            const space = std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue;
            const status = line[0..space];
            if (!std.mem.eql(u8, status, "install ok installed") and !std.mem.eql(u8, status, "hold ok installed")) continue;
            const name = line[space + 1 ..];
            if (name.len != 0) return name;
        }
        return null;
    }
};

/// Whether `name` is installed by the status text `text`.
pub fn isInstalled(text: []const u8, name: []const u8) bool {
    var it = Installed.of(text);
    while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The packages installed in `after` that were not in `before`, a name
/// a line, written into `out`; their number.
pub fn newPackages(before: []const u8, after: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!usize {
    var n: usize = 0;
    var it = Installed.of(after);
    while (it.next()) |name| {
        if (isInstalled(before, name)) continue;
        try out.print("{s}\n", .{name});
        n += 1;
    }
    return n;
}

// What apt says.

/// A line of `apt-get`'s that is shown while it runs.
pub const AptLine = struct {
    kind: enum { fetching, unpacking, setting_up, removing, need, err, warning },
    /// What is shown of it.
    what: []const u8,
};

/// Which line of apt's (or of the dpkg it runs) is one to show, if any:
/// a package fetched (`Get:3 http://... trixie/main amd64 foot amd64
/// 1.21.0-2 [...]`), unpacked, set up or removed, how much is fetched,
/// an error or a warning.
pub fn aptLine(line: []const u8) ?AptLine {
    if (std.mem.startsWith(u8, line, "Get:")) {
        // `Get:N <address> <suite/component> <arch> <package> <arch>
        // <version> [<size>]` for a package: from the package to the
        // version; for an index (`Get:N <address> trixie InRelease
        // [...]`) from the suite on.
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        var w: [8][]const u8 = undefined;
        var n: usize = 0;
        while (words.next()) |word| {
            if (n == w.len) break;
            w[n] = word;
            n += 1;
        }
        if (n < 3) return null;
        const first = if (n == 8 and std.mem.startsWith(u8, w[7], "[")) w[4] else w[2];
        const start = @intFromPtr(first.ptr) - @intFromPtr(line.ptr);
        const end = std.mem.indexOfPos(u8, line, start, " [") orelse line.len;
        return .{ .kind = .fetching, .what = line[start..end] };
    }
    const prefixes = [_]struct { word: []const u8, kind: @FieldType(AptLine, "kind") }{
        .{ .word = "Unpacking ", .kind = .unpacking },
        .{ .word = "Setting up ", .kind = .setting_up },
        .{ .word = "Removing ", .kind = .removing },
        .{ .word = "Purging configuration files for ", .kind = .removing },
    };
    for (prefixes) |p| {
        if (!std.mem.startsWith(u8, line, p.word)) continue;
        const rest = line[p.word.len..];
        const end = if (std.mem.indexOfScalar(u8, rest, ')')) |at| at + 1 else std.mem.indexOf(u8, rest, " ...") orelse rest.len;
        if (end == 0) return null;
        return .{ .kind = p.kind, .what = rest[0..end] };
    }
    if (std.mem.startsWith(u8, line, "Need to get ")) return .{ .kind = .need, .what = line };
    if (std.mem.startsWith(u8, line, "E: ")) return .{ .kind = .err, .what = line[3..] };
    if (std.mem.startsWith(u8, line, "W: ")) return .{ .kind = .warning, .what = line[3..] };
    return null;
}

// niri's configuration.

/// How niri's default configuration begins.
pub const CONFIG_START = "// This config is in the KDL format";
/// The terminal niri's default configuration names, and the one put in
/// its place.
pub const TERMINAL_WAS = "alacritty";
pub const TERMINAL = "foot";
/// The first line of the configuration `desktop` writes.
pub const CONFIG_HEADER = "// niri's default configuration, with foot as its terminal: written by\n" ++
    "// MyOS's `desktop install niri`, and removed by `desktop remove niri`.\n" ++
    "// A person's own ~/.config/niri/config.kdl is read in its place.\n";

/// niri's default configuration in `binary` (its bytes): the `size`
/// bytes that begin with `CONFIG_START` and have the SHA-256 `sha256`.
pub fn findConfig(binary: []const u8, size: u64, sha256: [32]u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, binary, at, CONFIG_START)) |start| {
        at = start + 1;
        if (binary.len - start < size) return null;
        const text = binary[start..][0..@intCast(size)];
        var sum: [32]u8 = undefined;
        Sha256.hash(text, &sum, .{});
        if (std.mem.eql(u8, &sum, &sha256)) return text;
    }
    return null;
}

/// The most a default configuration found by its marks may be.
pub const CONFIG_MAX = 96 * 1024;

/// niri's default configuration in `binary` where its size and SHA-256
/// are not known (a binary of another version): from `CONFIG_START`
/// over the text that follows (no byte that is not text's), to the last
/// line that is a `}` alone at which every brace opened has been
/// closed. The binary carries it with other text right after it, so the
/// end is found by the braces. Null where there is none such.
pub fn findConfigByMarks(binary: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, binary, at, CONFIG_START)) |start| {
        at = start + 1;
        var end = start;
        while (end < binary.len and end - start < CONFIG_MAX and isText(binary[end])) end += 1;
        var text = binary[start..end];
        while (std.mem.lastIndexOf(u8, text, "\n}\n")) |close| {
            text = text[0 .. close + 3];
            if (bracesClosed(text)) return text;
            text = text[0 .. close + 2];
        }
    }
    return null;
}

fn isText(c: u8) bool {
    return c == '\n' or c == '\t' or (c >= ' ' and c != 0x7f);
}

/// Whether every `{` of the KDL text `text` has its `}` and none is
/// closed that was not opened, with those in a `//` comment or a string
/// left out.
fn bracesClosed(text: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '/' => if (i + 1 < text.len and text[i + 1] == '/') {
                i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse return depth == 0;
            },
            '"' => {
                i += 1;
                while (i < text.len and text[i] != '"') : (i += 1) {
                    if (text[i] == '\\') i += 1;
                }
                if (i >= text.len) return false;
            },
            '{' => depth += 1,
            '}' => {
                if (depth == 0) return false;
                depth -= 1;
            },
            else => {},
        }
    }
    return depth == 0;
}

/// `config` with `CONFIG_HEADER` before it and every `alacritty` in it
/// made `foot` (the terminal `Super+T` opens, and its name in the list of
/// keys), into `out`.
pub fn withFoot(config: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.writeAll(CONFIG_HEADER);
    var rest = config;
    while (std.mem.indexOf(u8, rest, TERMINAL_WAS)) |at| {
        try out.writeAll(rest[0..at]);
        try out.writeAll(TERMINAL);
        rest = rest[at + TERMINAL_WAS.len ..];
    }
    try out.writeAll(rest);
}

// The person's groups.

/// The number of the group `name` in the text of `/etc/group`.
pub fn groupId(text: []const u8, name: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const n = fields.next() orelse continue;
        if (!std.mem.eql(u8, n, name)) continue;
        _ = fields.next() orelse continue;
        const gid = fields.next() orelse continue;
        return std.fmt.parseInt(u32, gid, 10) catch null;
    }
    return null;
}

// What apt would remove.

/// The packages a simulated removal (`apt-get -s purge ...`, `apt-get -s
/// autoremove --purge`) says it takes away: its `Purg <name> [...]` and
/// `Remv <name> [...]` lines.
pub const Removals = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    pub fn of(text: []const u8) Removals {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    pub fn next(it: *Removals) ?[]const u8 {
        while (it.lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r");
            if (!std.mem.startsWith(u8, line, "Purg ") and !std.mem.startsWith(u8, line, "Remv ")) continue;
            return simulatedName(line) orelse continue;
        }
        return null;
    }
};

/// The package of a simulation's line (`Purg`, `Remv`, `Inst`, `Conf`
/// and its name): `name:amd64` where apt says the architecture.
fn simulatedName(line: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeScalar(u8, line[5..], ' ');
    const name = words.next() orelse return null;
    return if (std.mem.indexOfScalar(u8, name, ':')) |colon| name[0..colon] else name;
}

/// Whether `name` is one of the names of `names` (a name a line).
pub fn isListed(names: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, names, " \n");
    while (it.next()) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// What a simulated removal comes to, held against the names that may
/// go.
pub const Simulated = union(enum) {
    /// It takes away those names alone, and installs nothing.
    within,
    /// It takes away this package too, which is not one of them.
    beyond: []const u8,
    /// It installs this package (in place of one it takes away).
    installs: []const u8,
    /// What apt said was cut off: it cannot be told.
    truncated,
};

/// The simulated removal `simulated` (`truncated`: not all of what apt
/// said) against `names`, the packages that may go: anything it removes
/// besides them, or installs, is said.
pub fn checkSimulated(simulated: []const u8, truncated: bool, names: []const u8) Simulated {
    if (truncated) return .truncated;
    var lines = std.mem.splitScalar(u8, simulated, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (std.mem.startsWith(u8, line, "Inst ")) return .{ .installs = simulatedName(line) orelse "a package" };
    }
    var it = Removals.of(simulated);
    while (it.next()) |name| if (!isListed(names, name)) return .{ .beyond = name };
    return .within;
}

/// Of the packages the simulated removal `simulated` takes away, those
/// that are among `names`, a name a line into `out`; how many those are,
/// and how many it takes away that are not.
pub fn removalsAmong(simulated: []const u8, names: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!struct { among: usize, others: usize } {
    var among: usize = 0;
    var others: usize = 0;
    var it = Removals.of(simulated);
    while (it.next()) |name| {
        if (isListed(names, name)) {
            try out.print("{s}\n", .{name});
            among += 1;
        } else others += 1;
    }
    return .{ .among = among, .others = others };
}

// Which packages a removal marks and counts.

/// The packages to mark as installed for others only (`apt-mark auto`)
/// when a desktop is removed: those the list names (`packages`) that its
/// install newly installed (`brought`, a name a line) and that are
/// installed in `now`; a name a line into `out`, their number. Not
/// what the install brought for them (apt marked that so itself), and
/// nothing else: a package a person installed by name is theirs.
pub fn namesToMark(packages: []const Package, brought: []const u8, now: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!usize {
    var n: usize = 0;
    for (packages) |p| {
        if (!isListed(brought, p.name) or !isInstalled(now, p.name)) continue;
        try out.print("{s}\n", .{p.name});
        n += 1;
    }
    return n;
}

/// Of `names` (a name a line), those installed in `now` that are marked
/// as installed for others only (`auto`: `apt-mark showauto`'s names, a
/// line each) where `marked` says so, and those that are not where it
/// does not; a name a line into `out`, their number.
pub fn installedOf(names: []const u8, now: []const u8, auto: []const u8, marked: bool, out: *std.Io.Writer) std.Io.Writer.Error!usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, names, " \n");
    while (it.next()) |name| {
        if (!isInstalled(now, name) or isListed(auto, name) != marked) continue;
        try out.print("{s}\n", .{name});
        n += 1;
    }
    return n;
}

// The person's name.

/// The name of the user `uid` in the text of `/etc/passwd`.
pub fn userName(text: []const u8, uid: u32) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const id = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        if (id == uid and name.len != 0) return name;
    }
    return null;
}

/// Those of `names` (a name a line) that are among `others` (`listed`)
/// or that are not; a name a line into `out`, their number.
pub fn namesWhere(names: []const u8, others: []const u8, listed: bool, out: *std.Io.Writer) std.Io.Writer.Error!usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, names, " \n");
    while (it.next()) |name| {
        if (isListed(others, name) != listed) continue;
        try out.print("{s}\n", .{name});
        n += 1;
    }
    return n;
}

/// The packages `apt-cache depends --recurse --installed <package>`
/// names: the package and every one it depends on, each on a line that
/// is not indented (what each depends on follows it, indented; a name
/// in `<>` is no package). A name a line into `out`, their number.
pub fn dependedOn(text: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        if (line.len == 0 or line[0] == ' ' or line[0] == '<' or line[0] == '|') continue;
        const name = if (std.mem.indexOfScalar(u8, line, ':')) |colon| line[0..colon] else line;
        try out.print("{s}\n", .{name});
        n += 1;
    }
    return n;
}
