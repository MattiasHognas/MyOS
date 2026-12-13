//! Debian's packages as `userland` (`app/bin/userland.zig`) reads them:
//! the list of what to fetch, a `.deb`'s `ar` archive, its compressed
//! `data.tar`, and the names of a tree whose `/bin`, `/sbin` and `/lib`
//! are links into `/usr`.
//!
//! A `.deb` is an `ar` archive of three members: `debian-binary` (the
//! format, "2.0"), `control.tar` and `data.tar`, each tar compressed
//! with xz, zstd or gzip, or not at all (`dpkg-deb(1)`, `deb(5)`). The
//! decoders are the standard library's (`std.compress`).
//!
//! No system calls but `write` to where a decompressed member goes: the
//! rest is tested on the host (`tests/host/deb_test.zig`).

const std = @import("std");
const linux = std.os.linux;

// The list: what is fetched, from where, and its checksum.
//
//     # comments, and empty lines
//     archive http://snapshot.debian.org/archive/debian/20261120T000000Z/
//     <name> <version> <size> <sha256> <path below the archive>
//
// One `archive` line, before the packages; the packages in the order they
// are unpacked. Made by `tools/userland-list` from the archive's own
// `Packages` index.

pub const Package = struct {
    name: []const u8,
    version: []const u8,
    size: u64,
    sha256: [32]u8,
    /// Below the archive: `pool/main/b/base-files/base-files_13.8_amd64.deb`.
    path: []const u8,

    /// The file's name in the cache: the last part of its path.
    pub fn fileName(p: Package) []const u8 {
        const slash = std.mem.lastIndexOfScalar(u8, p.path, '/') orelse return p.path;
        return p.path[slash + 1 ..];
    }
};

pub const ListError = error{
    /// A line that is neither a comment, the archive nor a package.
    BadLine,
    /// A second `archive` line, or one after the first package.
    BadArchive,
    /// A package's path that is absolute, has `..` in it, or does not end
    /// in `.deb`.
    BadPath,
};

/// The packages of a list, one after the other.
pub const List = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    /// The `archive` line's address, once it is read.
    archive: ?[]const u8 = null,
    /// The number of the line read last, for what is said of a wrong one.
    line: usize = 0,
    packages: usize = 0,

    pub fn init(list_text: []const u8) List {
        return .{ .lines = std.mem.splitScalar(u8, list_text, '\n') };
    }

    /// The next package, or null at the end.
    pub fn next(l: *List) ListError!?Package {
        while (l.lines.next()) |raw| {
            l.line += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const first = words.next().?;
            if (std.mem.eql(u8, first, "archive")) {
                if (l.archive != null or l.packages != 0) return error.BadArchive;
                l.archive = words.next() orelse return error.BadLine;
                if (words.next() != null) return error.BadLine;
                continue;
            }
            const version = words.next() orelse return error.BadLine;
            const size_text = words.next() orelse return error.BadLine;
            const sum_text = words.next() orelse return error.BadLine;
            const path = words.next() orelse return error.BadLine;
            if (words.next() != null) return error.BadLine;
            const size = std.fmt.parseInt(u64, size_text, 10) catch return error.BadLine;
            var sum: [32]u8 = undefined;
            if (sum_text.len != 64) return error.BadLine;
            _ = std.fmt.hexToBytes(&sum, sum_text) catch return error.BadLine;
            if (!pathOk(path)) return error.BadPath;
            l.packages += 1;
            return .{ .name = first, .version = version, .size = size, .sha256 = sum, .path = path };
        }
        return null;
    }
};

/// Whether a package's path is one below the archive, to a `.deb`, that
/// names no file outside the cache once its last part is taken.
fn pathOk(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    if (!std.mem.endsWith(u8, path, ".deb")) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return false;
    }
    for (path) |c| if (c <= ' ' or c == 0x7F or c == '?' or c == '#' or c == '%') return false;
    return true;
}

