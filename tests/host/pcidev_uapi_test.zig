//! Host tests for the rings a network card's, an input device's, a display's or a
//! radio's driver in a process shares with the kernel (`src/drivers/pcidev_uapi.zig`):
//! their layout, the counters a consumer takes from, and when a producer
//! tells; an input device's description (`driver.zig`), and what a
//! display's attach must say; a device node's memory, its names, a
//! request's data and a driver's result; a DRM node's attach, buffers,
//! events and the places its answers write handles at.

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

test "a display's shared memory: a header, a slot for each request, then a page of data, each in its own place" {
    // The kernel's and the driver's counters on cache lines of their own.
    try expect(@offsetOf(uapi.GpuHeader, "sq_tail") - @offsetOf(uapi.GpuHeader, "sq_head") >= 64);
    try expect(@offsetOf(uapi.GpuHeader, "cq_head") - @offsetOf(uapi.GpuHeader, "sq_tail") >= 64);
    try expect(@offsetOf(uapi.GpuHeader, "cq_tail") - @offsetOf(uapi.GpuHeader, "cq_head") >= 64);
    try expect(@sizeOf(uapi.GpuHeader) <= 4096);
    // Each end is one 8-byte word, read whole.
    try expectEqual(@as(usize, 8), @sizeOf(uapi.GpuCqe));
    try expect(@offsetOf(uapi.GpuHeader, "cq") % 8 == 0);
    // A request fits its slot; the slots follow the header's page, the
    // data their last.
    try expect(@sizeOf(driver.GpuRequest) <= uapi.GPU_REQUEST);
    try expectEqual(@as(u64, 4096), uapi.gpuSlot(0));
    try expectEqual(@as(u64, 4096 + 255 * uapi.GPU_REQUEST), uapi.gpuSlot(255));
    try expectEqual(uapi.gpuSlot(255) + uapi.GPU_REQUEST, uapi.gpuData());
    try expectEqual(uapi.GPU_SIZE, uapi.gpuData() + 4096);
    try expect(uapi.GPU_SIZE % 4096 == 0);
    // The kernel's description of an attach is the driver's, and the
    // place it answers with.
    try expectEqual(@sizeOf(driver.GpuDescription) + 16, @sizeOf(uapi.GpuAttach));
    try expect(@sizeOf(driver.GpuCounters) <= uapi.GPU_COUNTERS * 8);
    // Its region apart from the others'.
    try expect(uapi.GPU_OFFSET > uapi.BLOCK_OFFSET);
}

test "what the kernel may take of the display's ends: up to a full ring, across the wrap" {
    try expectEqual(@as(?u32, 0), uapi.gpuFilled(7, 7));
    try expectEqual(@as(?u32, uapi.GPU_SLOTS), uapi.gpuFilled(uapi.GPU_SLOTS, 0));
    try expectEqual(@as(?u32, 2), uapi.gpuFilled(0, 0xFFFF_FFFE));
    try expectEqual(@as(?u32, null), uapi.gpuFilled(uapi.GPU_SLOTS + 1, 0));
    try expectEqual(@as(?u32, null), uapi.gpuFilled(3, 4));
}

test "a display's attach: what the kernel takes, and the same device found again" {
    var a: uapi.GpuAttach = std.mem.zeroes(uapi.GpuAttach);
    // No outputs, or more than the most, is no display.
    try expect(!uapi.gpuAttachValid(&a));
    a.outputs = uapi.GPU_MAX_OUTPUTS + 1;
    try expect(!uapi.gpuAttachValid(&a));
    a.outputs = 2;
    a.features = uapi.GPU_F_EDID;
    // A device whose DMA does not reach the display's bus addresses
    // (or does not say) is none.
    try expect(!uapi.gpuAttachValid(&a));
    a.dma_bits = uapi.GPU_DMA_BITS_MIN - 1;
    try expect(!uapi.gpuAttachValid(&a));
    a.dma_bits = 65;
    try expect(!uapi.gpuAttachValid(&a));
    a.dma_bits = 64;
    try expect(uapi.gpuAttachValid(&a));
    a.dma_bits = uapi.GPU_DMA_BITS_MIN;
    try expect(uapi.gpuAttachValid(&a));
    try expectEqual(uapi.DMA_HIGH_BASE, uapi.GPU_WINDOW_BASE + uapi.GPU_WINDOW_PAGES * 4096);
    // A feature it does not know, or one of the 3D side without it.
    a.features = 1 << 20;
    try expect(!uapi.gpuAttachValid(&a));
    a.features = uapi.GPU_F_EDID | uapi.GPU_F_BLOB;
    try expect(!uapi.gpuAttachValid(&a));
    a.features = uapi.GPU_F_EDID;
    a.n_capsets = 1;
    a.capsets[0] = .{ .id = 2, .max_version = 2, .max_size = 1024 };
    try expect(!uapi.gpuAttachValid(&a));
    // With it: capability sets, each of a size the data page holds.
    a.features = uapi.GPU_F_EDID | uapi.GPU_F_3D | uapi.GPU_F_BLOB | uapi.GPU_F_CONTEXT_INIT;
    try expect(uapi.gpuAttachValid(&a));
    a.capsets[0].max_size = uapi.GPU_MAX_CAPSET_SIZE + 1;
    try expect(!uapi.gpuAttachValid(&a));
    a.capsets[0].max_size = 0;
    try expect(!uapi.gpuAttachValid(&a));
    a.capsets[0].max_size = 1024;
    a.n_capsets = uapi.GPU_MAX_CAPSETS + 1;
    try expect(!uapi.gpuAttachValid(&a));
    a.n_capsets = 1;
    // The next driver's attach says the same device, or is refused.
    var b = a;
    b.size = 123; // the kernel's answer, not what the device is
    try expect(uapi.gpuSameDevice(&a, &b));
    b.outputs = 1;
    try expect(!uapi.gpuSameDevice(&a, &b));
    b = a;
    b.features &= ~uapi.GPU_F_BLOB;
    try expect(!uapi.gpuSameDevice(&a, &b));
    b = a;
    b.capsets[0].max_version = 1;
    try expect(!uapi.gpuSameDevice(&a, &b));
}

