//! virtio-gpu's commands and answers, as the virtio specification (1.2,
//! 5.7 "GPU Device") lays them out: the 2D ones a display needs. All
//! little-endian, as the machine is. Apart from the driver
//! (`virtio_gpu.zig`), so the host's tests hold their layout
//! (`tests/host/virtio_gpu_test.zig`).

const std = @import("std");

/// The device's features: 3D (virgl), and EDID for each output.
pub const F_VIRGL: u6 = 0;
pub const F_EDID: u6 = 1;

/// The control queue and the cursor queue.
pub const CONTROLQ: u16 = 0;
pub const CURSORQ: u16 = 1;

/// The most outputs (scanouts) a device has.
pub const MAX_SCANOUTS = 16;

pub const CMD = struct {
    pub const GET_DISPLAY_INFO: u32 = 0x0100;
    pub const RESOURCE_CREATE_2D: u32 = 0x0101;
    pub const RESOURCE_UNREF: u32 = 0x0102;
    pub const SET_SCANOUT: u32 = 0x0103;
    pub const RESOURCE_FLUSH: u32 = 0x0104;
    pub const TRANSFER_TO_HOST_2D: u32 = 0x0105;
    pub const RESOURCE_ATTACH_BACKING: u32 = 0x0106;
    pub const RESOURCE_DETACH_BACKING: u32 = 0x0107;
    pub const GET_EDID: u32 = 0x010a;
};

pub const RESP = struct {
    pub const OK_NODATA: u32 = 0x1100;
    pub const OK_DISPLAY_INFO: u32 = 0x1101;
    pub const OK_EDID: u32 = 0x1104;
    /// The errors begin here.
    pub const ERR_FIRST: u32 = 0x1200;
};

/// The display's event in the configuration's `events_read`: what the
/// outputs are has changed.
pub const EVENT_DISPLAY: u32 = 1;

/// `VIRTIO_GPU_FORMAT_B8G8R8X8_UNORM`: the bytes blue, green, red, unused;
/// DRM's `XRGB8888` on a little-endian machine.
pub const FORMAT_B8G8R8X8_UNORM: u32 = 2;

/// The device's configuration.
pub const Config = extern struct {
    events_read: u32,
    events_clear: u32,
    num_scanouts: u32,
    num_capsets: u32,
};

pub const Header = extern struct {
    type: u32,
    flags: u32 = 0,
    fence_id: u64 = 0,
    ctx_id: u32 = 0,
    ring_idx: u8 = 0,
    padding: [3]u8 = @splat(0),
};

pub const Rect = extern struct { x: u32 = 0, y: u32 = 0, width: u32 = 0, height: u32 = 0 };

pub const DisplayOne = extern struct {
    r: Rect,
    enabled: u32,
    flags: u32,
};

pub const RespDisplayInfo = extern struct {
    hdr: Header,
    pmodes: [MAX_SCANOUTS]DisplayOne,
};

pub const GetEdid = extern struct {
    hdr: Header = .{ .type = CMD.GET_EDID },
    scanout: u32,
    padding: u32 = 0,
};

pub const RespEdid = extern struct {
    hdr: Header,
    size: u32,
    padding: u32,
    edid: [1024]u8,
};

pub const ResourceCreate2d = extern struct {
    hdr: Header = .{ .type = CMD.RESOURCE_CREATE_2D },
    resource_id: u32,
    format: u32,
    width: u32,
    height: u32,
};

pub const ResourceUnref = extern struct {
    hdr: Header = .{ .type = CMD.RESOURCE_UNREF },
    resource_id: u32,
    padding: u32 = 0,
};

pub const SetScanout = extern struct {
    hdr: Header = .{ .type = CMD.SET_SCANOUT },
    r: Rect,
    scanout_id: u32,
    resource_id: u32,
};

pub const ResourceFlush = extern struct {
    hdr: Header = .{ .type = CMD.RESOURCE_FLUSH },
    r: Rect,
    resource_id: u32,
    padding: u32 = 0,
};

