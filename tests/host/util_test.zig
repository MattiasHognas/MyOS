//! Host tests for what MyOS's programs share (`app/util.zig`): the kind
//! of the root in `/proc/mounts`, by which `init` and `userland` know
//! that the machine runs from memory.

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
