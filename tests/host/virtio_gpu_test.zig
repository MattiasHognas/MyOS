//! virtio-gpu's commands as the driver sends them
//! (`src/drivers/virtio_gpu_cmd.zig`): their layout, byte for byte as
//! the virtio specification has it, and the answers read.

const std = @import("std");
const cmd = @import("virtio_gpu_cmd");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

test "virtio-gpu: a command's bytes" {
    const c: cmd.TransferToHost2d = .{ .r = .{ .x = 1, .y = 2, .width = 3, .height = 4 }, .offset = 0x1122334455, .resource_id = 7 };
    const b = std.mem.asBytes(&c);
    try expectEqual(@as(usize, 56), b.len);
    // The header: its type first, the rest 0.
    try expectEqual(cmd.CMD.TRANSFER_TO_HOST_2D, std.mem.readInt(u32, b[0..4], .little));
    try expectEqualSlices(u8, &@as([20]u8, @splat(0)), b[4..24]);
    // The rectangle, the offset, the resource.
    try expectEqual(@as(u32, 1), std.mem.readInt(u32, b[24..28], .little));
    try expectEqual(@as(u32, 4), std.mem.readInt(u32, b[36..40], .little));
    try expectEqual(@as(u64, 0x1122334455), std.mem.readInt(u64, b[40..48], .little));
    try expectEqual(@as(u32, 7), std.mem.readInt(u32, b[48..52], .little));

    const s: cmd.SetScanout = .{ .r = .{ .width = 800, .height = 600 }, .scanout_id = 1, .resource_id = 9 };
    const sb = std.mem.asBytes(&s);
    try expectEqual(cmd.CMD.SET_SCANOUT, std.mem.readInt(u32, sb[0..4], .little));
    try expectEqual(@as(u32, 800), std.mem.readInt(u32, sb[32..36], .little));
    try expectEqual(@as(u32, 1), std.mem.readInt(u32, sb[40..44], .little));
    try expectEqual(@as(u32, 9), std.mem.readInt(u32, sb[44..48], .little));

    const r: cmd.ResourceCreate2d = .{ .resource_id = 3, .format = cmd.FORMAT_B8G8R8X8_UNORM, .width = 640, .height = 480 };
    const rb = std.mem.asBytes(&r);
    try expectEqual(cmd.CMD.RESOURCE_CREATE_2D, std.mem.readInt(u32, rb[0..4], .little));
    try expectEqual(@as(u32, 2), std.mem.readInt(u32, rb[28..32], .little));
}

test "virtio-gpu: the outputs of a display info answer" {
    var resp = std.mem.zeroes(cmd.RespDisplayInfo);
    resp.hdr.type = cmd.RESP.OK_DISPLAY_INFO;
    resp.pmodes[0] = .{ .r = .{ .width = 1280, .height = 800 }, .enabled = 1, .flags = 0 };
    resp.pmodes[1] = .{ .r = .{ .width = 0, .height = 0 }, .enabled = 0, .flags = 0 };
    var out: [2]cmd.Output = undefined;
    try expect(cmd.displayInfo(&resp, 2, &out) != null);
    try expect(out[0].enabled and out[0].width == 1280 and out[0].height == 800);
    try expect(!out[1].enabled);
    resp.hdr.type = cmd.RESP.OK_NODATA;
    try expectEqual(null, cmd.displayInfo(&resp, 2, &out));
}

test "virtio-gpu: an EDID answer" {
    var resp = std.mem.zeroes(cmd.RespEdid);
    resp.hdr.type = cmd.RESP.OK_EDID;
    resp.size = 256;
    try expectEqual(@as(usize, 256), cmd.edidOf(&resp).?.len);
    resp.size = 2000; // more than the answer holds
    try expectEqual(null, cmd.edidOf(&resp));
    resp.size = 0;
    try expectEqual(null, cmd.edidOf(&resp));
}

test "virtio-gpu: a buffer's backing, one entry for each run of pages next to each other" {
    const P = cmd.PAGE;
    // Pages 0x10000.. three in a row, one apart, two in a row going back.
    const pages = [_]u64{ 0x10000, 0x10000 + P, 0x10000 + 2 * P, 0x40000, 0x80000, 0x80000 + P, 0x7F000 };
    try expectEqual(@as(usize, 4), cmd.countRuns(&pages));
    var out: [8]cmd.MemEntry = undefined;
    const all = cmd.runs(&pages, 0, &out);
    try expectEqual(@as(usize, 4), all.n);
    try expectEqual(pages.len, all.next);
    try expectEqual(@as(u64, 0x10000), out[0].addr);
    try expectEqual(@as(u32, 3 * P), out[0].length);
    try expectEqual(@as(u64, 0x40000), out[1].addr);
    try expectEqual(@as(u32, P), out[1].length);
    try expectEqual(@as(u64, 0x80000), out[2].addr);
    try expectEqual(@as(u32, 2 * P), out[2].length);
    try expectEqual(@as(u64, 0x7F000), out[3].addr);
    try expectEqual(@as(u32, P), out[3].length);
    // In parts, as they are written page by page of entries.
    var part: [3]cmd.MemEntry = undefined;
    const first = cmd.runs(&pages, 0, &part);
    try expectEqual(@as(usize, 3), first.n);
    try expectEqual(@as(usize, 6), first.next);
    const rest = cmd.runs(&pages, first.next, &part);
    try expectEqual(@as(usize, 1), rest.n);
    try expectEqual(pages.len, rest.next);
    try expectEqual(@as(u64, 0x7F000), part[0].addr);
    try expectEqual(@as(usize, 0), cmd.countRuns(&.{}));
}

test "virtio-gpu: no entry of a backing is longer than its length holds" {
    const P = cmd.PAGE;
    const n: usize = @intCast(cmd.RUN_MAX / P + 2);
    const pages = try std.testing.allocator.alloc(u64, n);
    defer std.testing.allocator.free(pages);
    for (pages, 0..) |*p, i| p.* = 0x100000000 + i * P;
    try expectEqual(@as(usize, 2), cmd.countRuns(pages));
    var out: [2]cmd.MemEntry = undefined;
    const r = cmd.runs(pages, 0, &out);
    try expectEqual(@as(usize, 2), r.n);
    try expectEqual(@as(u32, @intCast(cmd.RUN_MAX)), out[0].length);
    try expectEqual(@as(u32, 2 * P), out[1].length);
}
