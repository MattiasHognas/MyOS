//! Kernel heap, exposed as a `std.mem.Allocator`.
//!
//! The heap lives in its own 1 GiB virtual region and grows on demand by
//! mapping pages from the PMM. All sizes are rounded up to 16 bytes, which
//! is also the maximum supported alignment; use the PMM directly for
//! page-aligned memory. Safe to use from threads and interrupt handlers.
//!
//! **Small blocks** (up to `SMALL_MAX` bytes) come in size classes, as in
//! Bonwick's magazines and Linux's slab caches. Each CPU keeps a short
//! stack of free blocks of every class (`MAG_SIZE`), under a lock of its
//! own that other CPUs take only when memory runs out, so most allocations
//! and frees touch no shared lock. Behind them, blocks of a class are cut
//! from 32 KiB slabs, aligned to their size, so a block's slab is found
//! from its address; a slab whose blocks are all free again goes back to
//! the general free list (one is kept per class, against back and forth).
//!
//! **Large blocks** and slabs come from a first-fit list of free chunks,
//! sorted by address and merged with their neighbours when freed, under
//! the heap lock.
//!
//! **Kept ahead of need** (`heap_ahead.zig` has the marks): a few whole
//! slabs stay cut and ready beside the free list, and some memory stays
//! free at the end of the heap, so that a class that has run out, or a
//! large block nothing fits, is served without mapping pages under its
//! caller. `keepAhead` fills both again, from the way back to user mode
//! and from a thread of the heap's own (`startKeeper`), when either fell
//! under its low mark. An allocation that still finds nothing ready is
//! served as it always was, by searching the free list and growing the
//! heap, but that part runs on the CPU's interrupt stack
//! (`takeChunkAway`, `growAway`): an allocation is made at the bottom of
//! the deepest paths there are, and what state the heap is in must not
//! decide how deep they go.
//!
//! Usage counters are always kept (see `stats`). Building with
//! `-Dalloc-debug=true` additionally logs every allocation and free at debug
//! level in the `heap` scope.

const std = @import("std");
const build_options = @import("build_options");

