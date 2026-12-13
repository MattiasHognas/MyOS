//! System V shared memory: `shmget`, `shmat`, `shmdt` and `shmctl`.
//!
//! A segment is memory with a key, an ID and an owner, which processes
//! attach (`shmat`: a shared mapping of it) and detach (`shmdt`). X11's
//! `MIT-SHM` hands images between a program and the server through one.
//! Its pages are a memory object's (`memfd.zig`), made as they are first
//! touched; a mapping of it is a shared mapping of that object, as
//! `mmap` makes one, with its own node operations (`ops`) so that the
//! segment knows of each of its mappings.
//!
//! As on Linux (`ipc/shm.c`, `ipc/util.c`):
//!
//! - **Keys and IDs.** `shmget` finds the segment with a key, or makes one
//!   (`IPC_CREAT`; `IPC_EXCL`: only a new one); `IPC_PRIVATE` always
//!   makes a new one. An ID is the segment's place in the table and the
//!   number of times the places have gone round, `seq * 32768 + index`,
//!   the places given out in turn from where the last one was, within
//!   the larger of 64 and half again the segments there are (Linux's
//!   `idr_alloc_cyclic` in `ipc_idr_alloc`); so the first segment's ID
//!   is 0, and an old ID does not name a new segment soon.
//! - **Who may.** A segment has an owner and a creator, each a user and
//!   a group, and permission bits; using it is decided as for a file, by
//!   the effective user (`cred.ipcMay`), and removing or changing it is
//!   for the owner, the creator and `CAP_SYS_ADMIN` (`cred.ipcOwns`).
//! - **Attached.** Every region of a process's mapping of a segment
//!   counts as one attachment (`shm_nattch`), so a mapping split in two
//!   by `mprotect` counts twice, a child made by `fork` has its own, and
//!   `munmap`, `execve` and the end of the process detach as `shmdt`
//!   does; each attachment and detachment says when and by which process
//!   (`shm_atime`, `shm_dtime`, `shm_lpid`).
//! - **Removed.** `IPC_RMID` takes the key away (it is `IPC_PRIVATE`
//!   from then on) and marks the segment `SHM_DEST`; it goes, with its
//!   memory, when the last attachment does, and at once if there is
//!   none. Until then its ID still works, for `shmat` too (as on Linux).
//! - **Limits**: Linux's defaults. At most `SHMMNI` (4096) segments; a
//!   segment of at least 1 byte; no more than `SHMMAX` bytes in one and
//!   `SHMALL` pages in all (both Linux's "as good as unlimited"), and no
//!   more than a memory object may be (`memfd.MAX_SIZE`).
//!
//! There is one table for the machine: no IPC namespaces, nor any
//! narrowing by views yet.
//!
//! ## Locking
//!
//! One spinlock for the table and every segment's state (rank
//! `sysv_shm`). A mapping's region comes and goes under the process's
//! address-space lock (`holdMap`), which is taken first; `shmat` lets
//! the table's lock go before it maps. Under it only a memory object's
//! lock is taken (to count its pages), and nothing is allocated or
//! freed.

const std = @import("std");

