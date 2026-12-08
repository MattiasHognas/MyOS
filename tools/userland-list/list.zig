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
