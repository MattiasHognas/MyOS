//! The page cache's core: pages of objects kept in memory, what state each
//! is in, which may be dropped, when they are written back, and the errors
//! that stick to an object after a write-back failed.
//!
//! An object is anything with pages and a way to read and write them (a
//! `Backing`): a block device, or a file on a disk mapped shared
//! (`filemap.zig`), whose pages programs map: such a page is never dropped
//! while a page table maps it (`Env.isMapped`), and is made dirty when a
//! mapping is to write it (`mapPage`, `markMappedWrite`).
//! The cache keeps a page of an object under (object, page number) and
//! every `read` and `write` of the object goes through it, so there is one
//! copy of each page in memory however many use it.
//!
//! **States.** A page is `filling` while it is read from its object (or
//! written whole for the first time) and nobody else may look at it;
//! `clean` when it holds what the object holds; `dirty` once written and
//! not yet written back; `writeback` while it is being written back; and
//! `failed` when a write-back of it failed. Only a clean page that nobody
//! is copying from or into (unpinned) is ever dropped: a dirty, failed or
//! busy page never is, so nothing written is lost to make room.
//!
//! **Errors stick** (Linux's "fsyncgate", 2018, the other way round): a
//! page whose write-back failed keeps its data and stays `failed`, never
//! clean, and is not tried again behind the program's back. While an
//! object has a failed page, or a flush of it failed, every `sync` of it
//! (what `fsync` and `fdatasync` are) returns `error.Io`, however often it
//! is asked. A failed page becomes an ordinary dirty page again only when
//! the program writes all of it anew (its old contents no longer matter),
//! and the whole error goes when the object is truncated or discarded.
//! Every failure is also counted in the object's `Volume` (its mount, or
//! the device).
//!
//! **Write-back.** A page is written back when it has been dirty longer
//! than `Limits.expire_ticks` (Linux: 30 s), by `writebackPass`, which the
//! kernel's write-back thread runs every `Limits.period_ticks` (Linux:
//! 5 s) while anything is dirty; when the dirty pages are more than the
//! background threshold (Linux's 10% of the memory that could hold them),
//! the thread is told at once (`Env.kick`); and above the hard threshold
//! (Linux's 20%) a writer writes back the oldest dirty pages itself before
//! its write goes on, as Linux's writers did before 3.2, so no writer can
//! make the dirty pages grow past it. `sync` writes back the pages of one
//! object that were dirtied before it began, waits for those already on
//! their way, and then flushes the object, so that when it returns
//! without an error everything written before it is on the medium.
//!
//! **Memory** comes from `Env.allocPage` and goes back with `freePage`.
//! The cache never holds more than `Limits.max_pages`, and when the
//! machine has fewer than `Limits.low_free` pages free it drops clean
//! pages (the least recently used first) before it takes a new one.
//!
//! **Locking** is the environment's (`Env`): one lock for the whole
//! cache, which is never held while an object is read, written or
//! flushed; a page being read or written back is in a busy state
//! meanwhile, and whoever needs it waits (`Env.wait`) until it is not.
//!
//! No kernel dependencies: the kernel's environment is in `pagecache.zig`,
//! and the host tests (`tests/host/pagecache_test.zig`) give it one of
//! their own.

const std = @import("std");

pub const PAGE_SIZE = 4096;
pub const Page = [PAGE_SIZE]u8;

/// What an object's reads, writes and flushes can fail with: the block
/// layer's errors (`block/device.zig`; error sets with the same names are
/// the same set, so this file needs no import of it).
pub const IoError = error{ OutOfRange, BadBuffer, Io, ReadOnly, NoDevice };
/// What the cache's operations can fail with.
pub const Error = IoError || error{OutOfMemory};

/// What has pages: the interface every cached object has.
pub const Backing = struct {
    ctx: *anyopaque,
    ops: *const Ops,

    pub const Ops = struct {
        /// Fill `page` with the object's page `index` (bytes from `index *
        /// PAGE_SIZE`); what is past the object's end reads as zeroes.
        read_page: *const fn (ctx: *anyopaque, index: u64, page: *Page) IoError!void,
        /// Write the object's page `index` from `page`: only the part of
        /// it inside the object. Null for an object that cannot be written.
        write_page: ?*const fn (ctx: *anyopaque, index: u64, page: *const Page) IoError!void = null,
        /// Return when everything written is on the medium. Null: nothing
        /// to do.
        flush: ?*const fn (ctx: *anyopaque) IoError!void = null,
        /// The object's size in bytes.
        size: *const fn (ctx: *anyopaque) u64,
    };
};

/// What is counted for the objects of one mount (or one device).
pub const Volume = struct {
    /// Write-backs that failed.
    writeback_errors: u64 = 0,
    /// Flushes that failed.
    flush_errors: u64 = 0,
};

pub const State = enum(u8) { filling, clean, dirty, writeback, failed };

/// A doubly linked list's links in an entry.
const Links = struct { prev: ?*Entry = null, next: ?*Entry = null };

