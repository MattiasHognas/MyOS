//! The list `userland install debian` fetches by (`app/deb.zig` reads
//! it), made from the archive's own `Packages` index: for each package
//! named, with its version, the stanza of the index that has both, and
//! from it the path of its `.deb`, its size and its SHA-256. No system
//! calls: tested on the host (`tests/host/deb_test.zig`).

const std = @import("std");

pub const Error = error{
    /// A line of the names that is not `<name> <version>`.
    BadName,
    /// A package of the names with no stanza of that version in the index.
    Missing,
    /// A stanza of a package named that lacks a field, or has a wrong one.
    BadStanza,
    OutOfMemory,
    WriteFailed,
};

/// The fields of one stanza that the list needs.
pub const Stanza = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    filename: []const u8 = "",
    size: []const u8 = "",
    sha256: []const u8 = "",
};

const Wanted = struct {
    name: []const u8,
    version: []const u8,
    found: ?Stanza = null,
};

/// The list, written to `w`: `comments` (each line given `# `), the
/// archive, then one line for each package of `names` (lines of
/// `<name> <version>`, as `tools/seed/packages.txt` has them; `#` lines
/// and empty ones skipped), in the order `names` has them. `missing` is
/// given the name of each package not found, and the list is then not
/// written.
pub fn write(w: *std.Io.Writer, archive: []const u8, comments: []const []const u8, index: []const u8, names: []const u8, missing: *std.ArrayList([]const u8), gpa: std.mem.Allocator) Error!void {
    var wanted: std.ArrayList(Wanted) = .empty;
    defer wanted.deinit(gpa);
    var lines = std.mem.splitScalar(u8, names, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const name = words.next().?;
        const version = words.next() orelse return error.BadName;
        if (words.next() != null) return error.BadName;
        try wanted.append(gpa, .{ .name = name, .version = version });
    }
    // One pass over the index (some 70 000 stanzas).
    var stanzas = std.mem.splitSequence(u8, index, "\n\n");
    while (stanzas.next()) |text| {
        const s = parse(text);
        for (wanted.items) |*p| {
            if (p.found == null and std.mem.eql(u8, s.name, p.name) and std.mem.eql(u8, s.version, p.version)) p.found = s;
        }
    }
    for (wanted.items) |p| if (p.found == null) try missing.append(gpa, p.name);
    if (missing.items.len != 0) return error.Missing;

    for (comments) |c| try w.print("# {s}\n", .{c});
    try w.print("archive {s}{s}\n", .{ archive, if (std.mem.endsWith(u8, archive, "/")) "" else "/" });
    for (wanted.items) |p| {
        const s = p.found.?;
        if (s.filename.len == 0 or s.size.len == 0 or s.sha256.len != 64) return error.BadStanza;
        _ = std.fmt.parseInt(u64, s.size, 10) catch return error.BadStanza;
        for (s.sha256) |c| if (!std.ascii.isHex(c)) return error.BadStanza;
        try w.print("{s} {s} {s} {s} {s}\n", .{ p.name, p.version, s.size, s.sha256, s.filename });
    }
}

/// What `check` found.
pub const Checked = struct {
    /// The packages of the list.
    packages: usize = 0,
    /// Those of them the index has at their version, each held against
    /// its stanza.
    covered: usize = 0,
};

/// Every package of `list_text` (a list as `write` makes it, as the image
/// carries it) held against the index: where the index has a stanza of
/// its name at its version, that stanza's path, size and SHA-256 must be
/// the list's. `wrong` is given the name of each that differs; one the
/// index does not have at its version is not covered (counted, not an
/// error: the index may be of another snapshot).
pub fn check(gpa: std.mem.Allocator, index: []const u8, list_text: []const u8, wrong: *std.ArrayList([]const u8)) Error!Checked {
    const Entry = struct {
        name: []const u8,
        version: []const u8,
        size: []const u8,
        sha256: []const u8,
        path: []const u8,
        found: ?Stanza = null,
    };
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(gpa);
    var lines = std.mem.splitScalar(u8, list_text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next().?;
        if (std.mem.eql(u8, first, "archive")) continue;
        var e: Entry = .{ .name = first, .version = "", .size = "", .sha256 = "", .path = "" };
        e.version = words.next() orelse return error.BadName;
        e.size = words.next() orelse return error.BadName;
        e.sha256 = words.next() orelse return error.BadName;
        e.path = words.next() orelse return error.BadName;
        if (words.next() != null) return error.BadName;
        try entries.append(gpa, e);
    }
    var stanzas = std.mem.splitSequence(u8, index, "\n\n");
    while (stanzas.next()) |text| {
        const s = parse(text);
        for (entries.items) |*e| {
            if (e.found == null and std.mem.eql(u8, s.name, e.name) and std.mem.eql(u8, s.version, e.version)) e.found = s;
        }
    }
    var c: Checked = .{ .packages = entries.items.len };
    for (entries.items) |e| {
        const s = e.found orelse continue;
        c.covered += 1;
        if (!std.mem.eql(u8, s.filename, e.path) or !std.mem.eql(u8, s.size, e.size) or !std.ascii.eqlIgnoreCase(s.sha256, e.sha256))
            try wrong.append(gpa, e.name);
    }
    return c;
}

/// The fields of one stanza.
pub fn parse(text: []const u8) Stanza {
    var s: Stanza = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        // Continuation lines (a description's) begin with a space.
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (std.mem.eql(u8, key, "Package")) {
            s.name = value;
        } else if (std.mem.eql(u8, key, "Version")) {
            s.version = value;
        } else if (std.mem.eql(u8, key, "Filename")) {
            s.filename = value;
        } else if (std.mem.eql(u8, key, "Size")) {
            s.size = value;
        } else if (std.mem.eql(u8, key, "SHA256")) {
            s.sha256 = value;
        }
    }
    return s;
}