/// A package's bytes checked against the list as they come: its size and
/// its SHA-256.
pub const Check = struct {
    size: u64,
    sha256: [32]u8,
    got: u64 = 0,
    /// More came than the list's size.
    over: bool = false,
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),

    pub const Verdict = enum { right, too_short, too_long, wrong_sum };

    pub fn init(p: Package) Check {
        return .{ .size = p.size, .sha256 = p.sha256 };
    }

    /// Whether a length the archive says (`Content-Length`) is the list's.
    pub fn lengthOk(c: *const Check, length: ?u64) bool {
        return if (length) |len| len == c.size else true;
    }

    /// The next bytes; false if they are more than the list's size.
    pub fn update(c: *Check, bytes: []const u8) bool {
        if (c.over or bytes.len > c.size - c.got) {
            c.over = true;
            return false;
        }
        c.hash.update(bytes);
        c.got += bytes.len;
        return true;
    }

    /// What all of it came to, and the checksum it had (when it was as
    /// long as the list says).
    pub fn verdict(c: *Check, sum: *[32]u8) Verdict {
        if (c.over) return .too_long;
        if (c.got < c.size) return .too_short;
        c.hash.final(sum);
        return if (std.mem.eql(u8, sum, &c.sha256)) .right else .wrong_sum;
    }
};

// The `ar` archive.

pub const ArError = error{
    /// Not an `ar` archive (no `!<arch>\n`), or a header that is wrong.
    NotAr,
    /// A member longer than what is left of the archive.
    Truncated,
};

pub const ArMember = struct {
    /// Without the padding spaces and GNU's trailing `/`.
    name: []const u8,
    data: []const u8,
};

/// The members of an `ar` archive held in memory.
pub const Ar = struct {
    bytes: []const u8,
    at: usize = 8,

    pub fn init(bytes: []const u8) ArError!Ar {
        if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], "!<arch>\n")) return error.NotAr;
        return .{ .bytes = bytes };
    }

    pub fn next(a: *Ar) ArError!?ArMember {
        if (a.at == a.bytes.len) return null;
        if (a.bytes.len - a.at < 60) return error.Truncated;
        const h = a.bytes[a.at..][0..60];
        if (h[58] != '`' or h[59] != '\n') return error.NotAr;
        var name = std.mem.trimEnd(u8, h[0..16], " ");
        if (name.len > 1 and name[name.len - 1] == '/') name = name[0 .. name.len - 1];
        const size = std.fmt.parseInt(u64, std.mem.trim(u8, h[48..58], " "), 10) catch return error.NotAr;
        const start = a.at + 60;
        if (size > a.bytes.len - start) return error.Truncated;
        const len: usize = @intCast(size);
        a.at = start + len;
        // Each member starts at an even offset: a newline pads an odd one.
        if (a.at % 2 == 1 and a.at < a.bytes.len) a.at += 1;
        return .{ .name = name, .data = a.bytes[start..][0..len] };
    }
};

// The members of a `.deb`.

pub const Compression = enum { none, xz, zstd, gzip };

pub const DebError = ArError || error{
    /// No `debian-binary` first, or a format other than 2.x.
    NotDeb,
    /// No `data.tar` member, or one compressed another way.
    NoData,
};

/// What a `.deb` holds.
pub const Deb = struct {
    control: []const u8,
    control_compression: Compression,
    data: []const u8,
    data_compression: Compression,
};

/// A member's compression, by the end of its name (`data.tar.xz`); null
/// if it is not `<base>.tar` or one of the three.
pub fn compressionOf(name: []const u8, base: []const u8) ?Compression {
    if (!std.mem.startsWith(u8, name, base)) return null;
    const rest = name[base.len..];
    if (std.mem.eql(u8, rest, ".tar")) return .none;
    if (std.mem.eql(u8, rest, ".tar.xz")) return .xz;
    if (std.mem.eql(u8, rest, ".tar.zst")) return .zstd;
    if (std.mem.eql(u8, rest, ".tar.gz")) return .gzip;
    return null;
}

/// A `.deb` taken apart: `debian-binary` first (format 2), then its two
/// tar members in either order, as `dpkg-deb` reads them.
pub fn openDeb(bytes: []const u8) DebError!Deb {
    var ar = try Ar.init(bytes);
    const first = (try ar.next()) orelse return error.NotDeb;
    if (!std.mem.eql(u8, first.name, "debian-binary") or !std.mem.startsWith(u8, first.data, "2.")) return error.NotDeb;
    var deb: Deb = .{ .control = "", .control_compression = .none, .data = "", .data_compression = .none };
    var have_control = false;
    var have_data = false;
    while (try ar.next()) |m| {
        if (compressionOf(m.name, "control")) |c| {
            deb.control = m.data;
            deb.control_compression = c;
            have_control = true;
        } else if (compressionOf(m.name, "data")) |c| {
            deb.data = m.data;
            deb.data_compression = c;
            have_data = true;
        } else if (std.mem.startsWith(u8, m.name, "data.tar")) {
            return error.NoData; // compressed some way not known here
        }
        // Members whose names begin with `_` may be added; they are not read.
    }
    if (!have_control) return error.NotDeb;
    if (!have_data) return error.NoData;
    return deb;
}

