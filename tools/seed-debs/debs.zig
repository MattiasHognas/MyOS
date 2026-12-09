//! The seed's packages as `.deb` files again, made from the seed's own
//! tree: what CI serves `userland install debian` in place of Debian's
//! archive, which it does not reach. The seed (`tools/seed/make.sh`) is a
//! tar archive of an installed tree and holds no `.deb`; but `dpkg`'s
//! database in it says what each package is made of:
//!
//! - `var/lib/dpkg/status`: every package's control fields. The package's
//!   `control` is its paragraph without what `dpkg` added when it
//!   installed it (`Status`, `Conffiles`, `Config-Version`).
//! - `var/lib/dpkg/info/<package>.list` (or `<package>:<arch>.list`): its
//!   files and directories. Each is taken from the seed as it is there,
//!   header and all (owner, mode, time, link), so `data.tar` is the
//!   seed's own members. A name the seed does not have was left out when
//!   the seed was made (manuals and documentation, by `dpkg`'s
//!   `path-exclude`) and is left out here; one below `/bin`, `/sbin` or
//!   `/lib*` is found below `/usr` (merged `/usr`).
//! - the other files of `info/` with the package's name (`postinst`,
//!   `preinst`, `prerm`, `postrm`, `conffiles`, `md5sums`, `triggers`,
//!   `shlibs`, `symbols`, ...): the rest of `control.tar`, under their
//!   names without the package's.
//!
//! So each is a package `dpkg` installs and configures with Debian's own
//! maintainer scripts, with the files of the package as the seed has
//! them. They are not Debian's `.deb` files byte for byte (a
//! configuration file a script changed is there as changed, and what was
//! left out is missing), and are never published: they are made where the
//! test runs, from the pinned seed, and served to the machine under test.
//!
//! `control.tar` and `data.tar` are gzip'ed (`std.compress.flate`), in an
//! `ar` archive after `debian-binary`, as `deb(5)` has it.

const std = @import("std");

pub const Error = error{
    /// The archive is not a tar archive this reads, or is cut short.
    BadTar,
    /// It has no `var/lib/dpkg/status`.
    NoStatus,
    /// A package of the status has no list of files in `info/`.
    NoList,
    OutOfMemory,
    WriteFailed,
};

const BLOCK = 512;
const INFO = "var/lib/dpkg/info/";

/// One member of the seed.
pub const Entry = struct {
    /// Without `./` before it or `/` after it; the root is "".
    name: []const u8,
    /// The member as the archive has it: the records that belong to it
    /// (a long name's), its header, its data, padded.
    raw: []const u8,
    data: []const u8,
    kind: u8,
    mode: u32,
    /// What a hard link is a link to, as `name`.
    link: []const u8,
};

pub const Seed = struct {
    entries: std.ArrayList(Entry) = .empty,
    by_name: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn find(s: *const Seed, name: []const u8) ?usize {
        return s.by_name.get(name);
    }
};

fn octal(text: []const u8) Error!u64 {
    var v: u64 = 0;
    for (text) |c| {
        if (c == 0 or c == ' ') {
            if (v == 0) continue;
            break;
        }
        if (c < '0' or c > '7') return error.BadTar;
        v = v * 8 + (c - '0');
    }
    return v;
}

fn cstr(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse text.len];
}

fn plainName(name: []const u8) []const u8 {
    var n = name;
    while (std.mem.startsWith(u8, n, "./")) n = n[2..];
    if (std.mem.eql(u8, n, ".")) return "";
    return std.mem.trimEnd(u8, n, "/");
}

/// The value of `key` in a pax extended header's records.
fn paxValue(records: []const u8, key: []const u8) ?[]const u8 {
    var rest = records;
    while (rest.len != 0) {
        const space = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
        const len = std.fmt.parseInt(usize, rest[0..space], 10) catch return null;
        if (len <= space + 1 or len > rest.len) return null;
        const record = rest[space + 1 .. len - 1];
        rest = rest[len..];
        const eq = std.mem.indexOfScalar(u8, record, '=') orelse continue;
        if (std.mem.eql(u8, record[0..eq], key)) return record[eq + 1 ..];
    }
    return null;
}