/// What a package needs of others and stands in for, as its stanza says.
pub const Needs = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    depends: []const u8 = "",
    pre_depends: []const u8 = "",
    provides: []const u8 = "",
};

/// Those fields of one stanza.
pub fn parseNeeds(text: []const u8) Needs {
    var s: Needs = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (std.mem.eql(u8, key, "Package")) {
            s.name = value;
        } else if (std.mem.eql(u8, key, "Version")) {
            s.version = value;
        } else if (std.mem.eql(u8, key, "Depends")) {
            s.depends = value;
        } else if (std.mem.eql(u8, key, "Pre-Depends")) {
            s.pre_depends = value;
        } else if (std.mem.eql(u8, key, "Provides")) {
            s.provides = value;
        }
    }
    return s;
}

/// The name in one entry of a dependency field: `libc6 (>= 2.34)`,
/// `python3:any`, `debconf-2.0`.
fn entryName(entry: []const u8) []const u8 {
    const e = std.mem.trim(u8, entry, " \t");
    const end = std.mem.indexOfAny(u8, e, " \t(:") orelse e.len;
    return e[0..end];
}

/// The packages `wanted` (names, separated by blanks or lines) need
/// beyond `installed` (`<name> <version>` lines), themselves included:
/// what `apt-get install --no-install-recommends` of them fetches into a
/// tree that has `installed`. Returned as `<name> <version>` lines by
/// name, the form `write` takes; the caller frees it.
///
/// It follows `Depends` and `Pre-Depends`. Of alternatives (`a | b`),
/// one that is there already, by its name or through `Provides`, settles
/// it; else the first the index has by its own name is taken, else the
/// first package of the index that provides the first. Versions are not
/// compared: the index is one moment of a release, with one version of
/// each package, and `installed` is of that moment. So this is what apt
/// does where there is no choice, and a guess where there is one: apt
/// itself, installing from what was fetched by this list, says whether
/// the guess was its own (a package it wants and the list lacks is not
/// there to fetch). `missing` is given each name nothing in the index
/// has or provides, and nothing is returned then.
pub fn needed(gpa: std.mem.Allocator, index: []const u8, installed: []const u8, wanted: []const u8, missing: *std.ArrayList([]const u8)) Error![]u8 {
    var by_name: std.StringHashMapUnmanaged(Needs) = .empty;
    defer by_name.deinit(gpa);
    // A name provided, and the first package of the index that does.
    var provider: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer provider.deinit(gpa);
    var stanzas = std.mem.splitSequence(u8, index, "\n\n");
    while (stanzas.next()) |text| {
        const s = parseNeeds(text);
        if (s.name.len == 0) continue;
        const slot = try by_name.getOrPut(gpa, s.name);
        if (!slot.found_existing) slot.value_ptr.* = s;
        var provided = std.mem.splitScalar(u8, s.provides, ',');
        while (provided.next()) |p| {
            const name = entryName(p);
            if (name.len == 0) continue;
            const first = try provider.getOrPut(gpa, name);
            if (!first.found_existing) first.value_ptr.* = s.name;
        }
    }

    // What is there: by its name, and by what it provides.
    var have: std.StringHashMapUnmanaged(void) = .empty;
    defer have.deinit(gpa);
    var lines = std.mem.splitScalar(u8, installed, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        try take(gpa, &have, &by_name, words.next().?);
    }

    var chosen: std.ArrayList([]const u8) = .empty;
    defer chosen.deinit(gpa);
    var queue: std.ArrayList([]const u8) = .empty;
    defer queue.deinit(gpa);
    var names = std.mem.tokenizeAny(u8, wanted, " \t\r\n");
    while (names.next()) |name| try queue.append(gpa, name);
    var at: usize = 0;
    while (at < queue.items.len) : (at += 1) {
        const name = queue.items[at];
        if (have.contains(name)) continue;
        const s = by_name.get(name) orelse {
            try missing.append(gpa, name);
            continue;
        };
        try take(gpa, &have, &by_name, name);
        try chosen.append(gpa, name);
        for ([_][]const u8{ s.pre_depends, s.depends }) |field| {
            var groups = std.mem.splitScalar(u8, field, ',');
            group: while (groups.next()) |group| {
                if (std.mem.trim(u8, group, " \t").len == 0) continue;
                var alternatives = std.mem.splitScalar(u8, group, '|');
                while (alternatives.next()) |a| {
                    if (have.contains(entryName(a))) continue :group;
                }
                alternatives.reset();
                while (alternatives.next()) |a| {
                    if (by_name.contains(entryName(a))) {
                        try queue.append(gpa, entryName(a));
                        continue :group;
                    }
                }
                alternatives.reset();
                const first = entryName(alternatives.first());
                try queue.append(gpa, provider.get(first) orelse first);
            }
        }
    }
    if (missing.items.len != 0) return error.Missing;

    std.mem.sort([]const u8, chosen.items, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (chosen.items) |name| try out.writer.print("{s} {s}\n", .{ name, by_name.get(name).?.version });
    return out.toOwnedSlice();
}

/// `name` is there now, and so is every name it provides.
fn take(gpa: std.mem.Allocator, have: *std.StringHashMapUnmanaged(void), by_name: *const std.StringHashMapUnmanaged(Needs), name: []const u8) error{OutOfMemory}!void {
    try have.put(gpa, name, {});
    const s = by_name.get(name) orelse return;
    var provided = std.mem.splitScalar(u8, s.provides, ',');
    while (provided.next()) |p| {
        const n = entryName(p);
        if (n.len != 0) try have.put(gpa, n, {});
    }
}
