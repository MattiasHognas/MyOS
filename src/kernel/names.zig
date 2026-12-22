//! The VFS's cache of names in the kernel: `names_core.zig`'s cache with
//! the kernel's locks, read sections, heap and memory, given to the VFS
//! at boot (`init`).
//!
//! A read section is interrupts off and the CPU's count of read sections
//! up by one (odd while it is in one, `counts`); `synchronize` waits for
//! every CPU whose count it finds odd to change it. A read section only
//! walks a hash chain and copies an entry, so the wait is short. The
//! group locks are spinlocks of rank `name_cache`, taken with no other
//! lock held.
//!
//! The cache holds at most one entry for every 8 KiB of memory (an entry
//! is 64 bytes and its name: about 1% of memory at most; 131 072
//! names with 1 GiB), and lets half of them go at once when memory is
//! short (below the page cache's low watermark), as the page cache lets
//! its clean pages go.

const std = @import("std");
const core = @import("names_core.zig");
const vfs = @import("vfs.zig");
const heap = @import("heap.zig");
const pmm = @import("pmm.zig");
const pagecache = @import("pagecache.zig");
const random = @import("random.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const Mutex = @import("sync/mutex.zig").Mutex;
const cpu = @import("../arch/x86_64/cpu.zig");
const percpu = @import("../arch/x86_64/percpu.zig");

const log = std.log.scoped(.names);

/// Each CPU's count of read sections, a cache line each.
const Count = struct {
    n: std.atomic.Value(u64) align(64) = .init(0),
};
var counts: [percpu.MAX_CPUS]Count = @splat(.{});

/// Free pages below which memory is short: the page cache's watermark.
var low_free: usize = 0;

const Env = struct {
    pub const Lock = struct {
        lock: SpinLock = .{ .rank = .name_cache },
        pub const Held = SpinLock.Held;
        pub fn acquire(l: *Lock) Held {
            return l.lock.acquire();
        }
        pub fn release(l: *Lock, held: Held) void {
            l.lock.release(held);
        }
    };

    pub const Token = struct { flags: u64, cpu: u32 };

    pub fn readBegin() Token {
        const flags = cpu.saveAndDisableInterrupts();
        const id: u32 = if (percpu.currentIfReady()) |c| c.id else 0;
        _ = counts[id].n.fetchAdd(1, .seq_cst);
        return .{ .flags = flags, .cpu = id };
    }

    /// A plain store, not a locked add: only this CPU writes its count,
    /// and with interrupts off nothing else on it does meanwhile; the
    /// store is a release (what the section read is read before it).
    pub fn readEnd(t: Token) void {
        const c = &counts[t.cpu].n;
        c.store(c.load(.monotonic) + 1, .release);
        cpu.restoreInterrupts(t.flags);
    }

    pub fn synchronize() void {
        const n = @max(percpu.count(), 1);
        for (counts[0..n]) |*c| {
            const v = c.n.load(.seq_cst);
            if (v & 1 == 0) continue;
            while (c.n.load(.acquire) == v) std.atomic.spinLoopHint();
        }
    }

    pub fn allocator() std.mem.Allocator {
        return heap.allocator;
    }

    /// The hashes' key (`names_core.Cache.seed`): `random` is ready
    /// before the cache is made (`main.zig`).
    pub fn seed() u64 {
        return random.int(u64);
    }

    pub fn memoryLow() bool {
        return @atomicLoad(usize, &pmm.free_pages, .monotonic) < low_free;
    }
};

pub const Cache = core.Cache(Env);

var cache: Cache = undefined;
var ready = false;

/// Bytes of memory for each entry the cache may hold.
const BYTES_PER_ENTRY = 8192;

/// The number of the CPU the caller is on, for the VFS's counts of the
/// holds of mounts, a CPU's each (`vfs.useStripes`). The caller may be
/// moved after: the VFS needs it only to spread the counts.
fn cpuNumber() usize {
    return if (percpu.currentIfReady()) |c| c.id else 0;
}

comptime {
    std.debug.assert(vfs.MAX_STRIPES >= percpu.MAX_CPUS);
}

/// What the list of held directories and their paths are changed under
/// (`dirs.zig`): a mutex, since memory is taken under it.
var dirs_lock: Mutex = .{};

/// What a rename of a directory and an `rmdir` are announced under, from
/// before the filesystem is asked until the held directories know
/// (`dirs.moveBegin`): a mutex, held while the filesystem works, and
/// slept on by a path walk from a held directory that meets a move.
/// Taken first of all: before a filesystem's locks, and before
/// `dirs_lock`.
var moves_lock: Mutex = .{};

fn lockDirs(ctx: *anyopaque) void {
    const m: *Mutex = @ptrCast(@alignCast(ctx));
    m.lock();
}

fn unlockDirs(ctx: *anyopaque) void {
    const m: *Mutex = @ptrCast(@alignCast(ctx));
    m.unlock();
}

fn dirsMine(ctx: *anyopaque) bool {
    const m: *Mutex = @ptrCast(@alignCast(ctx));
    return m.heldByMe();
}

/// Make the cache and have the VFS walk paths through it, its holds of
/// mounts counted a CPU each, its tables of mounts written with
/// interrupts off, and its held directories kept with the kernel's heap
/// and locks. Once, at boot, before the first filesystem
/// is mounted. Without memory for the cache, paths are walked by the
/// filesystems, as without a cache.
pub fn init() void {
    vfs.useStripes(cpuNumber);
    vfs.useTables(@import("process.zig").callerMountTable);
    vfs.useQuiet(cpu.saveAndDisableInterrupts, cpu.restoreInterrupts);
    vfs.useWriteLimit(@import("process.zig").callerMayChange);
    vfs.dirs.use(.{ .gpa = heap.allocator, .ctx = &dirs_lock, .lock = lockDirs, .unlock = unlockDirs, .quiet = cpu.saveAndDisableInterrupts, .wake = cpu.restoreInterrupts, .moves_ctx = &moves_lock, .moves_lock = lockDirs, .moves_unlock = unlockDirs, .moves_mine = dirsMine });
    const total = pmm.totalPages();
    low_free = pagecache.defaultLimits().low_free;
    const limit = total * pmm.PAGE_SIZE / BYTES_PER_ENTRY;
    cache.init(limit) catch {
        log.warn("no memory for the cache of names: paths are walked by the filesystems", .{});
        return;
    };
    ready = true;
    vfs.useNames(cache.interface());
    vfs.useKeeper(cache.keeper());
    log.debug("cache of names: at most {d} names, {d} chains", .{ limit, cache.chains.len });
}

/// The cache, for tests and statistics; null before `init`.
pub fn get() ?*Cache {
    return if (ready) &cache else null;
}
