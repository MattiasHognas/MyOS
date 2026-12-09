//! Views that move: where a view shows what it shows. A view's moves are
//! pairs of a path shown (what a process in the view names) and the path
//! it is (in the one tree of mounts), as a mount namespace's mounts are
//! on Linux: a directory shown as `/` (`chroot`, `pivot_root`, a
//! container's root), others shown at other places over it. A view with
//! no moves shows every path where it is.
//!
//! A shown path goes by the move whose shown path is the longest at or
//! above it, and of moves at the same place by the last, which is on top
//! (`find`); it is then that move's path with the rest behind
//! (`toReal`). Paths are made plain in the shown tree (`..` at its root
//! stays there), and a symbolic link met on the way is read in it too
//! (`vfs.walk`, `inPlace`): neither leads to what the view does not show.
//! What the view lets a process reach is still its paths (`view.zig`,
//! kept as the paths they are): moves only say what a name means, so a
//! move can never show more than the view it was made from.
//!
//! Shown back to the process (`getcwd`, `/proc/self/exe`) is the path a
//! real one has in the view (`toShown`): by the move whose path is the
//! longest above it, as Linux says a path from the mounts it lies in,
//! whatever is mounted over it since.
//!
//! The moves of a view made by `chroot`, `pivot_root` and `umount2` of a
//! moved place are made from the old ones here (`rooted`, `pivoted`,
//! `without`): each acts on the caller's view only, as in a mount
//! namespace of its own.
//!
//! Only the logic is here, with no kernel dependencies (tested on the
//! host, `tests/host/viewmoves_test.zig`); `view.zig` keeps the moves in
//! a view, `vfs.zig`'s walk goes by them.

const std = @import("std");

/// A path shown, and the path it is: both normalized and absolute.
pub const Move = struct {
    shown: []const u8,
    real: []const u8,
};

/// The most moves a view has; `myos_view_move` takes half of that, so
/// that a `pivot_root` of a view made with it still fits.
pub const MAX = 32;

/// The moves of a view that has none: everything where it is.
pub const identity = [_]Move{.{ .shown = "/", .real = "/" }};

pub const Error = error{
    /// No move shows the path; for `without`, none is at it.
    NotFound,
    NameTooLong,
    /// More than `MAX` moves.
    TooMany,
    /// A `pivot_root` whose old root is not at or below the new one.
    Invalid,
    /// An `umount2` of a place with moves over it below, without
    /// detaching them, or of the last move at `/`.
    Busy,
};