/// The members of a tar archive (ustar, with pax's and GNU's long names).
pub fn readSeed(gpa: std.mem.Allocator, tar: []const u8) Error!Seed {
    var seed: Seed = .{};
    var off: usize = 0;
    var first: ?usize = null; // where the records before a member begin
    var long_name: ?[]const u8 = null;
    var long_link: ?[]const u8 = null;
    while (off + BLOCK <= tar.len) {
        const h = tar[off..][0..BLOCK];
        // The end: a block of zeros. An archive without one was cut off.
        if (std.mem.allEqual(u8, h, 0)) return seed;
        const size = try octal(h[124..136]);
        const padded = std.mem.alignForward(usize, @intCast(size), BLOCK);
        if (off + BLOCK + padded > tar.len) return error.BadTar;
        const data = tar[off + BLOCK ..][0..@intCast(size)];
        const next = off + BLOCK + padded;
        const kind = h[156];
        switch (kind) {
            'g' => {
                // For every member after it: not one member's.
                off = next;
                continue;
            },
            'x' => {
                if (first == null) first = off;
                if (paxValue(data, "path")) |v| long_name = v;
                if (paxValue(data, "linkpath")) |v| long_link = v;
                off = next;
                continue;
            },
            'L', 'K' => {
                if (first == null) first = off;
                if (kind == 'L') long_name = cstr(data) else long_link = cstr(data);
                off = next;
                continue;
            },
            else => {},
        }
        var name_buf: []const u8 = cstr(h[0..100]);
        if (long_name == null and std.mem.eql(u8, h[257..262], "ustar") and h[345] != 0) {
            name_buf = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ cstr(h[345..500]), name_buf });
        }
        const name = plainName(long_name orelse name_buf);
        const link = long_link orelse cstr(h[157..257]);
        try seed.entries.append(gpa, .{
            .name = name,
            .raw = tar[first orelse off .. next],
            .data = data,
            .kind = if (kind == 0) '0' else kind,
            .mode = @intCast(try octal(h[100..108]) & 0o7777),
            .link = if (kind == '1') plainName(link) else link,
        });
        try seed.by_name.put(gpa, name, seed.entries.items.len - 1);
        first = null;
        long_name = null;
        long_link = null;
        off = next;
    }
    return error.BadTar;
}

/// One installed package of `var/lib/dpkg/status`.
pub const Package = struct {
    name: []const u8,
    version: []const u8,
    arch: []const u8,
    /// Its paragraph of the status.
    paragraph: []const u8,

    /// `<name>_<version without its epoch>_<arch>.deb`, as the archive
    /// names it.
    pub fn fileName(p: Package, gpa: std.mem.Allocator) Error![]const u8 {
        const colon = std.mem.indexOfScalar(u8, p.version, ':');
        const version = if (colon) |c| p.version[c + 1 ..] else p.version;
        return std.fmt.allocPrint(gpa, "{s}_{s}_{s}.deb", .{ p.name, version, p.arch });
    }
};

fn field(paragraph: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, paragraph, '\n');
    while (lines.next()) |line| {
        if (line.len > key.len + 1 and std.mem.startsWith(u8, line, key) and line[key.len] == ':')
            return std.mem.trim(u8, line[key.len + 1 ..], " \t");
    }
    return null;
}

/// The installed packages of a status file, in its order (by name).
pub fn packages(gpa: std.mem.Allocator, status: []const u8) Error![]Package {
    var list: std.ArrayList(Package) = .empty;
    var paragraphs = std.mem.splitSequence(u8, status, "\n\n");
    while (paragraphs.next()) |raw| {
        const paragraph = std.mem.trim(u8, raw, "\n");
        if (paragraph.len == 0) continue;
        const state = field(paragraph, "Status") orelse continue;
        if (!std.mem.eql(u8, state, "install ok installed")) continue;
        try list.append(gpa, .{
            .name = field(paragraph, "Package") orelse continue,
            .version = field(paragraph, "Version") orelse continue,
            .arch = field(paragraph, "Architecture") orelse continue,
            .paragraph = paragraph,
        });
    }
    return list.items;
}

