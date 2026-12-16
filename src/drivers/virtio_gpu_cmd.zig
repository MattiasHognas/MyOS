//! virtio-gpu's commands and answers, as the virtio specification (1.2,
//! 5.7 "GPU Device") lays them out: the 2D ones a display needs, and the
//! 3D ones of contexts, 3D resources and command streams. All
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

// The 3D side: contexts of the host's renderer (virglrenderer), each of
// one capability set (virgl's, or Venus's with `CONTEXT_INIT`), the
// resources attached to each, and the command streams submitted to them.

/// The features of the 3D side: blob resources and contexts of a chosen
/// capability set.
pub const F_RESOURCE_BLOB: u6 = 3;
pub const F_CONTEXT_INIT: u6 = 4;

pub const CMD3D = struct {
    pub const GET_CAPSET_INFO: u32 = 0x0108;
    pub const GET_CAPSET: u32 = 0x0109;
    pub const CTX_CREATE: u32 = 0x0200;
    pub const CTX_DESTROY: u32 = 0x0201;
    pub const CTX_ATTACH_RESOURCE: u32 = 0x0202;
    pub const CTX_DETACH_RESOURCE: u32 = 0x0203;
    pub const RESOURCE_CREATE_3D: u32 = 0x0204;
    pub const TRANSFER_TO_HOST_3D: u32 = 0x0205;
    pub const TRANSFER_FROM_HOST_3D: u32 = 0x0206;
    pub const SUBMIT_3D: u32 = 0x0207;
};

pub const RESP3D = struct {
    pub const OK_CAPSET_INFO: u32 = 0x1102;
    pub const OK_CAPSET: u32 = 0x1103;
};

/// The capability sets (`VIRTIO_GPU_CAPSET_*`).
pub const CAPSET = struct {
    pub const VIRGL: u32 = 1;
    pub const VIRGL2: u32 = 2;
    pub const VENUS: u32 = 4;
};

/// The most capability sets the driver keeps (Linux's driver takes as
/// many as the device has; QEMU offers at most a handful).
pub const MAX_CAPSETS = 8;

/// The header's flag that asks for a fence: the answer comes when the
/// host's work before it is done.
pub const FLAG_FENCE: u32 = 1;
/// With `FLAG_FENCE`: the fence is on the context's ring `ring_idx`, not
/// on the device's one timeline.
pub const FLAG_INFO_RING_IDX: u32 = 2;

pub const GetCapsetInfo = extern struct {
    hdr: Header = .{ .type = CMD3D.GET_CAPSET_INFO },
    capset_index: u32,
    padding: u32 = 0,
};

pub const RespCapsetInfo = extern struct {
    hdr: Header,
    capset_id: u32,
    capset_max_version: u32,
    capset_max_size: u32,
    padding: u32,
};

pub const GetCapset = extern struct {
    hdr: Header = .{ .type = CMD3D.GET_CAPSET },
    capset_id: u32,
    capset_version: u32,
};

pub const CtxCreate = extern struct {
    hdr: Header = .{ .type = CMD3D.CTX_CREATE },
    nlen: u32 = 0,
    /// The capability set the context is of (0: virgl's, as before
    /// `CONTEXT_INIT`).
    context_init: u32 = 0,
    debug_name: [64]u8 = @splat(0),
};

pub const CtxDestroy = extern struct {
    hdr: Header = .{ .type = CMD3D.CTX_DESTROY },
};

/// `CTX_ATTACH_RESOURCE`, `CTX_DETACH_RESOURCE`.
pub const CtxResource = extern struct {
    hdr: Header,
    resource_id: u32,
    padding: u32 = 0,
};

pub const ResourceCreate3d = extern struct {
    hdr: Header = .{ .type = CMD3D.RESOURCE_CREATE_3D },
    resource_id: u32,
    target: u32,
    format: u32,
    bind: u32,
    width: u32,
    height: u32,
    depth: u32,
    array_size: u32,
    last_level: u32,
    nr_samples: u32,
    flags: u32,
    padding: u32 = 0,
};

pub const Box = extern struct { x: u32 = 0, y: u32 = 0, z: u32 = 0, w: u32 = 0, h: u32 = 0, d: u32 = 0 };

/// `TRANSFER_TO_HOST_3D`, `TRANSFER_FROM_HOST_3D`.
pub const TransferHost3d = extern struct {
    hdr: Header,
    box: Box,
    offset: u64,
    resource_id: u32,
    level: u32,
    stride: u32,
    layer_stride: u32,
};

/// `SUBMIT_3D`: the command stream of `size` bytes follows it.
pub const CmdSubmit = extern struct {
    hdr: Header = .{ .type = CMD3D.SUBMIT_3D },
    size: u32,
    padding: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(GetCapsetInfo) == 32);
    std.debug.assert(@sizeOf(RespCapsetInfo) == 40);
    std.debug.assert(@sizeOf(GetCapset) == 32);
    std.debug.assert(@sizeOf(CtxCreate) == 96);
    std.debug.assert(@sizeOf(CtxResource) == 32);
    std.debug.assert(@sizeOf(ResourceCreate3d) == 72);
    std.debug.assert(@sizeOf(TransferHost3d) == 72);
    std.debug.assert(@sizeOf(CmdSubmit) == 32);
}