/// One page of an object in the cache. Its memory is the environment's
/// (`Env.allocEntry`).
pub const Entry = struct {
    object: *Object,
    /// The page's number in the object.
    index: u64,
    /// The page's memory, as the environment names it (a physical address
    /// in the kernel): `Env.bytes` gives the bytes.
    page: u64,
    state: State,
    /// Written again while its write-back was under way: dirty, not clean,
    /// once that is over.
    redirtied: bool = false,
    /// Users copying from or into it: it is not dropped meanwhile.
    pins: u32 = 0,
    /// When it last became dirty (the environment's clock), for expiry,
    /// and the cache's count of dirtyings then, for `sync`. For a page
    /// redirtied during its write-back, `redirty_seq` is when that was.
    dirtied_at: u64 = 0,
    seq: u64 = 0,
    redirty_seq: u64 = 0,
    redirty_at: u64 = 0,

    /// In its hash bucket's chain.
    hash_next: ?*Entry = null,
    /// In its object's list of pages.
    in_object: Links = .{},
    /// In the cache's clean pages, least recently used first (clean only).
    in_lru: Links = .{},
    /// In the cache's and in its object's dirty pages, the first dirtied
    /// first (dirty only).
    in_dirty: Links = .{},
    in_object_dirty: Links = .{},

    fn busy(e: *const Entry) bool {
        return e.pins != 0 or e.state == .filling or e.state == .writeback;
    }
};

/// A doubly linked list of entries through one of their `Links` fields.
fn List(comptime field: []const u8) type {
    return struct {
        head: ?*Entry = null,
        tail: ?*Entry = null,
        len: usize = 0,

        const L = @This();

        fn append(l: *L, e: *Entry) void {
            const links = &@field(e, field);
            links.* = .{ .prev = l.tail, .next = null };
            if (l.tail) |t| @field(t, field).next = e else l.head = e;
            l.tail = e;
            l.len += 1;
        }

        fn remove(l: *L, e: *Entry) void {
            const links = &@field(e, field);
            if (links.prev) |p| @field(p, field).next = links.next else l.head = links.next;
            if (links.next) |n| @field(n, field).prev = links.prev else l.tail = links.prev;
            links.* = .{};
            l.len -= 1;
        }

        fn next(e: *Entry) ?*Entry {
            return @field(e, field).next;
        }
    };
}

/// An object as the cache knows it. Its owner keeps it where it is from
/// its first use until `discard`.
pub const Object = struct {
    backing: Backing,
    /// Where its errors are counted.
    volume: *Volume,
    /// Whether a writer of another object held at the hard threshold, or a
    /// page taken when the cache is full, may write its pages back. False
    /// for a file's object (`filemap.zig`): writing one of its pages back
    /// takes its filesystem's lock, which such a writer (the filesystem
    /// itself, writing its volume's blocks) may hold. Its pages are written
    /// back by the write-back thread and by `sync`.
    by_writers: bool = true,
    /// A file's object, not a block device's (`/proc/meminfo`'s `Cached`).
    is_file: bool = false,
    /// Its pages, in no order.
    entries: List("in_object") = .{},
    /// Its dirty pages, the first dirtied first.
    dirty_list: List("in_object_dirty") = .{},
    /// Its pages in `writeback` and in `failed`.
    writeback: usize = 0,
    failed: usize = 0,
    /// Write-backs of it that failed, ever.
    errors: u64 = 0,
    /// A flush of it failed since it was last truncated: what was written
    /// before may not be on the medium.
    flush_failed: bool = false,
    /// A page of it was written back since its last flush.
    needs_flush: bool = false,

    pub fn size(o: *const Object) u64 {
        return o.backing.ops.size(o.backing.ctx);
    }

    /// Whether a `sync` of it would fail now whatever is written: the
    /// sticky error.
    pub fn hasError(o: *const Object) bool {
        return o.failed != 0 or o.flush_failed;
    }

    pub fn pages(o: *const Object) usize {
        return o.entries.len;
    }

    pub fn dirtyPages(o: *const Object) usize {
        return o.dirty_list.len;
    }
};

/// Sizes and times; the kernel's are Linux's, tests set their own.
pub const Limits = struct {
    /// The most pages the cache holds.
    max_pages: usize,
    /// Below this many free pages in the machine, clean pages are dropped
    /// before a new one is taken.
    low_free: usize = 0,
    /// The thresholds, in percent of the memory that could hold dirty
    /// pages (free pages and the cache's): Linux's `dirty_background_ratio`
    /// and `dirty_ratio`.
    background_percent: u8 = 10,
    hard_percent: u8 = 20,
    /// The thresholds in pages instead, when set (tests).
    background_pages: ?usize = null,
    hard_pages: ?usize = null,
    /// A dirty page older than this is written back by the next pass
    /// (Linux's `dirty_expire_centisecs`, 30 s, in 10 ms ticks).
    expire_ticks: u64 = 3000,
    /// How often the write-back thread makes a pass while anything is
    /// dirty (`dirty_writeback_centisecs`, 5 s).
    period_ticks: u64 = 500,
};

/// What the cache holds, by state.
pub const Counts = struct {
    pages: usize = 0,
    /// Of `pages`, files' (`Object.is_file`).
    file_pages: usize = 0,
    /// Pages a program's page tables map (a file's shared mapping): never
    /// dropped while they are, counted when one is looked for.
    mapped_skips: u64 = 0,
    filling: usize = 0,
    clean: usize = 0,
    dirty: usize = 0,
    writeback: usize = 0,
    failed: usize = 0,
    /// Pages read from objects, written back, and dropped to make room.
    reads: u64 = 0,
    writebacks: u64 = 0,
    evictions: u64 = 0,
    /// Pages written back by writers held at the hard threshold.
    throttled: u64 = 0,
    /// Flushes of objects.
    flushes: u64 = 0,
};