/// A package's `control`: its paragraph of the status without the fields
/// `dpkg` added when it installed it.
pub fn control(gpa: std.mem.Allocator, paragraph: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, paragraph, '\n');
    var dropping = false;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] != ' ' and line[0] != '\t') {
            dropping = false;
            for ([_][]const u8{ "Status:", "Conffiles:", "Config-Version:" }) |k| {
                if (std.mem.startsWith(u8, line, k)) dropping = true;
            }
        }
        if (dropping) continue;
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    return out.items;
}

/// A ustar header for a file (or, with `kind` '5', a directory) of
/// `control.tar`, user 0's.
fn header(name: []const u8, size: usize, mode: u32, kind: u8) [BLOCK]u8 {
    var h: [BLOCK]u8 = @splat(0);
    @memcpy(h[0..name.len], name);
    _ = std.fmt.bufPrint(h[100..108], "{o:0>7}", .{mode}) catch unreachable;
    @memcpy(h[108..115], "0000000");
    @memcpy(h[116..123], "0000000");
    _ = std.fmt.bufPrint(h[124..136], "{o:0>11}", .{size}) catch unreachable;
    @memcpy(h[136..147], "00000000000");
    h[156] = kind;
    @memcpy(h[257..263], "ustar\x00");
    @memcpy(h[263..265], "00");
    @memcpy(h[265..269], "root");
    @memcpy(h[297..301], "root");
    @memset(h[148..156], ' ');
    var sum: u32 = 0;
    for (h) |c| sum += c;
    _ = std.fmt.bufPrint(h[148..155], "{o:0>6}\x00", .{sum}) catch unreachable;
    return h;
}

fn appendFile(gpa: std.mem.Allocator, tar: *std.ArrayList(u8), name: []const u8, data: []const u8, mode: u32) Error!void {
    try tar.appendSlice(gpa, &header(name, data.len, mode, '0'));
    try tar.appendSlice(gpa, data);
    try tar.appendNTimes(gpa, 0, std.mem.alignForward(usize, data.len, BLOCK) - data.len);
}

/// Where the package's files of `info/` begin: `info/<name>:<arch>.` if
/// its list is there, else `info/<name>.`.
fn infoPrefix(gpa: std.mem.Allocator, seed: *const Seed, p: Package) Error![]const u8 {
    for ([_]bool{ true, false }) |with_arch| {
        const prefix = if (with_arch)
            try std.fmt.allocPrint(gpa, INFO ++ "{s}:{s}.", .{ p.name, p.arch })
        else
            try std.fmt.allocPrint(gpa, INFO ++ "{s}.", .{p.name});
        const list = try std.fmt.allocPrint(gpa, "{s}list", .{prefix});
        if (seed.find(list) != null) return prefix;
    }
    return error.NoList;
}

/// The package's `control.tar`.
pub fn controlTar(gpa: std.mem.Allocator, seed: *const Seed, p: Package) Error![]const u8 {
    const prefix = try infoPrefix(gpa, seed, p);
    var tar: std.ArrayList(u8) = .empty;
    try tar.appendSlice(gpa, &header("./", 0, 0o755, '5'));
    try appendFile(gpa, &tar, "./control", try control(gpa, p.paragraph), 0o644);
    for (seed.entries.items) |e| {
        if (e.kind != '0' or !std.mem.startsWith(u8, e.name, prefix)) continue;
        const what = e.name[prefix.len..];
        // `<name>.list` is dpkg's own; and no other package's file
        // (`<name>.<more>.postinst`) is this one's.
        if (std.mem.eql(u8, what, "list") or std.mem.indexOfScalar(u8, what, '.') != null) continue;
        const name = try std.fmt.allocPrint(gpa, "./{s}", .{what});
        try appendFile(gpa, &tar, name, e.data, e.mode);
    }
    try tar.appendNTimes(gpa, 0, 2 * BLOCK);
    return tar.items;
}