test "a node's shared memory: a header page, then its slots, each a request and its data, page-aligned" {
    try expect(@sizeOf(uapi.NodeHeader) <= 4096);
    try expect(@sizeOf(uapi.NodeRequest) <= uapi.NODE_HEADER);
    try expectEqual(@as(u64, 4096), uapi.nodeSlot(0));
    try expectEqual(uapi.nodeSlot(0), uapi.nodeSlot(uapi.NODE_SLOTS)); // the tag's slot modulo the slots
    try expectEqual(uapi.nodeSlot(0) + uapi.NODE_HEADER, uapi.nodeData(0));
    try expectEqual(uapi.NODE_SIZE, uapi.nodeSlot(uapi.NODE_SLOTS - 1) + uapi.NODE_SLOT_SIZE);
    var i: u32 = 0;
    while (i < uapi.NODE_SLOTS) : (i += 1) try expectEqual(@as(u64, 0), uapi.nodeSlot(i) % 4096);
    // The counters each on a cache line of their own.
    const offsets = [_]usize{
        @offsetOf(uapi.NodeHeader, "sq_head"),
        @offsetOf(uapi.NodeHeader, "sq_tail"),
        @offsetOf(uapi.NodeHeader, "cq_head"),
        @offsetOf(uapi.NodeHeader, "cq_tail"),
        @offsetOf(uapi.NodeHeader, "sq"),
        @offsetOf(uapi.NodeHeader, "cq"),
        @offsetOf(uapi.NodeHeader, "rel_head"),
        @offsetOf(uapi.NodeHeader, "rel_tail"),
        @offsetOf(uapi.NodeHeader, "rel_lost"),
    };
    for (offsets[0 .. offsets.len - 1], offsets[1..]) |a, b| try expect(b - a >= 64);
    // No number of it is another's of the device's calls.
    try expect(uapi.NODE_OFFSET > uapi.GPU_OFFSET + uapi.GPU_SIZE);
    try expect(uapi.NODE_ATTACH != uapi.GPU_ATTACH and uapi.NODE_KICK != uapi.GPU_OUTPUTS);
}

fn attachNamed(name: []const u8) uapi.NodeAttach {
    var a: uapi.NodeAttach = .{ .name = @splat(0) };
    @memcpy(a.name[0..name.len], name);
    return a;
}

test "a node's name: one name in /dev, of letters, digits, _ and -" {
    var a = attachNamed("edunode");
    try std.testing.expectEqualStrings("edunode", uapi.nodeName(&a).?);
    a = attachNamed("nvidia0");
    try expect(uapi.nodeName(&a) != null);
    a = attachNamed("render_d-1");
    try expect(uapi.nodeName(&a) != null);
    for ([_][]const u8{ "", "a/b", "..", ".hidden", "-x", "Upper", "sp ace", "dri/card0" }) |bad| {
        a = attachNamed(bad);
        try expect(uapi.nodeName(&a) == null);
    }
    // 31 characters, and a 0 after them; 32 with none is no name.
    a = attachNamed("");
    @memset(a.name[0..31], 'a');
    try expect(uapi.nodeName(&a) != null);
    a.name = @splat('a');
    try expect(uapi.nodeName(&a) == null);
}