pub const TransferToHost2d = extern struct {
    hdr: Header = .{ .type = CMD.TRANSFER_TO_HOST_2D },
    r: Rect,
    offset: u64,
    resource_id: u32,
    padding: u32 = 0,
};

pub const AttachBacking = extern struct {
    hdr: Header = .{ .type = CMD.RESOURCE_ATTACH_BACKING },
    resource_id: u32,
    nr_entries: u32,
};

pub const MemEntry = extern struct {
    addr: u64,
    length: u32,
    padding: u32 = 0,
};

pub const DetachBacking = extern struct {
    hdr: Header = .{ .type = CMD.RESOURCE_DETACH_BACKING },
    resource_id: u32,
    padding: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Header) == 24);
    std.debug.assert(@sizeOf(Config) == 16);
    std.debug.assert(@sizeOf(RespDisplayInfo) == 24 + 16 * 24);
    std.debug.assert(@sizeOf(GetEdid) == 32);
    std.debug.assert(@sizeOf(RespEdid) == 32 + 1024);
    std.debug.assert(@sizeOf(ResourceCreate2d) == 40);
    std.debug.assert(@sizeOf(SetScanout) == 48);
    std.debug.assert(@sizeOf(ResourceFlush) == 48);
    std.debug.assert(@sizeOf(TransferToHost2d) == 56);
    std.debug.assert(@sizeOf(AttachBacking) == 32);
    std.debug.assert(@sizeOf(MemEntry) == 16);
}

/// What the device says of one output: enabled or not, and its size
/// (the host's window's).
pub const Output = struct { enabled: bool, width: u32, height: u32 };

/// The outputs of a `RESP_OK_DISPLAY_INFO`, the first `n` of them into
/// `out`; null for another answer.
pub fn displayInfo(resp: *const RespDisplayInfo, n: usize, out: []Output) ?void {
    if (resp.hdr.type != RESP.OK_DISPLAY_INFO) return null;
    for (out[0..@min(n, out.len, MAX_SCANOUTS)], resp.pmodes[0..@min(n, out.len, MAX_SCANOUTS)]) |*o, p| {
        o.* = .{ .enabled = p.enabled != 0, .width = p.r.width, .height = p.r.height };
    }
}

/// The EDID of a `RESP_OK_EDID`, or null for another answer or a size
/// that is not one.
pub fn edidOf(resp: *const RespEdid) ?[]const u8 {
    if (resp.hdr.type != RESP.OK_EDID) return null;
    if (resp.size == 0 or resp.size > resp.edid.len) return null;
    return resp.edid[0..resp.size];
}

/// The size of a page of memory.
pub const PAGE: u64 = 4096;

/// The longest one entry of a backing is made here: the most a `length`
/// holds, in whole pages.
pub const RUN_MAX: u64 = (std.math.maxInt(u32) / PAGE) * PAGE;

/// How many entries the backing of the pages at `pages` (physical, in
/// order) takes: one for each run of pages that follow each other in
/// memory, as Linux's scatter list of a buffer's pages has.
pub fn countRuns(pages: []const u64) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < pages.len) : (n += 1) {
        i = runEnd(pages, i);
    }
    return n;
}

/// The entries of the backing of `pages` from page `first` on, as many
/// as `out` holds. How many were made, and the page the next one begins
/// at (`pages.len` when all are in).
pub fn runs(pages: []const u64, first: usize, out: []MemEntry) struct { n: usize, next: usize } {
    var n: usize = 0;
    var i = first;
    while (i < pages.len and n < out.len) : (n += 1) {
        const end = runEnd(pages, i);
        out[n] = .{ .addr = pages[i], .length = @intCast((end - i) * PAGE) };
        i = end;
    }
    return .{ .n = n, .next = i };
}

/// Where the run of pages that begins at `pages[i]` ends.
fn runEnd(pages: []const u64, i: usize) usize {
    var end = i + 1;
    while (end < pages.len and pages[end] == pages[end - 1] + PAGE and (end - i + 1) * PAGE <= RUN_MAX) end += 1;
    return end;
}
