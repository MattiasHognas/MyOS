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

test "virtio-gpu: the 3D side's commands' bytes" {
    const c: cmd.TransferHost3d = .{
        .hdr = .{ .type = cmd.CMD3D.TRANSFER_FROM_HOST_3D, .ctx_id = 5 },
        .box = .{ .x = 1, .w = 64, .h = 32, .d = 1 },
        .offset = 0x1000,
        .resource_id = 9,
        .level = 2,
        .stride = 256,
        .layer_stride = 0,
    };
    const b = std.mem.asBytes(&c);
    try expectEqual(@as(usize, 72), b.len);
    try expectEqual(@as(u32, 0x0206), std.mem.readInt(u32, b[0..4], .little));
    // The context in the header, after the type, the flags and the fence.
    try expectEqual(@as(u32, 5), std.mem.readInt(u32, b[16..20], .little));
    try expectEqual(@as(u32, 1), std.mem.readInt(u32, b[24..28], .little));
    try expectEqual(@as(u32, 64), std.mem.readInt(u32, b[36..40], .little));
    try expectEqual(@as(u64, 0x1000), std.mem.readInt(u64, b[48..56], .little));
    try expectEqual(@as(u32, 9), std.mem.readInt(u32, b[56..60], .little));
    try expectEqual(@as(u32, 256), std.mem.readInt(u32, b[64..68], .little));

    var x: cmd.CtxCreate = .{ .hdr = .{ .type = cmd.CMD3D.CTX_CREATE, .ctx_id = 3 }, .context_init = cmd.CAPSET.VENUS, .nlen = 4 };
    @memcpy(x.debug_name[0..4], "test");
    const xb = std.mem.asBytes(&x);
    try expectEqual(@as(u32, 0x0200), std.mem.readInt(u32, xb[0..4], .little));
    try expectEqual(@as(u32, 4), std.mem.readInt(u32, xb[24..28], .little));
    try expectEqual(@as(u32, 4), std.mem.readInt(u32, xb[28..32], .little)); // Venus's set
    try expectEqualSlices(u8, "test", xb[32..36]);

    const r: cmd.ResourceCreate3d = .{ .resource_id = 7, .target = 2, .format = 2, .bind = 2, .width = 64, .height = 64, .depth = 1, .array_size = 1, .last_level = 0, .nr_samples = 0, .flags = 0 };
    const rb = std.mem.asBytes(&r);
    try expectEqual(@as(u32, 0x0204), std.mem.readInt(u32, rb[0..4], .little));
    try expectEqual(@as(u32, 7), std.mem.readInt(u32, rb[24..28], .little));
    try expectEqual(@as(u32, 64), std.mem.readInt(u32, rb[40..44], .little));

    const s: cmd.CmdSubmit = .{ .hdr = .{ .type = cmd.CMD3D.SUBMIT_3D, .ctx_id = 1 }, .size = 76 };
    try expectEqual(@as(u32, 76), std.mem.readInt(u32, std.mem.asBytes(&s)[24..28], .little));
}

test "virtio-gpu: blob commands' bytes" {
    const c: cmd.ResourceCreateBlob = .{ .hdr = .{ .type = cmd.CMD_BLOB.RESOURCE_CREATE_BLOB, .ctx_id = 2 }, .resource_id = 5, .blob_mem = cmd.BLOB_MEM.HOST3D, .blob_flags = cmd.BLOB_FLAG.MAPPABLE, .nr_entries = 0, .blob_id = 0x1122334455667788, .size = 0x10000 };
    const b = std.mem.asBytes(&c);
    try expectEqual(@as(u32, 0x010c), std.mem.readInt(u32, b[0..4], .little));
    try expectEqual(@as(u32, 2), std.mem.readInt(u32, b[16..20], .little));
    try expectEqual(@as(u32, 5), std.mem.readInt(u32, b[24..28], .little));
    try expectEqual(@as(u32, 2), std.mem.readInt(u32, b[28..32], .little));
    try expectEqual(@as(u32, 1), std.mem.readInt(u32, b[32..36], .little));
    try expectEqual(@as(u32, 0), std.mem.readInt(u32, b[36..40], .little));
    try expectEqual(@as(u64, 0x1122334455667788), std.mem.readInt(u64, b[40..48], .little));
    try expectEqual(@as(u64, 0x10000), std.mem.readInt(u64, b[48..56], .little));

    const m: cmd.ResourceMapBlob = .{ .resource_id = 5, .offset = 0x200000 };
    const mb = std.mem.asBytes(&m);
    try expectEqual(@as(u32, 0x0208), std.mem.readInt(u32, mb[0..4], .little));
    try expectEqual(@as(u32, 5), std.mem.readInt(u32, mb[24..28], .little));
    try expectEqual(@as(u64, 0x200000), std.mem.readInt(u64, mb[32..40], .little));

    const u: cmd.ResourceUnmapBlob = .{ .resource_id = 5 };
    try expectEqual(@as(u32, 0x0209), std.mem.readInt(u32, std.mem.asBytes(&u)[0..4], .little));
}

test "virtio-gpu: places of the host-visible region given once" {
    const gpa = std.testing.allocator;
    var s: cmd.Space = .{ .size = 16 * cmd.PAGE };
    defer s.used.deinit(gpa);
    const a = s.take(gpa, 4 * cmd.PAGE).?;
    const b = s.take(gpa, 8 * cmd.PAGE).?;
    try expectEqual(@as(u64, 0), a);
    try expectEqual(@as(u64, 4 * cmd.PAGE), b);
    // Not whole pages, nothing, and more than is left: none.
    try expect(s.take(gpa, 100) == null);
    try expect(s.take(gpa, 0) == null);
    try expect(s.take(gpa, 5 * cmd.PAGE) == null);
    // A place freed is given again, the first that fits; one given is
    // never given to a second while it is held.
    try expect(s.give(a));
    try expect(!s.give(a));
    const c = s.take(gpa, 2 * cmd.PAGE).?;
    try expectEqual(@as(u64, 0), c);
    const d = s.take(gpa, 4 * cmd.PAGE).?;
    try expectEqual(@as(u64, 12 * cmd.PAGE), d);
    const e = s.take(gpa, 2 * cmd.PAGE).?;
    try expectEqual(@as(u64, 2 * cmd.PAGE), e);
    try expect(s.take(gpa, cmd.PAGE) == null);
    for (s.used.items, 0..) |p, i| {
        if (i + 1 < s.used.items.len) try expect(p.start + p.len <= s.used.items[i + 1].start);
    }
}