test "an ioctl number's direction and size, as Linux's _IOC_DIR and _IOC_SIZE" {
    // DRM_IOCTL_VERSION: _IOWR('d', 0x00, struct drm_version), 64 bytes.
    try expectEqual(@as(u32, 3), uapi.iocDir(0xC0406400));
    try expectEqual(@as(u32, 64), uapi.iocSize(0xC0406400));
    // DRM_IOCTL_GEM_CLOSE: _IOW('d', 0x09, struct drm_gem_close), 8 bytes.
    try expectEqual(uapi.NODE_IOC_WRITE, uapi.iocDir(0x40086409));
    try expectEqual(@as(u32, 8), uapi.iocSize(0x40086409));
    // TIOCGWINSZ: an old number, no direction, no size.
    try expectEqual(@as(u32, 0), uapi.iocDir(0x5413));
    try expectEqual(@as(u32, 0), uapi.iocSize(0x5413));
    // The largest size there is is less than the data.
    try expect(uapi.iocSize(0xFFFFFFFF) < uapi.NODE_DATA);
}

test "a request's data: the argument, then each range at the next multiple of 8, within the data" {
    var at: [uapi.NODE_RANGES]u64 = undefined;
    // No ranges: the argument alone.
    try expectEqual(@as(?u64, 13), uapi.nodeLayout(13, &.{}, &at));
    const two = [_]uapi.NodeRange{ .{ .address = 0x1000, .len = 5 }, .{ .address = 0x2000, .len = 3 } };
    try expectEqual(@as(?u64, 27), uapi.nodeLayout(13, &two, &at));
    try expectEqual(@as(u64, 16), at[0]);
    try expectEqual(@as(u64, 24), at[1]);
    // An empty range takes no room.
    const empty = [_]uapi.NodeRange{ .{ .len = 0 }, .{ .len = 8 } };
    try expectEqual(@as(?u64, 16), uapi.nodeLayout(8, &empty, &at));
    try expectEqual(@as(u64, 8), at[0]);
    try expectEqual(@as(u64, 8), at[1]);
    // The data full to its last byte, and one byte more.
    const full = [_]uapi.NodeRange{.{ .len = uapi.NODE_DATA - 8 }};
    try expectEqual(@as(?u64, uapi.NODE_DATA), uapi.nodeLayout(8, &full, &at));
    const over = [_]uapi.NodeRange{.{ .len = uapi.NODE_DATA - 7 }};
    try expect(uapi.nodeLayout(8, &over, &at) == null);
    // A length that would wrap, too many ranges, an argument too large.
    const huge = [_]uapi.NodeRange{.{ .len = std.math.maxInt(u64) - 3 }};
    try expect(uapi.nodeLayout(8, &huge, &at) == null);
    const many: [uapi.NODE_RANGES + 1]uapi.NodeRange = @splat(.{ .len = 1 });
    var at_many: [uapi.NODE_RANGES + 1]u64 = undefined;
    try expect(uapi.nodeLayout(0, &many, &at_many) == null);
    try expect(uapi.nodeLayout(uapi.NODE_DATA + 1, &.{}, &at) == null);
}

test "a driver's result: what an int holds and errors there are, the rest EIO's" {
    try expectEqual(@as(i64, 0), uapi.nodeResult(0));
    try expectEqual(@as(i64, 2000), uapi.nodeResult(2000));
    try expectEqual(@as(i64, std.math.maxInt(i32)), uapi.nodeResult(std.math.maxInt(i32)));
    try expectEqual(@as(i64, -5), uapi.nodeResult(@as(i64, std.math.maxInt(i32)) + 1));
    try expectEqual(@as(i64, -25), uapi.nodeResult(-25));
    try expectEqual(@as(i64, -4095), uapi.nodeResult(-4095));
    try expectEqual(@as(i64, -5), uapi.nodeResult(-4096));
    try expectEqual(@as(i64, -5), uapi.nodeResult(std.math.minInt(i64)));
}

fn drmAttach(name: []const u8, desc: []const u8, date: []const u8) uapi.DrmAttach {
    var a: uapi.DrmAttach = .{ .name = @splat(0) };
    @memcpy(a.name[0..name.len], name);
    @memcpy(a.desc[0..desc.len], desc);
    @memcpy(a.date[0..date.len], date);
    return a;
}

test "a DRM node's attach: the name as a node's, the description and date printable, each ended" {
    var a = drmAttach("nouveau", "nVidia Riva/TNT/GeForce/Quadro/Tesla/Tegra K1+", "20120801");
    const t = uapi.drmTexts(&a).?;
    try std.testing.expectEqualStrings("nouveau", t.name);
    try std.testing.expectEqualStrings("20120801", t.date);
    try std.testing.expectEqualStrings("nVidia Riva/TNT/GeForce/Quadro/Tesla/Tegra K1+", t.desc);
    // Empty description and date are texts too.
    a = drmAttach("edu", "", "");
    try expect(uapi.drmTexts(&a) != null);
    // A name that is no node's name, a byte that is no text, no end.
    a = drmAttach("dri/card0", "", "");
    try expect(uapi.drmTexts(&a) == null);
    a = drmAttach("edu", "bell\x07", "");
    try expect(uapi.drmTexts(&a) == null);
    a = drmAttach("edu", "", "\xff");
    try expect(uapi.drmTexts(&a) == null);
    a = drmAttach("edu", "", "");
    a.desc = @splat('x');
    try expect(uapi.drmTexts(&a) == null);
    a = drmAttach("edu", "", "");
    a.date = @splat('1');
    try expect(uapi.drmTexts(&a) == null);
}