/// The cache, for an environment `Env` that has:
///
/// - `Held`, and `lock(*Env) Held` / `unlock(*Env, Held)`: the cache's lock;
/// - `wait(*Env)`: with the lock held, release it, sleep until `wake`, take it again;
/// - `wake(*Env)`: wake every waiter (a busy page is no longer busy);
/// - `kick(*Env)`: tell the write-back thread there is work beyond the background threshold;
/// - `noteDirty(*Env)`: the first page became dirty: the thread is to start counting time;
/// - `allocPage(*Env) ?u64`, `freePage(*Env, u64)`, `bytes(*Env, u64) *Page`;
/// - `allocEntry(*Env) ?*Entry`, `freeEntry(*Env, *Entry)`;
/// - `freeMemory(*Env) usize`: free pages in the machine;
/// - `now(*Env) u64`: the clock `Limits` counts in;
/// - `share(*Env, u64) bool`: one more owner of a page, for a page-table
///   entry that maps it (false: as many as can be counted); the entry's
///   owner gives it up without the cache (an unmapped page is released,
///   so `freePage` lets go of the cache's own claim only);
/// - `isMapped(*Env, u64) bool`: whether a page has owners besides the
///   cache, that is, is mapped: such a page is never dropped.
///
/// The functions that wait for something (`wait`) are only called by an
/// operation that cannot go on without it; a single-threaded user never
/// meets a busy page and so never waits.
pub fn Cache(comptime Env: type) type {
    return struct {
        env: Env,
        buckets: []?*Entry,
        limits: Limits,
        counts: Counts = .{},
        /// Clean pages, least recently used first.
        lru: List("in_lru") = .{},
        /// Dirty pages of every object, the first dirtied first.
        dirty_list: List("in_dirty") = .{},
        /// Dirtyings so far: what `sync` tells older pages from newer by.
        seq: u64 = 0,
        /// Pages filling or being written back of objects that writers do
        /// not write back (`Object.by_writers`): what a writer making room
        /// must not wait for, since finishing them may need a lock it holds.
        not_by_writers_busy: usize = 0,

        const Self = @This();
        const Held = Env.Held;

        pub fn init(env: Env, buckets: []?*Entry, limits: Limits) Self {
            @memset(buckets, null);
            return .{ .env = env, .buckets = buckets, .limits = limits };
        }

        // ---- The index ----

        fn bucketOf(c: *const Self, o: *const Object, index: u64) usize {
            // A multiplicative mix of the two (a general hash's frame is
            // kilobytes in a debug build; this is on every page's path).
            var h: u64 = (@as(u64, @intFromPtr(o)) >> 4) *% 0x9E37_79B9_7F4A_7C15;
            h ^= index *% 0xC2B2_AE3D_27D4_EB4F;
            h ^= h >> 29;
            return @intCast(h % c.buckets.len);
        }

        /// The entry for `o`'s page `index`, or null. With the lock held.
        pub fn find(c: *const Self, o: *const Object, index: u64) ?*Entry {
            var it = c.buckets[c.bucketOf(o, index)];
            while (it) |e| : (it = e.hash_next) {
                if (e.object == o and e.index == index) return e;
            }
            return null;
        }

        fn link(c: *Self, e: *Entry) void {
            const b = &c.buckets[c.bucketOf(e.object, e.index)];
            e.hash_next = b.*;
            b.* = e;
            e.object.entries.append(e);
            c.counts.pages += 1;
            if (e.object.is_file) c.counts.file_pages += 1;
            c.enter(e, e.state);
        }

        /// Take `e` out of every list; it must not be busy. Its page and
        /// entry are then the caller's to free.
        fn unlink(c: *Self, e: *Entry) void {
            c.leave(e, e.state);
            const b = &c.buckets[c.bucketOf(e.object, e.index)];
            if (b.* == e) {
                b.* = e.hash_next;
            } else {
                var it = b.*;
                while (it) |x| : (it = x.hash_next) {
                    if (x.hash_next == e) {
                        x.hash_next = e.hash_next;
                        break;
                    }
                }
            }
            e.hash_next = null;
            e.object.entries.remove(e);
            c.counts.pages -= 1;
            if (e.object.is_file) c.counts.file_pages -= 1;
        }

        fn free(c: *Self, e: *Entry) void {
            c.env.freePage(e.page);
            c.env.freeEntry(e);
        }

        // ---- States and what is counted for them ----

        fn enter(c: *Self, e: *Entry, s: State) void {
            if ((s == .filling or s == .writeback) and !e.object.by_writers) c.not_by_writers_busy += 1;
            switch (s) {
                .filling => c.counts.filling += 1,
                .clean => {
                    c.counts.clean += 1;
                    c.lru.append(e);
                },
                .dirty => {
                    c.counts.dirty += 1;
                    c.dirty_list.append(e);
                    e.object.dirty_list.append(e);
                },
                .writeback => {
                    c.counts.writeback += 1;
                    e.object.writeback += 1;
                },
                .failed => {
                    c.counts.failed += 1;
                    e.object.failed += 1;
                },
            }
        }

        fn leave(c: *Self, e: *Entry, s: State) void {
            if ((s == .filling or s == .writeback) and !e.object.by_writers) c.not_by_writers_busy -= 1;
            switch (s) {
                .filling => c.counts.filling -= 1,
                .clean => {
                    c.counts.clean -= 1;
                    c.lru.remove(e);
                },
                .dirty => {
                    c.counts.dirty -= 1;
                    c.dirty_list.remove(e);
                    e.object.dirty_list.remove(e);
                },
                .writeback => {
                    c.counts.writeback -= 1;
                    e.object.writeback -= 1;
                },
                .failed => {
                    c.counts.failed -= 1;
                    e.object.failed -= 1;
                },
            }
        }

        fn setState(c: *Self, e: *Entry, s: State) void {
            c.leave(e, e.state);
            e.state = s;
            c.enter(e, s);
        }

        /// `e` becomes dirty now (from clean, filling or failed).
        fn makeDirty(c: *Self, e: *Entry) void {
            c.seq += 1;
            e.seq = c.seq;
            e.dirtied_at = c.env.now();
            const first = c.counts.dirty == 0;
            c.setState(e, .dirty);
            if (first) c.env.noteDirty();
        }

        /// The program has written into `e` (`whole`: all of the page that
        /// is inside the object).
        fn written(c: *Self, e: *Entry, whole: bool) void {
            switch (e.state) {
                .clean, .filling => c.makeDirty(e),
                .dirty => {}, // keeps its age, as on Linux
                .writeback => if (!e.redirtied) {
                    // What is being written may not have this; dirty again after.
                    c.seq += 1;
                    e.redirtied = true;
                    e.redirty_seq = c.seq;
                    e.redirty_at = c.env.now();
                },
                // Still failed unless nothing of what failed is left.
                .failed => if (whole) c.makeDirty(e),
            }
        }

        fn touch(c: *Self, e: *Entry) void {
            if (e.state == .clean) {
                c.lru.remove(e);
                c.lru.append(e);
            }
        }

        fn unpin(c: *Self, e: *Entry) void {
            std.debug.assert(e.pins != 0);
            e.pins -= 1;
            if (e.pins == 0) c.env.wake();
        }

        // ---- Thresholds ----

        /// Pages written and not yet on their way back or there: what the
        /// thresholds limit. Failed pages are not counted: no write-back
        /// would make them fewer.
        pub fn dirtyNow(c: *const Self) usize {
            return c.counts.dirty + c.counts.writeback;
        }

        fn dirtyable(c: *Self) usize {
            return c.env.freeMemory() + c.counts.pages;
        }

        pub fn backgroundLimit(c: *Self) usize {
            return c.limits.background_pages orelse c.dirtyable() * c.limits.background_percent / 100;
        }

        pub fn hardLimit(c: *Self) usize {
            return c.limits.hard_pages orelse c.dirtyable() * c.limits.hard_percent / 100;
        }

        // ---- Making room ----

        /// Drop the least recently used clean page nobody holds. False if
        /// there is none.
        fn evictOne(c: *Self) bool {
            var it = c.lru.head;
            while (it) |e| : (it = List("in_lru").next(e)) {
                if (!c.droppable(e)) continue;
                c.unlink(e);
                c.free(e);
                c.counts.evictions += 1;
                return true;
            }
            return false;
        }

        /// Whether the clean page `e` may be dropped: nobody copies from or
        /// into it, and no page table maps it. A mapped page dropped would
        /// leave the mapping with a copy the cache no longer knows: the
        /// next fault would read the object into another, and `read`,
        /// `write` and the mapping would part ways.
        fn droppable(c: *Self, e: *const Entry) bool {
            if (e.pins != 0) return false;
            if (c.env.isMapped(e.page)) {
                c.counts.mapped_skips += 1;
                return false;
            }
            return true;
        }

        /// The oldest dirty page a writer that is not its object's may
        /// write back (`Object.by_writers`), or null.
        fn oldestByWriters(c: *Self) ?*Entry {
            var it = c.dirty_list.head;
            while (it) |e| : (it = List("in_dirty").next(e)) {
                if (e.object.by_writers) return e;
            }
            return null;
        }

        fn short(c: *Self) bool {
            return c.counts.pages >= c.limits.max_pages or c.env.freeMemory() < c.limits.low_free;
        }

        /// Room for one more page: clean pages dropped while the cache is
        /// full or the machine short of memory; when the cache is full of
        /// pages that cannot be dropped, the oldest dirty one written back
        /// first, or a busy one waited for. `error.OutOfMemory` if nothing
        /// can be done.
        fn makeRoom(c: *Self, held: Held) Error!void {
            var tries: usize = 0;
            while (c.short()) : (tries += 1) {
                if (c.evictOne()) continue;
                // Short of memory, and nothing to give: let the allocation try.
                if (c.counts.pages < c.limits.max_pages) return;
                if (tries > 4 * c.limits.max_pages + 64) return error.OutOfMemory;
                if (c.oldestByWriters()) |e| {
                    c.writeOne(held, e) catch {}; // failed: one page fewer to try
                    continue;
                }
                // Waited for only if what keeps it busy cannot need a
                // lock this writer holds (`Object.by_writers`).
                if (c.busyByWriters() or c.anyPinned()) {
                    c.env.wait();
                    continue;
                }
                return error.OutOfMemory; // all failed, or mapped, or files' own
            }
        }

        /// Whether a page of an object writers may write back is being
        /// read or written back.
        fn busyByWriters(c: *const Self) bool {
            return c.counts.filling + c.counts.writeback > c.not_by_writers_busy;
        }

        fn anyPinned(c: *const Self) bool {
            var it = c.lru.head;
            while (it) |e| : (it = List("in_lru").next(e)) if (e.pins != 0 and e.object.by_writers) return true;
            return false;
        }

        /// The page `index` of `o`, pinned, with the lock held. A page not
        /// in the cache is read from the object (the lock released
        /// meanwhile) unless `whole`: then it is handed out `fresh`, still
        /// `filling`, for the caller to fill and `finishFill`.
        fn getPage(c: *Self, held: Held, o: *Object, index: u64, whole: bool) Error!struct { e: *Entry, fresh: bool } {
            while (true) {
                if (c.find(o, index)) |e| {
                    if (e.state == .filling) {
                        c.env.wait();
                        continue;
                    }
                    c.touch(e);
                    e.pins += 1;
                    return .{ .e = e, .fresh = false };
                }
                try c.makeRoom(held);
                if (c.find(o, index) != null) continue; // made meanwhile
                const page = c.env.allocPage() orelse {
                    if (c.evictOne()) continue;
                    return error.OutOfMemory;
                };
                const e = c.env.allocEntry() orelse {
                    c.env.freePage(page);
                    return error.OutOfMemory;
                };
                e.* = .{ .object = o, .index = index, .page = page, .state = .filling, .pins = 1 };
                c.link(e);
                if (whole) return .{ .e = e, .fresh = true };
                c.env.unlock(held);
                const r = o.backing.ops.read_page(o.backing.ctx, index, c.env.bytes(page));
                _ = c.env.lock();
                if (r) |_| {
                    c.counts.reads += 1;
                    c.setState(e, .clean);
                    c.env.wake();
                    return .{ .e = e, .fresh = false };
                } else |err| {
                    e.pins = 0;
                    c.unlink(e);
                    c.free(e);
                    c.env.wake();
                    return err;
                }
            }
        }

        // ---- Write-back ----

        /// Write `e` (dirty) back, the lock released meanwhile; it is clean
        /// after, or dirty again if it was written meanwhile, or failed.
        fn writeOne(c: *Self, held: Held, e: *Entry) IoError!void {
            std.debug.assert(e.state == .dirty);
            const o = e.object;
            const write_page = o.backing.ops.write_page orelse unreachable; // never dirty
            c.setState(e, .writeback);
            e.redirtied = false;
            c.env.unlock(held);
            const r = write_page(o.backing.ctx, e.index, c.env.bytes(e.page));
            _ = c.env.lock();
            c.counts.writebacks += 1;
            if (r) |_| {
                o.needs_flush = true;
                if (e.redirtied) {
                    c.leave(e, .writeback);
                    e.state = .dirty;
                    e.seq = e.redirty_seq;
                    e.dirtied_at = e.redirty_at;
                    c.enter(e, .dirty);
                } else c.setState(e, .clean);
            } else |_| {
                // Its data stays, and so does the error: never made clean.
                c.setState(e, .failed);
                o.errors += 1;
                o.volume.writeback_errors += 1;
            }
            e.redirtied = false;
            c.env.wake();
            return r;
        }

        /// Write back what is due: pages dirty for longer than
        /// `expire_ticks`, then the oldest ones while there are more than
        /// the background threshold. What the write-back thread does each
        /// period; returns the pages written.
        pub fn writebackPass(c: *Self) usize {
            const held = c.env.lock();
            defer c.env.unlock(held);
            var n: usize = 0;
            const now = c.env.now();
            // Bounded: pages written again meanwhile come back to the list.
            const most = 2 * (c.counts.dirty + c.counts.writeback) + 16;
            while (c.dirty_list.head) |e| {
                if (n >= most or e.dirtied_at +| c.limits.expire_ticks > now) break;
                c.writeOne(held, e) catch {};
                n += 1;
            }
            while (n < 2 * most and c.dirtyNow() > c.backgroundLimit()) {
                const e = c.dirty_list.head orelse break;
                c.writeOne(held, e) catch {};
                n += 1;
            }
            return n;
        }

        /// A writer held back at the hard threshold writes back the oldest
        /// dirty pages itself until the dirty pages are below it again;
        /// above the background threshold the write-back thread is told.
        fn balance(c: *Self, held: Held) void {
            var tries: usize = 0;
            while (c.dirtyNow() > c.hardLimit() and tries < 4096) : (tries += 1) {
                // Not a file's page (`Object.by_writers`): those are the
                // write-back thread's, and so is waiting for them.
                if (c.oldestByWriters()) |e| {
                    c.writeOne(held, e) catch {};
                    c.counts.throttled += 1;
                } else if (c.busyByWriters()) {
                    c.env.wait();
                } else break;
            }
            if (c.dirtyNow() > c.backgroundLimit()) c.env.kick();
        }

        // ---- What the cache's users call ----

        /// Read the bytes of `o` from `offset` into `buf`, as far as the
        /// object goes; returns how many. An error after some bytes were
        /// read returns those.
        pub fn read(c: *Self, o: *Object, offset: u64, buf: []u8) Error!usize {
            const size = o.size();
            if (offset >= size) return 0;
            const n: usize = @intCast(@min(buf.len, size - offset));
            var done: usize = 0;
            while (done < n) {
                const pos = offset + done;
                const at: usize = @intCast(pos % PAGE_SIZE);
                const len = @min(PAGE_SIZE - at, n - done);
                const held = c.env.lock();
                const got = c.getPage(held, o, pos / PAGE_SIZE, false) catch |e| {
                    c.env.unlock(held);
                    return if (done != 0) done else e;
                };
                c.env.unlock(held);
                @memcpy(buf[done..][0..len], c.env.bytes(got.e.page)[at..][0..len]);
                const again = c.env.lock();
                c.unpin(got.e);
                c.env.unlock(again);
                done += len;
            }
            return n;
        }

        /// `read` of bytes within one page of `o`, only if that page is in
        /// the cache and not being read in: true if `buf` was filled, false
        /// (nothing done) if the device would have to be read, or `buf`
        /// crosses a page. Never waits: for a caller deep on a kernel stack
        /// that has the device read elsewhere when this says no
        /// (`fs/myfsfs.zig`).
        pub fn readCached(c: *Self, o: *Object, offset: u64, buf: []u8) bool {
            const at: usize = @intCast(offset % PAGE_SIZE);
            if (at + buf.len > PAGE_SIZE or offset + buf.len > o.size()) return false;
            const held = c.env.lock();
            const e = c.find(o, offset / PAGE_SIZE) orelse {
                c.env.unlock(held);
                return false;
            };
            if (e.state == .filling) {
                c.env.unlock(held);
                return false;
            }
            c.touch(e);
            e.pins += 1;
            c.env.unlock(held);
            @memcpy(buf, c.env.bytes(e.page)[at..][0..buf.len]);
            const again = c.env.lock();
            c.unpin(e);
            c.env.unlock(again);
            return true;
        }

        /// Write `data` to `o` from `offset`, all of it inside the object
        /// (`error.OutOfRange` otherwise: the cache does not make objects
        /// grow; a filesystem sets the new size first). The pages are
        /// dirty after, to be written back later. An error after some
        /// bytes were written returns those.
        pub fn write(c: *Self, o: *Object, offset: u64, data: []const u8) Error!usize {
            if (o.backing.ops.write_page == null) return error.ReadOnly;
            const size = o.size();
            if (offset > size or data.len > size - offset) return error.OutOfRange;
            var done: usize = 0;
            while (done < data.len) {
                const pos = offset + done;
                const index = pos / PAGE_SIZE;
                const at: usize = @intCast(pos % PAGE_SIZE);
                const len = @min(PAGE_SIZE - at, data.len - done);
                // All of the page that is inside the object.
                const whole = at == 0 and (len == PAGE_SIZE or pos + len == size);
                const held = c.env.lock();
                c.balance(held);
                const got = c.getPage(held, o, index, whole) catch |e| {
                    c.env.unlock(held);
                    return if (done != 0) done else e;
                };
                c.env.unlock(held);
                const bytes = c.env.bytes(got.e.page);
                if (got.fresh) @memset(bytes[len..], 0);
                @memcpy(bytes[at..][0..len], data[done..][0..len]);
                const again = c.env.lock();
                c.written(got.e, whole);
                c.unpin(got.e);
                if (c.dirtyNow() > c.backgroundLimit()) c.env.kick();
                c.env.unlock(again);
                done += len;
            }
            return data.len;
        }

        // ---- A file's pages mapped by programs (`filemap.zig`) ----

        pub const MapError = error{ PastEnd, OutOfMemory };

        /// The page `index` of `o` for a page-table entry to map, with one
        /// more owner taken for the entry (`Env.share`); with `write` it is
        /// dirty from now on (the entry will let the program write it).
        /// Null if the page is not in the cache or is being read in: the
        /// caller has it read (`fill`, which may sleep) and asks again.
        /// `PastEnd` for a page wholly past the object's end. Never waits:
        /// for a page fault, under its address-space lock.
        pub fn mapPage(c: *Self, o: *Object, index: u64, writing: bool) MapError!?u64 {
            const held = c.env.lock();
            defer c.env.unlock(held);
            if (index >= pagesIn(o.size())) return error.PastEnd;
            const e = c.find(o, index) orelse return null;
            if (e.state == .filling) return null;
            if (!c.env.share(e.page)) return error.OutOfMemory;
            c.touch(e);
            if (writing) c.mappedWrite(e);
            return e.page;
        }

        /// A page-table entry that maps page `index` of `o` as `page`, read
        /// only until now, is to let the program write: the page is dirty
        /// from now on. `PastEnd` if it is wholly past the object's end now
        /// (cut short meanwhile), or not the cache's page there any more.
        /// Never waits.
        pub fn markMappedWrite(c: *Self, o: *Object, index: u64, page: u64) error{PastEnd}!void {
            const held = c.env.lock();
            defer c.env.unlock(held);
            if (index >= pagesIn(o.size())) return error.PastEnd;
            const e = c.find(o, index) orelse return error.PastEnd;
            if (e.page != page or e.state == .filling) return error.PastEnd;
            c.mappedWrite(e);
        }

        fn mappedWrite(c: *Self, e: *Entry) void {
            c.written(e, false);
            if (c.dirtyNow() > c.backgroundLimit()) c.env.kick();
        }

        /// Have page `index` of `o` in the cache: read from the object if it
        /// is not there (the lock let go meanwhile). For a page fault that
        /// found it missing (`mapPage`), without its address-space lock.
        pub fn fill(c: *Self, o: *Object, index: u64) Error!void {
            const held = c.env.lock();
            defer c.env.unlock(held);
            const got = try c.getPage(held, o, index, false);
            c.unpin(got.e);
        }

        /// The most pages one `copyIn` pins.
        pub const MAX_PINNED = 17;
        pub const Pinned = struct { entries: [MAX_PINNED]*Entry = undefined, n: usize = 0 };

        /// Copy `data` into the pages of `o` from `offset` (a page not in
        /// the cache read first, unless `data` covers it whole), leaving
        /// each in the state it was in (a new one clean): what a filesystem
        /// does just before it writes the same bytes to the object itself
        /// (`write` of a file that has mappings), so that the two agree
        /// once it has. The pages stay pinned in `out`, so none is dropped
        /// and read again from the object in between, until `unpinAll`,
        /// which the caller calls after its write, also when this fails
        /// part way. At most `MAX_PINNED - 1` pages' worth of `data`.
        pub fn copyIn(c: *Self, o: *Object, offset: u64, data: []const u8, out: *Pinned) Error!void {
            std.debug.assert(data.len <= (MAX_PINNED - 1) * PAGE_SIZE);
            var done: usize = 0;
            while (done < data.len) {
                const pos = offset + done;
                const at: usize = @intCast(pos % PAGE_SIZE);
                const len = @min(PAGE_SIZE - at, data.len - done);
                const held = c.env.lock();
                const got = c.getPage(held, o, pos / PAGE_SIZE, at == 0 and len == PAGE_SIZE) catch |e| {
                    c.env.unlock(held);
                    return e;
                };
                c.env.unlock(held);
                @memcpy(c.env.bytes(got.e.page)[at..][0..len], data[done..][0..len]);
                if (got.fresh) {
                    const again = c.env.lock();
                    c.setState(got.e, .clean);
                    c.env.wake();
                    c.env.unlock(again);
                }
                out.entries[out.n] = got.e;
                out.n += 1;
                done += len;
            }
        }

        /// Let go of the pages `copyIn` pinned.
        pub fn unpinAll(c: *Self, p: *Pinned) void {
            const held = c.env.lock();
            defer c.env.unlock(held);
            for (p.entries[0..p.n]) |e| c.unpin(e);
            p.n = 0;
        }

        /// Zero the page of `o` that holds byte `from`, from there to its
        /// end, if the cache has it: an object grown from `from` reads as
        /// zeroes past its old end, whatever a mapping wrote there while it
        /// was past the end (as Linux zeroes it). A page being read in
        /// reads the zeroes from the object itself.
        pub fn zeroTail(c: *Self, o: *Object, from: u64) void {
            const at: usize = @intCast(from % PAGE_SIZE);
            if (at == 0) return;
            const held = c.env.lock();
            defer c.env.unlock(held);
            const e = c.find(o, from / PAGE_SIZE) orelse return;
            if (e.state == .filling) return;
            @memset(c.env.bytes(e.page)[at..], 0);
        }

        fn pagesIn(size: u64) u64 {
            return std.math.divCeil(u64, size, PAGE_SIZE) catch unreachable;
        }

        /// What `fsync` is: write back every page of `o` dirtied before
        /// this began, wait for those on their way, flush the object, and
        /// only then return; `error.Io` if any of that failed or the object
        /// has a sticky error (a page that failed before, a flush that
        /// failed), however often it is asked.
        pub fn sync(c: *Self, o: *Object) Error!void {
            var held = c.env.lock();
            const start = c.seq;
            while (true) {
                var it = o.dirty_list.head;
                const due = while (it) |e| : (it = List("in_object_dirty").next(e)) {
                    if (e.seq <= start) break e;
                } else null;
                if (due) |e| {
                    c.writeOne(held, e) catch {};
                    continue;
                }
                if (o.writeback != 0) {
                    c.env.wait();
                    continue;
                }
                break;
            }
            const flush = o.needs_flush;
            o.needs_flush = false;
            c.env.unlock(held);
            if (flush) {
                if (o.backing.ops.flush) |f| {
                    const r = f(o.backing.ctx);
                    held = c.env.lock();
                    c.counts.flushes += 1;
                    if (r) |_| {} else |_| {
                        o.flush_failed = true;
                        o.needs_flush = true; // tried again by the next one
                        o.volume.flush_errors += 1;
                    }
                    c.env.unlock(held);
                }
            }
            held = c.env.lock();
            defer c.env.unlock(held);
            if (o.hasError()) return error.Io;
        }

        /// Make `o` `size` bytes long in the cache: its pages past the end
        /// go (dirty and failed ones too: they are no longer part of it),
        /// the end of its last page reads as zeroes, and its sticky error
        /// goes (failed pages left inside become dirty again, to be tried
        /// once more). The object itself is the caller's to shorten. Waits
        /// for the pages that go to be no longer busy.
        pub fn truncate(c: *Self, o: *Object, size: u64) void {
            const held = c.env.lock();
            defer c.env.unlock(held);
            const keep = std.math.divCeil(u64, size, PAGE_SIZE) catch unreachable;
            const tail: usize = @intCast(size % PAGE_SIZE);
            c.waitIdle(o, if (tail != 0) keep - 1 else keep);
            var it = o.entries.head;
            while (it) |e| {
                it = List("in_object").next(e);
                if (e.index >= keep) {
                    c.unlink(e);
                    c.free(e);
                } else if (e.state == .failed) {
                    c.makeDirty(e);
                }
            }
            if (tail != 0) {
                if (c.find(o, keep - 1)) |e| @memset(c.env.bytes(e.page)[tail..], 0);
            }
            o.flush_failed = false;
        }

        /// Wait until no page of `o` from `first` on is busy.
        fn waitIdle(c: *Self, o: *Object, first: u64) void {
            while (true) {
                var it = o.entries.head;
                const busy = while (it) |e| : (it = List("in_object").next(e)) {
                    if (e.index >= first and e.busy()) break true;
                } else false;
                if (!busy) return;
                c.env.wait();
            }
        }

        /// Throw away every page of `o`, dirty and failed ones too, with
        /// nothing written: the object is going away (or a test is done
        /// with it). Its error goes too.
        pub fn discard(c: *Self, o: *Object) void {
            c.truncate(o, 0);
            const held = c.env.lock();
            defer c.env.unlock(held);
            o.needs_flush = false;
        }

        /// Drop every clean page nobody holds (Linux's `drop_caches`);
        /// returns how many.
        pub fn dropClean(c: *Self) usize {
            const held = c.env.lock();
            defer c.env.unlock(held);
            var n: usize = 0;
            var it = c.lru.head;
            while (it) |e| {
                it = List("in_lru").next(e);
                if (!c.droppable(e)) continue;
                c.unlink(e);
                c.free(e);
                n += 1;
            }
            return n;
        }

        /// Drop clean pages while the machine has fewer than `low_free`
        /// free (what the write-back thread does after a pass).
        pub fn trim(c: *Self) usize {
            const held = c.env.lock();
            defer c.env.unlock(held);
            var n: usize = 0;
            while (c.env.freeMemory() < c.limits.low_free and c.evictOne()) n += 1;
            return n;
        }

        /// The counts, read under the lock.
        pub fn stats(c: *Self) Counts {
            const held = c.env.lock();
            defer c.env.unlock(held);
            return c.counts;
        }

        /// The state of `o`'s page `index`, or null if it is not cached.
        pub fn stateOf(c: *Self, o: *const Object, index: u64) ?State {
            const held = c.env.lock();
            defer c.env.unlock(held);
            return if (c.find(o, index)) |e| e.state else null;
        }

        // ---- Checking ----

        /// Walk every structure and compare it with the counts: every page
        /// in its bucket once, in its object's list, in the list its state
        /// puts it in and in no other; the counts per state and per object
        /// as walked. For tests: the caller holds the lock or is alone.
        pub fn consistent(c: *const Self) bool {
            var n: Counts = .{};
            for (c.buckets, 0..) |head, b| {
                var it = head;
                while (it) |e| : (it = e.hash_next) {
                    if (c.bucketOf(e.object, e.index) != b) return false;
                    n.pages += 1;
                    switch (e.state) {
                        .filling => n.filling += 1,
                        .clean => n.clean += 1,
                        .dirty => n.dirty += 1,
                        .writeback => n.writeback += 1,
                        .failed => n.failed += 1,
                    }
                    if (!inList("in_object", e.object.entries, e)) return false;
                    if ((e.state == .clean) != inList("in_lru", c.lru, e)) return false;
                    if ((e.state == .dirty) != inList("in_dirty", c.dirty_list, e)) return false;
                    if ((e.state == .dirty) != inList("in_object_dirty", e.object.dirty_list, e)) return false;
                }
            }
            return n.pages == c.counts.pages and n.filling == c.counts.filling and n.clean == c.counts.clean and
                n.dirty == c.counts.dirty and n.writeback == c.counts.writeback and n.failed == c.counts.failed and
                c.lru.len == n.clean and c.dirty_list.len == n.dirty;
        }

        fn inList(comptime field: []const u8, l: List(field), e: *const Entry) bool {
            var it = l.head;
            var seen: usize = 0;
            while (it) |x| : (it = List(field).next(x)) {
                seen += 1;
                if (seen > l.len) return false;
                if (x == e) return true;
            }
            return false;
        }

        /// The same for one object: its counts are those of its pages.
        pub fn objectConsistent(c: *const Self, o: *const Object) bool {
            _ = c;
            var wb: usize = 0;
            var failed: usize = 0;
            var dirty: usize = 0;
            var it = o.entries.head;
            var seen: usize = 0;
            while (it) |e| : (it = List("in_object").next(e)) {
                seen += 1;
                if (e.object != o) return false;
                switch (e.state) {
                    .writeback => wb += 1,
                    .failed => failed += 1,
                    .dirty => dirty += 1,
                    else => {},
                }
            }
            return seen == o.entries.len and wb == o.writeback and failed == o.failed and dirty == o.dirty_list.len;
        }
    };
}