const abi = @import("abi");
const heap = @import("heap.zig");
const memfd = @import("memfd.zig");
const vfs = @import("vfs.zig");
const thread = @import("thread.zig");
const clock = @import("clock.zig");
const kcred = @import("cred.zig");
const uaccess = @import("uaccess.zig");
const user_memory = @import("user_memory.zig");
const pmm = @import("pmm.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;

const PAGE = pmm.PAGE_SIZE;

/// Linux's defaults (`include/uapi/linux/shm.h`).
pub const SHMMNI: u32 = 4096;
pub const SHMMIN: u64 = 1;
pub const SHMMAX: u64 = std.math.maxInt(u64) - (1 << 24);
pub const SHMALL: u64 = std.math.maxInt(u64) - (1 << 24);
/// What a process may attach: as many as there may be.
pub const SHMSEG: u64 = SHMMNI;

/// The places of an ID (`IPCMNI`), and the most times they go round.
const IPCMNI: u32 = 32768;
const SEQ_MAX: u32 = 65535;
/// The smallest round of places (`ipc_min_cycle`).
const MIN_CYCLE: u32 = 64;
/// The most places there can be: half again `SHMMNI`.
const TABLE: u32 = SHMMNI * 3 / 2;

/// One segment.
pub const Segment = struct {
    key: i32,
    index: u32,
    seq: u16,
    perm: kcred.IpcPerm,
    /// `SHM_DEST` and `SHM_LOCKED`, as `IPC_STAT` adds them to the mode.
    removed: bool = false,
    locked: bool = false,
    size: u64,
    atime: i64 = 0,
    dtime: i64 = 0,
    ctime: i64,
    cpid: u32,
    lpid: u32 = 0,
    /// Regions of mappings of it, in every process, and `shmat`s under
    /// way.
    nattch: u64 = 0,
    /// Its memory, held once by the segment.
    object: *memfd.Object,
    /// "SYSV" and the key it was made with, as `/proc/<pid>/maps` shows.
    name_buf: [12]u8 = undefined,
};

var lock: SpinLock = .{ .rank = .sysv_shm };
var table: [TABLE]?*Segment = @splat(null);
/// Segments, and the pages of them all (`shm_tot`).
var in_use: u32 = 0;
var total_pages: u64 = 0;
/// Where the places were last given out from, and the round they are in.
var last_index: i64 = -1;
var seq: u32 = 0;

fn idOf(s: *const Segment) u64 {
    return @as(u64, s.seq) * IPCMNI + s.index;
}

fn nowSeconds() i64 {
    return @intCast(clock.wallNanos() / 1_000_000_000);
}

fn myPid() u32 {
    return if (thread.current().process) |p| @intCast(p.pid) else 0;
}

fn groupsOf(t: *const thread.Thread) []const u32 {
    return if (t.groups) |g| g.ids else &.{};
}

/// Whether the calling thread may use `s` for `access` (`S_IRUGO`...).
fn mayUse(s: *const Segment, access: u32) bool {
    const t = thread.current();
    return kcred.ipcMay(&t.cred, groupsOf(t), s.perm, access);
}

/// The segment with the ID `id`, or null. Under the lock.
fn byId(id: u64) ?*Segment {
    if (id > std.math.maxInt(i32)) return null; // a negative `int`, or none
    const index = id % IPCMNI;
    if (index >= TABLE) return null;
    const s = table[@intCast(index)] orelse return null;
    return if (s.seq == id / IPCMNI) s else null;
}

/// A free place, given out in turn (see the top), or null with every
/// place taken. Under the lock.
fn takeIndex() ?u32 {
    const cycle: u32 = @min(@max(in_use * 3 / 2, MIN_CYCLE), TABLE);
    var i: u32 = 0;
    while (i < cycle) : (i += 1) {
        const at: u32 = @intCast(@mod(last_index + 1 + i, cycle));
        if (table[at] != null) continue;
        if (at <= last_index) {
            seq += 1;
            if (seq > SEQ_MAX) seq = 0;
        }
        last_index = at;
        return at;
    }
    return null;
}

/// Take `s` out of the table, which is held. The caller frees it
/// (`free`) after letting the lock go.
fn unlinkLocked(s: *Segment) void {
    table[s.index] = null;
    in_use -= 1;
    total_pages -= pagesOf(s.size);
}

fn free(s: *Segment) void {
    memfd.release(s.object);
    heap.allocator.destroy(s);
}

fn pagesOf(size: u64) u64 {
    return size / PAGE + @intFromBool(size % PAGE != 0);
}

/// Whether `s` goes now: removed, and attached nowhere (`shm_may_destroy`).
fn goesLocked(s: *Segment) bool {
    return s.removed and s.nattch == 0;
}

fn err(e: abi.E) u64 {
    return abi.err(e);
}

// shmget

/// `shmget(key, size, flags)`: the ID of the segment with `key`, made if
/// asked for.
pub fn sysGet(key_arg: u64, size: u64, flags_arg: u64) u64 {
    const key: i32 = @bitCast(@as(u32, @truncate(key_arg)));
    const flags: u32 = @truncate(flags_arg);
    if (key != abi.IPC.PRIVATE) {
        const held = lock.acquire();
        const found = blk: {
            for (&table) |slot| {
                const s = slot orelse continue;
                if (!s.removed and s.key == key) break :blk s;
            }
            break :blk null;
        };
        if (found) |s| {
            defer lock.release(held);
            if (flags & abi.IPC.CREAT != 0 and flags & abi.IPC.EXCL != 0) return err(.EXIST);
            if (s.size < size) return err(.INVAL);
            if (!mayUse(s, flags)) return err(.ACCES);
            return idOf(s);
        }
        lock.release(held);
        if (flags & abi.IPC.CREAT == 0) return err(.NOENT);
    }
    return create(key, size, flags);
}

/// A new segment of `size` bytes with `key`, for `shmget`.
fn create(key: i32, size: u64, flags: u32) u64 {
    if (size < SHMMIN or size > SHMMAX) return err(.INVAL);
    if (size > memfd.MAX_SIZE) return err(.NOMEM); // more than a memory object holds
    // Large pages: Linux has none set aside unless asked to
    // (`vm.nr_hugepages` 0), and says `ENOMEM`; nor has MyOS.
    if (flags & abi.SHM.HUGETLB != 0) return err(.NOMEM);
    const pages = pagesOf(size);
    const t = thread.current();
    const s = heap.allocator.create(Segment) catch return err(.NOMEM);
    const object = memfd.createAnonymous(size) catch {
        heap.allocator.destroy(s);
        return err(.NOMEM);
    };
    s.* = .{
        .key = key,
        .index = 0,
        .seq = 0,
        .perm = .{
            .uid = t.cred.uid[kcred.EFFECTIVE],
            .gid = t.cred.gid[kcred.EFFECTIVE],
            .cuid = t.cred.uid[kcred.EFFECTIVE],
            .cgid = t.cred.gid[kcred.EFFECTIVE],
            .mode = flags & 0o777,
        },
        .size = size,
        .ctime = nowSeconds(),
        .cpid = myPid(),
        .object = object,
    };
    _ = std.fmt.bufPrint(&s.name_buf, "SYSV{x:0>8}", .{@as(u32, @bitCast(key))}) catch unreachable;
    const held = lock.acquire();
    const failure: ?abi.E = blk: {
        // Another may have made one with the key meanwhile.
        if (key != abi.IPC.PRIVATE) for (&table) |slot| {
            const other = slot orelse continue;
            if (!other.removed and other.key == key) break :blk if (flags & abi.IPC.EXCL != 0) .EXIST else .AGAIN;
        };
        if (total_pages +| pages > SHMALL) break :blk .NOSPC;
        if (in_use >= SHMMNI) break :blk .NOSPC;
        const index = takeIndex() orelse break :blk .NOSPC;
        s.index = index;
        s.seq = @intCast(seq);
        table[index] = s;
        in_use += 1;
        total_pages += pages;
        break :blk null;
    };
    lock.release(held);
    if (failure) |e| {
        free(s);
        // (Made by another meanwhile: as if it had been there, `shmget`
        // again finds it.)
        if (e == .AGAIN) return sysGet(@as(u32, @bitCast(key)), size, flags);
        return err(e);
    }
    return idOf(s);
}

// Mappings

/// The node operations of a mapping of a segment: its pages are its
/// object's, and each region of a mapping is an attachment.
pub const ops = vfs.Ops{
    .read = readNothing,
    .map_page = mapPage,
    .hold_map = holdMap,
};

/// (No descriptor is open on a segment: nothing reads it so.)
fn readNothing(_: *const vfs.Node, _: u64, _: []u8) usize {
    return 0;
}

fn segmentOf(n: *const vfs.Node) *Segment {
    return @ptrFromInt(n.ctx);
}

fn mapPage(n: *const vfs.Node, offset: u64) vfs.MapError!u64 {
    return memfd.pageForMapping(segmentOf(n).object, offset) catch |e| switch (e) {
        error.PastEnd => error.PastEnd,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// A region of a mapping of the segment comes (`take`) or goes, under
/// the caller's address-space lock: one attachment more or less (Linux's
/// `shm_open` and `shm_close`), and the segment goes with the last one
/// if it was removed.
fn holdMap(n: *const vfs.Node, take: bool, may_write: bool) void {
    const s = segmentOf(n);
    const object = s.object;
    if (take) memfd.holdRegion(object, true, may_write);
    const goes = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        if (take) {
            s.nattch += 1;
            s.atime = nowSeconds();
        } else {
            s.nattch -= 1;
            s.dtime = nowSeconds();
        }
        s.lpid = myPid();
        if (!goesLocked(s)) break :blk false;
        unlinkLocked(s);
        break :blk true;
    };
    if (goes) free(s);
    if (!take) memfd.holdRegion(object, false, may_write);
}

/// What `/proc/<pid>/maps` names a mapping of the segment behind `ctx`
/// by: "SYSV" and its key, in hexadecimal.
pub fn name(ctx: u64) []const u8 {
    const s: *const Segment = @ptrFromInt(ctx);
    return &s.name_buf;
}

fn sizeOfCtx(ctx: u64) u64 {
    const s: *const Segment = @ptrFromInt(ctx);
    return s.size;
}

// shmat, shmdt

/// `shmat(id, addr, flags)`: the segment mapped into the caller, at
/// `addr` or where there is room; its address.
pub fn sysAttach(id: u64, addr_arg: u64, flags_arg: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    const flags: u32 = @truncate(flags_arg);
    if (@as(i32, @bitCast(@as(u32, @truncate(id)))) < 0 or id > std.math.maxInt(u32)) return err(.INVAL);
    var addr = addr_arg;
    if (addr != 0) {
        if (addr % PAGE != 0) {
            if (flags & abi.SHM.RND == 0) return err(.INVAL);
            addr -= addr % PAGE; // `SHMLBA` is a page
            if (addr == 0 and flags & abi.SHM.REMAP != 0) return err(.INVAL);
        }
    } else if (flags & abi.SHM.REMAP != 0) return err(.INVAL);
    var prot: u64 = abi.PROT.READ;
    var access: u32 = 0o444;
    if (flags & abi.SHM.RDONLY == 0) {
        prot |= abi.PROT.WRITE;
        access |= 0o222;
    }
    if (flags & abi.SHM.EXEC != 0) {
        prot |= abi.PROT.EXEC;
        access |= 0o111;
    }
    // Found and counted as attached while it is mapped, so that it does
    // not go meanwhile.
    const s = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        const s = byId(id) orelse return err(.INVAL);
        if (!mayUse(s, access)) return err(.ACCES);
        s.nattch += 1;
        break :blk s;
    };
    const node: vfs.Node = .{ .size = 0, .ctx = @intFromPtr(s), .ops = &ops };
    // At an address asked for: over what is there only with `SHM_REMAP`.
    const place: user_memory.Place = if (addr == 0) .anywhere else if (flags & abi.SHM.REMAP != 0) .fixed else .fixed_noreplace;
    var result = user_memory.mapShared(p, addr, s.size, prot, place, node, flags & abi.SHM.RDONLY == 0);
    // Where something is mapped already: `EINVAL`, as Linux's own look.
    if (result == err(.EXIST)) result = err(.INVAL);
    const goes = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        s.nattch -= 1;
        if (!goesLocked(s)) break :blk false;
        unlinkLocked(s);
        break :blk true;
    };
    if (goes) free(s);
    return result;
}