test "a DRM node's buffer: a size within the window, an id not 0 and below the release bit" {
    const w = uapi.DRM_WINDOW_SIZE;
    try expect(uapi.drmBufferValid(1, 1, w));
    try expect(uapi.drmBufferValid(w, uapi.NODE_RELEASE_BUFFER - 1, w));
    try expect(!uapi.drmBufferValid(0, 1, w));
    try expect(!uapi.drmBufferValid(w + 1, 1, w));
    try expect(uapi.drmBufferValid(w + 1, 1, 8 << 30));
    try expect(!uapi.drmBufferValid(4096, 0, w));
    try expect(!uapi.drmBufferValid(4096, uapi.NODE_RELEASE_BUFFER, w));
    try expect(!uapi.drmBufferValid(std.math.maxInt(u64), 1, w));
    // The window is above DMA_ALLOC's addresses and below a 28-bit
    // device's reach, on a 2 MiB boundary; the offsets are no other's.
    try expect(uapi.DRM_WINDOW_BASE >= uapi.DMA_LOW_END);
    try expect(uapi.DRM_WINDOW_BASE + uapi.DRM_WINDOW_SIZE <= 1 << 28);
    try expectEqual(@as(u64, 0), uapi.DRM_WINDOW_BASE % (2 << 20));
    try expect(uapi.DRM_BUFFER_OFFSET >= uapi.NODE_OFFSET + uapi.NODE_SIZE);
    try expect(uapi.DRM_BUFFER_OFFSET + uapi.DRM_WINDOW_BASE + uapi.DRM_WINDOW_SIZE <= 15 << uapi.REGION_SHIFT);
    // Linux's render minors are 128 to 191.
    try expect(uapi.DRM_MINOR_BASE > 128 and uapi.DRM_MINOR_BASE + 8 <= 192);
}

fn drmEvent(kind: u32, len: u32) uapi.DrmEvent {
    var e: uapi.DrmEvent = .{ .file = 1 };
    std.mem.writeInt(u32, e.event[0..4], kind, .little);
    std.mem.writeInt(u32, e.event[4..8], len, .little);
    return e;
}

test "a DRM node's event: of the driver's own type, 8 to 32 bytes, a multiple of 8" {
    var e = drmEvent(0x8000_0001, 16);
    try expectEqual(@as(?u32, 16), uapi.drmEventLength(&e));
    e = drmEvent(0xFFFF_FFFF, 8);
    try expectEqual(@as(?u32, 8), uapi.drmEventLength(&e));
    e = drmEvent(0x8000_0000, uapi.DRM_EVENT_MAX);
    try expectEqual(@as(?u32, uapi.DRM_EVENT_MAX), uapi.drmEventLength(&e));
    // DRM's own types (a vertical blank's, a flip's) are the kernel's.
    e = drmEvent(0x01, 32);
    try expect(uapi.drmEventLength(&e) == null);
    e = drmEvent(0x02, 32);
    try expect(uapi.drmEventLength(&e) == null);
    // Shorter than the header, longer than the most, not whole words.
    for ([_]u32{ 0, 4, 12, uapi.DRM_EVENT_MAX + 8, 0xFFFF_FFF8 }) |len| {
        e = drmEvent(0x8000_0001, len);
        try expect(uapi.drmEventLength(&e) == null);
    }
}

test "a give writes inside an argument given back, aligned to what it writes" {
    const rw = uapi.NODE_IOC_READ | uapi.NODE_IOC_WRITE;
    // Nothing written always may.
    try expect(uapi.drmGiveAt(uapi.NODE_NOWHERE, 4, 0, 0));
    try expect(uapi.drmGiveAt(0, 4, 32, rw));
    try expect(uapi.drmGiveAt(28, 4, 32, rw));
    try expect(uapi.drmGiveAt(24, 8, 32, uapi.NODE_IOC_READ));
    // Past the end, over it, unaligned.
    try expect(!uapi.drmGiveAt(32, 4, 32, rw));
    try expect(!uapi.drmGiveAt(30, 4, 32, rw));
    try expect(!uapi.drmGiveAt(28, 8, 32, rw));
    try expect(!uapi.drmGiveAt(2, 4, 32, rw));
    try expect(!uapi.drmGiveAt(0xFFFF_FFFC, 4, 32, rw));
    // An argument not given back: nowhere to write.
    try expect(!uapi.drmGiveAt(0, 4, 32, uapi.NODE_IOC_WRITE));
    try expect(!uapi.drmGiveAt(0, 4, 0, rw));
}

