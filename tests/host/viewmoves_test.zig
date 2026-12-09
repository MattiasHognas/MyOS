//! Host tests for views that move (`src/kernel/viewmoves.zig`): a shown
//! path made the path it is and back, and the moves `chroot`,
//! `pivot_root` and `umount2` make.

const std = @import("std");
const m = @import("vfs").viewmoves;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const Move = m.Move;

fn real(moves: []const Move, shown: []const u8) ![]const u8 {
    const S = struct {
        var buf: [256]u8 = undefined;
    };
    return m.toReal(moves, shown, &S.buf);
}

fn shownOf(moves: []const Move, path: []const u8) ?[]const u8 {
    const S = struct {
        var buf: [256]u8 = undefined;
    };
    return m.toShown(moves, path, &S.buf);
}

const jail = [_]Move{
    .{ .shown = "/", .real = "/srv/c" },
    .{ .shown = "/usr", .real = "/usr" },
    .{ .shown = "/data", .real = "/mnt/vol" },
};

test "a shown path goes by the longest move above it" {
    try expectEqualStrings("/srv/c", try real(&jail, "/"));
    try expectEqualStrings("/srv/c/etc/motd", try real(&jail, "/etc/motd"));
    try expectEqualStrings("/usr", try real(&jail, "/usr"));
    try expectEqualStrings("/usr/lib/x", try real(&jail, "/usr/lib/x"));
    try expectEqualStrings("/mnt/vol", try real(&jail, "/data"));
    try expectEqualStrings("/mnt/vol/a", try real(&jail, "/data/a"));
    // A name that only begins like a move's is the root's.
    try expectEqualStrings("/srv/c/usrx", try real(&jail, "/usrx"));
    try expectEqualStrings("/srv/c/database", try real(&jail, "/database"));
    // Everything where it is.
    try expectEqualStrings("/etc/motd", try real(&m.identity, "/etc/motd"));
    try expectEqualStrings("/", try real(&m.identity, "/"));
    // A move to `/`, at another place.
    const up = [_]Move{ .{ .shown = "/", .real = "/srv/c" }, .{ .shown = "/host", .real = "/" } };
    try expectEqualStrings("/", try real(&up, "/host"));
    try expectEqualStrings("/etc", try real(&up, "/host/etc"));
    // No move for the path.
    const only = [_]Move{.{ .shown = "/a", .real = "/b" }};
    try expectError(error.NotFound, real(&only, "/c"));
}

test "of moves at one place the last is on top" {
    const stacked = [_]Move{ .{ .shown = "/", .real = "/new" }, .{ .shown = "/", .real = "/" } };
    try expectEqualStrings("/etc", try real(&stacked, "/etc"));
    try expectEqual(@as(?usize, 1), m.find(&stacked, "/x"));
}

fn expectEqual(a: anytype, b: @TypeOf(a)) !void {
    try std.testing.expectEqual(a, b);
}

test "a path in place grows and shrinks, and says where it stands" {
    var buf: [32]u8 = undefined;
    var at: m.Moved = undefined;
    @memcpy(buf[0..4], "/a/b");
    const long = [_]Move{.{ .shown = "/", .real = "/srv/c" }};
    const n = try m.inPlace(&long, &buf, 4, &at);
    try expectEqualStrings("/srv/c/a/b", buf[0..n]);
    try expectEqualStrings("", at.shown);
    try expect(at.real_skip == 6);
    const short = [_]Move{ .{ .shown = "/", .real = "/" }, .{ .shown = "/long/way", .real = "/x" } };
    @memcpy(buf[0..11], "/long/way/f");
    const k = try m.inPlace(&short, &buf, 11, &at);
    try expectEqualStrings("/x/f", buf[0..k]);
    try expectEqualStrings("/long/way", at.shown);
    try expect(at.real_skip == 2);
    // The place itself.
    @memcpy(buf[0..1], "/");
    try expectEqualStrings("/srv/c", buf[0..try m.inPlace(&long, &buf, 1, &at)]);
    // Too long for the buffer.
    var small: [8]u8 = undefined;
    @memcpy(small[0..4], "/a/b");
    try expectError(error.NameTooLong, m.inPlace(&long, &small, 4, &at));
}

test "a path it is shown back, by the longest move above it" {
    try expectEqualStrings("/", shownOf(&jail, "/srv/c").?);
    try expectEqualStrings("/etc", shownOf(&jail, "/srv/c/etc").?);
    try expectEqualStrings("/usr/lib", shownOf(&jail, "/usr/lib").?);
    try expectEqualStrings("/data/a", shownOf(&jail, "/mnt/vol/a").?);
    // Nothing above it is shown: the view does not show it.
    try expect(shownOf(&jail, "/etc/passwd") == null);
    try expect(shownOf(&jail, "/srv") == null);
    // Both ways agree on what is not shown over.
    for ([_][]const u8{ "/", "/etc/motd", "/usr/bin", "/data", "/data/x/y" }) |p| {
        try expectEqualStrings(p, shownOf(&jail, try real(&jail, p)).?);
    }
}

