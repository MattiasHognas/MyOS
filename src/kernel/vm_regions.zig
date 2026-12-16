//! The regions of a user address space: what is mapped where, and how.
//!
//! A region is a range of whole pages with one set of permissions:
//! a program segment, the stack, the `brk` heap, an `mmap`. A page inside a
//! region may or may not have memory yet: anonymous memory is given on
//! first touch (`process.zig` handles the page fault and asks `find`). A
//! page outside every region is not the program's, and touching it is a
//! fault.
//!
//! This is the record of *intent*; the page tables hold what has actually
//! been given. Keeping both is the simple one of two designs
//! (`docs/research.md`): the regions say what a fault at an address means
//! without looking at page tables, and reserving a gigabyte costs one
//! entry here and no page table at all. The cost is one lock per address
//! space around both, held only for a lookup and a page-table change (not
//! across the disk, a TLB flush or freeing); a finer lock is the first
//! thing to look at when a benchmark shows many threads of one process
//! waiting for it (a task in `docs/todo.md`).
//!
//! The regions are kept sorted by address in one array, never overlapping.
//! Neighbours that are alike are merged, so that a program that maps
//! memory piece by piece (every allocator does) does not grow the array
//! without bound.
//!
//! No kernel dependencies: tested on the host against a page-by-page model.

const std = @import("std");

pub const PAGE_SIZE: u64 = 4096;

/// What a program may do with the pages of a region. No bit set is a
/// reservation: address space that is taken, and faults when touched.
pub const Prot = packed struct(u8) {
    read: bool = false,
    write: bool = false,
    exec: bool = false,
    _pad: u5 = 0,

    pub const none: Prot = .{};
    pub const rw: Prot = .{ .read = true, .write = true };

    /// Whether two protections are the same.
    pub fn eql(a: Prot, b: Prot) bool {
        return @as(u8, @bitCast(a)) == @as(u8, @bitCast(b));
    }

    /// True if any access is allowed.
    pub fn any(p: Prot) bool {
        return p.read or p.write or p.exec;
    }
};

/// What a region is, for the rules that differ and for listings.
pub const Kind = enum(u8) {
    /// A segment of the program file: its pages were filled when it was loaded.
    image,
    /// The stack.
    stack,
    /// The `brk` heap.
    heap,
    /// An anonymous `mmap`.
    anon,
    /// A private mapping of a file: a page is filled from the file when
    /// it is first touched, and is the program's own from then on.
    file,
    /// The kernel's page with the clock for the vDSO (`[vvar]`), and the
    /// vDSO itself (`[vdso]`): pages shared by every process, mapped on
    /// first touch and never the process's own (`kernel/vdso.zig`).
    vvar,
    vdso,
    /// A shared mapping of a memory object (`MAP_SHARED`, `memfd.zig`):
    /// its pages are the object's own, the same for every mapping of it.
    shared,
    /// A device's registers, handed to the process (`pcidev.zig`): the
    /// device's own addresses, uncached, never the process's pages,
    /// never given to a child made by `fork`.
    device,
};

/// Where a file-backed region reads its pages from.
pub const Backing = struct {
    /// The file, in whatever terms the owner of the regions uses (the
    /// kernel keeps a `vfs.Node` here). Copied with the region.
    file: [3]u64 = .{ 0, 0, 0 },
    /// Offset in the file of the region's first byte. Page aligned.
    offset: u64 = 0,
    /// The region holds what `file` names (a memory object), through
    /// `hold`: one hold for each region, taken as it is made or cut in
    /// two and given up as it goes.
    counted: bool = false,
    /// For `hold`: a shared mapping that may be made writable.
    may_write: bool = false,
};

/// What takes and gives up a counted region's hold on its backing
/// (`Backing.counted`), set by the kernel (`memfd.zig`); none in the host
/// tests.
pub var hold: ?*const fn (backing: Backing, take: bool) void = null;

fn holdOf(r: Region, take: bool) void {
    if (!r.backing.counted) return;
    if (hold) |f| f(r.backing, take);
}

/// Whether a region's hold must outlast the flush of its translations
/// from every CPU: a device's memory (`Kind.device`) is mapped by
/// entries that own nothing, so the hold is all that keeps the memory
/// its; given up while a CPU still has a translation of it, the memory
/// could be given to another program (another blob's place in a GPU's
/// region, a device claimed anew) and reached through that translation.
/// Other regions' pages are owned by the entries themselves and freed
/// after the flush (`vmm.Unmapped`).
fn holdsPastFlush(r: Region) bool {
    return r.backing.counted and r.kind == .device;
}