test "a DRM node's request fits in its slot's header; its calls' numbers are no other's" {
    try expect(@sizeOf(uapi.NodeRequest) <= uapi.NODE_HEADER);
    try expect(uapi.NODE_HANDLES >= 1 and uapi.NODE_GIVES >= 1);
    const numbers = [_]u32{ uapi.NODE_ATTACH, uapi.NODE_KICK, uapi.DRM_ATTACH, uapi.DRM_BUFFER_NEW, uapi.DRM_BUFFER_FREE, uapi.DRM_EVENT, uapi.GPU_ATTACH, uapi.GPU_KICK, uapi.GPU_OUTPUTS };
    for (numbers, 0..) |a, i| for (numbers[i + 1 ..]) |b| try expect(a & 0xFF != b & 0xFF);
}

test "pcidev_uapi: a radio's attach, ring counters and scan are checked before use" {
    var a: uapi.WifiAttach = .{ .mac = .{ 2, 0, 0, 0, 2, 0 }, .flags = uapi.WIFI_F_SCAN, .bands = uapi.WIFI_BAND_2GHZ | uapi.WIFI_BAND_5GHZ };
    try std.testing.expect(uapi.wifiAttachValid(&a));
    a.mac[0] = 1; // group address
    try std.testing.expect(!uapi.wifiAttachValid(&a));
    a.mac = @splat(0);
    try std.testing.expect(!uapi.wifiAttachValid(&a));
    a.mac = .{ 2, 0, 0, 0, 2, 0 };
    a.flags = 2;
    try std.testing.expect(!uapi.wifiAttachValid(&a));
    a.flags = 0;
    a.bands = 4;
    try std.testing.expect(!uapi.wifiAttachValid(&a));
    a.bands = 0;
    try std.testing.expect(!uapi.wifiAttachValid(&a));

    // The version: this side's by default; a driver built before there
    // was one (its flags a u16 there, none set in the high half) says 0
    // in the same 32 bytes, and is not this version.
    a = .{ .mac = .{ 2, 0, 0, 0, 2, 0 } };
    try std.testing.expectEqual(@as(u8, 1), uapi.WIFI_VERSION);
    try std.testing.expectEqual(uapi.WIFI_VERSION, a.version);
    try std.testing.expect(uapi.wifiVersionOk(&a));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(uapi.WifiAttach));
    try std.testing.expectEqual(@as(usize, 6), @offsetOf(uapi.WifiAttach, "flags"));
    try std.testing.expectEqual(@as(usize, 7), @offsetOf(uapi.WifiAttach, "version"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(uapi.WifiAttach, "bands"));
    const Old = extern struct { mac: [6]u8, flags: u16, bands: u32, wiphy: u32, size: u64, offset: u64 };
    const old: Old = .{ .mac = .{ 2, 0, 0, 0, 2, 0 }, .flags = 1, .bands = 3, .wiphy = 0, .size = 0, .offset = 0 };
    const seen: *const uapi.WifiAttach = @ptrCast(&old);
    try std.testing.expectEqual(@as(u8, uapi.WIFI_F_SCAN), seen.flags);
    try std.testing.expectEqual(@as(u8, 0), seen.version);
    try std.testing.expect(!uapi.wifiVersionOk(seen));
    try std.testing.expect(uapi.wifiAttachValid(seen));
    a.version = uapi.WIFI_VERSION + 1;
    try std.testing.expect(!uapi.wifiVersionOk(&a));
    // What the process tells: four kinds, no two the same.
    try std.testing.expectEqual(@as(u16, 4), uapi.WIFI_RX_LINK_FAILED);
    try std.testing.expect(uapi.WIFI_RX_LINK_FAILED != uapi.WIFI_RX_FRAME and uapi.WIFI_RX_LINK_FAILED != uapi.WIFI_RX_SCAN_DONE and uapi.WIFI_RX_LINK_FAILED != uapi.WIFI_RX_TX_STATUS);

    try std.testing.expectEqual(@as(?u32, 3), uapi.wifiFilled(1, 0xFFFF_FFFE));
    try std.testing.expectEqual(@as(?u32, uapi.WIFI_SLOTS), uapi.wifiFilled(uapi.WIFI_SLOTS, 0));
    try std.testing.expectEqual(@as(?u32, null), uapi.wifiFilled(uapi.WIFI_SLOTS + 1, 0));
    try std.testing.expectEqual(@as(?u32, null), uapi.wifiFilled(0, 1));

    var s: uapi.WifiScan = .{ .n_freqs = 2, .n_ssids = 1 };
    s.ssid_len[0] = 3;
    @memcpy(s.ssids[0][0..3], "net");
    s.passive = 0b10;
    try std.testing.expect(s.valid());
    try std.testing.expectEqualSlices(u8, "net", s.ssid(0));
    try std.testing.expect(!s.isPassive(0) and s.isPassive(1));
    s.ssid_len[0] = 33;
    try std.testing.expect(!s.valid());
    s.ssid_len[0] = 3;
    s.n_freqs = 0;
    try std.testing.expect(!s.valid());
    s.n_freqs = uapi.WIFI_SCAN_FREQS + 1;
    try std.testing.expect(!s.valid());
    s.n_freqs = 1;
    s.ie_len = uapi.WIFI_SCAN_IE + 1;
    try std.testing.expect(!s.valid());
    s.ie_len = 0;
    s.n_ssids = 0;
    try std.testing.expect(s.isPassive(0));
}

