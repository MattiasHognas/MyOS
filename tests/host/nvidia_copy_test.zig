//! The display's VRAM with its copies by a copy engine
//! (`src/drivers/nvidia_copy.zig`), against the card's model: the copy
//! channel made in an address space of its own, a rectangle of system
//! memory copied into a block by the model's copy engine as it takes the
//! copy class's methods, a copy past the block refused, a copy engine
//! that never ends, and everything let go of.

const std = @import("std");
const nv = @import("nvidia");
const ct = @import("nvidia_chan_test.zig");
const Model = @import("nvidia_model.zig").Model;
const cp = nv.copy;
const ch = nv.chan;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Copy = cp.Copy(Model);

test "nvidia copy: the push of one copy is the object, its eight parameters and the launch" {
    const w = cp.copyPush(ch.BLACKWELL_DMA_COPY_B, 0x1_2345_6000, 0x2_0000_0040, 4096, 8192, 1024, 3);
    try expectEqual(ch.methodHeader(cp.SUBC, 0, 1), w[0]);
    try expectEqual(ch.BLACKWELL_DMA_COPY_B, w[1]);
    try expectEqual(ch.methodHeader(cp.SUBC, cp.NVC7B5_OFFSET_IN_UPPER, 8), w[2]);
    try expectEqual(@as(u32, 1), w[3]);
    try expectEqual(@as(u32, 0x2345_6000), w[4]);
    try expectEqual(@as(u32, 2), w[5]);
    try expectEqual(@as(u32, 0x40), w[6]);
    try expectEqual(@as(u32, 3), w[10]);
    // nouveau's launch of a pitch copy.
    try expectEqual(@as(u32, 0x386), w[12]);
}

test "nvidia copy: a rectangle of system memory copied into VRAM by the copy engine, then all let go of" {
    const b = try ct.Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var c = Copy.init(&b.fifo, b.stub.mem());
    try c.start();
    const v = c.displayVram();
    try expect(v.canCopy());
    const block = try v.alloc(64 << 10, 64 << 10);
    @memset(block.cpu, 0xee);
    const src = try b.stub.mem().allocSys(3 * 4096);
    for (src.mem, 0..) |*x, i| x.* = @truncate(i *% 7);
    // Three rows of 1000 bytes, 4096 apart, from 100 bytes into the
    // memory, into rows 2048 apart from 512 bytes in.
    try v.copyIn(block, 512, 2048, src.iova + 100, 4096, 1000, 3);
    try expectEqual(@as(u32, 1), b.model.copies);
    var row: usize = 0;
    while (row < 3) : (row += 1) {
        const d = block.cpu[512 + row * 2048 ..][0..1000];
        try expect(std.mem.eql(u8, src.mem[100 + row * 4096 ..][0..1000], d));
        try expectEqual(@as(u8, 0xee), block.cpu[512 + row * 2048 + 1000]);
    }
    try expectEqual(@as(u8, 0xee), block.cpu[511]);
    // Past the block's end: refused before the engine sees it.
    try expectError(error.CopyFailed, v.copyIn(block, 60 << 10, 4096, src.iova, 4096, 4096, 2));
    try expectEqual(@as(u32, 1), b.model.copies);
    v.free(block);
    b.stub.mem().freeSys(src);
    c.stop();
    b.fifo.stop();
    try b.empty();
}

test "nvidia copy: a copy the engine never ends fails in its time, and nothing is left" {
    const b = try ct.Rig.init();
    defer b.deinit();
    try b.fifo.start();
    var c = Copy.init(&b.fifo, b.stub.mem());
    try c.start();
    const v = c.displayVram();
    const block = try v.alloc(4096, 4096);
    const src = try b.stub.mem().allocSys(4096);
    b.model.hold = true;
    try expectError(error.CopyFailed, v.copyIn(block, 0, 4096, src.iova, 4096, 4096, 1));
    b.model.hold = false;
    v.free(block);
    b.stub.mem().freeSys(src);
    c.stop();
    b.fifo.stop();
    try b.empty();
}

test "nvidia copy: without a copy engine the display's VRAM offers no copies" {
    const b = try ct.Rig.init();
    defer b.deinit();
    var c = Copy.init(&b.fifo, b.stub.mem());
    const v = c.displayVram();
    try expect(!v.canCopy());
    const block = try v.alloc(4096, 4096);
    v.free(block);
    try b.empty();
}