// Blob resources: memory of the guest's (a list of its pages, as a
// backing), of the host's (made by a context's command stream, named by
// its `blob_id`), or both; and the host's memory shown to the guest in
// the device's host-visible region (`RESOURCE_MAP_BLOB`).

pub const CMD_BLOB = struct {
    pub const RESOURCE_CREATE_BLOB: u32 = 0x010c;
    pub const RESOURCE_MAP_BLOB: u32 = 0x0208;
    pub const RESOURCE_UNMAP_BLOB: u32 = 0x0209;
};

pub const RESP_OK_MAP_INFO: u32 = 0x1106;

/// Where a blob's memory is (`VIRTIO_GPU_BLOB_MEM_*`, as Linux's uAPI
/// `VIRTGPU_BLOB_MEM_*`).
pub const BLOB_MEM = struct {
    pub const GUEST: u32 = 1;
    pub const HOST3D: u32 = 2;
    pub const HOST3D_GUEST: u32 = 3;
};

/// What a blob is for (`VIRTIO_GPU_BLOB_FLAG_USE_*`).
pub const BLOB_FLAG = struct {
    pub const MAPPABLE: u32 = 1;
    pub const SHAREABLE: u32 = 2;
    pub const CROSS_DEVICE: u32 = 4;
    pub const ALL: u32 = MAPPABLE | SHAREABLE | CROSS_DEVICE;
};

/// How the host's memory of a mapped blob is to be cached
/// (`VIRTIO_GPU_MAP_CACHE_*`, the low bits of `map_info`).
pub const MAP_CACHE = struct {
    pub const MASK: u32 = 0x0f;
    pub const CACHED: u32 = 1;
    pub const UNCACHED: u32 = 2;
    pub const WC: u32 = 3;
};

/// The shared-memory region of the host's memory the device shows
/// (`VIRTIO_GPU_SHM_ID_HOST_VISIBLE`), and the PCI capability that
/// says where it is (`VIRTIO_PCI_CAP_SHARED_MEMORY_CFG`).
pub const SHM_ID_HOST_VISIBLE: u8 = 1;
pub const PCI_CAP_SHARED_MEMORY: u8 = 8;

/// `RESOURCE_CREATE_BLOB`: the backing's entries follow it.
pub const ResourceCreateBlob = extern struct {
    hdr: Header = .{ .type = CMD_BLOB.RESOURCE_CREATE_BLOB },
    resource_id: u32,
    blob_mem: u32,
    blob_flags: u32,
    nr_entries: u32,
    blob_id: u64,
    size: u64,
};

pub const ResourceMapBlob = extern struct {
    hdr: Header = .{ .type = CMD_BLOB.RESOURCE_MAP_BLOB },
    resource_id: u32,
    padding: u32 = 0,
    offset: u64,
};

pub const RespMapInfo = extern struct {
    hdr: Header,
    map_info: u32,
    padding: u32,
};

pub const ResourceUnmapBlob = extern struct {
    hdr: Header = .{ .type = CMD_BLOB.RESOURCE_UNMAP_BLOB },
    resource_id: u32,
    padding: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(ResourceCreateBlob) == 56);
    std.debug.assert(@sizeOf(ResourceMapBlob) == 40);
    std.debug.assert(@sizeOf(RespMapInfo) == 32);
    std.debug.assert(@sizeOf(ResourceUnmapBlob) == 32);
}

/// The places of the host-visible region given to mapped blobs: each
/// place is given to one blob, and given again only once it is freed.
/// First fit, in pages, as Linux's `drm_mm` gives them out there. The
/// caller holds a lock over it.
pub const Space = struct {
    size: u64 = 0,
    /// The places given, by where they begin.
    used: std.ArrayListUnmanaged(Place) = .empty,

    pub const Place = struct { start: u64, len: u64 };

    /// A place of `len` bytes (whole pages), or null if none is free or
    /// there is no memory to note it in.
    pub fn take(s: *Space, gpa: std.mem.Allocator, len: u64) ?u64 {
        if (len == 0 or len % PAGE != 0) return null;
        var at: u64 = 0;
        var i: usize = 0;
        while (i <= s.used.items.len) : (i += 1) {
            const end = if (i < s.used.items.len) s.used.items[i].start else s.size;
            if (end >= at and end - at >= len) {
                s.used.insert(gpa, i, .{ .start = at, .len = len }) catch return null;
                return at;
            }
            if (i < s.used.items.len) at = s.used.items[i].start + s.used.items[i].len;
        }
        return null;
    }

    /// The place that begins at `start` free again. Whether there was one.
    pub fn give(s: *Space, start: u64) bool {
        for (s.used.items, 0..) |p, i| {
            if (p.start != start) continue;
            _ = s.used.orderedRemove(i);
            return true;
        }
        return false;
    }
};