test "every call of the device's has a number of its own, every region an offset of its own" {
    const numbers = [_]u32{
        uapi.INFO,           uapi.DMA_ALLOC,    uapi.IRQ_ENABLE,     uapi.BUS_MASTER,
        uapi.CONFIG_READ,    uapi.FAULTS,       uapi.PORT,           uapi.NET_ATTACH,
        uapi.NET_KICK,       uapi.NET_LINK,     uapi.INPUT_ATTACH,   uapi.INPUT_KICK,
        uapi.INPUT_READY,    uapi.BLOCK_ATTACH, uapi.BLOCK_KICK,     uapi.BLOCK_READY,
        uapi.GPU_ATTACH,     uapi.GPU_KICK,     uapi.GPU_OUTPUTS,    uapi.NODE_ATTACH,
        uapi.NODE_KICK,      uapi.DRM_ATTACH,   uapi.DRM_BUFFER_NEW, uapi.DRM_BUFFER_FREE,
        uapi.DRM_EVENT,      uapi.WIFI_ATTACH,  uapi.WIFI_KICK,      uapi.DRM_FENCE_SIGNAL,
        uapi.DRM_BUFFER_BAR,
    };
    for (numbers, 0..) |a, i| for (numbers[i + 1 ..]) |b| try expect(a & 0xFF != b & 0xFF);
    // Each region below the next one's offset, as mmap tests them highest
    // first: a buffer's bus address within its region, the radio's rings
    // the highest.
    try expect(uapi.NODE_OFFSET + uapi.NODE_SIZE <= uapi.DRM_BUFFER_OFFSET);
    try expect(uapi.DRM_BUFFER_OFFSET + uapi.DRM_BUS_END <= uapi.WIFI_OFFSET);
    try expect(uapi.WIFI_SIZE < @as(u64, 1) << uapi.REGION_SHIFT);
}

test "a driver's fence signal, waits and signals are checked" {
    try expect(uapi.drmFenceValid(&.{ .id = 1 }));
    try expect(uapi.drmFenceValid(&.{ .id = 1, .err = -19 }));
    try expect(uapi.drmFenceValid(&.{ .id = 1, .err = -4095 }));
    try expect(!uapi.drmFenceValid(&.{ .id = 0 }));
    try expect(!uapi.drmFenceValid(&.{ .id = 1, .err = 1 }));
    try expect(!uapi.drmFenceValid(&.{ .id = 1, .err = -4096 }));
    try expect(!uapi.drmFenceValid(&.{ .id = 1, .pad = 1 }));
    try expect(uapi.nodeWaitValid(&.{ .handle = 1, .flags = uapi.NODE_WAIT_EXISTS }));
    try expect(!uapi.nodeWaitValid(&.{ .handle = 1, .flags = 2 }));
    try expect(uapi.nodeSignalValid(&.{ .handle = 1, .fence = 5 }));
    try expect(!uapi.nodeSignalValid(&.{ .handle = 1, .fence = 0 }));
    try expect(!uapi.nodeSignalValid(&.{ .handle = 1, .fence = 5, .flags = 1 }));
    try expectEqual(@as(u32, 27), (uapi.DRM_FENCE_SIGNAL >> 0) & 0xFF);
}