/// The holds of device regions taken out by `removeKeeping`, given up by
/// the caller once every CPU has flushed the range (`release`).
pub const Kept = struct {
    held: [MAX]Backing = undefined,
    n: usize = 0,

    /// Device regions one unmap may keep; an unmap of more is flushed
    /// before its regions go (`remove`).
    pub const MAX = 4;

    /// Give up the holds: the range is flushed from every CPU.
    pub fn release(k: *Kept) void {
        for (k.held[0..k.n]) |b| {
            if (hold) |f| f(b, false);
        }
        k.n = 0;
    }
};

/// A range of a process's addresses: its permissions and what its pages
/// are (anonymous, a file, the stack), whether given yet or not.
pub const Region = struct {
    /// First address, page aligned.
    start: u64,
    /// First address past the end, page aligned.
    end: u64,
    prot: Prot,
    kind: Kind,
    /// For `kind == .file`.
    backing: Backing = .{},
    /// Left out of a child made by `fork` (`MADV_DONTFORK`; Linux's
    /// `VM_DONTCOPY`). Kept through `mprotect`, as there.
    dont_fork: bool = false,
    /// Kept by a child made by `fork`, but empty there: its pages are
    /// not copied, so the child reads zeroes (`MADV_WIPEONFORK`; Linux's
    /// `VM_WIPEONFORK`). Only for private anonymous memory. Kept through
    /// `mprotect` and `mremap`, and by the child, as there.
    wipe_on_fork: bool = false,
    /// Locked in memory (`mlock`, `MAP_LOCKED`; Linux's `VM_LOCKED`),
    /// counted against `RLIMIT_MEMLOCK`. Kept through `mprotect`; not
    /// given to a child made by `fork`, as there.
    locked: bool = false,

    /// The file offset of the page at `addr`, which is in this region.
    /// Whether the region has a file offset: a file's or an object's.
    pub fn hasOffset(r: *const Region) bool {
        return r.kind == .file or r.kind == .shared or r.kind == .device;
    }

    /// Where in the file the page at `addr` of a file's region is.
    pub fn fileOffset(r: *const Region, addr: u64) u64 {
        return r.backing.offset + (addr - r.start);
    }

    /// How many pages the region spans.
    pub fn pages(r: *const Region) u64 {
        return (r.end - r.start) / PAGE_SIZE;
    }

    fn mergeable(a: Region, b: Region) bool {
        // Only anonymous memory: the others are known by their extent.
        return a.end == b.start and a.kind == .anon and b.kind == .anon and a.prot.eql(b.prot) and a.dont_fork == b.dont_fork and a.wipe_on_fork == b.wipe_on_fork and a.locked == b.locked;
    }
};

pub const Error = error{
    OutOfMemory,
    /// The range is not page aligned, empty, or wraps around.
    BadRange,
    /// Part of the range is already in a region.
    Overlap,
    /// Part of the range is in no region.
    NotMapped,
    /// More regions than an address space may have.
    TooManyRegions,
};

/// A range of addresses, `[start, end)`.
pub const Span = struct {
    start: u64,
    end: u64,
};

/// The first of `spans` that overlaps `[start, end)`, or null.
pub fn overlapping(spans: []const Span, start: u64, end: u64) ?Span {
    for (spans) |s| {
        if (s.start < end and start < s.end) return s;
    }
    return null;
}

/// Most regions one address space may have (Linux's default is 65530).
pub const MAX_REGIONS = 65530;