/// `shmdt(addr)`: the segment mapped at `addr` detached (see
/// `user_memory.unmapSharedAt`). `EINVAL` if none is.
pub fn sysDetach(addr: u64) u64 {
    const p = thread.current().process orelse return err(.NOSYS);
    if (addr % PAGE != 0) return err(.INVAL);
    return if (user_memory.unmapSharedAt(p, addr, &ops, sizeOfCtx)) 0 else err(.INVAL);
}

// shmctl

/// What `IPC_STAT` says of `s`. Under the lock.
fn statLocked(s: *const Segment) abi.ShmidDs {
    var mode = s.perm.mode;
    if (s.removed) mode |= abi.SHM.DEST;
    if (s.locked) mode |= abi.SHM.LOCKED;
    return .{
        .perm = .{
            .key = s.key,
            .uid = s.perm.uid,
            .gid = s.perm.gid,
            .cuid = s.perm.cuid,
            .cgid = s.perm.cgid,
            .mode = mode,
            .seq = s.seq,
        },
        .segsz = s.size,
        .atime = s.atime,
        .dtime = s.dtime,
        .ctime = s.ctime,
        .cpid = @intCast(s.cpid),
        .lpid = @intCast(s.lpid),
        .nattch = s.nattch,
    };
}

/// The highest place in use, or 0 with none (`ipc_get_maxidx`). Under
/// the lock.
fn maxIndexLocked() u64 {
    var i: usize = TABLE;
    while (i > 0) {
        i -= 1;
        if (table[i] != null) return i;
    }
    return 0;
}