test "pcidev_uapi: the station's network a radio is told is checked before use" {
    try expect(@sizeOf(uapi.WifiLink) == 20 and @sizeOf(uapi.WifiLink) <= uapi.WIFI_BUF);
    // None, a BSSID while joining, associated with an AID and the rates
    // both sides have.
    var l: uapi.WifiLink = .{};
    try expect(l.valid());
    l.bssid = .{ 2, 0, 0, 0, 1, 0 };
    l.freq = 2412;
    try expect(l.valid());
    // (What an association gives means nothing before it.)
    l.rates = uapi.WIFI_RATES_ALL;
    try expect(!l.valid());
    l.rates = 0;
    l.beacon_int = 100;
    try expect(!l.valid());
    l.beacon_int = 0;
    l.flags = uapi.WIFI_LINK_SHORT_SLOT;
    try expect(!l.valid());
    l.flags = 0;
    l.assoc = 1;
    l.aid = 1;
    // Associated with no rate cannot be; a rate that is none neither.
    try expect(!l.valid());
    l.rates = 0x1000;
    try expect(!l.valid());
    l.rates = uapi.WIFI_RATES_CCK;
    try expect(l.valid());
    l.rates = uapi.WIFI_RATES_ALL;
    l.flags = uapi.WIFI_LINK_SHORT_SLOT;
    l.beacon_int = 100;
    l.dtim_period = 2;
    try expect(l.valid());
    l.flags = 2;
    try expect(!l.valid());
    l.flags = 0;
    l.aid = 2007;
    try expect(l.valid());
    // An AID that cannot be, one while not associated, associated with
    // no BSSID, a flag that is not one.
    l.aid = 2008;
    try expect(!l.valid());
    l.aid = 0;
    try expect(!l.valid());
    l.assoc = 0;
    l.aid = 5;
    l.rates = 0;
    l.beacon_int = 0;
    l.dtim_period = 0;
    try expect(!l.valid());
    l.aid = 1;
    l.assoc = 1;
    l.rates = uapi.WIFI_RATES_ALL;
    try expect(l.valid());
    l.bssid = @splat(0);
    try expect(!l.valid());
    l.bssid[0] = 2;
    l.assoc = 2;
    try expect(!l.valid());
}

test "a DRM node's window: 16 MiB below a 32-bit reach, else half of the memory as far as the device and the IOMMU reach" {
    const GiB: u64 = 1 << 30;
    // Too small a reach, or none that is one.
    try expect(uapi.drmWindow(uapi.DRM_DMA_BITS_MIN - 1, 16 * GiB) == null);
    try expect(uapi.drmWindow(65, 16 * GiB) == null);
    // A test device's 28 bits, and the smallest reach: the small window,
    // within it.
    inline for (.{ uapi.DRM_DMA_BITS_MIN, 28, 31 }) |bits| {
        const w = uapi.drmWindow(bits, 16 * GiB).?;
        try expectEqual(uapi.DRM_WINDOW_BASE, w.base);
        try expectEqual(uapi.DRM_WINDOW_SIZE, w.size);
        try expect(w.base + w.size <= @as(u64, 1) << bits);
    }
    // 32 bits: half of 16 GiB does not fit below 4 GiB, so up to it.
    var w = uapi.drmWindow(32, 16 * GiB).?;
    try expectEqual(4 * GiB - uapi.DRM_WINDOW_BASE, w.size);
    // A real GPU's 40 or 47 bits: half of the memory, as Linux's TTM
    // lets a GPU's buffers take, never more.
    inline for (.{ 40, 47, 64 }) |bits| {
        w = uapi.drmWindow(bits, 16 * GiB).?;
        try expectEqual(8 * GiB, w.size);
        try expect(w.base + w.size <= uapi.DRM_BUS_END);
    }
    // Memory of half the IOMMU's reach and more: up to where a display's
    // bus addresses begin, in 2 MiB blocks.
    w = uapi.drmWindow(48, 2048 * GiB).?;
    try expect(w.base + w.size <= uapi.DRM_BUS_END);
    try expectEqual(@as(u64, 0), w.size % (2 << 20));
    try expect(w.base + w.size <= uapi.GPU_BUS_BASE);
    try expect(w.size > uapi.GPU_BUS_BASE - uapi.DRM_WINDOW_BASE - (2 << 20));
    // A machine with little memory still has the small window.
    w = uapi.drmWindow(40, 16 << 20).?;
    try expectEqual(uapi.DRM_WINDOW_SIZE, w.size);
    // Every window's addresses map at offsets of the buffers' region.
    try expect(uapi.DRM_BUFFER_OFFSET + uapi.DRM_BUS_END <= uapi.WIFI_OFFSET);
}

test "a DRM node's buffer in a BAR: whole pages inside a memory BAR, an id as any buffer's" {
    const bar: u64 = 1 << 20;
    try expect(uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = 0, .size = 4096 }, bar));
    try expect(uapi.drmBarValid(&.{ .id = 1, .bar = 5, .at = bar - 4096, .size = 4096 }, bar));
    try expect(uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = 0, .size = bar }, bar));
    // A BAR smaller than a page: its page.
    try expect(uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = 0, .size = 4096 }, 256));
    // No such BAR, none of memory (size 0), past its end, across it.
    try expect(!uapi.drmBarValid(&.{ .id = 1, .bar = 6, .at = 0, .size = 4096 }, bar));
    try expect(!uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = 0, .size = 4096 }, 0));
    try expect(!uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = bar, .size = 4096 }, bar));
    try expect(!uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = bar - 4096, .size = 8192 }, bar));
    try expect(!uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = 4096, .size = std.math.maxInt(u64) - 4095 }, bar));
    // Not whole pages, empty, padding, an id that is none.
    try expect(!uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = 100, .size = 4096 }, bar));
    try expect(!uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = 0, .size = 100 }, bar));
    try expect(!uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = 0, .size = 0 }, bar));
    try expect(!uapi.drmBarValid(&.{ .id = 1, .bar = 0, .pad = 1, .at = 0, .size = 4096 }, bar));
    try expect(!uapi.drmBarValid(&.{ .id = 0, .bar = 0, .at = 0, .size = 4096 }, bar));
    try expect(!uapi.drmBarValid(&.{ .id = uapi.NODE_RELEASE_BUFFER, .bar = 0, .at = 0, .size = 4096 }, bar));
    // A BAR as large as the address space: no overflow.
    try expect(uapi.drmBarValid(&.{ .id = 1, .bar = 0, .at = 0, .size = 4096 }, std.math.maxInt(u64)));
}