/// Whether `path` is `dir` or below it. Both normalized.
pub fn within(path: []const u8, dir: []const u8) bool {
    if (dir.len == 1) return true;
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// How many bytes of a path its place `p` takes: none for `/`, whose
/// paths go on with their own slash.
pub fn skip(p: []const u8) usize {
    return if (p.len == 1) 0 else p.len;
}

/// The move a shown path goes by: the one whose shown path is the
/// longest at or above `path`, and of those at one place the last.
pub fn find(moves: []const Move, path: []const u8) ?usize {
    var best: ?usize = null;
    for (moves, 0..) |m, i| {
        if (!within(path, m.shown)) continue;
        if (best) |b| if (m.shown.len < moves[b].shown.len) continue;
        best = i;
    }
    return best;
}

/// Where a path that went by a move stands: the bytes of its shown place
/// that came before the rest (`shown`), and how many bytes of the path
/// it is now its real place takes (`real_skip`). A link at or before
/// `real_skip` is in the move's own path.
pub const Moved = struct {
    shown: []const u8 = "",
    real_skip: usize = 0,
};

/// The shown path in `buf[0..len]` made the path it is, in place (by the
/// move `find` picks); its new length, and where it stands in `at`.
/// `error.NotFound` if no move shows it, `error.NameTooLong` if the
/// result does not fit `buf`.
pub fn inPlace(moves: []const Move, buf: []u8, len: usize, at: *Moved) Error!usize {
    const m = moves[find(moves, buf[0..len]) orelse return error.NotFound];
    const s = skip(m.shown);
    const rest = buf[s..len];
    at.* = .{ .shown = m.shown[0..s], .real_skip = skip(m.real) };
    // The place itself: the move's path, whole.
    if (rest.len <= 1) {
        if (m.real.len > buf.len) return error.NameTooLong;
        @memcpy(buf[0..m.real.len], m.real);
        at.real_skip = m.real.len;
        return m.real.len;
    }
    const r = at.real_skip;
    if (r + rest.len > buf.len) return error.NameTooLong;
    if (r > s) std.mem.copyBackwards(u8, buf[r..][0..rest.len], rest) else std.mem.copyForwards(u8, buf[r..][0..rest.len], rest);
    @memcpy(buf[0..r], m.real[0..r]);
    return r + rest.len;
}

/// `inPlace` into `out`, for a path in memory of its own.
pub fn toReal(moves: []const Move, path: []const u8, out: []u8) Error![]const u8 {
    if (path.len > out.len) return error.NameTooLong;
    @memcpy(out[0..path.len], path);
    var at: Moved = undefined;
    return out[0..try inPlace(moves, out, path.len, &at)];
}

/// The path `real` is shown at, in `out`: by the move whose path is the
/// longest at or above it, of those the last; null if no move shows
/// anything at or above it, or it does not fit.
pub fn toShown(moves: []const Move, real: []const u8, out: []u8) ?[]const u8 {
    var best: ?usize = null;
    for (moves, 0..) |m, i| {
        if (!within(real, m.real)) continue;
        if (best) |b| if (m.real.len < moves[b].real.len) continue;
        best = i;
    }
    const m = moves[best orelse return null];
    const rest = real[skip(m.real)..];
    if (rest.len == 0) {
        if (m.shown.len > out.len) return null;
        @memcpy(out[0..m.shown.len], m.shown);
        return out[0..m.shown.len];
    }
    const s = skip(m.shown);
    if (s + rest.len > out.len) return null;
    @memcpy(out[0..s], m.shown[0..s]);
    @memcpy(out[s..][0..rest.len], rest);
    return out[0 .. s + rest.len];
}

/// Whether the shown path `shown`, which is at or below the directory
/// `real_base` as `toShown` shows it, goes by the move that shows that
/// directory: then the path it is (`inPlace`) is at or below `real_base`,
/// whose bytes are its first. (A path below it that another move shows,
/// a place moved into the directory, is elsewhere.)
pub fn sameMove(moves: []const Move, real_base: []const u8, shown: []const u8) bool {
    var best: ?usize = null;
    for (moves, 0..) |m, i| {
        if (!within(real_base, m.real)) continue;
        if (best) |b| if (m.real.len < moves[b].real.len) continue;
        best = i;
    }
    const b = best orelse return false;
    return find(moves, shown) == b;
}

/// A list of moves being made: the moves in `list`, the bytes of shown
/// paths that are joined from two in `bytes` (the rest are the old
/// moves' and the caller's, which the view copies).
pub const Builder = struct {
    list: []Move,
    n: usize = 0,
    bytes: []u8,
    used: usize = 0,

    pub fn moves(b: *const Builder) []const Move {
        return b.list[0..b.n];
    }

    fn add(b: *Builder, shown: []const u8, real: []const u8) Error!void {
        if (b.n == b.list.len) return error.TooMany;
        b.list[b.n] = .{ .shown = shown, .real = real };
        b.n += 1;
    }

    /// `shown`, placed below `at` (a shown path, `/` included).
    fn addBelow(b: *Builder, at: []const u8, shown: []const u8, real: []const u8) Error!void {
        if (at.len == 1) return b.add(shown, real);
        if (shown.len == 1) return b.add(at, real);
        const len = at.len + shown.len;
        if (b.used + len > b.bytes.len) return error.NameTooLong;
        const joined = b.bytes[b.used..][0..len];
        @memcpy(joined[0..at.len], at);
        @memcpy(joined[at.len..], shown);
        b.used += len;
        return b.add(joined, real);
    }
};

/// The paths a process in a view with the moves `moves` may reach, made
/// from a view that let it reach `old` (`view.zig`'s paths; null:
/// everything): what is under both, so that a view that moves never
/// reaches more than the one it was made from. Into `out`, which has
/// room for `old.len + moves.len`; slices of the two. Its length.
pub fn kept(old: ?[]const []const u8, moves: []const Move, out: [][]const u8) usize {
    var n: usize = 0;
    const paths = old orelse {
        for (moves) |m| n = keep(out, n, m.real);
        return n;
    };
    for (paths) |p| {
        for (moves) |m| if (within(p, m.real)) {
            n = keep(out, n, p);
            break;
        };
    }
    for (moves) |m| {
        for (paths) |p| if (within(m.real, p)) {
            n = keep(out, n, m.real);
            break;
        };
    }
    return n;
}

/// `path` added to `out[0..n]` unless it is there; the new length.
fn keep(out: [][]const u8, n: usize, path: []const u8) usize {
    for (out[0..n]) |q| if (std.mem.eql(u8, q, path)) return n;
    out[n] = path;
    return n + 1;
}

/// The part of `path` below `dir` (`path` strictly below it), as a path.
fn below(path: []const u8, dir: []const u8) []const u8 {
    return path[skip(dir)..];
}

/// The moves of a view whose root is now the directory `root_real`, which
/// `moves` (none: everything where it is) show at `root_shown` (null:
/// they do not show it, it was reached through a directory open
/// before): `chroot`. Moves below it stay, below the new root; those
/// elsewhere are gone with what they showed.
pub fn rooted(moves: []const Move, root_shown: ?[]const u8, root_real: []const u8, out: *Builder) Error!void {
    try out.add("/", root_real);
    const at = root_shown orelse return;
    for (if (moves.len == 0) &identity else moves) |m| {
        if (m.shown.len > at.len and within(m.shown, at)) try out.add(below(m.shown, at), m.real);
    }
}

/// The moves of a view after `pivot_root(new_root, put_old)`: the root is
/// the directory `new_real`, shown at `new_shown` by `moves` (none:
/// everything where it is), and the old root and the moves over it are
/// shown below `old_shown` (where `put_old` was shown, at or below
/// `new_shown`: else `error.Invalid`), above what the new root has
/// there. The moves the old root had below the new root stay below it.
pub fn pivoted(moves: []const Move, new_shown: []const u8, new_real: []const u8, old_shown: []const u8, out: *Builder) Error!void {
    if (!within(old_shown, new_shown)) return error.Invalid;
    const all = if (moves.len == 0) &identity else moves;
    try rooted(all, new_shown, new_real, out);
    const old_at = if (old_shown.len == new_shown.len) "/" else below(old_shown, new_shown);
    for (all) |m| try out.addBelow(old_at, m.shown, m.real);
}

/// The moves of a view after `umount2` of the shown place `at`: the last
/// move at it taken away, and with `detach` the moves after it below it
/// too (what was mounted over it); without, `error.Busy` if there are
/// any. `error.NotFound` if no move is at `at`; `error.Busy` for the
/// last move at `/`, which the view cannot be without.
pub fn without(moves: []const Move, at: []const u8, detach: bool, out: *Builder) Error!void {
    var i = moves.len;
    const gone = while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, moves[i].shown, at)) break i;
    } else return error.NotFound;
    var roots: usize = 0;
    for (moves, 0..) |m, k| {
        if (k == gone) continue;
        const over = k > gone and within(m.shown, at);
        if (over and !detach) return error.Busy;
        if (over) continue;
        if (m.shown.len == 1) roots += 1;
        try out.add(m.shown, m.real);
    }
    if (roots == 0) return error.Busy;
}
