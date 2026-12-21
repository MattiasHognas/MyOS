//! A buffer in a device's own memory (a range of a memory BAR: a GPU's
//! VRAM) that a driver process gives programs through its DRM node
//! (`served.zig`), and whose mappings the kernel can take back.
//!
//! **Mapped** by a program as a device's memory: a region of its own kind
//! (`user_memory.zig`, never copied by `fork`), each page faulted in from
//! the BAR, write-combining as Linux maps a GPU's VRAM. Each process that
//! maps it is listed by its ID (`pids`), which is never given twice, so
//! the list needs nothing of the process to stay valid.
//!
//! **Shared as a `dma-buf`** (`dmabufNode`): a file of its own, not the
//! memory object that stands for it, so that mapping it maps the BAR as a
//! GEM object's mapping does, and is taken back with them. It goes back
//! in as the same buffer, by that memory object (`mem`), on the node it
//! is of alone (`drm.zig`, PRIME).
//!
//! **Held**, as Linux holds a GEM object, by its GEM objects, its
//! `dma-buf`s and its mappings (`users`): when the last of them goes the
//! driver is told the buffer is gone (`pcnode.bufferGone`), so it frees
//! it. Its memory (`refs`) is held by those, by the driver's table and
//! for a moment by a call.
//!
//! **Taken back** when the driver frees the buffer or ends: first marked
//! (`revoke`), so that no fault maps a page of it from then on and no new
//! mapping is made; then every listed process's entries of it are taken
//! out and flushed (`zap`, Linux's `drm_vma_node_unmap`). A touch there
//! afterwards faults, and the program gets `SIGBUS`. The regions stay
//! until the program unmaps them, holding this object, not the BAR. Only
//! once `zap` has returned may the BAR be another's.
//!
//! `revoke`, `put` and `drop` from any context (`drop` takes the device's
//! slot lock, a condition lock, as the driver is told); `map` and `zap`
//! from a thread that may sleep, with no lock held.

const std = @import("std");

