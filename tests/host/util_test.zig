//! Host tests for what MyOS's programs share (`app/util.zig`): the kind
//! of the root in `/proc/mounts`, by which `init` and `userland` know
//! that the machine runs from memory; and whether a userland's removal
//! is left for `init` to finish.

const std = @import("std");
const u = @import("util");

test "the root's kind is the third word of the line that names /" {
    const from_iso =
        \\/dev/boot-image / erofs ro,relatime 0 0
        \\tmpfs /tmp tmpfs rw,relatime 0 0
        \\devtmpfs /dev devtmpfs rw,relatime 0 0
        \\
    ;
    try std.testing.expectEqualStrings("erofs", u.rootKind(from_iso).?);
    const installed =
        \\overlay / overlay rw,relatime 0 0
        \\tmpfs /tmp tmpfs rw,relatime 0 0
        \\
    ;
    try std.testing.expectEqualStrings("overlay", u.rootKind(installed).?);
}

test "a later mount at / is the one that counts, and other places are not the root" {
    const text =
        \\rootfs / rootfs rw 0 0
        \\/dev/nvme0n1p5 /mnt myfs rw,relatime 0 0
        \\overlay / overlay rw,relatime 0 0
        \\overlay /mnt/x overlay rw 0 0
    ;
    try std.testing.expectEqualStrings("overlay", u.rootKind(text).?);
}

test "no line for the root, short lines and an empty table give nothing" {
    try std.testing.expect(u.rootKind("") == null);
    try std.testing.expect(u.rootKind("tmpfs /tmp tmpfs rw 0 0\n") == null);
    try std.testing.expect(u.rootKind("overlay /\n\noverlay\n") == null);
}

test "a userland's removal to finish: a tree under its removal's name, or one with the mark" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = try u.bufZ(&buf, ".zig-cache/tmp/{s}/userlands", .{tmp.sub_path});
    // Not there at all: nothing to finish.
    try std.testing.expect(!u.userlandRemovalPending(dir));
    try mkdir(dir, "");
    try std.testing.expect(!u.userlandRemovalPending(dir)); // empty, as a removal leaves it
    try mkdir(dir, "/debian");
    try mkdir(dir, "/debian/var");
    try mkdir(dir, "/debian/var/lib");
    try mkdir(dir, "/debian/var/lib/myos");
    try std.testing.expect(!u.userlandRemovalPending(dir)); // a tree, not marked
    // The mark in the tree: asked for under it.
    try make(dir, "/debian/" ++ u.USERLAND_REMOVE_MARK);
    try std.testing.expect(u.userlandRemovalPending(dir));
    try remove(dir, "/debian/" ++ u.USERLAND_REMOVE_MARK);
    try std.testing.expect(!u.userlandRemovalPending(dir));
    // The rest of a removal that was cut off.
    try mkdir(dir, "/debian" ++ u.USERLAND_REMOVING);
    try std.testing.expect(u.userlandRemovalPending(dir));
}

fn at(dir: [:0]const u8, rest: []const u8, buf: *[256]u8) ![:0]u8 {
    return u.bufZ(buf, "{s}{s}", .{ dir, rest });
}

fn mkdir(dir: [:0]const u8, rest: []const u8) !void {
    var buf: [256]u8 = undefined;
    const p = try at(dir, rest, &buf);
    if (u.isErr(u.sys3(.mkdirat, u.AT_FDCWD, @intFromPtr(p.ptr), 0o755))) return error.Mkdir;
}

fn make(dir: [:0]const u8, rest: []const u8) !void {
    var buf: [256]u8 = undefined;
    const p = try at(dir, rest, &buf);
    const fd = u.open(p, u.O.WRONLY | u.O.CREAT | u.O.CLOEXEC, 0o600);
    if (u.isErr(fd)) return error.Create;
    u.close(fd);
}

fn remove(dir: [:0]const u8, rest: []const u8) !void {
    var buf: [256]u8 = undefined;
    const p = try at(dir, rest, &buf);
    if (u.isErr(u.sys3(.unlinkat, u.AT_FDCWD, @intFromPtr(p.ptr), 0))) return error.Unlink;
}