pub const DecompressError = error{
    /// The compressed data is not what its compression says, or is cut off.
    Corrupt,
    /// It decompresses to more than the most it may (`DATA_MAX`).
    TooLarge,
    /// Memory for the decoder could not be had.
    OutOfMemory,
    /// The output could not be written.
    Write,
};

/// The most a package's `data.tar` may decompress to: far more than any
/// package of Debian's smallest tree (none of the image's list is more
/// than 3 MiB compressed), so that what a few KiB of compressed data can
/// grow to (a decompression bomb) is refused before it fills the state
/// volume.
pub const DATA_MAX: u64 = 4 << 30;

/// `data`, compressed by `c`, decompressed into the descriptor `out`
/// through `buf`; the decompressed length. `TooLarge` past `max` bytes,
/// with what came before it written.
pub fn decompress(c: Compression, data: []const u8, out: i32, buf: []u8, max: u64) DecompressError!u64 {
    var in: std.Io.Reader = .fixed(data);
    const gpa = std.heap.page_allocator;
    switch (c) {
        .none => {
            if (data.len > max) return error.TooLarge;
            try writeAll(out, data);
            return data.len;
        },
        .xz => {
            var d = std.compress.xz.Decompress.init(&in, gpa, &.{}) catch return error.Corrupt;
            defer d.deinit();
            return copyOut(&d.reader, out, buf, max);
        },
        .zstd => {
            const window = gpa.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max) catch return error.OutOfMemory;
            defer gpa.free(window);
            // The frame's own checksum is not checked (this version of the
            // standard library cannot yet): the package's SHA-256 was.
            var d: std.compress.zstd.Decompress = .init(&in, window, .{});
            return copyOut(&d.reader, out, buf, max);
        },
        .gzip => {
            const window = gpa.alloc(u8, std.compress.flate.max_window_len) catch return error.OutOfMemory;
            defer gpa.free(window);
            var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
            return copyOut(&d.reader, out, buf, max);
        },
    }
}

fn copyOut(r: *std.Io.Reader, out: i32, buf: []u8, max: u64) DecompressError!u64 {
    var total: u64 = 0;
    while (true) {
        const n = r.readSliceShort(buf) catch return error.Corrupt;
        if (n == 0) return total;
        if (n > max - total) return error.TooLarge;
        try writeAll(out, buf[0..n]);
        total += n;
        if (n < buf.len) return total;
    }
}

fn writeAll(fd: i32, bytes: []const u8) DecompressError!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = linux.write(fd, bytes[done..].ptr, bytes.len - done);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Write,
        }
        if (rc == 0) return error.Write;
        done += rc;
    }
}

// Merged `/usr`.

/// The directories of the root that are links into `/usr` in a Debian
/// tree of amd64, as `debootstrap` makes them before it unpacks anything
/// (its `setup_merged_usr`): `bin -> usr/bin` and the like.
pub const MERGED = [_][]const u8{ "bin", "sbin", "lib", "lib32", "lib64", "libx32" };

/// A member's name in a tree whose `MERGED` directories are links: below
/// one of them, the same name below `usr/` (written into `out`, which
/// must be 4 bytes longer than `name`); one of them itself, `.skip` (the
/// link is there, and stays); anything else as it is.
pub const Merged = union(enum) { skip, name: []const u8 };

pub fn mergedName(name: []const u8, out: []u8) Merged {
    for (MERGED) |d| {
        if (std.mem.eql(u8, name, d)) return .skip;
        if (name.len > d.len and std.mem.startsWith(u8, name, d) and name[d.len] == '/') {
            @memcpy(out[0..4], "usr/");
            @memcpy(out[4..][0..name.len], name);
            return .{ .name = out[0 .. name.len + 4] };
        }
    }
    return .{ .name = name };
}

// What `dpkg` is given in the tree, as `debootstrap`'s second stage
// (`second_stage_install` in its `scripts/debian-common`).