test "DMA memory: the first 8 MiB at low bus addresses, past them from DMA_HIGH_BASE" {
    // The low addresses: below every DRM window.
    try expect(uapi.DMA_LOW_END <= uapi.DRM_WINDOW_BASE);
    try expectEqual(@as(?u64, uapi.DMA_BASE), uapi.dmaPlace(uapi.DMA_BASE, uapi.DMA_HIGH_BASE, 4096));
    try expectEqual(@as(?u64, uapi.DMA_BASE), uapi.dmaPlace(uapi.DMA_BASE, uapi.DMA_HIGH_BASE, uapi.DMA_LOW));
    // Past them: high, and small ones low again while they fit there.
    try expectEqual(@as(?u64, uapi.DMA_HIGH_BASE), uapi.dmaPlace(uapi.DMA_BASE, uapi.DMA_HIGH_BASE, 62 << 20));
    try expectEqual(@as(?u64, uapi.DMA_BASE + 4096), uapi.dmaPlace(uapi.DMA_BASE + 4096, uapi.DMA_HIGH_BASE + (63 << 20), 4096));
    // Up to the IOMMU's end and no further, without wrapping.
    try expectEqual(@as(?u64, null), uapi.dmaPlace(uapi.DMA_LOW_END, uapi.DMA_BUS_END - 4096, 8192));
    try expectEqual(@as(?u64, null), uapi.dmaPlace(uapi.DMA_LOW_END, uapi.DMA_BUS_END + 4096, 4096));
    try expectEqual(@as(?u64, null), uapi.dmaPlace(uapi.DMA_LOW_END, uapi.DMA_HIGH_BASE, std.math.maxInt(u64) - 4096));
    // Every window ends below the high memory, whatever the machine.
    inline for (.{ 32, 40, 64 }) |bits| {
        const w = uapi.drmWindow(bits, 4096 * (1 << 30)).?;
        try expect(w.base + w.size <= uapi.DMA_HIGH_BASE);
    }
}

test "a display's bus addresses: its pool and its window between every DRM node's window and the high DMA memory, for a display device only" {
    const GiB: u64 = 1 << 30;
    // The pool, then the window, in order and apart, up to the high DMA
    // memory and no further.
    try expectEqual(uapi.GPU_BUS_BASE, uapi.GPU_POOL_BASE);
    try expect(uapi.GPU_POOL_BASE + uapi.GPU_POOL_PAGES * 4096 <= uapi.GPU_WINDOW_BASE);
    try expectEqual(uapi.DMA_HIGH_BASE, uapi.GPU_WINDOW_BASE + uapi.GPU_WINDOW_PAGES * 4096);
    // What the IOMMU's window of them asks: whole words of pages, from a
    // 2 MiB boundary.
    try expectEqual(@as(u64, 0), uapi.GPU_WINDOW_PAGES % 64);
    try expectEqual(@as(u64, 0), uapi.GPU_WINDOW_BASE % (2 << 20));
    try expectEqual(@as(u64, 0), uapi.GPU_POOL_BASE % (2 << 20));
    // Above the low DMA memory and every DRM node's window, whatever the
    // device's reach and the machine's memory: one claim may have both.
    try expect(uapi.DMA_LOW_END <= uapi.GPU_BUS_BASE);
    inline for (.{ uapi.DRM_DMA_BITS_MIN, 28, 32, 36, 38, 39, 40, 47, 64 }) |bits| {
        inline for (.{ 16 << 20, 16 * GiB, 512 * GiB, 4096 * GiB }) |ram| {
            const w = uapi.drmWindow(bits, ram).?;
            try expect(w.base + w.size <= uapi.GPU_BUS_BASE);
        }
    }
    // Within the 38 bits a device with a display reaches.
    try expect(uapi.GPU_WINDOW_BASE + uapi.GPU_WINDOW_PAGES * 4096 <= @as(u64, 1) << 38);
    // A display controller (VGA, XGA, 3D, other) may be given one at its
    // driver's attach; nothing else.
    try expect(uapi.gpuClass(0x03));
    inline for (.{ 0x00, 0x01, 0x02, 0x04, 0x06, 0x0C, 0xFF }) |class| try expect(!uapi.gpuClass(class));
}