/// A process's regions, sorted by address, never overlapping.
pub const Regions = struct {
    list: std.ArrayListUnmanaged(Region) = .empty,

    /// Let go of every region (and what each holds) and of the list.
    pub fn deinit(self: *Regions, gpa: std.mem.Allocator) void {
        for (self.list.items) |r| holdOf(r, false);
        self.list.deinit(gpa);
        self.* = .{};
    }

    /// Take a hold for every counted region: for a copy of another
    /// address space's list (`fork`), which holds them as well.
    pub fn holdAll(self: *const Regions) void {
        for (self.list.items) |r| holdOf(r, true);
    }

    /// The regions, in order of address.
    pub fn items(self: *const Regions) []const Region {
        return self.list.items;
    }

    fn checkRange(start: u64, len: u64) Error!u64 {
        if (len == 0 or start % PAGE_SIZE != 0 or len % PAGE_SIZE != 0) return error.BadRange;
        return std.math.add(u64, start, len) catch error.BadRange;
    }

    /// Index of the first region that ends after `addr`.
    fn lowerBound(self: *const Regions, addr: u64) usize {
        var lo: usize = 0;
        var hi: usize = self.list.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.list.items[mid].end <= addr) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// The region `addr` is in, or null.
    pub fn find(self: *const Regions, addr: u64) ?Region {
        const i = self.lowerBound(addr);
        if (i == self.list.items.len) return null;
        const r = self.list.items[i];
        return if (r.start <= addr) r else null;
    }

    /// `find`, as a pointer into the list: good until the list changes.
    pub fn findPtr(self: *const Regions, addr: u64) ?*const Region {
        const i = self.lowerBound(addr);
        if (i == self.list.items.len) return null;
        const r = &self.list.items[i];
        return if (r.start <= addr) r else null;
    }

    /// True if no page of `[start, start + len)` is in a region.
    pub fn isFree(self: *const Regions, start: u64, len: u64) bool {
        const end = checkRange(start, len) catch return false;
        const i = self.lowerBound(start);
        return i == self.list.items.len or self.list.items[i].start >= end;
    }

    /// True if every page of `[start, start + len)` is in a region.
    pub fn isCovered(self: *const Regions, start: u64, len: u64) bool {
        const end = checkRange(start, len) catch return false;
        var at = start;
        var i = self.lowerBound(start);
        while (at < end) : (i += 1) {
            if (i == self.list.items.len) return false;
            const r = self.list.items[i];
            if (r.start > at) return false;
            at = r.end;
        }
        return true;
    }

    /// The highest address in `[low, high)` at which `len` bytes are free,
    /// or null if there is no such place. Top down, as Linux places
    /// mappings: the low addresses stay free for the `brk` heap to grow.
    pub fn findFree(self: *const Regions, len: u64, low: u64, high: u64) ?u64 {
        if (len == 0 or len % PAGE_SIZE != 0 or low % PAGE_SIZE != 0 or high % PAGE_SIZE != 0) return null;
        var top = high; // the free space being looked at ends here
        var i = self.lowerBound(high -| 1);
        if (i < self.list.items.len and self.list.items[i].start < high) {
            top = self.list.items[i].start; // `high` is inside a region
        }
        while (true) {
            const floor = if (i == 0) low else @max(low, self.list.items[i - 1].end);
            if (top >= floor and top - floor >= len) return top - len;
            if (i == 0) return null;
            i -= 1;
            top = self.list.items[i].start;
            if (top <= low) return null;
        }
    }

    /// `findFree`, leaving out the addresses of `busy` as well (ranges in
    /// no region that are not to be given yet: `user_memory.zig`'s
    /// unmaps whose flush is still going on). Still the highest place: a
    /// place that `findFree` finds and that overlaps a busy range has no
    /// room above that range within its gap (it is the highest place
    /// there), so the next one is below the range's start. Each busy
    /// range is met at most once, so this looks `busy.len + 1` times at
    /// most.
    pub fn findFreeAvoiding(self: *const Regions, len: u64, low: u64, high: u64, busy: []const Span) ?u64 {
        var top = high;
        while (true) {
            const at = self.findFree(len, low, top) orelse return null;
            const hit = overlapping(busy, at, at + len) orelse return at;
            if (hit.start <= low) return null;
            top = hit.start; // page aligned, below `top`: `hit` overlaps `[at, at + len)`
        }
    }

    /// Add the region `[start, start + len)`, which must be free.
    /// Make room for `n` more regions, so that the next changes that add at
    /// most that many cannot fail for want of memory (or of the limit).
    pub fn reserve(self: *Regions, gpa: std.mem.Allocator, n: usize) Error!void {
        if (self.list.items.len + n > MAX_REGIONS) return error.TooManyRegions;
        self.list.ensureUnusedCapacity(gpa, n) catch return error.OutOfMemory;
    }

    /// Add a region of `len` bytes at `start` that is not a file's.
    pub fn add(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64, prot: Prot, kind: Kind) Error!void {
        return self.addBacked(gpa, start, len, prot, kind, .{});
    }

    /// `add` for a region of a file (`kind` `.file`), with where its
    /// pages come from.
    pub fn addBacked(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64, prot: Prot, kind: Kind, backing: Backing) Error!void {
        const end = try checkRange(start, len);
        if (!self.isFree(start, len)) return error.Overlap;
        const new: Region = .{ .start = start, .end = end, .prot = prot, .kind = kind, .backing = backing };
        const i = self.lowerBound(start);
        const list = self.list.items;
        const joins_before = i > 0 and list[i - 1].mergeable(new);
        const joins_after = i < list.len and new.mergeable(list[i]);
        if (joins_before and joins_after) {
            list[i - 1].end = list[i].end;
            _ = self.list.orderedRemove(i);
        } else if (joins_before) {
            list[i - 1].end = end;
        } else if (joins_after) {
            list[i].start = start;
        } else {
            if (list.len >= MAX_REGIONS) return error.TooManyRegions;
            self.list.insert(gpa, i, new) catch return error.OutOfMemory;
            holdOf(new, true); // (a counted region never merges)
        }
    }

    /// Make sure a region starts or ends at `addr`, by cutting the region
    /// it is inside of in two. Does nothing if no region spans it.
    fn splitAt(self: *Regions, gpa: std.mem.Allocator, addr: u64) Error!void {
        const i = self.lowerBound(addr);
        if (i == self.list.items.len) return;
        const r = self.list.items[i];
        if (r.start >= addr) return;
        if (self.list.items.len >= MAX_REGIONS) return error.TooManyRegions;
        var upper = r;
        upper.start = addr;
        if (r.hasOffset()) upper.backing.offset = r.fileOffset(addr);
        self.list.insert(gpa, i + 1, upper) catch return error.OutOfMemory;
        self.list.items[i].end = addr;
        holdOf(upper, true); // two regions now, each holding
    }

    /// Remove `[start, start + len)` from whatever regions it is in; parts
    /// of it that are in no region are skipped. A region it only partly
    /// covers is shortened or cut in two. On error nothing has changed
    /// that a program could see (a region may have been cut in two).
    /// What the regions hold is given up at once: for a range no CPU can
    /// reach any more (flushed, or never mapped), since a device's memory
    /// may be given to another program as its hold goes
    /// (`holdsPastFlush`); `isolate` first makes sure this cannot fail
    /// once the range is flushed.
    pub fn remove(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64) Error!void {
        return self.removeInto(gpa, start, len, null);
    }

    /// `remove` for a range that is flushed only later: the holds of its
    /// device regions go into `kept`, to be given up after the flush
    /// (`Kept.release`); the others' at once. At most `Kept.MAX` device
    /// regions (`devicesIn`).
    pub fn removeKeeping(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64, kept: *Kept) Error!void {
        return self.removeInto(gpa, start, len, kept);
    }

    fn removeInto(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64, kept: ?*Kept) Error!void {
        const end = try checkRange(start, len);
        try self.isolate(gpa, start, len);
        const first = self.lowerBound(start);
        var last = first;
        while (last < self.list.items.len and self.list.items[last].start < end) last += 1;
        for (self.list.items[first..last]) |r| {
            if (kept) |k| if (holdsPastFlush(r)) {
                std.debug.assert(k.n < Kept.MAX);
                k.held[k.n] = r.backing;
                k.n += 1;
                continue;
            };
            holdOf(r, false);
        }
        self.list.replaceRangeAssumeCapacity(first, last - first, &.{});
    }

    /// Make the regions start and end at the bounds of `[start, start +
    /// len)`, cutting those they cross in two: after it, a `remove` of
    /// the range cannot fail. Nothing a program could see changes.
    pub fn isolate(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64) Error!void {
        const end = try checkRange(start, len);
        try self.splitAt(gpa, start);
        try self.splitAt(gpa, end);
    }

    /// How many device regions (`holdsPastFlush`) overlap `[start, start
    /// + len)`: those `removeKeeping` would keep.
    pub fn devicesIn(self: *const Regions, start: u64, len: u64) usize {
        const end = start +| len;
        var n: usize = 0;
        var i = self.lowerBound(start);
        while (i < self.list.items.len and self.list.items[i].start < end) : (i += 1) {
            if (holdsPastFlush(self.list.items[i])) n += 1;
        }
        return n;
    }

    /// Give `[start, start + len)` the permissions `prot`. All of it must
    /// be in regions (`error.NotMapped` otherwise, and nothing changes).
    pub fn protect(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64, prot: Prot) Error!void {
        const end = try checkRange(start, len);
        if (!self.isCovered(start, len)) return error.NotMapped;
        try self.splitAt(gpa, start);
        try self.splitAt(gpa, end);
        var i = self.lowerBound(start);
        const first = i;
        while (i < self.list.items.len and self.list.items[i].start < end) : (i += 1) {
            self.list.items[i].prot = prot;
        }
        self.mergeAround(first -| 1, i);
    }

    /// Mark `[start, start + len)` as left out of `fork`'s copy, or not
    /// (`MADV_DONTFORK`, `MADV_DOFORK`). All of it must be in regions
    /// (`error.NotMapped` otherwise, and nothing changes).
    pub fn setDontFork(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64, on: bool) Error!void {
        return self.setFlag("dont_fork", gpa, start, len, on);
    }

    /// Mark `[start, start + len)` as empty in a child made by `fork`, or
    /// not (`MADV_WIPEONFORK`, `MADV_KEEPONFORK`). All of it must be in
    /// regions (`error.NotMapped` otherwise, and nothing changes); the
    /// caller sees that they are private anonymous memory.
    pub fn setWipeOnFork(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64, on: bool) Error!void {
        return self.setFlag("wipe_on_fork", gpa, start, len, on);
    }

    /// Mark `[start, start + len)` as locked in memory, or not (`mlock`,
    /// `munlock`). All of it must be in regions (`error.NotMapped`
    /// otherwise, and nothing changes).
    pub fn setLocked(self: *Regions, gpa: std.mem.Allocator, start: u64, len: u64, on: bool) Error!void {
        return self.setFlag("locked", gpa, start, len, on);
    }

    fn setFlag(self: *Regions, comptime field: []const u8, gpa: std.mem.Allocator, start: u64, len: u64, on: bool) Error!void {
        const end = try checkRange(start, len);
        if (!self.isCovered(start, len)) return error.NotMapped;
        try self.splitAt(gpa, start);
        try self.splitAt(gpa, end);
        var i = self.lowerBound(start);
        const first = i;
        while (i < self.list.items.len and self.list.items[i].start < end) : (i += 1) {
            @field(self.list.items[i], field) = on;
        }
        self.mergeAround(first -| 1, i);
    }

    /// Bytes of `[start, end)` in locked regions; of `0, maxInt` the
    /// whole space's (Linux's `locked_vm`, in bytes).
    pub fn lockedIn(self: *const Regions, start: u64, end: u64) u64 {
        var covered: u64 = 0;
        var i = self.lowerBound(start);
        while (i < self.list.items.len and self.list.items[i].start < end) : (i += 1) {
            const r = self.list.items[i];
            if (r.locked) covered += @min(r.end, end) - @max(r.start, start);
        }
        return covered;
    }

    /// Unlock every region: a child's copy of its parent's list (locks
    /// are not inherited by `fork`).
    pub fn unlockAll(self: *Regions) void {
        var any = false;
        for (self.list.items) |*r| {
            any = any or r.locked;
            r.locked = false;
        }
        if (any) self.mergeAround(0, self.list.items.len);
    }

    /// How much of a range `fork` does not copy.
    pub const Share = enum { none, all, part };

    /// How much of `[start, end)` is in regions whose pages `fork` does
    /// not copy: left out of the child (`MADV_DONTFORK`) or empty there
    /// (`MADV_WIPEONFORK`).
    pub fn uncopiedIn(self: *const Regions, start: u64, end: u64) Share {
        var covered: u64 = 0;
        var i = self.lowerBound(start);
        while (i < self.list.items.len and self.list.items[i].start < end) : (i += 1) {
            const r = self.list.items[i];
            if (r.dont_fork or r.wipe_on_fork) covered += @min(r.end, end) - @max(r.start, start);
        }
        return if (covered == 0) .none else if (covered == end - start) .all else .part;
    }

    /// True if any region is left out of `fork`.
    pub fn anyDontFork(self: *const Regions) bool {
        for (self.list.items) |r| if (r.dont_fork) return true;
        return false;
    }

    /// True if any region's pages are not copied by `fork` (`uncopiedIn`).
    pub fn anyUncopied(self: *const Regions) bool {
        for (self.list.items) |r| if (r.dont_fork or r.wipe_on_fork) return true;
        return false;
    }

    /// Take out the regions left out of `fork`, without letting go of
    /// what they hold: for a copy of another space's list, before
    /// `holdAll`.
    pub fn dropDontFork(self: *Regions) void {
        var kept: usize = 0;
        for (self.list.items) |r| {
            if (r.dont_fork) continue;
            self.list.items[kept] = r;
            kept += 1;
        }
        self.list.shrinkRetainingCapacity(kept);
    }

    /// Merge neighbours that have become alike, among the regions with
    /// index `from` up to and including `to`.
    fn mergeAround(self: *Regions, from: usize, to: usize) void {
        var i = from;
        var limit = @min(to, self.list.items.len -| 1);
        while (i < limit) {
            if (self.list.items[i].mergeable(self.list.items[i + 1])) {
                self.list.items[i].end = self.list.items[i + 1].end;
                _ = self.list.orderedRemove(i + 1);
                limit -= 1;
            } else i += 1;
        }
    }

    /// Total pages in regions that allow any access: what the program could
    /// come to use.
    pub fn accessiblePages(self: *const Regions) u64 {
        var n: u64 = 0;
        for (self.list.items) |r| {
            if (r.prot.any()) n += r.pages();
        }
        return n;
    }
};
