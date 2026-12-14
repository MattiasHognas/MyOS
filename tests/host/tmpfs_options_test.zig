//! Host tests for the options of `mount -t tmpfs`
//! (`src/kernel/fs/tmpfs_options.zig`): read as Linux's `shmem_parse_one`
//! reads them.

const std = @import("std");
const o = @import("tmpfs_options");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// A machine of 1 GiB.
const RAM = 262144;

test "tmpfs options: none says nothing, and empty pieces are passed by" {
    const none = try o.parse("", RAM);
    try expect(none.blocks == null and none.inodes == null and none.mode == null and none.uid == null and none.gid == null);
    const commas = try o.parse(",,mode=700,,", RAM);
    try expectEqual(@as(?u16, 0o700), commas.mode);
}

test "tmpfs options: size in bytes with memparse's suffixes, rounded up to pages, or a part of memory" {
    try expectEqual(@as(?u64, 1), (try o.parse("size=1", RAM)).blocks);
    try expectEqual(@as(?u64, 1), (try o.parse("size=4096", RAM)).blocks);
    try expectEqual(@as(?u64, 2), (try o.parse("size=4097", RAM)).blocks);
    try expectEqual(@as(?u64, 16), (try o.parse("size=64k", RAM)).blocks);
    try expectEqual(@as(?u64, 16), (try o.parse("size=64K", RAM)).blocks);
    try expectEqual(@as(?u64, 256), (try o.parse("size=1m", RAM)).blocks);
    try expectEqual(@as(?u64, 262144), (try o.parse("size=1G", RAM)).blocks);
    try expectEqual(@as(?u64, 16), (try o.parse("size=0x10000", RAM)).blocks);
    try expectEqual(@as(?u64, 1), (try o.parse("size=010", RAM)).blocks); // octal: 8 bytes
    try expectEqual(@as(?u64, RAM / 2), (try o.parse("size=50%", RAM)).blocks);
    try expectEqual(@as(?u64, RAM / 10 + 1), (try o.parse("size=10%", RAM)).blocks); // rounded up
    // No limit.
    try expectEqual(@as(?u64, 0), (try o.parse("size=0", RAM)).blocks);
    // What follows the number must be the end.
    try expectError(error.Invalid, o.parse("size=1x", RAM));
    try expectError(error.Invalid, o.parse("size=1mb", RAM));
    try expectError(error.Invalid, o.parse("size=50%%", RAM));
    try expectError(error.Invalid, o.parse("size=abc", RAM));
    try expectError(error.Invalid, o.parse("size", RAM));
}

test "tmpfs options: nr_blocks and nr_inodes count, mode is octal, uid and gid decimal" {
    const all = try o.parse("nr_blocks=8,nr_inodes=1k,mode=0750,uid=1000,gid=100", RAM);
    try expectEqual(@as(?u64, 8), all.blocks);
    try expectEqual(@as(?u64, 1024), all.inodes);
    try expectEqual(@as(?u16, 0o750), all.mode);
    try expectEqual(@as(?u32, 1000), all.uid);
    try expectEqual(@as(?u32, 100), all.gid);
    // The later of two says it; bits beyond the permission bits go.
    try expectEqual(@as(?u64, 2), (try o.parse("size=1m,size=8k", RAM)).blocks);
    try expectEqual(@as(?u16, 0o1777), (try o.parse("mode=41777", RAM)).mode);
    try expectError(error.Invalid, o.parse("mode=8", RAM));
    try expectError(error.Invalid, o.parse("mode=", RAM));
    try expectError(error.Invalid, o.parse("uid=root", RAM));
    try expectError(error.Invalid, o.parse("uid=4294967295", RAM));
    try expectError(error.Invalid, o.parse("gid=-1", RAM));
    try expectError(error.Invalid, o.parse("nr_inodes=5x", RAM));
}

test "tmpfs options: what changes nothing here is taken, the unknown refused" {
    _ = try o.parse("huge=never,inode64,noswap,rw", RAM);
    _ = try o.parse("mode=755,ro,inode32", RAM);
    try expectError(error.Invalid, o.parse("huge=sometimes", RAM));
    try expectError(error.Invalid, o.parse("bogus", RAM));
    try expectError(error.Invalid, o.parse("bogus=1", RAM));
    try expectError(error.Invalid, o.parse("mode=755,nosuch", RAM));
    try expectError(error.Invalid, o.parse("mpol=bind:0", RAM));
    try expectError(error.Invalid, o.parse("inode64=1", RAM));
    // A comma before a digit stays in the value, as Linux keeps it for
    // `mpol=`'s lists: so it is no number.
    try expectError(error.Invalid, o.parse("size=1m,0755", RAM));
}

test "tmpfs options: memparse" {
    var rest: []const u8 = undefined;
    try expectEqual(@as(u64, 0), o.memparse("", &rest));
    try expectEqual(@as(usize, 0), rest.len);
    try expectEqual(@as(u64, 3 << 30), o.memparse("3g,", &rest));
    try std.testing.expectEqualStrings(",", rest);
    try expectEqual(@as(u64, 0x1f), o.memparse("0x1f", &rest));
    try expectEqual(@as(u64, 0), o.memparse("0", &rest));
    try expectEqual(@as(u64, 7), o.memparse("7%", &rest));
    try std.testing.expectEqualStrings("%", rest);
}