/// The packages `dpkg --force-depends --install` is given first, one run
/// each and in this order, before the rest is unpacked: what every other
/// package's scripts stand on. Those of them a list has.
pub const CORE = [_][]const u8{ "base-passwd", "base-files", "dpkg", "libc6", "perl-base", "mawk", "debconf" };

/// The package of that name in a list (one that was read through before).
pub fn find(list_text: []const u8, name: []const u8) ?Package {
    var l = List.init(list_text);
    while (l.next() catch return null) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

/// `dpkg`'s own entry in an empty `var/lib/dpkg/status`, before it
/// installs itself (`debootstrap`'s `x_feign_install`): the first
/// packages' scripts ask which `dpkg` is there.
pub fn feignedStatus(buf: []u8, version: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "Package: dpkg\nVersion: {s}\nMaintainer: unknown\nStatus: install ok installed\n\n", .{version});
}

/// Debian's suite the image's list is of.
pub const SUITE = "trixie";

/// The tree's `etc/apt/sources.list`: the archive the packages came from
/// and were checked against, as it was at that moment; and, as comments,
/// Debian's archive as it is now.
pub fn sourcesList(buf: []u8, archive: []const u8) error{NoSpaceLeft}![]const u8 {
    const a = std.mem.trimEnd(u8, archive, "/");
    return std.fmt.bufPrint(buf,
        \\# Written by `userland install debian`.
        \\#
        \\# Debian's archive as it was at the moment the packages installed here
        \\# were taken from it: what each of them was checked against. Nothing in
        \\# it changes, so what `apt` installs from it fits what is here.
        \\deb {s} {s} main
        \\
        \\# Debian's archive as it is now, with what was corrected since. To
        \\# follow it, take the `#` from these lines and put one before the line
        \\# above; then `apt update` and `apt upgrade`.
        \\# deb http://deb.debian.org/debian {s} main
        \\# deb http://deb.debian.org/debian {s}-updates main
        \\# deb http://deb.debian.org/debian-security {s}-security main
        \\
    , .{ a, SUITE, SUITE, SUITE, SUITE });
}

// What `dpkg` says in the tree: kept in a file of the tree, with a line
// on the terminal for each package (`userland`'s `takeLine`).

/// A line of `dpkg`'s that says a package is unpacked or set up.
pub const Progress = struct {
    kind: enum { unpacking, setting_up },
    /// The package and its version, as `dpkg` names them:
    /// `libc6:amd64 (2.41-12)`.
    what: []const u8,
};

/// Which of the two a line of `dpkg`'s is, if either: "Unpacking
/// libc6:amd64 (2.41-12) ...", "Unpacking libc6:amd64 (2.41-12) over
/// (2.41-11) ...", "Setting up libc6:amd64 (2.41-12) ...".
pub fn progress(line: []const u8) ?Progress {
    const kinds = [_]struct { word: []const u8, kind: @FieldType(Progress, "kind") }{
        .{ .word = "Unpacking ", .kind = .unpacking },
        .{ .word = "Setting up ", .kind = .setting_up },
    };
    for (kinds) |k| {
        if (!std.mem.startsWith(u8, line, k.word)) continue;
        const rest = line[k.word.len..];
        const end = if (std.mem.indexOfScalar(u8, rest, ')')) |at| at + 1 else std.mem.indexOf(u8, rest, " ...") orelse rest.len;
        if (end == 0) return null;
        return .{ .kind = k.kind, .what = rest[0..end] };
    }
    return null;
}

/// The last `n` lines of `text` (without the newline after the last),
/// what a failure shows of what a program said. `cut` says that `text`
/// is the end of something longer: its first line, which may be the end
/// of one, is then left out unless it is all there is.
pub fn lastLines(text: []const u8, n: usize, cut: bool) []const u8 {
    const t = std.mem.trimEnd(u8, text, "\n");
    var start = t.len;
    var lines: usize = 0;
    while (start > 0 and lines < n) : (lines += 1) {
        start = if (std.mem.lastIndexOfScalar(u8, t[0 .. start - 1], '\n')) |at| at + 1 else 0;
    }
    if (start == 0 and cut) {
        if (std.mem.indexOfScalar(u8, t, '\n')) |at| start = at + 1;
    }
    return t[start..];
}