test "chroot: the new root, with the moves below it kept below it" {
    var list: [m.MAX]Move = undefined;
    var bytes: [256]u8 = undefined;
    var b: m.Builder = .{ .list = &list, .bytes = &bytes };
    // From no moves at all.
    try m.rooted(&.{}, "/srv/c", "/srv/c", &b);
    try expect(b.n == 1);
    try expectEqualStrings("/srv/c/x", try real(b.moves(), "/x"));
    // From a view that moves: `/data` (at `/mnt/vol`) chosen as the root;
    // a move below it stays, the others are gone.
    const more = jail ++ [_]Move{.{ .shown = "/data/sub", .real = "/elsewhere" }};
    b = .{ .list = &list, .bytes = &bytes };
    try m.rooted(&more, "/data", "/mnt/vol", &b);
    try expect(b.n == 2);
    try expectEqualStrings("/mnt/vol/a", try real(b.moves(), "/a"));
    try expectEqualStrings("/elsewhere/z", try real(b.moves(), "/sub/z"));
    try expectEqualStrings("/mnt/vol/usr", try real(b.moves(), "/usr"));
    // A root the view does not show (an open directory): only it.
    b = .{ .list = &list, .bytes = &bytes };
    try m.rooted(&jail, null, "/opt", &b);
    try expect(b.n == 1);
}

test "pivot_root: the old root put below the new, and taken away again" {
    var list: [m.MAX]Move = undefined;
    var bytes: [256]u8 = undefined;
    var b: m.Builder = .{ .list = &list, .bytes = &bytes };
    try m.pivoted(&.{}, "/new", "/new", "/new/old", &b);
    try expectEqualStrings("/new/etc", try real(b.moves(), "/etc"));
    try expectEqualStrings("/etc", try real(b.moves(), "/old/etc"));
    try expectEqualStrings("/", try real(b.moves(), "/old"));
    // `umount2("/old")`: the old root gone.
    var list2: [m.MAX]Move = undefined;
    var b2: m.Builder = .{ .list = &list2, .bytes = &.{} };
    try m.without(b.moves(), "/old", false, &b2);
    try expectEqualStrings("/new/old/etc", try real(b2.moves(), "/old/etc"));
    // Not at or below the new root.
    b = .{ .list = &list, .bytes = &bytes };
    try expectError(error.Invalid, m.pivoted(&.{}, "/new", "/new", "/old", &b));

    // `pivot_root(".", ".")`: the old root on top at `/`, with what was
    // shown over it; `umount2(".", MNT_DETACH)` takes all of that away.
    b = .{ .list = &list, .bytes = &bytes };
    try m.pivoted(&jail, "/box", "/srv/c/box", "/box", &b);
    try expectEqualStrings("/srv/c/etc", try real(b.moves(), "/etc"));
    try expectEqualStrings("/mnt/vol", try real(b.moves(), "/data"));
    try expectEqualStrings("/", shownOf(b.moves(), "/srv/c/box").?);
    b2 = .{ .list = &list2, .bytes = &.{} };
    try expectError(error.Busy, m.without(b.moves(), "/", false, &b2));
    b2 = .{ .list = &list2, .bytes = &.{} };
    try m.without(b.moves(), "/", true, &b2);
    try expect(b2.n == 1);
    try expectEqualStrings("/srv/c/box/etc", try real(b2.moves(), "/etc"));
    try expectEqualStrings("/srv/c/box/data", try real(b2.moves(), "/data"));
    // The last root is not taken away; a place with no move is no
    // unmount here.
    var list3: [m.MAX]Move = undefined;
    var b3: m.Builder = .{ .list = &list3, .bytes = &.{} };
    try expectError(error.Busy, m.without(b2.moves(), "/", true, &b3));
    b3 = .{ .list = &list3, .bytes = &.{} };
    try expectError(error.NotFound, m.without(b2.moves(), "/etc", true, &b3));
}

test "too many moves" {
    var list: [2]Move = undefined;
    var b: m.Builder = .{ .list = &list, .bytes = &.{} };
    try expectError(error.TooMany, m.rooted(&jail, "/", "/srv/c", &b));
}

test "what a view that moves reaches is what the old one did of what it shows" {
    var out: [8][]const u8 = undefined;
    // From everything: what the moves show.
    var n = m.kept(null, &jail, &out);
    try expect(n == 3);
    // From a view of `/srv/c/www` and `/usr`: of `/srv/c` only its `www`,
    // `/usr` whole, nothing of `/mnt/vol`.
    const old = [_][]const u8{ "/srv/c/www", "/usr", "/home" };
    n = m.kept(&old, &jail, &out);
    try expect(n == 2);
    try expectEqualStrings("/srv/c/www", out[0]);
    try expectEqualStrings("/usr", out[1]);
}

test "a walk may start at a held directory only by the move that shows it" {
    // The directory is shown by the root's move, and so is the path.
    try expect(m.sameMove(&jail, "/srv/c/home", "/home/user/file"));
    try expect(m.sameMove(&jail, "/srv/c", "/etc"));
    // The path is shown by another move: it is another place.
    try expect(!m.sameMove(&jail, "/srv/c/home", "/usr/bin"));
    try expect(!m.sameMove(&jail, "/srv/c/home", "/data/x"));
    // A directory in a place another move shows.
    try expect(m.sameMove(&jail, "/mnt/vol/a", "/data/a/b"));
    try expect(!m.sameMove(&jail, "/mnt/vol/a", "/a/b"));
    // A directory no move shows is started at by none.
    try expect(!m.sameMove(&jail, "/elsewhere/d", "/d/x"));
    try expect(!m.sameMove(&.{}, "/a", "/a/b"));
}
