//! What `net-peer --serve` answers a request's path with: which file of
//! its directory, or where the path was moved to. No system calls:
//! tested on the host (`tests/host/net_peer_test.zig`).

const std = @import("std");

pub const Answer = union(enum) {
    /// The file of this name below the directory (it may have `/` in it:
    /// a path, none of whose parts begins with a dot).
    file: []const u8,
    /// `302`, to `/file/<name>`.
    moved: []const u8,
    /// `404`.
    none,
};

/// - `/file/<path>` is the file `<path>` below the directory, which may
///   be in directories of it (an archive's `dists/...` and `pool/...`);
///   `/file/./<path>` is the same (what `apt` asks of an archive whose
///   files are all in one directory, `deb http://host/file ./`).
/// - `/pool/<name>` is moved to `/file/<name>`, as Debian's snapshot
///   archive answers for a package; one name, no directories.
/// - Anything else is nothing, and so is a path with an empty part or one
///   that begins with a dot (`..`, a hidden file), or one too long for
///   `buf`.
///
/// `%XX` in the path is the byte it stands for (`apt` writes `+` and `~`
/// of a package's file name so); the name returned is in `buf`.
pub fn answer(path: []const u8, buf: []u8) Answer {
    const pool = std.mem.startsWith(u8, path, "/pool/");
    if (!pool and !std.mem.startsWith(u8, path, "/file/")) return .none;
    var len: usize = 0;
    var i: usize = "/file/".len;
    while (i < path.len) : (i += 1) {
        var c = path[i];
        if (c == '?' or c == '#') return .none;
        if (c == '%') {
            if (i + 2 >= path.len) return .none;
            c = std.fmt.parseInt(u8, path[i + 1 .. i + 3], 16) catch return .none;
            i += 2;
        }
        if (c == 0 or len == buf.len) return .none;
        buf[len] = c;
        len += 1;
    }
    var name = buf[0..len];
    if (!pool and std.mem.startsWith(u8, name, "./")) name = name[2..];
    if (name.len == 0) return .none;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or part[0] == '.') return .none;
    }
    if (pool) return if (std.mem.indexOfScalar(u8, name, '/') == null) .{ .moved = name } else .none;
    return .{ .file = name };
}