fn toUser(ptr: u64, value: anytype) bool {
    uaccess.copyToUser(ptr, std.mem.asBytes(&value)) catch return false;
    return true;
}

/// `shmctl(id, cmd, buf)`.
pub fn sysCtl(id: u64, cmd_arg: u64, buf: u64) u64 {
    const cmd: i32 = @bitCast(@as(u32, @truncate(cmd_arg)));
    if (cmd < 0 or @as(i32, @bitCast(@as(u32, @truncate(id)))) < 0) return err(.INVAL);
    switch (cmd) {
        abi.IPC.INFO => {
            const info: abi.ShmInfo64 = .{ .shmmax = SHMMAX, .shmmin = SHMMIN, .shmmni = SHMMNI, .shmseg = SHMSEG, .shmall = SHMALL };
            const most = blk: {
                const held = lock.acquire();
                defer lock.release(held);
                break :blk maxIndexLocked();
            };
            return if (toUser(buf, info)) most else err(.FAULT);
        },
        abi.SHM.INFO => {
            var info: abi.ShmUsage = .{};
            const most = blk: {
                const held = lock.acquire();
                defer lock.release(held);
                info.used_ids = @intCast(in_use);
                info.shm_tot = total_pages;
                for (&table) |slot| {
                    const s = slot orelse continue;
                    info.shm_rss += memfd.residentPages(s.object);
                }
                break :blk maxIndexLocked();
            };
            return if (toUser(buf, info)) most else err(.FAULT);
        },
        abi.IPC.STAT, abi.SHM.STAT, abi.SHM.STAT_ANY => {
            const result = blk: {
                const held = lock.acquire();
                defer lock.release(held);
                const s = if (cmd == abi.IPC.STAT) byId(id) orelse return err(.INVAL) else ((if (id < TABLE) table[@intCast(id)] else null) orelse return err(.INVAL));
                if (cmd != abi.SHM.STAT_ANY and !mayUse(s, 0o444)) return err(.ACCES);
                break :blk .{ statLocked(s), if (cmd == abi.IPC.STAT) 0 else idOf(s) };
            };
            return if (toUser(buf, result[0])) result[1] else err(.FAULT);
        },
        abi.IPC.SET => {
            var given: abi.ShmidDs = undefined;
            uaccess.copyFromUser(std.mem.asBytes(&given), buf) catch return err(.FAULT);
            const held = lock.acquire();
            defer lock.release(held);
            const s = byId(id) orelse return err(.INVAL);
            if (!kcred.ipcOwns(&thread.current().cred, s.perm)) return err(.PERM);
            if (given.perm.uid == kcred.NONE or given.perm.gid == kcred.NONE) return err(.INVAL);
            s.perm.uid = given.perm.uid;
            s.perm.gid = given.perm.gid;
            s.perm.mode = (s.perm.mode & ~@as(u32, 0o777)) | (given.perm.mode & 0o777);
            s.ctime = nowSeconds();
            return 0;
        },
        abi.IPC.RMID => {
            const goes = blk: {
                const held = lock.acquire();
                defer lock.release(held);
                const s = byId(id) orelse return err(.INVAL);
                if (!kcred.ipcOwns(&thread.current().cred, s.perm)) return err(.PERM);
                s.removed = true;
                s.key = abi.IPC.PRIVATE;
                if (!goesLocked(s)) break :blk null;
                unlinkLocked(s);
                break :blk s;
            };
            if (goes) |s| free(s);
            return 0;
        },
        abi.SHM.LOCK, abi.SHM.UNLOCK => {
            const t = thread.current();
            const limit: u64 = if (t.process) |p| @atomicLoad(u64, &p.other_limits[abi.RLIMIT.MEMLOCK].cur, .monotonic) else 0;
            const held = lock.acquire();
            defer lock.release(held);
            const s = byId(id) orelse return err(.INVAL);
            const may_lock = kcred.capable(&t.cred, .ipc_lock);
            if (!may_lock) {
                const me = t.cred.uid[kcred.EFFECTIVE];
                if (me != s.perm.uid and me != s.perm.cuid) return err(.PERM);
                if (cmd == abi.SHM.LOCK and limit == 0) return err(.PERM);
            }
            if (cmd == abi.SHM.LOCK) {
                // Within `RLIMIT_MEMLOCK` (Linux's `user_shm_lock`, which
                // counts a user's locked segments together: here each
                // alone). Memory is never paged out: the mark is all.
                if (!s.locked and !may_lock and limit != kcred.NO_LIMIT and pagesOf(s.size) > limit / PAGE) return err(.NOMEM);
                s.locked = true;
            } else s.locked = false;
            return 0;
        },
        else => return err(.INVAL),
    }
}

// For tests.

/// Segments there are now.
pub fn count() u32 {
    const held = lock.acquire();
    defer lock.release(held);
    return in_use;
}
