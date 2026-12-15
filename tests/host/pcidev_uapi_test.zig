//! Host tests for the rings a network card's or an input device's driver
//! in a process shares with the kernel (`src/drivers/pcidev_uapi.zig`):
//! their layout, the counters a consumer takes from, and when a producer
//! tells; and an input device's description (`driver.zig`).

const std = @import("std");
const uapi = @import("pcidev_uapi");
const driver = @import("hid").driver; // (the driver files are one module: hid.zig has the interface)
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the header is one page, its counters each on a cache line of its own" {
    try expect(@sizeOf(uapi.NetHeader) <= 4096);
    const offsets = [_]usize{
        @offsetOf(uapi.NetHeader, "tx_head"),
        @offsetOf(uapi.NetHeader, "tx_tail"),
        @offsetOf(uapi.NetHeader, "rx_head"),
        @offsetOf(uapi.NetHeader, "rx_tail"),
        @offsetOf(uapi.NetHeader, "tx_len"),
    };
    for (offsets[0 .. offsets.len - 1], offsets[1..]) |a, b| try expect(b - a >= 64);
}

test "the slots: in the pages after the header, none across a page, the two rings apart" {
    try expectEqual(@as(u64, 4096), uapi.netTxBuf(0));
    try expectEqual(uapi.netTxBuf(0), uapi.netTxBuf(uapi.NET_SLOTS)); // the counter modulo the slots
    try expectEqual(uapi.netTxBuf(uapi.NET_SLOTS - 1) + uapi.NET_BUF, uapi.netRxBuf(0));
    try expectEqual(uapi.NET_SIZE, uapi.netRxBuf(uapi.NET_SLOTS - 1) + uapi.NET_BUF);
    var i: u32 = 0;
    while (i < uapi.NET_SLOTS) : (i += 1) {
        for ([_]u64{ uapi.netTxBuf(i), uapi.netRxBuf(i) }) |at| {
            try expectEqual(at / 4096, (at + uapi.NET_BUF - 1) / 4096);
        }
    }
}

test "what a consumer may take: up to a full ring, across the counters' wrap" {
    try expectEqual(@as(?u32, 0), uapi.netFilled(5, 5));
    try expectEqual(@as(?u32, 3), uapi.netFilled(8, 5));
    try expectEqual(@as(?u32, uapi.NET_SLOTS), uapi.netFilled(uapi.NET_SLOTS, 0));
    // Free-running counters wrap at 2^32 and still count.
    try expectEqual(@as(?u32, 4), uapi.netFilled(2, 0xFFFF_FFFE));
    // More than the ring holds, or a producer behind its consumer: a
    // counter that cannot be, refused.
    try expectEqual(@as(?u32, null), uapi.netFilled(uapi.NET_SLOTS + 1, 0));
    try expectEqual(@as(?u32, null), uapi.netFilled(4, 5));
}

test "a producer tells only a consumer that had taken everything" {
    // The frame went in at 7: a consumer at 7 had emptied the ring and
    // may be waiting; one at 5 still has 5 and 6 to take, and reads the
    // producer's counter again before it waits.
    try expect(uapi.netMustTell(7, 7));
    try expect(!uapi.netMustTell(7, 5));
    try expect(uapi.netMustTell(0xFFFF_FFFF, 0xFFFF_FFFF));
}

test "the driver's counters: in the header, on a cache line of their own, room for the interface's" {
    try expect(@offsetOf(uapi.NetHeader, "counters") % 64 == 0);
    try expect(@offsetOf(uapi.NetHeader, "counters") >= @offsetOf(uapi.NetHeader, "rx_len") + uapi.NET_SLOTS * 4);
    try expect(@sizeOf(driver.NetCounters) <= uapi.NET_COUNTERS * 8);
    try expect(@sizeOf(driver.NetCounters) % 8 == 0);
}

test "the input ring: one page, its counters each on a cache line of their own, events of 8 bytes" {
    try expect(@sizeOf(uapi.InputHeader) <= uapi.INPUT_SIZE);
    try expectEqual(@as(usize, 8), @sizeOf(uapi.InputEvent));
    try expect(@offsetOf(uapi.InputHeader, "tail") - @offsetOf(uapi.InputHeader, "head") >= 64);
    try expect(@offsetOf(uapi.InputHeader, "events") - @offsetOf(uapi.InputHeader, "tail") >= 64);
    // Each event is 8-aligned, so the kernel reads it in one load.
    try expect(@offsetOf(uapi.InputHeader, "events") % 8 == 0);
    // Its offsets apart from the network card's and the DMA memory's.
    try expect(uapi.INPUT_OFFSET > uapi.NET_OFFSET + uapi.NET_SIZE);
}

test "what the kernel may take of the input ring: up to a full ring, across the wrap" {
    try expectEqual(@as(?u32, 0), uapi.inputFilled(9, 9));
    try expectEqual(@as(?u32, uapi.INPUT_SLOTS), uapi.inputFilled(uapi.INPUT_SLOTS, 0));
    try expectEqual(@as(?u32, 3), uapi.inputFilled(1, 0xFFFF_FFFE));
    try expectEqual(@as(?u32, null), uapi.inputFilled(uapi.INPUT_SLOTS + 1, 0));
    try expectEqual(@as(?u32, null), uapi.inputFilled(4, 5));
}

test "an input device's description: Linux's evdev's bit maps, laid out for the C ABI" {
    var d: driver.InputDescription = .{};
    // As many bits as evdev's maps: keys to KEY_MAX (0x2ff), sound to
    // SND_MAX, force feedback to FF_MAX (0x7f), axes to ABS_MAX (0x3f).
    try expectEqual(@as(usize, 0x300), d.key.len * 64);
    try expectEqual(@as(usize, 0x80), d.ff.len * 64);
    try expectEqual(@as(usize, 64), d.absinfo.len);
    driver.InputDescription.set(&d.key, 0x110); // BTN_LEFT
    try expect(driver.InputDescription.has(&d.key, 0x110));
    try expectEqual(@as(u64, 1) << 16, d.key[4]);
    // A bit past the map is neither set nor had.
    driver.InputDescription.set(&d.rel, 64);
    try expect(!driver.InputDescription.has(&d.rel, 64));
    try expectEqual(@as(u64, 0), d.rel[0]);
}