/// A block device as a cached object: page `index` is the device's blocks
/// from `index * PAGE_SIZE / block_size`, and the last page of a device
/// whose size is not a whole number of pages has only the blocks there
/// are (the rest reads as zeroes and is never written). `Device` is the
/// block layer's `Device` (a parameter, so that this file imports nothing).
pub fn DeviceBacking(comptime Device: type) type {
    return struct {
        dev: *const Device,

        const DeviceBackingT = @This();

        /// Whether `dev`'s pages can be cached: blocks no larger than a page.
        pub fn fits(dev: *const Device) bool {
            return dev.block_size <= PAGE_SIZE and PAGE_SIZE % dev.block_size == 0 and dev.bytes() != null;
        }

        pub fn backing(d: *DeviceBackingT) Backing {
            return .{ .ctx = d, .ops = if (d.dev.ops.write != null) &ops else &read_only_ops };
        }

        const ops: Backing.Ops = .{ .read_page = readPage, .write_page = writePage, .flush = flush, .size = size };
        const read_only_ops: Backing.Ops = .{ .read_page = readPage, .flush = flush, .size = size };

        /// The blocks of page `index` that are on the device: the first, and
        /// how many (0 past the end).
        fn span(d: *const DeviceBackingT, index: u64) struct { lba: u64, count: u32 } {
            const per: u64 = PAGE_SIZE / d.dev.block_size;
            const lba = std.math.mul(u64, index, per) catch return .{ .lba = 0, .count = 0 };
            if (lba >= d.dev.blocks) return .{ .lba = lba, .count = 0 };
            return .{ .lba = lba, .count = @intCast(@min(per, d.dev.blocks - lba)) };
        }

        fn readPage(ctx: *anyopaque, index: u64, page: *Page) IoError!void {
            const d: *DeviceBackingT = @ptrCast(@alignCast(ctx));
            const s = d.span(index);
            const n = @as(usize, s.count) * d.dev.block_size;
            if (s.count != 0) try d.dev.read(s.lba, s.count, page[0..n]);
            @memset(page[n..], 0);
        }

        fn writePage(ctx: *anyopaque, index: u64, page: *const Page) IoError!void {
            const d: *DeviceBackingT = @ptrCast(@alignCast(ctx));
            const s = d.span(index);
            if (s.count == 0) return error.OutOfRange;
            return d.dev.write(s.lba, s.count, page[0 .. @as(usize, s.count) * d.dev.block_size]);
        }

        fn flush(ctx: *anyopaque) IoError!void {
            const d: *DeviceBackingT = @ptrCast(@alignCast(ctx));
            return d.dev.flush();
        }

        fn size(ctx: *anyopaque) u64 {
            const d: *DeviceBackingT = @ptrCast(@alignCast(ctx));
            return d.dev.bytes() orelse 0;
        }
    };
}