const abi = @import("abi");
const vfs = @import("../vfs.zig");
const heap = @import("../heap.zig");
const memfd = @import("../memfd.zig");
const pcnode = @import("../pcnode.zig");
const process = @import("../process.zig");
const user_memory = @import("../user_memory.zig");
const kms = @import("kms.zig");
const pat = @import("../../arch/x86_64/pat.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;

pub const BarMem = struct {
    /// The driver's table, each GEM object, `dma-buf` and mapping, and
    /// a call's moment.
    refs: std.atomic.Value(u32) = .init(1),
    /// Its GEM objects, `dma-buf`s and mappings: the driver is told it is
    /// gone when the last goes.
    users: std.atomic.Value(u32) = .init(0),
    /// Where it is in the machine's physical memory, and its bytes.
    phys: u64,
    size: u64,
    /// The memory object that stands for it, held: what its GEM objects
    /// and the driver's table go by, and what `fstat` of its `dma-buf`
    /// names.
    mem: *memfd.Object,
    revoked: std.atomic.Value(bool) = .init(false),
    /// The node, the driver (by the node's generation) and the driver's
    /// id it is of, set before anyone else sees it.
    owner: ?*pcnode.Node = null,
    generation: u32 = 0,
    id: u64 = 0,
    /// The processes that mapped it, by ID (`lock`).
    lock: Mutex = .{},
    pids: std.ArrayListUnmanaged(u64) = .empty,
    /// The node it is mapped through, for `/proc/<pid>/maps`.
    path: [32]u8 = undefined,
    path_len: usize = 0,
};

/// How many there are (tests: none once their driver, programs and
/// `dma-buf`s are gone).
var live: std.atomic.Value(u32) = .init(0);

pub fn liveCount() u32 {
    return live.load(.acquire);
}

/// A new buffer of `size` bytes at physical address `phys`, held once,
/// mapped through the node at `path`, standing for `mem` (held now too).
pub fn create(phys: u64, size: u64, mem: *memfd.Object, path: []const u8) error{OutOfMemory}!*BarMem {
    const m = try heap.allocator.create(BarMem);
    m.* = .{ .phys = phys, .size = size, .mem = mem };
    memfd.retain(mem);
    const len = @min(path.len, m.path.len);
    @memcpy(m.path[0..len], path[0..len]);
    m.path_len = len;
    _ = live.fetchAdd(1, .monotonic);
    return m;
}

pub fn retain(m: *BarMem) void {
    _ = m.refs.fetchAdd(1, .monotonic);
}

/// A hold given up; the last frees it. From any context.
pub fn put(m: *BarMem) void {
    if (m.refs.fetchSub(1, .acq_rel) != 1) return;
    m.pids.deinit(heap.allocator);
    memfd.release(m.mem);
    heap.allocator.destroy(m);
    _ = live.fetchSub(1, .release);
}

/// A user's hold: a GEM object's, a `dma-buf`'s or a mapping's.
pub fn hold(m: *BarMem) void {
    retain(m);
    _ = m.users.fetchAdd(1, .acq_rel);
}

/// A user's hold given up: the last, while the driver has the buffer,
/// tells it the buffer is gone. From any context.
pub fn drop(m: *BarMem) void {
    if (m.users.fetchSub(1, .acq_rel) == 1 and !isRevoked(m)) {
        if (m.owner) |n| pcnode.bufferGone(n, m.generation, m.id);
    }
    put(m);
}

/// No page of it is mapped from now on, nor a new mapping made, nor the
/// driver told it is gone. From any context.
pub fn revoke(m: *BarMem) void {
    m.revoked.store(true, .seq_cst);
}

pub fn isRevoked(m: *const BarMem) bool {
    return m.revoked.load(.seq_cst);
}

/// Every entry of every process that mapped it taken out and flushed:
/// none reaches the BAR once this returns. After `revoke`.
pub fn zap(m: *BarMem) void {
    m.lock.lock();
    defer m.lock.unlock();
    for (m.pids.items) |pid| {
        const p = process.findRetained(pid) orelse continue;
        defer process.release(p);
        user_memory.zapDevice(p, @intFromPtr(m), &ops);
    }
    m.pids.clearAndFree(heap.allocator);
}

/// `mmap` of `length` bytes of it from `at` into `p`, the caller's
/// process. `ENODEV` once it is revoked.
pub fn map(p: *process.Process, m: *BarMem, hint: u64, length: u64, prot: u64, flags: u64, at: u64, writable: bool) u64 {
    if (prot & abi.PROT.EXEC != 0) return abi.err(.PERM);
    {
        m.lock.lock();
        defer m.lock.unlock();
        if (isRevoked(m)) return abi.err(.NODEV);
        const listed = for (m.pids.items) |pid| {
            if (pid == p.pid) break true;
        } else false;
        if (!listed) m.pids.append(heap.allocator, p.pid) catch return abi.err(.NOMEM);
    }
    // (Revoked meanwhile: its pages fault, and `zap` finds the process
    // listed.)
    const node: vfs.Node = .{ .size = 0, .ctx = @intFromPtr(m), .ops = &ops };
    return user_memory.mmap(p, hint, length, prot, flags, .{ .node = node, .offset = at, .writable = writable });
}

/// What a mapping of it is: the buffer, held by each region.
const ops = vfs.Ops{
    .read = noRead,
    .map_page = noPage,
    .hold_map = holdMap,
    .device_page = devicePage,
    .device_path = pathOf,
};

fn noRead(_: *const vfs.Node, _: u64, _: []u8) usize {
    return 0;
}

fn noPage(_: *const vfs.Node, _: u64) vfs.MapError!u64 {
    return error.PastEnd; // (a device's region is faulted by `device_page`)
}

fn holdMap(n: *const vfs.Node, take: bool, _: bool) void {
    const m: *BarMem = @ptrFromInt(n.ctx);
    if (take) hold(m) else drop(m);
}

/// The page at `offset`, write-combining; none past its end or once it is
/// revoked (the fault is then `SIGBUS`). Under the faulting process's
/// address-space lock, which `zap` takes after `revoke`.
fn devicePage(ctx: u64, offset: u64) ?vfs.DevicePage {
    const m: *BarMem = @ptrFromInt(ctx);
    if (isRevoked(m) or offset >= m.size) return null;
    return .{ .phys = m.phys + (offset & ~@as(u64, 4095)), .cache = pat.writeCombining(false) };
}

fn pathOf(ctx: u64) []const u8 {
    const m: *BarMem = @ptrFromInt(ctx);
    return m.path[0..m.path_len];
}

// Its `dma-buf`.

/// What a descriptor of its `dma-buf` is: a file of its size, read as
/// empty, that holds it as a user.
const dmabuf_ops = vfs.Ops{
    .read = noRead,
    .retain = dmabufRetain,
    .release = dmabufRelease,
};

fn dmabufRetain(n: *const vfs.Node) void {
    hold(@ptrFromInt(n.ctx));
}

fn dmabufRelease(n: *const vfs.Node) void {
    drop(@ptrFromInt(n.ctx));
}

/// The node of a `dma-buf` of `m`, taking a user's hold of it: its
/// inode number its memory object's, so every `dma-buf` of it is the
/// same file to `fstat`, as Linux's one `dma-buf` of a GEM object.
pub fn dmabufNode(m: *BarMem) vfs.Node {
    hold(m);
    return .{ .size = m.size, .ctx = @intFromPtr(m), .ops = &dmabuf_ops, .ino = m.mem.ino };
}

/// The buffer whose `dma-buf` `n` is, if it is one.
pub fn ofDmabuf(n: *const vfs.Node) ?*BarMem {
    return if (n.ops == &dmabuf_ops) @ptrFromInt(n.ctx) else null;
}

/// `mmap` of its `dma-buf` (Linux's `dma_buf_mmap_internal`, then
/// TTM's): shared only and inside it (`EINVAL`), then as a GEM object's
/// mapping of it, so it is taken back with them.
pub fn mapDmabuf(p: *process.Process, m: *BarMem, hint: u64, length: u64, prot: u64, flags: u64, offset: u64, writable: bool) u64 {
    if (kms.dmabufMap(offset, length, m.size, flags & abi.MAP.SHARED != 0)) |e| return abi.err(e);
    return map(p, m, hint, length, prot, flags, offset, writable);
}
