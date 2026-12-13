//! Host tests for devices by number (`src/kernel/devices.zig`): Linux's
//! encoding of device numbers, the special file's word a filesystem keeps
//! for a node, the table from number to driver, and `/dev` as the kernel
//! fills it (`fs/devtmpfs.zig`) in a filesystem in memory.

const std = @import("std");
const devices = @import("devices");
const ramfs = @import("ramfs");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const Special = devices.Special;

test "device numbers are encoded as Linux's new_encode_dev" {
    try expectEqual(@as(u32, 0x103), devices.makedev(1, 3));
    try expectEqual(@as(u32, 0x8800), devices.makedev(136, 0));
    // A minor past 255: its upper bits above the major's.
    const big = devices.makedev(136, 300);
    try expectEqual(@as(u32, (300 & 0xff) | (136 << 8) | ((300 & ~@as(u32, 0xff)) << 12)), big);
    try expectEqual(@as(u32, 136), devices.major(big));
    try expectEqual(@as(u32, 300), devices.minor(big));
    try expectEqual(@as(u32, 259), devices.major(devices.makedev(259, 7)));
    try expectEqual(@as(u32, 7), devices.minor(devices.makedev(259, 7)));
}

test "a special file's word says what it is" {
    const fifo = Special.fifo(42);
    try expectEqual(Special.Kind.fifo, fifo.kind());
    try expectEqual(@as(?devices.Node, null), fifo.asNode());
    try expectEqual(@as(u64, 42), fifo.word); // a FIFO's word is its pipe's number
    const sock = Special.socket(42);
    try expectEqual(Special.Kind.socket, sock.kind());
    try expect(sock.word != fifo.word);
    const chr = Special.node(.{ .type = .char, .rdev = devices.makedev(1, 3) });
    try expectEqual(Special.Kind.char, chr.kind());
    try expectEqual(devices.Node{ .type = .char, .rdev = 0x103 }, chr.asNode().?);
    const blk = Special.node(.{ .type = .block, .rdev = devices.makedev(259, 2) });
    try expectEqual(Special.Kind.block, blk.kind());
    try expectEqual(devices.Node{ .type = .block, .rdev = devices.makedev(259, 2) }, Special.of(blk.word).asNode().?);
    // Character and block devices of one number are two nodes; device 0
    // still has a word that is not 0 (a filesystem's "no FIFO").
    try expect(chr.word != Special.node(.{ .type = .block, .rdev = 0x103 }).word);
    try expect(Special.node(.{ .type = .char, .rdev = 0 }).word != 0);
}

test "a character device's number finds its driver, Linux's numbers" {
    try expectEqual(devices.Driver.null, devices.charOf(devices.makedev(1, 3)).?.driver);
    try expectEqual(devices.Driver.zero, devices.charOf(devices.makedev(1, 5)).?.driver);
    try expectEqual(devices.Driver.full, devices.charOf(devices.makedev(1, 7)).?.driver);
    try expectEqual(devices.Driver.random, devices.charOf(devices.makedev(1, 8)).?.driver);
    try expectEqual(devices.Driver.urandom, devices.charOf(devices.makedev(1, 9)).?.driver);
    try expectEqual(devices.Driver.tty, devices.charOf(devices.makedev(5, 0)).?.driver);
    try expectEqual(devices.Driver.console, devices.charOf(devices.makedev(5, 1)).?.driver);
    try expectEqual(devices.Driver.ptmx, devices.charOf(devices.makedev(5, 2)).?.driver);
    const pts = devices.charOf(devices.makedev(136, 4)).?;
    try expectEqual(devices.Driver.pts, pts.driver);
    try expectEqual(@as(u32, 4), pts.index);
    // A number no device has.
    try expectEqual(@as(?devices.Char, null), devices.charOf(devices.makedev(1, 4)));
    try expectEqual(@as(?devices.Char, null), devices.charOf(devices.makedev(42, 0)));
    // DRM's primary nodes, `/dev/dri/card<n>`.
    const card = devices.charOf(devices.makedev(226, 0)).?;
    try expectEqual(devices.Driver.drm, card.driver);
    try expectEqual(@as(u32, 0), card.index);
    try expectEqual(@as(?devices.Char, null), devices.charOf(0));
    for (devices.standard) |s| try expectEqual(s.driver, devices.charOf(s.rdev()).?.driver);
}

test "an event device's number finds the input device, Linux's numbers" {
    const first = devices.charOf(devices.makedev(13, 64)).?;
    try expectEqual(devices.Driver.input, first.driver);
    try expectEqual(@as(u32, 0), first.index);
    try expectEqual(@as(u32, 31), devices.charOf(devices.makedev(13, 95)).?.index);
    // Linux's other numbers of major 13 (the joysticks and mice, the
    // old event devices past 32) are no devices here.
    try expectEqual(@as(?devices.Char, null), devices.charOf(devices.makedev(13, 0)));
    try expectEqual(@as(?devices.Char, null), devices.charOf(devices.makedev(13, 63)));
    try expectEqual(@as(?devices.Char, null), devices.charOf(devices.makedev(13, 96)));
}