const MERGED = [_][]const u8{ "bin", "sbin", "lib", "lib32", "lib64", "libx32" };

/// The seed's member a line of a package's list names.
fn listed(gpa: std.mem.Allocator, seed: *const Seed, line: []const u8) Error!?usize {
    const name = plainName(std.mem.trimStart(u8, line, "/"));
    if (seed.find(name)) |i| return i;
    for (MERGED) |d| {
        if (name.len > d.len and std.mem.startsWith(u8, name, d) and name[d.len] == '/') {
            const below = try std.fmt.allocPrint(gpa, "usr/{s}", .{name});
            return seed.find(below);
        }
    }
    return null;
}

/// The package's `data.tar`: the members its list names, in the seed's
/// order. `left_out` counts the names the seed does not have.
pub fn dataTar(gpa: std.mem.Allocator, seed: *const Seed, p: Package, left_out: *usize) Error![]const u8 {
    const prefix = try infoPrefix(gpa, seed, p);
    const list = try std.fmt.allocPrint(gpa, "{s}list", .{prefix});
    const text = seed.entries.items[seed.find(list).?].data;
    const taken = try gpa.alloc(bool, seed.entries.items.len);
    @memset(taken, false);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (try listed(gpa, seed, line)) |i| {
            // A link of merged /usr is the tree's, not a package's.
            if (seed.entries.items[i].kind == '2' and isMergedLink(seed.entries.items[i].name)) continue;
            taken[i] = true;
        } else left_out.* += 1;
    }
    var tar: std.ArrayList(u8) = .empty;
    for (seed.entries.items, taken) |e, t| {
        if (!t) continue;
        // A hard link to a file that is not the package's has nothing
        // to be a link to.
        if (e.kind == '1') {
            const to = seed.find(e.link) orelse continue;
            if (!taken[to]) continue;
        }
        try tar.appendSlice(gpa, e.raw);
    }
    try tar.appendNTimes(gpa, 0, 2 * BLOCK);
    return tar.items;
}

fn isMergedLink(name: []const u8) bool {
    for (MERGED) |d| if (std.mem.eql(u8, name, d)) return true;
    return false;
}

pub fn gzip(gpa: std.mem.Allocator, bytes: []const u8) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    try out.ensureUnusedCapacity(64);
    const window = try gpa.alloc(u8, 2 * std.compress.flate.max_window_len);
    var c = std.compress.flate.Compress.init(&out.writer, window, .gzip, .level_4) catch return error.WriteFailed;
    c.writer.writeAll(bytes) catch return error.WriteFailed;
    c.finish() catch return error.WriteFailed;
    return out.written();
}

fn arMember(gpa: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, data: []const u8) Error!void {
    var h: [60]u8 = @splat(' ');
    @memcpy(h[0..name.len], name);
    h[16] = '0'; // time
    h[28] = '0'; // user
    h[34] = '0'; // group
    @memcpy(h[40..46], "100644");
    _ = std.fmt.bufPrint(h[48..58], "{d}", .{data.len}) catch unreachable;
    @memcpy(h[58..60], "`\n");
    try out.appendSlice(gpa, &h);
    try out.appendSlice(gpa, data);
    if (data.len % 2 != 0) try out.append(gpa, '\n');
}

/// The package as a `.deb`.
pub fn makeDeb(gpa: std.mem.Allocator, seed: *const Seed, p: Package, left_out: *usize) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(gpa, "!<arch>\n");
    try arMember(gpa, &out, "debian-binary", "2.0\n");
    try arMember(gpa, &out, "control.tar.gz", try gzip(gpa, try controlTar(gpa, seed, p)));
    try arMember(gpa, &out, "data.tar.gz", try gzip(gpa, try dataTar(gpa, seed, p, left_out)));
    return out.items;
}

/// The seed's status file.
pub fn statusOf(seed: *const Seed) Error![]const u8 {
    return seed.entries.items[seed.find("var/lib/dpkg/status") orelse return error.NoStatus].data;
}