const cpu = @import("../arch/x86_64/cpu.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const pmm = @import("../kernel/pmm.zig");
const assert = @import("debug/assert.zig");
const panicFmt = @import("debug/panic.zig").panicFmt;
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const percpu = @import("../arch/x86_64/percpu.zig");
const context = @import("../arch/x86_64/context.zig");
const ahead = @import("heap_ahead.zig");
/// The marks and levels of what is kept ahead of need.
pub const marks = ahead;
const thread = @import("thread.zig");

const log = std.log.scoped(.heap);
// Below this: HHDM (covers up to 16 TiB of RAM). Above: kernel image.
const HEAP_START: usize = 0xFFFF_9000_0000_0000;
const HEAP_MAX: usize = 1 << 30; // 1 GiB of virtual space
const MIN = 16; // granularity + max supported alignment

/// The size classes of small blocks.
const CLASS_SIZES = [_]u16{ 16, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048 };
const CLASSES = CLASS_SIZES.len;
/// The largest small block.
pub const SMALL_MAX: usize = CLASS_SIZES[CLASSES - 1];
/// The class of every rounded size up to `SMALL_MAX`, by size / 16.
const class_of: [SMALL_MAX / MIN + 1]u8 = blk: {
    var t: [SMALL_MAX / MIN + 1]u8 = undefined;
    var c: u8 = 0;
    for (&t, 0..) |*e, i| {
        while (CLASS_SIZES[c] < i * MIN) c += 1;
        e.* = c;
    }
    break :blk t;
};

fn classOf(n: usize) usize {
    return class_of[n / MIN];
}

/// Size and alignment of a slab.
const SLAB_SIZE = 32 * 1024;
/// Free blocks a CPU keeps per class at most, and how many move between
/// it and the slabs at a time.
pub const MAG_SIZE = 16;
const MAG_BATCH = 8;

/// The start of a slab.
const Slab = struct {
    class: u8,
    /// Blocks on `free`, and blocks the slab has.
    free_count: u32,
    total: u32,
    free: ?*FreeBlock,
    /// In its class's list of slabs with free blocks while `free_count > 0`.
    prev: ?*Slab = null,
    next: ?*Slab = null,
};
const FreeBlock = struct { next: ?*FreeBlock };
const SLAB_FIRST = std.mem.alignForward(usize, @sizeOf(Slab), MIN);

/// Per class: slabs with free blocks, and how many. Under the heap lock.
var partial: [CLASSES]?*Slab = @splat(null);
var partial_count: [CLASSES]usize = @splat(0);

/// One CPU's free blocks.
const Cache = struct {
    lock: SpinLock = .{ .rank = .heap_cache },
    len: [CLASSES]u8 = @splat(0),
    blocks: [CLASSES][MAG_SIZE]usize = undefined,
};
/// Each CPU's, by CPU number, made on its first use.
var caches: [percpu.MAX_CPUS]?*Cache = @splat(null);

/// Header of a free chunk, stored inside the free memory itself. With
/// poisoning on, the lowest bit of `size` (sizes are multiples of 16) is
/// `RAW`: the chunk is not poison all through. Read the size with `bytes`.
const Chunk = struct {
    size: usize,
    next: ?*Chunk,

    fn bytes(c: *const Chunk) usize {
        return c.size & ~RAW;
    }

    fn isRaw(c: *const Chunk) bool {
        return c.size & RAW != 0;
    }
};

const vtable = std.mem.Allocator.VTable{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

/// The kernel heap allocator.
pub const allocator = std.mem.Allocator{ .ptr = undefined, .vtable = &vtable };

/// Protects the free list, the slabs, the end of the heap and `bytes_mapped`.
var lock: SpinLock = .{ .rank = .kernel_region };
var free_list: ?*Chunk = null; // sorted by address
var heap_end: usize = HEAP_START;

/// Heap usage counters, as returned by `stats`. Byte counts include the
/// rounding of every block to 16 bytes.
pub const Stats = struct {
    /// Successful allocations since boot.
    allocs: usize = 0,
    /// Frees since boot.
    frees: usize = 0,
    /// Bytes currently handed out.
    bytes_in_use: usize = 0,
    /// Highest value `bytes_in_use` has reached.
    peak_bytes: usize = 0,
    /// Bytes of virtual memory mapped for the heap so far.
    bytes_mapped: usize = 0,
};

var counters: Stats = .{};

/// Return a snapshot of the heap usage counters. (Each counter is read
/// atomically; together they are exact while nothing allocates. The peak
/// is at least the bytes in use read: an allocation on another CPU adds
/// its bytes before it raises the peak.)
pub fn stats() Stats {
    const held = lock.acquire();
    defer lock.release(held);
    const in_use = @atomicLoad(usize, &counters.bytes_in_use, .monotonic);
    return .{
        .allocs = @atomicLoad(usize, &counters.allocs, .monotonic),
        .frees = @atomicLoad(usize, &counters.frees, .monotonic),
        .bytes_in_use = in_use,
        .peak_bytes = @max(in_use, @atomicLoad(usize, &counters.peak_bytes, .monotonic)),
        .bytes_mapped = counters.bytes_mapped,
    };
}

/// What the allocations and frees made on one CPU changed the counters
/// by, since boot (each wrapping: a CPU may free what another took).
pub const Here = struct {
    allocs: usize = 0,
    frees: usize = 0,
    bytes: usize = 0,
    /// Pages the heap took growing on this CPU, its page tables included:
    /// the heap's, not a leak, for a test that counts `pmm.takenHere`.
    pages: usize = 0,
};

/// `Here` by CPU number, kept in the test kernel only: each written by
/// its own CPU with interrupts off.
var here_on: [if (build_options.is_test) percpu.MAX_CPUS else 0]Here = @splat(.{});

/// Count an allocation (`allocs` 1) or a free (`frees` 1) of `bytes`
/// (negative: given back) on this CPU, in the test kernel.
fn noteHere(allocs: usize, frees: usize, bytes: isize) void {
    if (comptime !build_options.is_test) return;
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const me = percpu.currentIfReady() orelse return;
    const h = &here_on[me.id];
    h.allocs +%= allocs;
    h.frees +%= frees;
    h.bytes +%= @bitCast(bytes);
}

/// Count `pages` the heap's growth took on this CPU (`Here.pages`).
/// Interrupts are off (`grow`).
fn noteGrownHere(pages: usize) void {
    const me = percpu.currentIfReady() orelse return;
    here_on[me.id].pages +%= pages;
}

/// What this CPU's allocations and frees have changed the counters by
/// (test kernel only; zeroes otherwise). For a test that runs with
/// interrupts off and does not block: its change is the test's own
/// allocations and frees, whatever other CPUs do meanwhile, which
/// `stats` counts too.
pub fn statsHere() Here {
    if (comptime !build_options.is_test) return .{};
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const me = percpu.currentIfReady() orelse return .{};
    return here_on[me.id];
}

/// The free pages with those the heap has grown by and the page tables
/// the kernel has made for its own memory (`vmm.kernelTablePages`), read
/// under the heap's lock: a growth (`grow`, which takes its pages and
/// tables under it) is in all of them or in none, so the sum stays as it
/// is while the heap grows on another CPU (its keeper's thread does,
/// whenever it runs short). For tests that count the kernel's memory.
pub fn freeWithHeapPages() usize {
    const held = lock.acquire();
    defer lock.release(held);
    return @atomicLoad(usize, &pmm.free_pages, .monotonic) + counters.bytes_mapped / pmm.PAGE_SIZE + vmm.kernelTablePages();
}

/// Count an allocation of `n` bytes, and update the peak.
fn addInUse(n: usize) void {
    _ = @atomicRmw(usize, &counters.allocs, .Add, 1, .monotonic);
    const now = @atomicRmw(usize, &counters.bytes_in_use, .Add, n, .monotonic) + n;
    _ = @atomicRmw(usize, &counters.peak_bytes, .Max, now, .monotonic);
    noteHere(1, 0, @intCast(n));
}

/// Count `n` bytes given back (a free, or a shrink in place).
fn subInUse(n: usize) void {
    noteHere(0, 0, -@as(isize, @intCast(n)));
    const old = @atomicRmw(usize, &counters.bytes_in_use, .Sub, n, .monotonic);
    assert.check(.heap, n <= old, "freeing {d} bytes but only {d} in use", .{ n, old });
}

/// Round `n` up to a multiple of `MIN` (and at least `MIN`), so every chunk can hold a `Chunk` header.
fn round(n: usize) usize {
    return std.mem.alignForward(usize, @max(n, MIN), MIN);
}

/// True if free heap memory is filled with `POISON` and checked when it is
/// handed out again (`-Dpoison`).
pub const poison = build_options.poison;
/// The byte free heap memory is filled with.
pub const POISON: u8 = 0xDD;

/// A freed block up to this size is poisoned all through, and checked
/// all through when it is handed out again: Linux's limit for what its
/// slab caches serve (and SLUB poisons), two pages. A larger one is
/// poisoned only for `POISON_EDGE` bytes at each end, and the chunk it
/// goes into is `RAW`: what is cut from that chunk is not checked. So a
/// free costs at most a fixed amount, whatever the block's size, and so
/// does an allocation (a 64 KiB buffer of a TCP connection had 64 KiB
/// written at its free and read at its next allocation).
pub const POISON_ALL_MAX: usize = 2 * pmm.PAGE_SIZE;
/// The bytes poisoned at each end of a larger freed block.
pub const POISON_EDGE: usize = 256;
/// `Chunk.size`'s bit for a chunk that is not poison all through.
const RAW: usize = if (poison) 1 else 0;

/// What `insertFree` does with the bytes of the range it is given.
const Fill = enum {
    /// Poison them, all of them up to `POISON_ALL_MAX` bytes, the ends
    /// of a larger range (which makes its chunk raw).
    freed,
    /// Poison them all, whatever the size: memory new to the heap, and
    /// whole slabs.
    all,
    /// They are poison already: what was cut from a chunk that was.
    poisoned,
    /// They are not known to be poison: what was cut from a raw chunk.
    raw,
};

/// With poisoning on, the bytes poisoned and checked since boot: what
/// poisoning costs, for the tests that keep it bounded.
pub var poison_bytes: usize = 0;

/// Fill `len` bytes at `addr` with the poison byte.
fn poisonRange(addr: usize, len: usize) void {
    _ = @atomicRmw(usize, &poison_bytes, .Add, len, .monotonic);
    @memset(@as([*]u8, @ptrFromInt(addr))[0..len], POISON);
}

/// With poisoning on, check that the `size` bytes of free memory at `addr`
/// still hold the poison byte after their `Chunk` header. If not, something
/// wrote to the memory after it was freed: panic, naming the first byte.
fn checkPoison(addr: usize, size: usize) void {
    checkPoisonIn(addr, size, @sizeOf(Chunk), size);
}

/// `checkPoison` of the bytes `from` to `to` of the block of `size` at `addr`.
fn checkPoisonIn(addr: usize, size: usize, from: usize, to: usize) void {
    if (!poison or to <= from) return;
    _ = @atomicRmw(usize, &poison_bytes, .Add, to - from, .monotonic);
    const bytes = @as([*]const u8, @ptrFromInt(addr))[0..size];
    for (bytes[from..to], from..) |b, i| {
        if (b != POISON) panicFmt("heap: freed memory at 0x{x} was written to (0x{x} at offset {d} of a {d}-byte block)", .{ addr + i, b, i, size });
    }
}

/// `checkPoison` of a large block about to be handed out from a chunk
/// that is poison all through: all of it up to `POISON_ALL_MAX` bytes,
/// `POISON_EDGE` bytes at each end of a larger one.
fn checkTaken(addr: usize, size: usize) void {
    if (size <= POISON_ALL_MAX) return checkPoison(addr, size);
    checkPoisonIn(addr, size, @sizeOf(Chunk), POISON_EDGE);
    checkPoisonIn(addr, size, size - POISON_EDGE, size);
}

/// Return `size` bytes at `addr` to the free list, keeping it sorted by
/// address and merging with adjacent free chunks. The range must not overlap
/// any free chunk. Callers must have interrupts disabled.
///
/// With poisoning on, everything in a free chunk after its header holds the
/// poison byte, unless the chunk is raw: `fill` says how the range comes
/// to (see `Fill`), and the headers that disappear when chunks merge are
/// filled here. A chunk merged with a raw one is raw.
fn insertFree(addr: usize, size: usize, fill: Fill) void {
    var prev: ?*Chunk = null;
    var cur = free_list;
    while (cur) |c| : (cur = c.next) {
        if (@intFromPtr(c) > addr) break;
        prev = c;
    }
    if (assert.enabled) checkFreeRange(addr, size, prev, cur);

    var raw = false;
    if (poison) switch (fill) {
        .all => poisonRange(addr, size),
        .freed => if (size <= POISON_ALL_MAX) poisonRange(addr, size) else {
            poisonRange(addr, POISON_EDGE);
            poisonRange(addr + size - POISON_EDGE, POISON_EDGE);
            raw = true;
        },
        .poisoned => {},
        .raw => raw = true,
    };
    const new: *Chunk = @ptrFromInt(addr);
    new.* = .{ .size = size | (if (raw) RAW else 0), .next = cur };

    if (cur) |c| { // merge with the following chunk
        if (addr + size == @intFromPtr(c)) {
            new.size += c.bytes();
            new.size |= c.size & RAW;
            new.next = c.next;
            if (poison) poisonRange(@intFromPtr(c), @sizeOf(Chunk)); // its header is inside the chunk now
        }
    }
    if (prev) |p| { // merge with the preceding chunk
        if (@intFromPtr(p) + p.bytes() == addr) {
            p.size = (p.size + new.bytes()) | (new.size & RAW);
            p.next = new.next;
            if (poison) poisonRange(addr, @sizeOf(Chunk));
        } else p.next = new;
    } else free_list = new;
}

/// `insertFree`'s checks of the range `[addr, addr + size)` that goes
/// between the free chunks `prev` and `cur`. (A function of its own: every
/// allocation of a large block comes through `insertFree`, on top of deep
/// paths, and the messages' arguments would be in its frame.)
noinline fn checkFreeRange(addr: usize, size: usize, prev: ?*Chunk, cur: ?*Chunk) void {
    assert.check(.heap, addr % MIN == 0 and size % MIN == 0 and size >= MIN, "bad free range 0x{x}+{d}", .{ addr, size });
    assert.check(.heap, addr >= HEAP_START and addr + size <= heap_end, "free range 0x{x}+{d} outside the heap", .{ addr, size });
    if (cur) |c| assert.check(.heap, addr + size <= @intFromPtr(c), "free range 0x{x}+{d} overlaps a free chunk (double free?)", .{ addr, size });
    if (prev) |p| assert.check(.heap, @intFromPtr(p) + p.bytes() <= addr, "free range 0x{x}+{d} overlaps a free chunk (double free?)", .{ addr, size });
}

/// The least the heap grows by at a time.
const GROW_MIN = 16 * pmm.PAGE_SIZE;

/// Map at least `min_bytes` more (minimum 64 KiB) at the end of the heap and
/// add it to the free list. Returns false if the heap region is exhausted or
/// fewer than `min_bytes` could be mapped. Callers must have interrupts disabled.
fn grow(min_bytes: usize) bool {
    const want = std.mem.alignForward(usize, @max(min_bytes, GROW_MIN), pmm.PAGE_SIZE);
    if (heap_end + want > HEAP_START + HEAP_MAX) return false;

    const taken = if (comptime build_options.is_test) pmm.takenHere() else 0;
    defer if (comptime build_options.is_test) noteGrownHere(pmm.takenHere() -% taken);
    var got: usize = 0;
    while (got < want) : (got += pmm.PAGE_SIZE) {
        const phys = pmm.alloc() orelse break;
        vmm.map(vmm.kernel_root, heap_end + got, phys, vmm.WRITABLE | vmm.NX, false) catch {
            pmm.free(phys); // no page table for it: stop here
            break;
        };
    }
    if (got == 0) return false;
    if (keeping) grown_ahead += 1 else grown_under += 1;
    heap_end += got;
    counters.bytes_mapped += got;
    insertFree(heap_end - got, got, .all);
    return got >= min_bytes;
}

/// For tests: the next search for a chunk (a new slab's, a large block's)
/// grows the heap first, as it does when nothing free fits, and clears
/// this: how deep an allocation that has to grow the heap goes is
/// measured so (`tests/kernel/helpers.zig`, `allocDepthOf`). Looked at
/// only there, not where a block is taken from a CPU's own or from a
/// slab.
pub var grow_next: bool = false;

/// Take `n` bytes, aligned to `alignment`, from the first free chunk with
/// room for them, growing the heap if none has. Null when out of memory.
/// The heap lock must be held.
fn takeChunk(n: usize, alignment: usize) ?usize {
    if (grow_next and !keeping) {
        grow_next = false;
        _ = growAway(n + alignment);
    }
    while (true) {
        var prev: ?*Chunk = null;
        var cur = free_list;
        while (cur) |c| : ({
            prev = c;
            cur = c.next;
        }) {
            const at = @intFromPtr(c);
            const start = std.mem.alignForward(usize, at, alignment);
            if (start + n > at + c.bytes()) continue;
            const raw = c.isRaw();
            if (!raw) checkTaken(start, n); // the part about to be handed out
            const end = at + c.bytes();
            const next = c.next;
            // Take the chunk off the list, and give the parts around the
            // block back (always multiples of 16): poison still if they
            // were, not filled again (the rest of the chunk can be most
            // of the heap).
            const rest: Fill = if (raw) .raw else .poisoned;
            if (prev) |p| p.next = next else free_list = next;
            if (start > at) insertFree(at, start - at, rest);
            if (end > start + n) insertFree(start + n, end - start - n, rest);
            // Cut from the end of the heap, and little is left of it.
            if (end == heap_end and end - start - n < ahead.TAIL_LOW) noteShort();
            return start;
        }
        if (!growAway(n + alignment)) return null;
    }
}

/// The CPU whose interrupt stack the caller can do its work on: null
/// before CPUs have numbers or this one has such a stack, and when it is
/// on that stack already (an allocation in an interrupt's handler, or
/// `takeChunk` under `takeChunkAway`). Interrupts must be off, as they
/// are under the heap's locks: nothing else comes onto that stack then.
fn awayStack() ?*percpu.PerCpu {
    const c = percpu.currentIfReady() orelse return null;
    if (c.irq_stack_top == 0 or c.on_irq_stack) return null;
    return c;
}

const Away = struct { n: usize, alignment: usize = 0, at: ?usize = null, ok: bool = false };

fn growOnStack(arg: usize) callconv(.c) void {
    const a: *Away = @ptrFromInt(arg);
    a.ok = grow(a.n);
}

fn takeChunkOnStack(arg: usize) callconv(.c) void {
    const a: *Away = @ptrFromInt(arg);
    a.at = takeChunk(a.n, a.alignment);
}

/// `grow`, on the CPU's interrupt stack where there is one to go to: the
/// pages mapped, a page table made for them at times, a page taken for
/// each, none of it on the stack of whoever allocates. The heap lock is
/// held, as for `grow`.
noinline fn growAway(min_bytes: usize) bool {
    const c = awayStack() orelse return grow(min_bytes);
    var a: Away = .{ .n = min_bytes };
    c.on_irq_stack = true;
    context.callOnStack(c.irq_stack_top, &growOnStack, @intFromPtr(&a));
    c.on_irq_stack = false;
    return a.ok;
}

/// `takeChunk`, all of it on the CPU's interrupt stack where there is one
/// to go to: for a new slab when none is ready (`newSlab`), under an
/// allocation of a small block, which is on top of every deep path.
noinline fn takeChunkAway(n: usize, alignment: usize) ?usize {
    const c = awayStack() orelse return takeChunk(n, alignment);
    var a: Away = .{ .n = n, .alignment = alignment };
    c.on_irq_stack = true;
    context.callOnStack(c.irq_stack_top, &takeChunkOnStack, @intFromPtr(&a));
    c.on_irq_stack = false;
    return a.at;
}

/// Whole free slabs, cut and aligned, out of the free list and linked
/// through their first word: at most `ahead.SPARE_SLABS`. With poisoning
/// on they hold the poison byte after that word, as a free chunk does.
/// Under the heap lock.
var spare: ?*FreeBlock = null;
var spare_count: usize = 0;

/// What is kept ahead fell under a low mark: `keepAhead` has work. Set
/// under the heap lock, read without it (`isShort`).
var is_short: bool = false;
/// `keepAhead` is at work under the heap lock: a growth is its own, not
/// one under an allocation.
var keeping: bool = false;
/// Times the heap grew for `keepAhead`, and under an allocation. Under
/// the heap lock.
var grown_ahead: usize = 0;
var grown_under: usize = 0;
/// Times `keepAhead` found work and did it. Under the heap lock.
var refills: usize = 0;

/// The heap's own thread (`startKeeper`), and whether it has been woken
/// for the shortage there is now.
var keeper: ?*thread.Thread = null;
var keeper_kicked: bool = false;

fn noteShort() void {
    @atomicStore(bool, &is_short, true, .release);
}

/// Whether `keepAhead` has anything to do: one look at a flag, for the
/// places that call it on every pass (the way back to user mode).
pub inline fn isShort() bool {
    return @atomicLoad(bool, &is_short, .monotonic);
}

fn popSpare() ?usize {
    const b = spare orelse return null;
    spare = b.next;
    spare_count -= 1;
    checkPoison(@intFromPtr(b), SLAB_SIZE);
    return @intFromPtr(b);
}

fn pushSpare(at: usize) void {
    if (poison) poisonRange(at, SLAB_SIZE);
    const b: *FreeBlock = @ptrFromInt(at);
    b.* = .{ .next = spare };
    spare = b;
    spare_count += 1;
}

/// The free bytes that end where the heap ends: what a large block is cut
/// from when nothing lower fits. The heap lock must be held.
fn tailFree() usize {
    var last = free_list orelse return 0;
    while (last.next) |n| last = n;
    return if (@intFromPtr(last) + last.bytes() == heap_end) last.bytes() else 0;
}

/// Fill what is kept ahead of need up to its levels again: slabs cut for
/// the stock, the end of the heap grown. Called where the stack is
/// shallow and no lock is held, when `isShort`: on the way back to user
/// mode, and by the heap's own thread. One step at a time under the heap
/// lock, so that interrupts get in between; several callers at once each
/// do steps until none is left. Without memory for it, it stops: the next
/// allocation that finds something short asks again.
pub noinline fn keepAhead() void {
    var worked = false;
    while (true) {
        const held = lock.acquire();
        defer lock.release(held);
        keeping = true;
        defer keeping = false;
        const done = switch (ahead.next(spare_count, tailFree())) {
            .slab => if (takeChunk(SLAB_SIZE, SLAB_SIZE)) |at| done: {
                pushSpare(at);
                break :done false;
            } else true,
            .grow => |n| !grow(n),
            .done => true,
        };
        if (!done) {
            worked = true;
            continue;
        }
        @atomicStore(bool, &is_short, false, .release);
        if (worked) refills += 1;
        return;
    }
}

/// Start the heap's own thread, which keeps it ahead of need for the
/// threads that never go back to user mode (the kernel's own, at the
/// bottom of a filesystem call as often as any program), and ask for the
/// first fill. Once, when threads can be made. Without it the way back to
/// user mode still refills.
pub fn startKeeper() void {
    keeper = thread.spawn(keeperMain, null) catch {
        log.warn("no thread to keep the heap ahead of need: it is refilled on the way back to user mode only", .{});
        return;
    };
    noteShort();
    wakeKeeper();
}

fn keeperMain() void {
    var flags = cpu.saveAndDisableInterrupts(); // `block` wants them off
    while (true) {
        // Cleared before the look: one who sets the flag after it finds
        // this cleared and wakes, and the wake is kept for the `block`.
        @atomicStore(bool, &keeper_kicked, false, .seq_cst);
        if (!@atomicLoad(bool, &is_short, .seq_cst)) {
            thread.block();
            continue;
        }
        cpu.restoreInterrupts(flags | (1 << 9));
        keepAhead();
        flags = cpu.saveAndDisableInterrupts();
    }
}

/// Wake the heap's thread if there is a shortage it has not been woken
/// for. Called from an interrupt's handler (`idt.zig`), on the interrupt
/// stack: an allocation cannot wake it itself, since it may be made under
/// the scheduler's lock, and comes from where the stack is deepest.
pub inline fn kickIfShort() void {
    if (isShort()) wakeKeeper();
}

noinline fn wakeKeeper() void {
    const t = keeper orelse return;
    if (@atomicRmw(bool, &keeper_kicked, .Xchg, true, .seq_cst)) return;
    thread.wake(t);
}

/// What is kept ahead of need and what it has cost, for tests and
/// reports.
pub const Ahead = struct {
    /// Whole slabs ready, and free bytes at the end of the heap.
    spare: usize,
    tail: usize,
    /// A refill has been asked for and not finished.
    short: bool,
    /// Refills that did something.
    refills: usize,
    /// Times the heap grew in a refill, and under an allocation.
    grown_ahead: usize,
    grown_under: usize,
};

pub fn aheadState() Ahead {
    const held = lock.acquire();
    defer lock.release(held);
    return .{
        .spare = spare_count,
        .tail = tailFree(),
        .short = isShort(),
        .refills = refills,
        .grown_ahead = grown_ahead,
        .grown_under = grown_under,
    };
}

/// `Allocator.alloc` implementation. Returns null when out of memory.
/// Panics if `alignment` is larger than 16 bytes.
fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    @import("kstack.zig").noteDepth();
    if (alignment.toByteUnits() > MIN) @panic("heap: alignment > 16 unsupported; use pmm for pages");
    const n = round(len);
    const addr = if (n <= SMALL_MAX) allocSmall(classOf(n)) else allocLarge(n);
    const a = addr orelse {
        if (build_options.alloc_debug) log.debug("alloc {d} bytes failed: out of memory", .{len});
        return null; // -> error.OutOfMemory
    };
    addInUse(blockSize(n));
    if (build_options.alloc_debug) log.debug("alloc {d} bytes -> 0x{x}", .{ len, a });
    return @ptrFromInt(a);
}

/// One `T` from the heap, not set to anything; null when out of memory.
/// What `allocator.create(T)` gives, without the two frames of
/// `std.mem.Allocator` between the caller and the heap in a build that
/// inlines nothing: for an allocation made at the bottom of a deep path
/// (the page cache's entry for a page it reads, under every filesystem
/// call). Freed as any other (`allocator.destroy`).
pub inline fn create(comptime T: type) ?*T {
    comptime std.debug.assert(@alignOf(T) <= MIN and @sizeOf(T) != 0);
    return @ptrCast(@alignCast(alloc(undefined, @sizeOf(T), .of(T), 0) orelse return null));
}

/// What a block of `n` rounded bytes really takes.
fn blockSize(n: usize) usize {
    return if (n <= SMALL_MAX) CLASS_SIZES[classOf(n)] else n;
}

fn allocLarge(n: usize) ?usize {
    const held = lock.acquire();
    defer lock.release(held);
    if (takeChunk(n, MIN)) |a| return a;
    lock.drop();
    reclaim();
    lock.take();
    return takeChunk(n, MIN);
}

fn allocSmall(class: usize) ?usize {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const c = ownCache() orelse return allocSmallEarly(class);
    for (0..2) |attempt| {
        c.lock.take();
        if (c.len[class] == 0) {
            lock.take();
            c.len[class] = @intCast(refill(class, &c.blocks[class], MAG_BATCH));
            lock.drop();
        }
        if (c.len[class] > 0) {
            c.len[class] -= 1;
            const a = c.blocks[class][c.len[class]];
            c.lock.drop();
            checkPoison(a, CLASS_SIZES[class]);
            return a;
        }
        c.lock.drop();
        if (attempt == 0) reclaim(); // out of memory: what the CPUs keep, back first
    }
    return null;
}

/// `allocSmall` this early in boot: no CPU numbers yet, so no cache.
noinline fn allocSmallEarly(class: usize) ?usize {
    lock.take();
    defer lock.drop();
    var one: [1]usize = undefined;
    if (refill(class, &one, 1) == 0) return null;
    checkPoison(one[0], CLASS_SIZES[class]);
    return one[0];
}

/// Put up to `want` free blocks of `class` in `out`, from slabs with free
/// blocks or a new slab. Returns how many. The heap lock must be held.
fn refill(class: usize, out: []usize, want: usize) usize {
    var got: usize = 0;
    while (got < want) {
        const slab = partial[class] orelse newSlab(class) orelse break;
        const b = slab.free.?;
        slab.free = b.next;
        slab.free_count -= 1;
        if (slab.free_count == 0) unlinkSlab(slab);
        out[got] = @intFromPtr(b);
        got += 1;
    }
    return got;
}

/// A new slab for `class`, in the list of slabs with free blocks; null when
/// out of memory. The heap lock must be held.
fn newSlab(class: usize) ?*Slab {
    // One that is ready; with none, the free list searched and the heap
    // grown as before there was a stock, off this stack.
    const at = popSpare() orelse takeChunkAway(SLAB_SIZE, SLAB_SIZE) orelse return null;
    if (spare_count < ahead.SPARE_LOW) noteShort();
    if (poison) poisonRange(at, SLAB_SIZE);
    const size = CLASS_SIZES[class];
    const slab: *Slab = @ptrFromInt(at);
    const total = (SLAB_SIZE - SLAB_FIRST) / size;
    slab.* = .{ .class = @intCast(class), .free_count = @intCast(total), .total = @intCast(total), .free = null };
    var i = total;
    while (i > 0) {
        i -= 1;
        const b: *FreeBlock = @ptrFromInt(at + SLAB_FIRST + i * size);
        b.* = .{ .next = slab.free };
        slab.free = b;
    }
    linkSlab(slab);
    return slab;
}

fn linkSlab(slab: *Slab) void {
    const class = slab.class;
    slab.prev = null;
    slab.next = partial[class];
    if (partial[class]) |n| n.prev = slab;
    partial[class] = slab;
    partial_count[class] += 1;
}

fn unlinkSlab(slab: *Slab) void {
    const class = slab.class;
    if (slab.prev) |p| p.next = slab.next else partial[class] = slab.next;
    if (slab.next) |n| n.prev = slab.prev;
    slab.prev = null;
    slab.next = null;
    partial_count[class] -= 1;
}

/// Give free blocks back to their slabs; a slab that is all free goes back
/// to the free list, unless it is the last of its class with free blocks.
/// The heap lock must be held.
fn release(blocks: []const usize) void {
    for (blocks) |a| {
        const slab: *Slab = @ptrFromInt(a & ~@as(usize, SLAB_SIZE - 1));
        assert.check(.heap, slab.free_count < slab.total, "heap: block 0x{x} freed into a slab with every block free (double free?)", .{a});
        const b: *FreeBlock = @ptrFromInt(a);
        b.* = .{ .next = slab.free };
        slab.free = b;
        slab.free_count += 1;
        if (slab.free_count == 1) linkSlab(slab);
        if (slab.free_count == slab.total and partial_count[slab.class] > 1) {
            unlinkSlab(slab);
            insertFree(@intFromPtr(slab), SLAB_SIZE, .all);
        }
    }
}

/// Give every CPU's free blocks back, so that slabs all free return to the
/// free list: when memory runs out. No lock may be held.
fn reclaim() void {
    for (0..percpu.count()) |n| {
        const c = caches[n] orelse continue;
        const held = c.lock.acquire();
        defer c.lock.release(held);
        lock.take();
        defer lock.drop();
        for (0..CLASSES) |class| {
            release(c.blocks[class][0..c.len[class]]);
            c.len[class] = 0;
        }
    }
    // And the slabs kept ready: memory has run out, and a large block may
    // fit where they are.
    const held = lock.acquire();
    defer lock.release(held);
    while (popSpare()) |at| insertFree(at, SLAB_SIZE, .poisoned);
    noteShort();
}

/// This CPU's cache, made if it has none yet; null this early in boot
/// that CPUs have no numbers, or if there is no memory for it. Interrupts
/// must be off.
fn ownCache() ?*Cache {
    const me = percpu.currentIfReady() orelse return null;
    if (caches[me.id]) |c| return c;
    lock.take();
    const at = takeChunk(round(@sizeOf(Cache)), MIN);
    lock.drop();
    const c: *Cache = @ptrFromInt(at orelse return null);
    c.* = .{};
    caches[me.id] = c;
    return c;
}

/// Make the running CPU's cache now, when it comes up (see `pmm.initCpu`).
pub fn initCpu() void {
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    _ = ownCache();
}

fn freeSmall(a: usize, class: usize) void {
    if (poison) poisonRange(a, CLASS_SIZES[class]);
    const flags = cpu.saveAndDisableInterrupts();
    defer cpu.restoreInterrupts(flags);
    const c = ownCache() orelse {
        lock.take();
        defer lock.drop();
        release(&.{a});
        return;
    };
    c.lock.take();
    defer c.lock.drop();
    if (assert.enabled) checkNotFree(c.blocks[class][0..c.len[class]], a, class);
    if (c.len[class] == MAG_SIZE) halveMagazine(c, class);
    c.blocks[class][c.len[class]] = a;
    c.len[class] += 1;
}

/// `freeSmall`'s check that `a` is not in the magazine `mag` already.
/// (Its own function, as `halveMagazine`: `freeSmall` is on top of deep
/// paths, and these would be in its frame.)
noinline fn checkNotFree(mag: []const usize, a: usize, class: usize) void {
    for (mag) |other| assert.check(.heap, other != a, "heap: double free of 0x{x} (a {d}-byte block)", .{ a, CLASS_SIZES[class] });
}

/// A full magazine of `c` for `class`: the oldest half goes back to the
/// slabs.
noinline fn halveMagazine(c: anytype, class: usize) void {
    lock.take();
    release(c.blocks[class][0..MAG_BATCH]);
    lock.drop();
    std.mem.copyForwards(usize, c.blocks[class][0 .. MAG_SIZE - MAG_BATCH], c.blocks[class][MAG_BATCH..]);
    c.len[class] -= MAG_BATCH;
}

/// `Allocator.resize` implementation: in place when the block stays in its
/// size class, or stays large and does not grow (the tail goes back to the
/// free list). Otherwise false, and the caller moves it.
fn resize(_: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
    const old = round(memory.len);
    const new = round(new_len);
    if (old <= SMALL_MAX or new <= SMALL_MAX) {
        return old <= SMALL_MAX and new <= SMALL_MAX and classOf(old) == classOf(new);
    }
    if (new > old) return false; // can't grow in place; caller reallocates
    if (new < old) {
        const held = lock.acquire();
        defer lock.release(held);
        insertFree(@intFromPtr(memory.ptr) + new, old - new, .freed);
        subInUse(old - new);
    }
    return true;
}

/// `Allocator.remap` implementation: same as `resize`, returning the
/// unchanged pointer on success or null if the block would have to move.
fn remap(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
    return if (resize(ctx, memory, a, new_len, ra)) memory.ptr else null;
}

/// `Allocator.free` implementation. Heap pages are never unmapped or given
/// back to the PMM.
fn free(_: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
    const n = round(memory.len);
    const a = @intFromPtr(memory.ptr);
    if (n <= SMALL_MAX) {
        freeSmall(a, classOf(n));
    } else {
        const held = lock.acquire();
        defer lock.release(held);
        insertFree(a, n, .freed);
    }
    _ = @atomicRmw(usize, &counters.frees, .Add, 1, .monotonic);
    noteHere(0, 1, 0);
    subInUse(blockSize(n));
    if (build_options.alloc_debug) log.debug("free {d} bytes at 0x{x}", .{ memory.len, a });
}