/// Blocks from the testing allocator.
const TestBlocks = struct {
    pub fn alloc() ?*[ramfs.BLOCK]u8 {
        return testing.allocator.create([ramfs.BLOCK]u8) catch null;
    }

    pub fn free(block: *[ramfs.BLOCK]u8) void {
        testing.allocator.destroy(block);
    }
};

const Fs = ramfs.RamFs(TestBlocks);

fn nodeAt(fs: *const Fs, path: []const u8) ?devices.Node {
    return Special.of(fs.fifoAt(path) orelse return null).asNode();
}

test "/dev as the kernel fills it, and changed as programs change it" {
    var fs: Fs = .{ .gpa = testing.allocator, .blocks_max = 16 };
    defer fs.deinit();
    try devices.fill(&fs, &.{ .{ "nvme0n1", devices.makedev(259, 0) }, .{ "nvme0n1p1", devices.makedev(259, 1) } });
    // The standard devices: their numbers and Linux's devtmpfs's modes.
    try expectEqual(devices.Node{ .type = .char, .rdev = 0x103 }, nodeAt(&fs, "/null").?);
    try expectEqual(devices.Node{ .type = .char, .rdev = devices.makedev(5, 2) }, nodeAt(&fs, "/ptmx").?);
    try expectEqual(@as(?u16, 0o666), fs.modeOf("/null"));
    try expectEqual(@as(?u16, 0o600), fs.modeOf("/console"));
    try expectEqual(@as(?[2]u32, .{ 0, 0 }), fs.ownerOf("/null"));
    // The block devices, the directory and the links.
    try expectEqual(devices.Node{ .type = .block, .rdev = devices.makedev(259, 1) }, nodeAt(&fs, "/nvme0n1p1").?);
    try expectEqual(@as(?u16, devices.BLOCK_MODE), fs.modeOf("/nvme0n1"));
    try expectEqual(ramfs.Kind.directory, fs.info("/pts").?.kind);
    try testing.expectEqualStrings("/proc/self/fd/1", fs.readlink("/stdout").?);
    // The display, as Linux's devtmpfs names DRM's first card.
    try expectEqual(devices.Node{ .type = .char, .rdev = devices.makedev(226, 0) }, nodeAt(&fs, "/dri/card0").?);
    try expectEqual(@as(?u16, 0o600), fs.modeOf("/dri/card0"));
    try expectEqual(ramfs.Kind.directory, fs.info("/dri").?.kind);
    // Listed in the order a listing of `/dev` has always had.
    var cookie: u64 = 0;
    var buf: [64]u8 = undefined;
    const names = [_][]const u8{ "null", "zero", "urandom", "random" };
    for (names) |want| try testing.expectEqualStrings(want, fs.next("/", &cookie, &buf).?.name);
    // A node renamed opens the same device: its number goes with it.
    try fs.rename("/null", "/nothing");
    try expectEqual(@as(?devices.Node, null), nodeAt(&fs, "/null"));
    try expectEqual(devices.Node{ .type = .char, .rdev = 0x103 }, nodeAt(&fs, "/nothing").?);
    // Removed and made again, as `mknod` makes it; a new block device.
    try fs.unlink("/nothing");
    try fs.mkfifo("/null", Special.node(.{ .type = .char, .rdev = 0x103 }).word);
    try expectEqual(devices.Node{ .type = .char, .rdev = 0x103 }, nodeAt(&fs, "/null").?);
    try devices.addBlock(&fs, "seed", devices.makedev(259, 2));
    try expectEqual(devices.Node{ .type = .block, .rdev = devices.makedev(259, 2) }, nodeAt(&fs, "/seed").?);
    try testing.expectError(error.Exists, devices.addBlock(&fs, "seed", devices.makedev(259, 2)));
    // A FIFO beside them is no node.
    try fs.mkfifo("/initctl", Special.fifo(7).word);
    try expectEqual(@as(?devices.Node, null), nodeAt(&fs, "/initctl"));
    // Event devices, in a directory of their own made with the first:
    // root's alone until a program gives them to a group, as Linux's
    // devtmpfs makes them.
    try devices.addInput(&fs, 0);
    try devices.addInput(&fs, 1);
    try expectEqual(ramfs.Kind.directory, fs.info("/input").?.kind);
    try expectEqual(devices.Node{ .type = .char, .rdev = devices.makedev(13, 65) }, nodeAt(&fs, "/input/event1").?);
    try expectEqual(@as(?u16, 0o600), fs.modeOf("/input/event0"));
    try expectEqual(@as(?[2]u32, .{ 0, 0 }), fs.ownerOf("/input/event0"));
    try testing.expectError(error.Exists, devices.addInput(&fs, 1));
}
