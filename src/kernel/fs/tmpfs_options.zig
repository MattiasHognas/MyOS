//! The options of `mount -t tmpfs`, read as Linux reads them
//! (`mm/shmem.c`, `shmem_parse_options` and `shmem_parse_one`; tmpfs(5)).
//!
//! The text is cut at each comma that no digit follows (Linux keeps a
//! comma before a digit in the value, for `mpol=`'s lists), and each
//! piece is a key, or a key and a value after `=`:
//!
//! - `size=`: the most its files hold, in bytes, with `k`, `m`, `g`, `t`,
//!   `p` or `e` after the number as `memparse` takes them (and `0x`, or a
//!   leading `0` for octal), or with `%` after it: that much of the
//!   machine's memory. Rounded up to whole pages. `0`: no limit.
//! - `nr_blocks=`: the same limit in pages, with the same suffixes.
//! - `nr_inodes=`: the most files, directories and links it holds, a
//!   hard link counted as one more; `0`: no limit.
//! - `mode=`: the permission bits of its own directory, octal.
//! - `uid=`, `gid=`: its own directory's owner and group, decimal.
//! - `huge=` with one of Linux's four values, `inode32`, `inode64` and
//!   `noswap` are taken and change nothing (pages are 4 KiB, inode
//!   numbers 64 bits, nothing is swapped).
//! - `ro`, `rw` and the other flags a superblock takes by name are taken
//!   and change nothing here: `mount`'s own flags say them.
//!
//! Anything else, a key without the value it needs and a value that is
//! no number are `error.Invalid` (`EINVAL`), as on Linux. `mpol=` is, as
//! on a Linux built without NUMA.
//!
//! No kernel dependencies: tested on the host
//! (`tests/host/tmpfs_options_test.zig`).

const std = @import("std");

/// What the options say; null: not said, the mounter's default.
pub const Options = struct {
    /// The most pages its files hold together; 0: no limit.
    blocks: ?u64 = null,
    /// The most entries; 0: no limit.
    inodes: ?u64 = null,
    mode: ?u16 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
};

pub const Error = error{Invalid};

const PAGE = 4096;

/// The options in `text`, on a machine with `ram_pages` pages of memory
/// (what `size=` with `%` is a part of).
pub fn parse(text: []const u8, ram_pages: u64) Error!Options {
    var out: Options = .{};
    var start: usize = 0;
    while (start <= text.len) {
        // The piece ends at a comma no digit follows, or at the end.
        var end = start;
        while (end < text.len) : (end += 1) {
            if (text[end] != ',') continue;
            if (end + 1 < text.len and std.ascii.isDigit(text[end + 1])) continue;
            break;
        }
        const piece = text[start..end];
        start = end + 1;
        if (piece.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, piece, '=');
        const key = piece[0 .. eq orelse piece.len];
        const value: ?[]const u8 = if (eq) |e| piece[e + 1 ..] else null;
        try one(&out, key, value, ram_pages);
    }
    return out;
}

fn one(out: *Options, key: []const u8, value: ?[]const u8, ram_pages: u64) Error!void {
    const eql = std.mem.eql;
    if (eql(u8, key, "size")) {
        const v = value orelse return error.Invalid;
        var rest: []const u8 = undefined;
        var size = memparse(v, &rest);
        if (rest.len != 0 and rest[0] == '%') {
            // That much of the machine's memory, as Linux counts it.
            size = std.math.mul(u64, size, PAGE) catch return error.Invalid;
            size = std.math.mul(u64, size, ram_pages) catch return error.Invalid;
            size /= 100;
            rest = rest[1..];
        }
        if (rest.len != 0) return error.Invalid;
        out.blocks = size / PAGE + @intFromBool(size % PAGE != 0);
    } else if (eql(u8, key, "nr_blocks")) {
        var rest: []const u8 = undefined;
        const n = memparse(value orelse return error.Invalid, &rest);
        if (rest.len != 0 or n > std.math.maxInt(i64)) return error.Invalid;
        out.blocks = n;
    } else if (eql(u8, key, "nr_inodes")) {
        var rest: []const u8 = undefined;
        const n = memparse(value orelse return error.Invalid, &rest);
        if (rest.len != 0 or n > std.math.maxInt(i64)) return error.Invalid;
        out.inodes = n;
    } else if (eql(u8, key, "mode")) {
        const v = value orelse return error.Invalid;
        const n = std.fmt.parseInt(u32, v, 8) catch return error.Invalid;
        out.mode = @intCast(n & 0o7777);
    } else if (eql(u8, key, "uid") or eql(u8, key, "gid")) {
        const v = value orelse return error.Invalid;
        const n = std.fmt.parseInt(u32, v, 10) catch return error.Invalid;
        // (The ID that says "none" is no owner.)
        if (n == std.math.maxInt(u32)) return error.Invalid;
        if (key[0] == 'u') out.uid = n else out.gid = n;
    } else if (eql(u8, key, "huge")) {
        const v = value orelse return error.Invalid;
        for ([_][]const u8{ "never", "always", "within_size", "advise" }) |known| {
            if (eql(u8, v, known)) return;
        }
        return error.Invalid;
    } else {
        // Flags with no value: tmpfs's own, and a superblock's by name.
        if (value != null) return error.Invalid;
        for ([_][]const u8{ "inode32", "inode64", "noswap", "ro", "rw", "sync", "async", "dirsync", "lazytime", "nolazytime", "mand", "nomand" }) |known| {
            if (eql(u8, key, known)) return;
        }
        return error.Invalid;
    }
}

/// Linux's `memparse`: the number `text` begins with (`0x` for
/// hexadecimal, a leading `0` for octal, else decimal; nothing: 0), times
/// 1024 for each step of the suffix after it (`k`, `m`, `g`, `t`, `p`,
/// `e`, either case); what follows that in `rest`. A number too large
/// wraps, as there.
pub fn memparse(text: []const u8, rest: *[]const u8) u64 {
    var at: usize = 0;
    var base: u64 = 10;
    if (text.len > 1 and text[0] == '0') {
        if ((text[1] == 'x' or text[1] == 'X') and text.len > 2 and std.ascii.isHex(text[2])) {
            base = 16;
            at = 2;
        } else base = 8;
    }
    var n: u64 = 0;
    while (at < text.len) : (at += 1) {
        const d = std.fmt.charToDigit(text[at], 16) catch break;
        if (d >= base) break;
        n = n *% base +% d;
    }
    if (at < text.len) {
        const steps: ?u6 = switch (std.ascii.toLower(text[at])) {
            'k' => 1,
            'm' => 2,
            'g' => 3,
            't' => 4,
            'p' => 5,
            'e' => 6,
            else => null,
        };
        if (steps) |s| {
            n <<= s * 10;
            at += 1;
        }
    }
    rest.* = text[at..];
    return n;
}
