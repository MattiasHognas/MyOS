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
//! make the dirty pages grow past it. A file's `write` (`copyInDirty`,
//! which a filesystem makes written with `markWritten` once it has set
//! the file's size: delayed allocation) waits there instead for the
//! write-back thread, as Linux's writers have since 3.2: a file's page
//! goes back through its filesystem, deeper than a stack under `write`
//! has room for (`balanceAny`). The pages of an object written and not
//! yet in it (dirty, being written back, failed) are counted
//! (`Object.unwritten`, and `Object.group` for a filesystem's room). `sync` writes back the pages of one
//! object that were dirtied before it began, waits for those already on
//! their way, and then flushes the object, so that when it returns
//! without an error everything written before it is on the medium.
//!
//! **Requests of many pages** (a `Run`), for an object whose backing reads
//! and writes several pages at once (`Backing.Ops.read_pages`: a block
//! device). A read that misses takes the missing pages from there on, as
//! far as it reads and the next page the cache has (at most
//! `MAX_READ_RUN`), `filling`, and reads them as one request; a write-back
//! takes the dirty page with its dirty neighbours (at most `MAX_RUN`),
//! `writeback`, and writes them as one. The request itself is done by the
//! environment's I/O threads (`Env.submit`; `perform` is what they call),
//! so a thread deep in a filesystem waits for a page's state, never for
//! the device on its own stack; `sync` and a write-back pass have up to
//! `BATCH_IN_FLIGHT` requests in flight and wait for them all. The
//! requests come from a pool of `RUNS`, the cache's own: a thread takes
//! one only when it is about to start it, and a thread with requests
//! done looks at them (and gives them back) before it waits for another,
//! so the pool never runs dry for good. A request that fails is tried
//! again a page at a time, so that a failure sticks to the pages that
//! failed and to no others (a read: the page the reader waits for).
//!
//! **Read-ahead** (`Readahead`, an object's when it has one: block
//! devices'), Linux's on-demand read-ahead as the guide: each read is told
//! to a table of streams; a read that carries on where one ended (the
//! second in a row) opens a window of pages beyond it, read as requests
//! that nobody waits for, and a read that reaches the window opens the
//! next, each larger (four times, then twice) up to `MAX_READ_RUN` pages
//! (128 KiB, Linux's default). A read elsewhere starts a stream and reads
//! nothing ahead; a window never goes past the object's end, and takes only
//! pages the cache does not have, `filling` until read, so nobody sees one
//! before it is whole; and a window that fails is dropped: its pages are
//! read again by whoever wants them, who sees that read's error, if any.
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
//! The hash chains have locks of their own (`Env.lockIndex`, a lock for a
//! group of them): who changes a chain holds both, and a read of a page
//! the cache has whole takes only its chain's, to find and pin it
//! (`Cache.pinCached`); an entry leaves its chain only while nobody has
//! it pinned, looked at under that lock. Such a read marks the page used
//! (`Entry.referenced`) instead of moving it in the clean list, and the
//! list gives a marked page a second chance when it looks for one to
//! drop (Linux's referenced bit). An object's pages are hashed in
//! aligned runs of `RUN_PAGES`, side by side under one lock, so a read
//! into user memory pins a run under it taken once (`Cache.pinRun`); an
//! object's read-ahead table is told under one of these locks too
//! (`Cache.lockAhead`), not the cache's.
//!
//! **Reads into user memory** (`Cache.readUser`) copy straight from the
//! pinned pages with the environment's copy that resolves no fault
//! (`Env.copyToUser`): no buffer of the kernel's between, as Linux's
//! `filemap_read` copies. A page of user memory that would fault stops
//! the read, and the caller moves that part its own way.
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
/// What is kept of a request between `Backing.Ops.start` and its end by
/// whoever makes it (a block device's driver: `block.device.Pending`,
/// the same eight words).
pub const Pending = extern struct { words: [8]u64 = @splat(0) };

/// A request started without waiting (`Backing.Ops.start`): how its end
/// is told, and room for whoever is below. The block layer's
/// `block.device.Ending`, the same words (so this file imports nothing).
pub const Ending = extern struct {
    /// Called once when the request has ended, perhaps in an interrupt
    /// handler: with 0 or an error's code (`errorOf`).
    done: *const fn (e: *Ending, code: u16) callconv(.c) void,
    driver: Pending = .{},
};

/// The error an `Ending` is told by its code (`block.device.codeOf`).
pub fn errorOf(code: u16) IoError!void {
    return switch (code) {
        0 => {},
        1 => error.OutOfRange,
        2 => error.BadBuffer,
        4 => error.ReadOnly,
        5 => error.NoDevice,
        else => error.Io,
    };
}

/// What a read into user memory did (`Cache.readUser`): `n` bytes read;
/// `stopped`: the copy stopped at byte `n`, at a page of user memory it
/// could not write without a fault, and the rest was not read.
pub const UserRead = struct { n: usize, stopped: bool = false };

/// What `Backing.Ops.unmap` did.
pub const Unmapped = enum { gone, referenced };

/// What an object's pages are of: a device or a file, and how they are
/// read, written and unmapped (`Ops`).
pub const Backing = struct {
    ctx: *anyopaque,
    ops: *const Ops,

    /// The functions of a backing, called without the cache's lock.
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
        /// Take the object's page `index` out of every page table that maps
        /// it, unless a program used it through one since this was last
        /// asked of it (then `.referenced`, and it stays mapped: its second
        /// chance). Called without the cache's lock, the page pinned, by a
        /// thread that may sleep. Null: its pages are in no page table
        /// this could find.
        unmap: ?*const fn (ctx: *anyopaque, index: u64) Unmapped = null,
        /// The object is being read in sequence (`Object.readahead`), and
        /// its pages `first .. first + n` are likely to be read next. For
        /// an object whose pages are filled one at a time from somewhere
        /// else (a file's, through its filesystem, from the device's
        /// blocks): it has that somewhere made ready (the blocks the pages
        /// lie in read ahead, wherever on the device they are:
        /// `Cache.prefetch`). Called without the cache's lock, by the
        /// reader; it should not wait for anything the reader could do
        /// without. Null: the cache reads the object's own pages ahead
        /// (an object read in runs).
        ahead: ?*const fn (ctx: *anyopaque, first: u64, n: u64) void = null,
        /// Start the request `read_pages` (or, with `write`, `write_pages`)
        /// would make and return without waiting for it: it is ended once,
        /// through `e.done`, wherever it ends (the driver's interrupt),
        /// and the thread that started it waits for nothing. The pages
        /// stay as they are until then. An error: not started (`done` not
        /// called), and the request is made the waiting way. Null: every
        /// request of the object waits (`Cache.performMany`).
        start: ?*const fn (ctx: *anyopaque, first: u64, pages: []const *const Page, write: bool, e: *Ending) IoError!void = null,
        /// Fill `pages` with the object's pages from `first` on, as one
        /// request (what is past the end reads as zeroes). Null: the
        /// object is read a page at a time, on the reader's own stack.
        /// An object that has it is read and written in runs (`Run`).
        read_pages: ?*const fn (ctx: *anyopaque, first: u64, pages: []const *Page) IoError!void = null,
        /// Write `pages` as the object's pages from `first` on, as one
        /// request. Null for an object read in runs only if it cannot be
        /// written.
        write_pages: ?*const fn (ctx: *anyopaque, first: u64, pages: []const *const Page) IoError!void = null,
        /// `write_pages`, and on the medium when it returns: Force Unit
        /// Access, this request alone (`Cache.syncDurable`). Null: the
        /// object's writes are made on the medium by a flush only.
        write_pages_fua: ?*const fn (ctx: *anyopaque, first: u64, pages: []const *const Page) IoError!void = null,
    };
};

// Requests of many pages, and read-ahead

/// The most pages one request writes: 512 KiB, an NVMe controller's usual
/// largest transfer (Linux's `max_sectors_kb` is held to the same).
pub const MAX_RUN = 128;
/// The most pages one write of an object written on the thread that
/// writes it back (`Object.runs_here`: a file's, into its filesystem)
/// takes: 128 KiB, a smaller frame below which the filesystem goes deep.
pub const MAX_RUN_HERE = 32;
/// The most pages one read asks for, and the largest read-ahead window:
/// 128 KiB, Linux's default `read_ahead_kb`.
pub const MAX_READ_RUN = 32;
/// Requests the cache has at once (waiting, in flight, or done and not
/// yet looked at by who waits for them): its pool. Linux's block layer
/// allows more per device (`nr_requests`, 64 and up); fewer is enough to
/// keep a disk busy.
pub const RUNS = 32;
/// Requests one `sync` or write-back pass has in flight at most.
pub const BATCH_IN_FLIGHT = 16;
/// The index's chains share a lock in groups: this many locks in all
/// (`Cache`, "The index").
pub const INDEX_LOCKS = 64;
/// The index hashes an object's pages in aligned runs of this many, whose
/// chains are side by side under one lock (`Cache.pinRun`): 64 KiB.
pub const RUN_PAGES = 16;

comptime {
    // `Cache.runs_free` and `Cache.Mask` have a bit for each.
    std.debug.assert(RUNS == 32 and MAX_RUN == 128);
}

/// One request: `n` pages of `object` from `first`, read (`filling`
/// until it is done) or written back (`writeback`), or a flush.
pub const Run = struct {
    object: *Object = undefined,
    first: u64 = 0,
    n: u32 = 0,
    kind: Kind = .read,
    /// Nobody waits for it (read-ahead): the cache takes it back once done.
    detached: bool = false,
    /// Done: its pages are in their new states.
    done: bool = false,
    /// A read: whether its first page was read (then it is clean, and
    /// pinned for the reader who waits). A write: whether all of it was
    /// written. A flush: whether it failed.
    result: IoError!void = {},
    /// In the list of the `sync` or pass that started it.
    batch_next: ?*Run = null,
    /// The environment's, for its queue.
    next: ?*Run = null,
    /// Started without waiting (`Backing.Ops.start`): how its end is told
    /// (`Cache.runEnded`), and the cache it is of.
    ending: Ending = .{ .done = undefined },
    owner: ?*anyopaque = null,
    /// It failed once started that way: made the waiting way now, which
    /// tries its pages one at a time.
    waiting_way: bool = false,
    /// A write with Force Unit Access (`Backing.Ops.write_pages_fua`): its
    /// pages are on the medium once it is done, and need no flush. Made
    /// the waiting way.
    fua: bool = false,

    /// What a request does: read pages, write them, or flush the device.
    pub const Kind = enum(u8) { read, write, flush };
};

/// Where an object is being read in sequence, and what has been read
/// ahead for it (Linux's on-demand read-ahead, `mm/readahead.c`, as the
/// guide). A table of streams, so that several files read at once on one
/// device (its blocks are the object's pages) are each seen as the
/// sequence they are. No lock of its own: one of the
/// cache's index locks, by its address (`Cache.lockAhead`).
pub const Readahead = struct {
    streams: [STREAMS]Stream = @splat(.{}),
    clock: u64 = 0,

    pub const STREAMS = 8;

    /// One sequence a reader is reading in: where it is and what was read
    /// ahead of it.
    pub const Stream = struct {
        /// The page after the last one read.
        next: u64 = 0,
        /// The pages read ahead end here (not included).
        ahead_end: u64 = 0,
        /// A read that reaches this page opens the next window: the first
        /// page of the last one.
        trigger: u64 = std.math.maxInt(u64),
        /// The last window's size in pages; 0 before the first.
        size: u64 = 0,
        /// When it was last read (`clock`); 0: not in use.
        used: u64 = 0,

        /// A window of `size` pages from `from`, as far as `end`.
        fn open(s: *Stream, from: u64, end: u64) ?Window {
            if (from >= end) {
                s.trigger = std.math.maxInt(u64);
                return null;
            }
            const n = @min(s.size, end - from);
            s.trigger = from;
            s.ahead_end = from + n;
            return .{ .first = from, .n = n };
        }
    };

    /// Pages `first .. first + n` to read ahead.
    pub const Window = struct { first: u64, n: u64 };

    /// A read of pages `first .. first + n` of an object `end` pages long:
    /// the pages to read ahead now, if any, at most `max`.
    pub fn access(ra: *Readahead, first: u64, n: u64, end: u64, max: u64) ?Window {
        if (n == 0 or first >= end or max == 0) return null;
        const last = first + n;
        ra.clock += 1;
        const s = ra.find(first, last) orelse {
            ra.oldest().* = .{ .next = last, .used = ra.clock };
            return null;
        };
        s.used = ra.clock;
        // A read of what was read already (another piece of the same page)
        // says nothing new.
        if (last <= s.next) return null;
        s.next = last;
        if (s.size == 0) {
            // The second read in a row: the first window, after it.
            s.size = initSize(n, max);
            return s.open(s.next, end);
        }
        if (last <= s.trigger) return null;
        s.size = nextSize(s.size, max);
        return s.open(@max(s.ahead_end, s.next), end);
    }

    /// The stream a read of `first .. last` carries on, if any: one it
    /// starts where the last read ended, overlaps the end of, or starts
    /// inside the window read ahead of.
    fn find(ra: *Readahead, first: u64, last: u64) ?*Stream {
        for (&ra.streams) |*s| {
            if (s.used == 0) continue;
            if (first <= s.next and last >= s.next) return s;
            if (first > s.next and first < s.ahead_end) return s;
        }
        return null;
    }

    fn oldest(ra: *Readahead) *Stream {
        var o = &ra.streams[0];
        for (&ra.streams) |*s| {
            if (s.used < o.used) o = s;
        }
        return o;
    }

    /// The first window: four times the read (to a power of two) while
    /// that is small, twice while it is middling, else the most.
    fn initSize(n: u64, max: u64) u64 {
        var s = std.math.ceilPowerOfTwo(u64, n) catch max;
        if (s <= max / 32) s *= 4 else if (s <= max / 4) s *= 2 else s = max;
        return @min(s, max);
    }

    /// The next window: four times the last while it is small, then twice.
    fn nextSize(cur: u64, max: u64) u64 {
        const s = if (cur < max / 16) 4 * cur else if (cur <= max / 2) 2 * cur else max;
        return @min(s, max);
    }
};

/// What is counted for the objects of one mount (or one device).
pub const Volume = struct {
    /// Write-backs that failed.
    writeback_errors: u64 = 0,
    /// Flushes that failed.
    flush_errors: u64 = 0,
};

/// Where a cached page is in its life (the file's top comment says each).
pub const State = enum(u8) { filling, clean, dirty, writeback, failed };

/// How many users have `e` pinned (changed atomically: `Entry.pins`).
fn pinsOf(e: *const Entry) u32 {
    return @atomicLoad(u32, &e.pins, .seq_cst);
}

/// A page of `o` became written-and-not-in-the-object (`more`) or stopped
/// being (`Object.unwritten`, `Object.group`).
fn countUnwritten(o: *Object, more: bool) void {
    if (more) {
        _ = o.unwritten.fetchAdd(1, .release);
        if (o.group) |g| _ = g.fetchAdd(1, .release);
    } else {
        _ = o.unwritten.fetchSub(1, .release);
        if (o.group) |g| _ = g.fetchSub(1, .release);
    }
}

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
    /// Users copying from or into it: it is not dropped meanwhile. Changed
    /// atomically: a read of cached pages pins under its chain's lock only
    /// (`Cache.pinCached`).
    pins: u32 = 0,
    /// Read since it was last looked at for dropping (`Cache.evictOne`):
    /// a read without the cache's lock marks it instead of moving it to
    /// the end of the clean list, and it is moved when it is looked at.
    referenced: bool = false,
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
        return @atomicLoad(u32, &e.pins, .seq_cst) != 0 or e.state == .filling or e.state == .writeback;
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
    /// Its requests of many pages (writes: `Backing.Ops.write_pages`) are
    /// made on the thread that starts them, never handed to the
    /// environment's I/O threads: a file's write-back goes through its
    /// filesystem, which reads the device's pages through those threads
    /// and would wait for them from one of them.
    runs_here: bool = false,
    /// Its pages, in no order.
    entries: List("in_object") = .{},
    /// Its dirty pages, the first dirtied first.
    dirty_list: List("in_object_dirty") = .{},
    /// Its pages in `writeback` and in `failed`.
    writeback: usize = 0,
    failed: usize = 0,
    /// Write-backs of it that failed, ever. Changed under the lock and
    /// read without it (`pagecache.errorCount`, at every `close`): a
    /// count that only grows, read as Linux reads its `errseq_t`.
    errors: u64 = 0,
    /// A flush of it failed since it was last truncated: what was written
    /// before may not be on the medium.
    flush_failed: bool = false,
    /// A page of it was written back since its last flush.
    needs_flush: bool = false,
    /// Its reads are watched for sequences, and pages read ahead (an
    /// object read in runs only: `Backing.Ops.read_pages`).
    readahead: ?*Readahead = null,
    /// Its pages written and not yet in the object: dirty, being written
    /// back, or failed. Changed under the cache's lock, read without it
    /// (a filesystem looking for objects to write back).
    unwritten: std.atomic.Value(usize) = .init(0),
    /// Where such pages are counted for a group of objects as well (a
    /// filesystem's: the room its volume keeps for them), or null.
    group: ?*std.atomic.Value(usize) = null,
    /// Where its pages in the cache are counted for a group of objects (a
    /// filesystem's files', for tests), or null: changed as they are
    /// linked and unlinked, so a page left behind by an object that has
    /// gone stays counted.
    pages_group: ?*std.atomic.Value(usize) = null,
    /// Pages of it asked of its backing: counted when the read is
    /// started (a reader's, read-ahead's), not when it ends, under the
    /// cache's lock. Unlike `Counts.reads`, which counts a read when it
    /// ends, whoever started it and on whatever object, this tells what
    /// a stretch of work asked of this object, even while requests
    /// started before it are still in flight (tests).
    asked: u64 = 0,
    /// Pages of it dropped to make room, ever (`Counts.evictions` counts
    /// every object's): what a test that reads again what it has cached
    /// counts of its own objects, under the cache's lock.
    evicted: u64 = 0,

    /// The object's size in bytes, as its backing says.
    pub fn size(o: *const Object) u64 {
        return o.backing.ops.size(o.backing.ctx);
    }

    /// Whether a `sync` of it would fail now whatever is written: the
    /// sticky error.
    pub fn hasError(o: *const Object) bool {
        return o.failed != 0 or o.flush_failed;
    }

    /// How many of its pages are in the cache.
    pub fn pages(o: *const Object) usize {
        return o.entries.len;
    }

    /// How many of its pages are dirty.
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
    /// Mapped pages taken out of the page tables and dropped, to make
    /// room (`unmapOne`); and those left for having been used.
    unmapped: u64 = 0,
    unmap_referenced: u64 = 0,
    /// Pages of a device's object taken past `max_pages`, the cache being
    /// full of files' pages that could not go (`makeRoom`).
    over_bound: u64 = 0,
    /// Requests started without being waited for, several in flight from
    /// one thread (`performMany`).
    started: u64 = 0,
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
    /// Requests of many pages (`Run`) started: reads (read-ahead's among
    /// them) and writes; and the pages read ahead.
    read_requests: u64 = 0,
    write_requests: u64 = 0,
    readahead_pages: u64 = 0,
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
///   cache, that is, is mapped: such a page is not dropped until it is
///   unmapped (`Backing.Ops.unmap`);
/// - for `readUser`, `copyToUser(*Env, addr: u64, bytes: []const u8) bool`:
///   copy to user memory without resolving a fault (false if one came;
///   some of it may have been written);
/// - optionally `submit(*Env, *Run) bool`, with the lock held: have the
///   request done by another thread, which calls `perform` with it (and
///   nothing else that could wait); false if there is none, and then the
///   caller does it itself, the lock let go meanwhile.
///
/// The functions that wait for something (`wait`) are only called by an
/// operation that cannot go on without it; a single-threaded user without
/// `submit` never meets a busy page and so never waits.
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
        /// A page fault waits for room that only the write-back thread can
        /// make (`fill`, `writebackPass`).
        starved: bool = false,
        /// Threads waiting, perhaps, for a page's pins to go (`pinWaitBegin`):
        /// while there are any, the last unpin of a page read without the
        /// cache's lock takes it to wake them (`unpinCached`).
        pin_waiters: std.atomic.Value(u32) = .init(0),
        /// The requests (`Run`), and which of them are free (a bit each).
        runs: [RUNS]Run = @splat(.{}),
        runs_free: u32 = std.math.maxInt(u32),

        const Self = @This();
        const Held = Env.Held;
        const IndexHeld = if (@hasDecl(Env, "IndexHeld")) Env.IndexHeld else void;
        /// Which pages of a request were read or written: a bit each.
        const Mask = u128;

        /// A cache with no pages, its hash table in `buckets`.
        pub fn init(env: Env, buckets: []?*Entry, limits: Limits) Self {
            std.debug.assert(std.math.isPowerOfTwo(buckets.len) and buckets.len >= RUN_PAGES);
            @memset(buckets, null);
            return .{ .env = env, .buckets = buckets, .limits = limits };
        }

        /// `init` into `c` where it is (the cache is kilobytes: not to be
        /// built in a frame and copied).
        pub fn initAt(c: *Self, env: Env, buckets: []?*Entry, limits: Limits) void {
            std.debug.assert(std.math.isPowerOfTwo(buckets.len) and buckets.len >= RUN_PAGES);
            @memset(buckets, null);
            c.* = .{ .env = env, .buckets = buckets, .limits = limits };
        }

        // The index
        //
        // The hash chains have locks of their own (`Env.lockIndex`, one per
        // group of chains), so that a read of cached pages finds and pins
        // its pages without the cache's lock (`pinCached`). Who changes a
        // chain holds both: the cache's lock, then the chain's. An entry
        // leaves its chain only while nobody has it pinned, which is
        // looked at under the chain's lock (`tryUnlink`), so a reader that
        // pinned an entry under that lock has it until it lets go.
        //
        // An object's pages are hashed in runs of `RUN_PAGES` (aligned):
        // the pages of one run have chains side by side, under one lock,
        // so a read finds and pins a run's pages under that lock taken
        // once (`pinRun`), as Linux's `filemap_get_read_batch` looks up a
        // batch of pages at once.

        fn bucketOf(c: *const Self, o: *const Object, index: u64) usize {
            // A multiplicative mix of the two (a general hash's frame is
            // kilobytes in a debug build; this is on every page's path).
            var h: u64 = (@as(u64, @intFromPtr(o)) >> 4) *% 0x9E37_79B9_7F4A_7C15;
            h ^= (index / RUN_PAGES) *% 0xC2B2_AE3D_27D4_EB4F;
            h ^= h >> 29;
            // (A power of two, at least a run's: `init`.)
            return @intCast(((h *% RUN_PAGES) | (index % RUN_PAGES)) & (c.buckets.len - 1));
        }

        fn lockChain(c: *Self, bucket: usize) IndexHeld {
            if (comptime @hasDecl(Env, "lockIndex")) return c.env.lockIndex(bucket / RUN_PAGES % INDEX_LOCKS);
            return {};
        }

        fn unlockChain(c: *Self, bucket: usize, h: IndexHeld) void {
            if (comptime @hasDecl(Env, "lockIndex")) c.env.unlockIndex(bucket / RUN_PAGES % INDEX_LOCKS, h);
        }

        fn findIn(c: *const Self, bucket: usize, o: *const Object, index: u64) ?*Entry {
            var it = c.buckets[bucket];
            while (it) |e| : (it = e.hash_next) {
                if (e.object == o and e.index == index) return e;
            }
            return null;
        }

        /// The entry for `o`'s page `index`, or null. With the lock held.
        pub fn find(c: *const Self, o: *const Object, index: u64) ?*Entry {
            return c.findIn(c.bucketOf(o, index), o, index);
        }

        fn link(c: *Self, e: *Entry) void {
            const bucket = c.bucketOf(e.object, e.index);
            {
                const h = c.lockChain(bucket);
                defer c.unlockChain(bucket, h);
                e.hash_next = c.buckets[bucket];
                c.buckets[bucket] = e;
            }
            e.object.entries.append(e);
            c.counts.pages += 1;
            if (e.object.is_file) c.counts.file_pages += 1;
            if (e.object.pages_group) |g| _ = g.fetchAdd(1, .monotonic);
            c.enter(e, e.state);
        }

        /// Take `e` out of every list, if nobody has it pinned (looked at
        /// under its chain's lock: a read of cached pages pins without the
        /// cache's lock); false if somebody has. Its page and entry are
        /// then the caller's to free.
        fn tryUnlink(c: *Self, e: *Entry) bool {
            const bucket = c.bucketOf(e.object, e.index);
            {
                const h = c.lockChain(bucket);
                defer c.unlockChain(bucket, h);
                if (@atomicLoad(u32, &e.pins, .seq_cst) != 0) return false;
                const b = &c.buckets[bucket];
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
            }
            c.leave(e, e.state);
            e.hash_next = null;
            e.object.entries.remove(e);
            c.counts.pages -= 1;
            if (e.object.is_file) c.counts.file_pages -= 1;
            if (e.object.pages_group) |g| _ = g.fetchSub(1, .monotonic);
            return true;
        }

        /// `tryUnlink` of an entry nobody can have pinned (filling: a read
        /// of cached pages never pins one).
        fn unlink(c: *Self, e: *Entry) void {
            if (!c.tryUnlink(e)) unreachable;
        }

        fn free(c: *Self, e: *Entry) void {
            c.env.freePage(e.page);
            c.env.freeEntry(e);
        }

        /// Pin `o`'s page `index` if the cache has it whole (not
        /// `filling`), taking only its chain's lock: null if it has not.
        /// It is marked used for the clean list (`Entry.referenced`), not
        /// moved there, which would need the cache's lock. `unpinCached`
        /// lets it go.
        fn pinCached(c: *Self, o: *const Object, index: u64) ?*Entry {
            var one: [1]*Entry = undefined;
            return if (c.pinRun(o, index, &one) == 1) one[0] else null;
        }

        /// `pinCached` of `o`'s pages from `first` on, as many as `out`
        /// has room for and the run of `first` goes (`RUN_PAGES`, aligned),
        /// up to the first the cache does not have whole: under the run's
        /// lock, taken once. Returns how many were pinned, in `out`.
        fn pinRun(c: *Self, o: *const Object, first: u64, out: []*Entry) usize {
            const n: usize = @intCast(@min(out.len, RUN_PAGES - first % RUN_PAGES));
            const bucket = c.bucketOf(o, first);
            const h = c.lockChain(bucket);
            defer c.unlockChain(bucket, h);
            for (0..n) |i| {
                // (The run's chains are side by side: `bucketOf`.)
                const e = c.findIn(bucket + i, o, first + i) orelse return i;
                if (@atomicLoad(State, &e.state, .acquire) == .filling) return i;
                _ = @atomicRmw(u32, &e.pins, .Add, 1, .seq_cst);
                if (!@atomicLoad(bool, &e.referenced, .monotonic)) @atomicStore(bool, &e.referenced, true, .monotonic);
                out[i] = e;
            }
            return n;
        }

        /// Whether the cache has `o`'s page `index` (whole, or being
        /// read in), looked at under its chain's lock alone.
        fn has(c: *Self, o: *const Object, index: u64) bool {
            const bucket = c.bucketOf(o, index);
            const h = c.lockChain(bucket);
            defer c.unlockChain(bucket, h);
            return c.findIn(bucket, o, index) != null;
        }

        /// A read-ahead table's lock: one of the index's, by the table's
        /// address (taken alone, as a chain's is by a read of cached pages).
        fn lockAhead(c: *Self, ra: *const Readahead) IndexHeld {
            return c.lockChain(aheadLock(ra));
        }

        fn unlockAhead(c: *Self, ra: *const Readahead, h: IndexHeld) void {
            c.unlockChain(aheadLock(ra), h);
        }

        fn aheadLock(ra: *const Readahead) usize {
            return @as(usize, @intCast(((@as(u64, @intFromPtr(ra)) >> 6) *% 0x9E37_79B9_7F4A_7C15) >> 58)) * RUN_PAGES;
        }

        /// Let go of a page `pinCached` pinned, without the cache's lock
        /// unless somebody waits for a page's pins to go (`pin_waiters`).
        fn unpinCached(c: *Self, e: *Entry) void {
            if (@atomicRmw(u32, &e.pins, .Sub, 1, .seq_cst) != 1) return;
            if (c.pin_waiters.load(.seq_cst) == 0) return;
            const held = c.env.lock();
            defer c.env.unlock(held);
            c.env.wake();
        }

        /// A wait that may be for a page's pins to go: counted, before the
        /// waiter looks (so that the `unpinCached` that ends it, which
        /// looks at the count after its pin is gone, wakes it).
        fn pinWaitBegin(c: *Self) void {
            _ = c.pin_waiters.fetchAdd(1, .seq_cst);
        }

        fn pinWaitEnd(c: *Self) void {
            _ = c.pin_waiters.fetchSub(1, .seq_cst);
        }

        // States and what is counted for them

        fn enter(c: *Self, e: *Entry, s: State) void {
            if ((s == .filling or s == .writeback) and !e.object.by_writers) c.not_by_writers_busy += 1;
            if (s == .dirty or s == .writeback or s == .failed) countUnwritten(e.object, true);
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
            if (s == .dirty or s == .writeback or s == .failed) countUnwritten(e.object, false);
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
            @atomicStore(State, &e.state, s, .release); // (read by `pinCached` without the lock)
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

        /// Let go of a pin taken with the cache's lock, which is held.
        fn unpin(c: *Self, e: *Entry) void {
            std.debug.assert(pinsOf(e) != 0);
            if (@atomicRmw(u32, &e.pins, .Sub, 1, .seq_cst) == 1) c.env.wake();
        }

        // Thresholds

        /// Pages written and not yet on their way back or there: what the
        /// thresholds limit. Failed pages are not counted: no write-back
        /// would make them fewer.
        pub fn dirtyNow(c: *const Self) usize {
            return c.counts.dirty + c.counts.writeback;
        }

        fn dirtyable(c: *Self) usize {
            return c.env.freeMemory() + c.counts.pages;
        }

        /// Dirty pages above which the write-back thread writes back at once
        /// (Linux's `dirty_background_ratio`).
        pub fn backgroundLimit(c: *Self) usize {
            return c.limits.background_pages orelse c.dirtyable() * c.limits.background_percent / 100;
        }

        /// Dirty pages above which a writer writes back itself before it goes
        /// on (Linux's `dirty_ratio`).
        pub fn hardLimit(c: *Self) usize {
            return c.limits.hard_pages orelse c.dirtyable() * c.limits.hard_percent / 100;
        }

        // Making room

        /// Drop the least recently used clean page nobody holds. False if
        /// there is none. One read since it was last looked at
        /// (`Entry.referenced`) goes to the end of the list instead, once.
        fn evictOne(c: *Self) bool {
            var looked: usize = 0;
            const most = c.lru.len;
            var it = c.lru.head;
            while (it) |e| {
                it = List("in_lru").next(e);
                if (@atomicLoad(bool, &e.referenced, .monotonic) and looked < most) {
                    looked += 1;
                    @atomicStore(bool, &e.referenced, false, .monotonic);
                    c.touch(e);
                    continue;
                }
                if (!c.droppable(e) or !c.tryUnlink(e)) continue;
                e.object.evicted += 1;
                c.free(e);
                c.counts.evictions += 1;
                return true;
            }
            return false;
        }

        /// Whether the clean page `e` may be dropped as it is: nobody copies
        /// from or into it, and no page table maps it (one that is mapped is
        /// taken out of the page tables first: `unmapOne`). A mapped page dropped would
        /// leave the mapping with a copy the cache no longer knows: the
        /// next fault would read the object into another, and `read`,
        /// `write` and the mapping would part ways.
        fn droppable(c: *Self, e: *const Entry) bool {
            if (pinsOf(e) != 0) return false;
            if (c.env.isMapped(e.page)) {
                c.counts.mapped_skips += 1;
                return false;
            }
            return true;
        }

        /// How many mapped pages one `unmapOne` asks about before it gives up.
        const UNMAP_TRIES = 32;

        /// Room made by a page that page tables map: the least recently
        /// used clean one whose object can find its mappings
        /// (`Backing.Ops.unmap`) is taken out of them, the lock let go
        /// meanwhile and the page pinned, and dropped. One that a program
        /// used since it was last asked about stays, as recently used: its
        /// second chance (the next round takes it, if it is not used
        /// again). So is one mapped again, or written, meanwhile. `.asked`
        /// if none was dropped but some were asked about (they are at the
        /// end of the list now, their marks taken off: another call goes
        /// on with the next, and comes round to them). What Linux does
        /// through its reverse map; here the object knows the processes
        /// that map it (`filemap.zig`).
        fn unmapOne(c: *Self, held: Held) enum { dropped, asked, none } {
            var asked: usize = 0;
            var it = c.lru.head;
            while (it) |e| {
                const unmap = e.object.backing.ops.unmap;
                if (unmap == null or pinsOf(e) != 0 or !c.env.isMapped(e.page)) {
                    it = List("in_lru").next(e);
                    continue;
                }
                if (asked == UNMAP_TRIES) return .asked;
                asked += 1;
                _ = @atomicRmw(u32, &e.pins, .Add, 1, .seq_cst);
                const o = e.object;
                c.env.unlock(held);
                const did = unmap.?(o.backing.ctx, e.index);
                _ = c.env.lock();
                c.unpin(e);
                if (did == .gone and e.state == .clean and !c.env.isMapped(e.page) and c.tryUnlink(e)) {
                    o.evicted += 1;
                    c.free(e);
                    c.counts.evictions += 1;
                    c.counts.unmapped += 1;
                    return .dropped;
                }
                if (did == .referenced) c.counts.unmap_referenced += 1;
                c.touch(e);
                // (The list changed while the lock was let go.)
                it = c.lru.head;
            }
            return if (asked != 0) .asked else .none;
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
        /// full or the machine short of memory, those that programs map
        /// last (`unmapOne`); when the cache is full of
        /// pages that cannot be dropped, the oldest dirty one written back
        /// first, or a busy one waited for. `error.OutOfMemory` if nothing
        /// can be done; but see the end, for an object that is not a file's.
        fn makeRoom(c: *Self, held: Held, o: *const Object) Error!void {
            // (It may wait for pins to go: `anyPinned`.)
            c.pinWaitBegin();
            defer c.pinWaitEnd();
            var tries: usize = 0;
            while (c.short()) : (tries += 1) {
                if (c.evictOne()) continue;
                // Then one that programs map, for a file's page only: a
                // device's page is wanted by a filesystem deep in a call
                // of its own, with its lock held; it goes past the bound
                // instead (below), and the next file's page makes the
                // room. (Bounded by `tries`, should programs use every
                // page again between two looks.)
                if (o.is_file and tries <= 4 * c.limits.max_pages + 64 and c.unmapOne(held) != .none) continue;
                // Short of memory, and nothing to give: let the allocation try.
                if (c.counts.pages < c.limits.max_pages) return;
                if (tries > 4 * c.limits.max_pages + 64) return error.OutOfMemory;
                if (c.oldestByWriters()) |e| {
                    _ = c.writeOne(held, e); // failed: one page fewer to try
                    continue;
                }
                // Waited for only if what keeps it busy cannot need a
                // lock this writer holds (`Object.by_writers`).
                if (c.busyByWriters() or c.anyPinned()) {
                    c.env.wait();
                    continue;
                }
                // What is left is failed, or mapped and in use, or files'
                // own and dirty. A filesystem's own blocks (a device's
                // object) are not refused for the files' pages: its reads
                // and writes would fail as if the disk had, and it cannot
                // wait for them (writing one back needs its lock). They
                // go past the bound by as much as the files hold, while
                // the machine has the memory; the files' pages go as they
                // are written back.
                if (!o.is_file and c.counts.pages - c.counts.file_pages < c.limits.max_pages and c.env.freeMemory() >= c.limits.low_free) {
                    c.counts.over_bound += 1;
                    return;
                }
                return error.OutOfMemory;
            }
        }

        /// Whether a page of an object writers may write back is being
        /// read or written back.
        fn busyByWriters(c: *const Self) bool {
            return c.counts.filling + c.counts.writeback > c.not_by_writers_busy;
        }

        fn anyPinned(c: *const Self) bool {
            var it = c.lru.head;
            while (it) |e| : (it = List("in_lru").next(e)) if (pinsOf(e) != 0 and e.object.by_writers) return true;
            return false;
        }

        /// The page `index` of `o`, pinned, with the lock held. A page not
        /// in the cache is read from the object (the lock released
        /// meanwhile) unless `whole`: then it is handed out fresh, still
        /// `filling` (`isFresh`: no page that was in the cache is), for the
        /// caller to fill and `finishFill`. (The entry alone is the answer,
        /// not a struct with a flag beside it: this is under every read of
        /// a filesystem's block, and its callers keep the answer in their
        /// frames.) An object
        /// read in runs has the missing pages from `index` read with it,
        /// as far as `want` pages (what the caller goes on to read).
        fn getPage(c: *Self, held: Held, o: *Object, index: u64, whole: bool, want: u64) Error!*Entry {
            // (Each of the three ways in a function of its own, none of
            // them `noinline`: a build that inlines nothing keeps only
            // this loop in the frame a run is read under, deep below a
            // filesystem's call; a release build makes one function of
            // them, as it was written before.)
            while (true) {
                if (c.find(o, index)) |e| return c.pinFound(e) orelse continue;
                if (!whole and o.backing.ops.read_pages != null) {
                    return try c.readRun(held, o, index, want) orelse continue;
                }
                return try c.makePage(held, o, index, whole) orelse continue;
            }
        }

        /// For `getPage`: `e`, which the cache has, pinned; null after a
        /// wait for one that is being read in (the caller looks again).
        fn pinFound(c: *Self, e: *Entry) ?*Entry {
            if (e.state == .filling) {
                c.env.wait();
                return null;
            }
            c.touch(e);
            _ = @atomicRmw(u32, &e.pins, .Add, 1, .seq_cst);
            return e;
        }

        /// For `getPage`: a page made for `index` of `o`, which the cache
        /// has not, pinned: handed out `filling` if `whole`, else read
        /// from the object, a page at a time. Null if the caller is to
        /// look again (room was made, and the lock let go meanwhile).
        fn makePage(c: *Self, held: Held, o: *Object, index: u64, whole: bool) Error!?*Entry {
            try c.makeRoom(held, o);
            if (c.find(o, index) != null) return null; // made meanwhile
            const page = c.env.allocPage() orelse {
                if (c.evictOne()) return null;
                return error.OutOfMemory;
            };
            const e = c.env.allocEntry() orelse {
                c.env.freePage(page);
                return error.OutOfMemory;
            };
            e.* = .{ .object = o, .index = index, .page = page, .state = .filling, .pins = 1 };
            c.link(e);
            if (whole) return e;
            try c.readMade(held, e);
            return e;
        }

        /// The page `e` made for it (`filling`, pinned once) read from its
        /// object, the lock let go meanwhile: clean after; on a failed
        /// read it is gone from the cache, freed.
        fn readMade(c: *Self, held: Held, e: *Entry) Error!void {
            const o = e.object;
            o.asked += 1;
            c.env.unlock(held);
            const r = o.backing.ops.read_page(o.backing.ctx, e.index, c.env.bytes(e.page));
            _ = c.env.lock();
            if (r) |_| {
                c.counts.reads += 1;
                c.setState(e, .clean);
                c.env.wake();
            } else |err| {
                @atomicStore(u32, &e.pins, 0, .seq_cst);
                c.unlink(e);
                c.free(e);
                c.env.wake();
                return err;
            }
        }

        /// Whether `e`, which `getPage` just gave (the lock still held), is
        /// a page it made for a caller that fills it whole.
        inline fn isFresh(e: *const Entry) bool {
            return e.state == .filling;
        }

        // Write-back

        /// Write `e` (dirty) back, the lock released meanwhile; it is clean
        /// after, or dirty again if it was written meanwhile, or failed.
        /// An object written in runs has `e`'s dirty neighbours written
        /// with it, as one request; if no request is free, this waits for
        /// one and writes nothing (`e` may be gone by then: the caller
        /// looks again). Returns the pages written back.
        fn writeOne(c: *Self, held: Held, e: *Entry) usize {
            if (e.object.backing.ops.write_pages == null) {
                c.writeSingle(held, e);
                return 1;
            }
            const run = c.takeRun() orelse {
                c.env.wait();
                return 0;
            };
            c.claimWrite(run, e);
            const n = run.n;
            c.startRun(held, run);
            while (!run.done) c.env.wait();
            c.releaseRun(run);
            return n;
        }

        /// `writeOne` of an object written a page at a time.
        fn writeSingle(c: *Self, held: Held, e: *Entry) void {
            std.debug.assert(e.state == .dirty);
            const o = e.object;
            const write_page = o.backing.ops.write_page orelse unreachable; // never dirty
            c.setState(e, .writeback);
            e.redirtied = false;
            c.env.unlock(held);
            const r = write_page(o.backing.ctx, e.index, c.env.bytes(e.page));
            _ = c.env.lock();
            c.counts.writebacks += 1;
            c.wroteBack(e, if (r) |_| true else |_| false, false);
            c.env.wake();
        }

        /// The write-back of `e` is over: it went well (`ok`) or not;
        /// `fua`: with Force Unit Access, on the medium already.
        fn wroteBack(c: *Self, e: *Entry, ok: bool, fua: bool) void {
            std.debug.assert(e.state == .writeback);
            const o = e.object;
            if (ok) {
                if (!fua) o.needs_flush = true;
                if (e.redirtied) {
                    c.leave(e, .writeback);
                    e.state = .dirty;
                    e.seq = e.redirty_seq;
                    e.dirtied_at = e.redirty_at;
                    c.enter(e, .dirty);
                } else c.setState(e, .clean);
            } else {
                // Its data stays, and so does the error: never made clean.
                c.setState(e, .failed);
                @atomicStore(u64, &o.errors, o.errors + 1, .release);
                o.volume.writeback_errors += 1;
            }
            e.redirtied = false;
        }

        // Requests of many pages (`Run`)

        /// A free request, or null.
        fn takeRun(c: *Self) ?*Run {
            if (c.runs_free == 0) return null;
            const i = @ctz(c.runs_free);
            c.runs_free &= ~(@as(@TypeOf(c.runs_free), 1) << @intCast(i));
            c.runs[i] = .{};
            return &c.runs[i];
        }

        /// A free request, waiting for one if there is none. Only by a
        /// thread with no request of its own that is done and not given
        /// back.
        fn takeRunWait(c: *Self) *Run {
            while (true) {
                if (c.takeRun()) |r| return r;
                c.env.wait();
            }
        }

        fn releaseRun(c: *Self, run: *Run) void {
            const i = (@intFromPtr(run) - @intFromPtr(&c.runs[0])) / @sizeOf(Run);
            const bit = @as(@TypeOf(c.runs_free), 1) << @intCast(i);
            std.debug.assert(c.runs_free & bit == 0);
            c.runs_free |= bit;
            c.env.wake(); // someone may wait for a request
        }

        /// Requests not free now: for tests.
        pub fn runsInUse(c: *const Self) usize {
            return RUNS - @popCount(c.runs_free);
        }

        /// Have `run` done: by the environment's threads, or here (the lock
        /// let go meanwhile) if it has none.
        fn startRun(c: *Self, held: Held, run: *Run) void {
            switch (run.kind) {
                .read => c.counts.read_requests += 1,
                .write => c.counts.write_requests += 1,
                .flush => {},
            }
            if (comptime @hasDecl(Env, "submit")) {
                if (!run.object.runs_here and c.env.submit(run)) return;
            }
            c.env.unlock(held);
            if (run.object.runs_here) c.performUpTo(MAX_RUN_HERE, run) else c.perform(run);
            _ = c.env.lock();
        }

        /// Do the I/O of `run` and put its pages in their new states: what
        /// the environment's I/O thread does with a request it was given,
        /// without the lock (taken here). Never waits for anything but the
        /// object and the lock, so every request started ends.
        pub fn perform(c: *Self, run: *Run) void {
            return c.performUpTo(MAX_RUN, run);
        }

        /// `perform` with room for `max` pages' addresses on the stack: a
        /// run of an object written on the thread that writes it back
        /// (`Object.runs_here`), with a filesystem deep below, has a
        /// smaller frame (`MAX_RUN_HERE`).
        fn performUpTo(c: *Self, comptime max: usize, run: *Run) void {
            std.debug.assert(run.n <= max);
            const o = run.object;
            // The pages are busy (`filling`, `writeback`) until this is
            // done, so they stay where they are.
            var pages: [max]*Page = undefined;
            if (run.kind != .flush) {
                const held = c.env.lock();
                for (pages[0..run.n], 0..) |*p, i| p.* = c.env.bytes(c.find(o, run.first + i).?.page);
                c.env.unlock(held);
            }
            var ok: Mask = 0;
            switch (run.kind) {
                .read => ok = readPages(run, pages[0..run.n]),
                .write => ok = writePages(run, pages[0..run.n]),
                .flush => if (o.backing.ops.flush) |f| {
                    run.result = f(o.backing.ctx);
                },
            }
            const held = c.env.lock();
            defer c.env.unlock(held);
            c.complete(run, ok);
        }

        /// The most requests one `performMany` is given at once.
        pub const MANY = 8;

        /// `perform` of several requests at once (none a flush), by one
        /// thread: each that its object can start without waiting for
        /// (`Backing.Ops.start`) is started and left: its object ends it
        /// (`runEnded`, from the driver's interrupt), and the thread waits
        /// for none of them. Those that could not be started, and those
        /// handed back after they failed (`Run.waiting_way`), are made
        /// the waiting way, here. `scratch` holds the pages' addresses
        /// while they are started: `MAX_RUN` for each request (the
        /// caller's: more than a stack has room for).
        pub fn performMany(c: *Self, runs: []const *Run, scratch: []*Page) void {
            std.debug.assert(runs.len <= MANY and scratch.len >= runs.len * MAX_RUN);
            {
                const held = c.env.lock();
                defer c.env.unlock(held);
                for (runs, 0..) |run, i| {
                    std.debug.assert(run.kind != .flush);
                    for (scratch[i * MAX_RUN ..][0..run.n], 0..) |*p, k| p.* = c.env.bytes(c.find(run.object, run.first + k).?.page);
                }
            }
            for (runs, 0..) |run, i| {
                const pages = scratch[i * MAX_RUN ..][0..run.n];
                const b = run.object.backing;
                if (!run.waiting_way and !run.fua) if (b.ops.start) |start| {
                    run.ending = .{ .done = runEnded };
                    run.owner = c;
                    // Counted first: once started, it may be over (and the
                    // request reused) before `start` returns.
                    {
                        const held = c.env.lock();
                        defer c.env.unlock(held);
                        c.counts.started += 1;
                    }
                    if (start(b.ctx, run.first, @ptrCast(pages), run.kind == .write, &run.ending)) |_| {
                        continue;
                    } else |_| {
                        const held = c.env.lock();
                        defer c.env.unlock(held);
                        c.counts.started -= 1;
                    }
                };
                // Not started, or it failed: the waiting way, which tries
                // the pages one by one where a request of many fails.
                const ok = if (run.kind == .read) readPages(run, pages) else writePages(run, pages);
                const held = c.env.lock();
                c.complete(run, ok);
                c.env.unlock(held);
            }
        }

        /// A request started without waiting has ended (`Ending.done`,
        /// perhaps in the driver's interrupt handler). Done: its pages in
        /// their new states, as `perform` would leave them. Failed: handed
        /// back to the environment's threads (`Env.submit`), which make it
        /// the waiting way, a page at a time where the whole fails, so
        /// that the error sticks to the pages that failed and no others;
        /// that may wait, which an interrupt handler may not.
        fn runEnded(e: *Ending, code: u16) callconv(.c) void {
            const run: *Run = @fieldParentPtr("ending", e);
            const c: *Self = @ptrCast(@alignCast(run.owner.?));
            const held = c.env.lock();
            defer c.env.unlock(held);
            if (code == 0) return c.complete(run, all(run.n));
            run.result = errorOf(code);
            run.waiting_way = true;
            if (comptime @hasDecl(Env, "submit")) {
                if (c.env.submit(run)) return;
            }
            // Started only by the environment's threads, which are there.
            @panic("page cache: a failed request with no thread to make it again");
        }

        fn all(n: u32) Mask {
            return if (n == MAX_RUN) std.math.maxInt(Mask) else (@as(Mask, 1) << @intCast(n)) - 1;
        }

        /// Read `run`'s pages: which were read. If the request fails, a
        /// reader who waits has its own page (the first) read alone.
        fn readPages(run: *Run, pages: []const *Page) Mask {
            const b = run.object.backing;
            if (b.ops.read_pages.?(b.ctx, run.first, pages)) |_| return all(run.n) else |err| run.result = err;
            if (run.detached or run.n == 1) return 0;
            if (b.ops.read_page(b.ctx, run.first, pages[0])) |_| {
                run.result = {};
                return 1;
            } else |err| run.result = err;
            return 0;
        }

        /// Write `run`'s pages: which were written. If the request fails,
        /// each page is written alone, so that only those that fail again
        /// are failed.
        fn writePages(run: *Run, pages: []const *Page) Mask {
            const b = run.object.backing;
            const many = if (run.fua) b.ops.write_pages_fua.? else b.ops.write_pages.?;
            if (many(b.ctx, run.first, pages)) |_| return all(run.n) else |err| run.result = err;
            if (run.n == 1) return 0;
            var ok: Mask = 0;
            for (pages, 0..) |p, i| {
                const r = if (run.fua) many(b.ctx, run.first + i, pages[i..][0..1]) else b.ops.write_page.?(b.ctx, run.first + i, p);
                if (r) |_| ok |= @as(Mask, 1) << @intCast(i) else |_| {}
            }
            return ok;
        }

        /// `run` is done (`ok`: its pages that were read or written): its
        /// pages leave their busy states. With the lock held.
        fn complete(c: *Self, run: *Run, ok: Mask) void {
            const o = run.object;
            switch (run.kind) {
                .read => for (0..run.n) |i| {
                    const e = c.find(o, run.first + i).?;
                    std.debug.assert(e.state == .filling and pinsOf(e) == 0);
                    if (ok & (@as(Mask, 1) << @intCast(i)) != 0) {
                        c.counts.reads += 1;
                        // The reader's page, kept for it.
                        if (i == 0 and !run.detached) @atomicStore(u32, &e.pins, 1, .seq_cst);
                        c.setState(e, .clean);
                    } else {
                        c.unlink(e);
                        c.free(e);
                    }
                },
                .write => for (0..run.n) |i| {
                    const e = c.find(o, run.first + i).?;
                    c.counts.writebacks += 1;
                    c.wroteBack(e, ok & (@as(Mask, 1) << @intCast(i)) != 0, run.fua);
                },
                .flush => c.flushed(run),
            }
            run.done = true;
            if (run.detached) c.releaseRun(run);
            c.env.wake();
        }

        /// A flush of `run.object` is over, with `run.result`.
        fn flushed(c: *Self, run: *const Run) void {
            const o = run.object;
            c.counts.flushes += 1;
            if (run.result) |_| {} else |_| {
                o.flush_failed = true;
                o.needs_flush = true; // tried again by the next one
                o.volume.flush_errors += 1;
            }
        }

        /// Room for one more page without writing anything back or waiting:
        /// clean pages dropped while the cache is short. False if there is
        /// none.
        fn roomNow(c: *Self) bool {
            while (c.short()) {
                if (c.evictOne()) continue;
                return c.counts.pages < c.limits.max_pages;
            }
            return true;
        }

        /// Take the pages of `o` from `first` that are not in the cache, as
        /// far as `most` (and the object's end), `filling` and unpinned, for
        /// one request to read: how many (0 if the first is there, or came
        /// meanwhile). With `wait`, the caller has made room for the first
        /// page as `getPage` makes it (`makeRoom`: written back, waited
        /// for), before any page is taken: a page taken is busy until its
        /// request is done, and that request is not started yet. The rest
        /// are taken only while there is room without waiting.
        fn claimRead(c: *Self, o: *Object, first: u64, most: u64, wait: bool) Error!u32 {
            const end = pagesIn(o.size());
            var n: u32 = 0;
            // (A reader may ask for the page past the end, which reads as
            // zeroes; read-ahead never.)
            while (n < most and ((n == 0 and wait) or first + n < end)) : (n += 1) {
                const index = first + n;
                if (c.find(o, index) != null) break;
                if (!(n == 0 and wait) and !c.roomNow()) break;
                const page = c.env.allocPage() orelse blk: {
                    if (c.evictOne()) if (c.env.allocPage()) |p| break :blk p;
                    if (n == 0 and wait) return error.OutOfMemory;
                    break;
                };
                const e = c.env.allocEntry() orelse {
                    c.env.freePage(page);
                    if (n == 0 and wait) return error.OutOfMemory;
                    break;
                };
                e.* = .{ .object = o, .index = index, .page = page, .state = .filling };
                c.link(e);
            }
            o.asked += n;
            return n;
        }

        /// Read page `index` of `o` (not in the cache) with the missing
        /// pages after it, as far as `want`, as one request, and wait for
        /// it: the page, pinned; null if it came meanwhile.
        fn readRun(c: *Self, held: Held, o: *Object, index: u64, want: u64) Error!?*Entry {
            // Room for the first page, made from this frame and not from
            // `claimRead`'s: dropping a page goes as deep as taking one.
            try c.makeRoom(held, o);
            const n = try c.claimRead(o, index, std.math.clamp(want, 1, MAX_READ_RUN), true);
            if (n == 0) return null;
            // The pages wait for the request; any request that is taken
            // ends, so one comes free.
            const run = c.takeRunWait();
            run.* = .{ .object = o, .first = index, .n = n, .kind = .read };
            c.startRun(held, run);
            while (!run.done) c.env.wait();
            const r = run.result;
            c.releaseRun(run);
            try r;
            return c.find(o, index).?;
        }

        /// Read ahead the pages of window `w` of `o` that the cache does not
        /// have, as requests nobody waits for; as many as there are free
        /// requests and room for without waiting.
        fn readAhead(c: *Self, held: Held, o: *Object, w: *const Readahead.Window) void {
            var i = w.first;
            const end = w.first + w.n;
            while (i < end) {
                if (c.find(o, i) != null) {
                    i += 1;
                    continue;
                }
                const run = c.takeRun() orelse return;
                const n = c.claimRead(o, i, @min(end - i, MAX_READ_RUN), false) catch 0;
                if (n == 0) return c.releaseRun(run);
                run.* = .{ .object = o, .first = i, .n = n, .kind = .read, .detached = true };
                c.counts.readahead_pages += n;
                c.startRun(held, run);
                i += n;
            }
        }

        /// `e` (dirty) and its dirty neighbours, as far as `MAX_RUN` pages
        /// in all (`MAX_RUN_HERE` for an object written on the thread
        /// that writes back), made `writeback`, as `run`.
        fn claimWrite(c: *Self, run: *Run, e: *Entry) void {
            std.debug.assert(e.state == .dirty);
            const o = e.object;
            const most: u64 = if (o.runs_here) MAX_RUN_HERE else MAX_RUN;
            var first = e.index;
            var last = e.index + 1;
            while (last - first < most and first > 0) {
                const p = c.find(o, first - 1) orelse break;
                if (p.state != .dirty) break;
                first -= 1;
            }
            while (last - first < most) {
                const p = c.find(o, last) orelse break;
                if (p.state != .dirty) break;
                last += 1;
            }
            for (first..last) |i| {
                const p = c.find(o, i).?;
                c.setState(p, .writeback);
                p.redirtied = false;
            }
            run.* = .{ .object = o, .first = first, .n = @intCast(last - first), .kind = .write };
        }

        /// The requests one `sync` or pass has started and not yet seen
        /// done.
        const Batch = struct { list: ?*Run = null, out: u32 = 0 };

        /// Start writing `e` (dirty) back with its dirty neighbours, not
        /// waited for: the pages started (0 if it waited instead, for one
        /// of its requests to end or one to come free: the caller looks
        /// again). An object written a page at a time is written here.
        fn batchWrite(c: *Self, held: Held, b: *Batch, e: *Entry) usize {
            return c.batchWriteFua(held, b, e, false);
        }

        /// `batchWrite`, with Force Unit Access if `fua` and the object
        /// has it (`Backing.Ops.write_pages_fua`).
        fn batchWriteFua(c: *Self, held: Held, b: *Batch, e: *Entry, fua: bool) usize {
            if (e.object.backing.ops.write_pages == null) {
                c.writeSingle(held, e);
                return 1;
            }
            c.reap(b);
            if (b.out >= BATCH_IN_FLIGHT) {
                c.env.wait();
                return 0;
            }
            const run = c.takeRun() orelse {
                c.env.wait();
                return 0;
            };
            c.claimWrite(run, e);
            run.fua = fua and e.object.backing.ops.write_pages_fua != null;
            run.batch_next = b.list;
            b.list = run;
            b.out += 1;
            const n = run.n;
            c.startRun(held, run);
            return n;
        }

        /// Give back the batch's requests that are done.
        fn reap(c: *Self, b: *Batch) void {
            var at = &b.list;
            while (at.*) |r| {
                if (r.done) {
                    at.* = r.batch_next;
                    c.releaseRun(r);
                    b.out -= 1;
                } else at = &r.batch_next;
            }
        }

        /// Wait for the batch's requests to end, and give them back.
        fn batchEnd(c: *Self, b: *Batch) void {
            while (true) {
                c.reap(b);
                if (b.out == 0) return;
                c.env.wait();
            }
        }

        /// Write back what is due: pages dirty for longer than
        /// `expire_ticks`, then the oldest ones while there are more than
        /// the background threshold. What the write-back thread does each
        /// period, with requests in flight together; returns the pages
        /// written.
        pub fn writebackPass(c: *Self) usize {
            const held = c.env.lock();
            defer c.env.unlock(held);
            var b: Batch = .{};
            var n: usize = 0;
            const now = c.env.now();
            // Bounded: pages written again meanwhile come back to the list.
            const most = 2 * (c.counts.dirty + c.counts.writeback) + 16;
            var tries: usize = 0;
            while (c.dirty_list.head) |e| : (tries += 1) {
                if (n >= most or tries >= 4 * most or e.dirtied_at +| c.limits.expire_ticks > now) break;
                n += c.batchWrite(held, &b, e);
            }
            // Those on their way are not counted: they will soon be clean.
            while (n < 2 * most and tries < 8 * most and c.counts.dirty > c.backgroundLimit()) : (tries += 1) {
                const e = c.dirty_list.head orelse break;
                n += c.batchWrite(held, &b, e);
            }
            // A fault waits for room in a cache full of pages written
            // through mappings (`fill`): the oldest, whatever the
            // thresholds say.
            if (c.starved) {
                c.starved = false;
                var k: usize = 0;
                while (k < STARVED_PAGES) : (k += 1) {
                    const e = c.dirty_list.head orelse break;
                    n += c.batchWrite(held, &b, e);
                }
            }
            c.batchEnd(&b);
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
                    c.counts.throttled += c.writeOne(held, e);
                } else if (c.busyByWriters()) {
                    c.env.wait();
                } else break;
            }
            if (c.dirtyNow() > c.backgroundLimit()) c.env.kick();
        }

        // What the cache's users call

        /// Read the bytes of `o` from `offset` into `buf`, as far as the
        /// object goes; returns how many. An error after some bytes were
        /// read returns those.
        pub inline fn read(c: *Self, o: *Object, offset: u64, buf: []u8) Error!usize {
            // (First, and not under the read itself: both go deep.)
            c.ahead(o, offset, buf.len);
            return c.readPlain(o, offset, buf);
        }

        /// The first half of `read`: a read of `len` bytes of `o` from
        /// `offset` is told to its read-ahead table, if it has one, and
        /// the window that opens is read ahead. For a caller that then
        /// reads with `readPlain` itself.
        pub inline fn ahead(c: *Self, o: *Object, offset: u64, len: usize) void {
            if (o.readahead != null and len != 0) c.lookAhead(o, offset, len);
        }

        /// `read` that is not looked at for a sequence, and reads nothing
        /// ahead: for a reader that has had what it will read made ready
        /// itself (`prefetch`), whose reads say nothing about what comes
        /// next on this object (a file's blocks, in the file's order).
        ///
        /// A page at a time (`pinCached`), not a run (`readUser`): the
        /// kernel's own readers (a filesystem's blocks, a program's pages
        /// for `execve`) read under deep stacks, and a run's frame would
        /// weigh on them all.
        pub fn readPlain(c: *Self, o: *Object, offset: u64, buf: []u8) Error!usize {
            const size = o.size();
            if (offset >= size) return 0;
            const n: usize = @intCast(@min(buf.len, size - offset));
            var done: usize = 0;
            while (done < n) {
                const index = (offset + done) / PAGE_SIZE;
                // A page the cache has: found and pinned under its chain's
                // lock alone, not the cache's (`pinCached`). One it has
                // not is read below this frame, which holds the loop's
                // own and no more (`copyOut` has the copy's).
                const e = c.pinCached(o, index) orelse c.pinMissing(o, index, pagesIn(offset + n) - index) catch |err| {
                    return if (done != 0) done else err;
                };
                done += c.copyOut(e, offset + done, buf[done..n]);
            }
            return n;
        }

        /// For `readPlain`: the bytes of `e`'s page from the object's byte
        /// `pos` on into `buf`, as far as the page and `buf` go, and `e`
        /// let go; how many.
        fn copyOut(c: *Self, e: *Entry, pos: u64, buf: []u8) usize {
            const at: usize = @intCast(pos % PAGE_SIZE);
            const len = @min(PAGE_SIZE - at, buf.len);
            @memcpy(buf[0..len], c.env.bytes(e.page)[at..][0..len]);
            c.unpinCached(e);
            return len;
        }

        /// `read` of `len` bytes into user memory at `addr`, copied
        /// straight from the cache's pages (`Env.copyToUser`), never
        /// through a buffer of the kernel's, as Linux's `filemap_read`
        /// copies. The copy resolves no fault: it is made deep in a
        /// filesystem, where a fault that reads a page of a file from a
        /// disk would not fit on the stack. A page of user memory it
        /// cannot write so (not there yet, shared copy-on-write, bad)
        /// stops it (`UserRead.stopped`), and its caller moves that part
        /// its own way and asks again. An error only before anything was
        /// read, as `read`.
        pub fn readUser(c: *Self, o: *Object, offset: u64, addr: u64, len: usize) Error!UserRead {
            if (o.readahead != null and len != 0) c.lookAhead(o, offset, len);
            return c.readOut(o, offset, len, IntoUser{ .env = &c.env, .addr = addr });
        }

        /// Where `readOut` puts what it reads: user memory, by the
        /// environment's copy that resolves no fault.
        const IntoUser = struct {
            env: *Env,
            addr: u64,
            inline fn put(t: IntoUser, at: usize, bytes: []const u8) bool {
                return t.env.copyToUser(t.addr + at, bytes);
            }
        };

        /// The pages of `o` from `offset`, at most `max` bytes, put where
        /// `out` puts them (`put(out, at, bytes) bool`: false if it could
        /// not, which stops the read there). The pages the cache has whole
        /// are found and pinned a run at a time under the run's lock alone
        /// (`pinRun`), then each put and let go; a page it has not is got
        /// under the cache's lock.
        fn readOut(c: *Self, o: *Object, offset: u64, max: usize, out: IntoUser) Error!UserRead {
            const size = o.size();
            if (offset >= size) return .{ .n = 0 };
            const n: usize = @intCast(@min(max, size - offset));
            if (n == 0) return .{ .n = 0 };
            const end_page = pagesIn(offset + n);
            var pinned: [RUN_PAGES]*Entry = undefined;
            var done: usize = 0;
            while (done < n) {
                const page = (offset + done) / PAGE_SIZE;
                var k = c.pinRun(o, page, pinned[0..@intCast(@min(RUN_PAGES, end_page - page))]);
                if (k == 0) {
                    pinned[0] = c.pinMissing(o, page, end_page - page) catch |err| {
                        if (done != 0) return .{ .n = done };
                        return err;
                    };
                    k = 1;
                }
                if (!c.putPinned(pinned[0..k], offset, n, &done, out)) return .{ .n = done, .stopped = true };
            }
            return .{ .n = n };
        }

        /// `readOut`'s pages `pinned`, from the read's byte `done.*` on (of
        /// `n` from `offset`): each put and let go, `done` moved past it;
        /// false if one could not be put (all let go). A function of its
        /// own, not inlined: its temporaries are not in the frame under
        /// which a page missing is read (`pinMissing`, deep).
        noinline fn putPinned(c: *Self, pinned: []const *Entry, offset: u64, n: usize, done: *usize, out: IntoUser) bool {
            for (pinned, 0..) |e, i| {
                const at: usize = @intCast((offset + done.*) % PAGE_SIZE);
                const len = @min(PAGE_SIZE - at, n - done.*);
                if (!out.put(done.*, c.env.bytes(e.page)[at..][0..len])) {
                    for (pinned[i..]) |x| c.unpinCached(x);
                    return false;
                }
                c.unpinCached(e);
                done.* += len;
            }
            return true;
        }

        /// `o`'s page `index`, which `pinRun` did not find whole, got
        /// under the cache's lock (read, with up to `want` pages from it
        /// for an object read in runs) and pinned. A function of its own,
        /// not inlined: its frame is not under every read of cached pages
        /// (`readOut`), and the read below it goes deep.
        noinline fn pinMissing(c: *Self, o: *Object, index: u64, want: u64) Error!*Entry {
            const held = c.env.lock();
            defer c.env.unlock(held);
            return c.getPage(held, o, index, false, want);
        }

        /// Have the pages `first .. first + n` of `o` read, as far as the
        /// object goes and the cache does not have them, by requests
        /// nobody waits for (as many as there are free requests and room
        /// for). For an object read in runs.
        pub fn prefetch(c: *Self, o: *Object, first: u64, n: u64) void {
            const end = pagesIn(o.size());
            if (first >= end or n == 0 or o.backing.ops.read_pages == null) return;
            const held = c.env.lock();
            defer c.env.unlock(held);
            c.readAhead(held, o, &.{ .first = first, .n = @min(n, end - first) });
        }

        /// A read of `len` bytes of `o` from `offset`, which has a read-ahead
        /// table: if it carries a sequence on and a
        /// window opens, the window is read ahead (an object read in
        /// runs), or the object is told (`Backing.Ops.ahead`), without
        /// the lock. A function of its own: the read goes deep after it.
        ///
        /// The table is told under a lock of the index's (`lockAhead`),
        /// not the cache's, which a read of cached pages takes nowhere
        /// else; and a window whose first and last pages the cache has
        /// already (a file read again, its pages all in memory) is taken
        /// to need nothing, looked at under their chains' locks, so the
        /// cache's lock is taken only for a window that does. A page
        /// missing between two the cache has is then read when it is
        /// reached, as a request from there to the next page it has
        /// (`readRun`), not ahead. (The cache's lock once a call, 32
        /// lookups under it each window, weighed on every cached read,
        /// and on four threads reading at once, measured 2026-12-02.)
        noinline fn lookAhead(c: *Self, o: *Object, offset: u64, len: usize) void {
            // (The window in a function of its own: what it is worked out
            // from is not in this frame, under which pages are taken.)
            var w: Readahead.Window = undefined;
            if (!c.aheadWindow(o, offset, len, &w)) return;
            var from: u64 = 0;
            var to: u64 = 0;
            {
                const held = c.env.lock();
                defer c.env.unlock(held);
                if (o.backing.ops.ahead == null) return c.readAhead(held, o, &w);
                // Of the window, from the first page the cache does not
                // have to the last: what it has needs nothing made ready.
                from = w.first;
                to = w.first + w.n;
                while (from < to and c.find(o, from) != null) from += 1;
                while (to > from and c.find(o, to - 1) != null) to -= 1;
            }
            if (to > from) o.backing.ops.ahead.?(o.backing.ctx, from, to - from);
        }

        /// For `lookAhead`: the window the read opens, into `w`; false if
        /// it opens none, or the cache has its first and last pages.
        fn aheadWindow(c: *Self, o: *Object, offset: u64, len: usize, w: *Readahead.Window) bool {
            const size = o.size();
            if (offset >= size) return false;
            const first = offset / PAGE_SIZE;
            const last = pagesIn(offset + @min(len, size - offset));
            {
                const ra = o.readahead.?;
                const h = c.lockAhead(ra);
                defer c.unlockAhead(ra, h);
                w.* = ra.access(first, last - first, pagesIn(size), MAX_READ_RUN) orelse return false;
            }
            return !(c.has(o, w.first) and c.has(o, w.first + w.n - 1));
        }

        /// `read` of bytes within one page of `o`, only if that page is in
        /// the cache and not being read in: true if `buf` was filled, false
        /// (nothing done) if the device would have to be read, or `buf`
        /// crosses a page. Never waits: for a caller that must not (tests,
        /// and whoever cannot sleep where it is).
        pub fn readCached(c: *Self, o: *Object, offset: u64, buf: []u8) bool {
            const at: usize = @intCast(offset % PAGE_SIZE);
            if (at + buf.len > PAGE_SIZE or offset + buf.len > o.size()) return false;
            const e = c.pinCached(o, offset / PAGE_SIZE) orelse return false;
            @memcpy(buf, c.env.bytes(e.page)[at..][0..buf.len]);
            c.unpinCached(e);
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
                const got = c.getPage(held, o, index, whole, 1) catch |e| {
                    c.env.unlock(held);
                    return if (done != 0) done else e;
                };
                const fresh = isFresh(got);
                c.env.unlock(held);
                const bytes = c.env.bytes(got.page);
                if (fresh) @memset(bytes[len..], 0);
                @memcpy(bytes[at..][0..len], data[done..][0..len]);
                const again = c.env.lock();
                c.written(got, whole);
                c.unpin(got);
                if (c.dirtyNow() > c.backgroundLimit()) c.env.kick();
                c.env.unlock(again);
                done += len;
            }
            return data.len;
        }

        // A file's pages mapped by programs (`filemap.zig`)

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
        ///
        /// An object read a page at a time has its page made by `getPage`
        /// (handed out `filling`, as for a caller that fills it whole) and
        /// read here (`readMade`), not under `getPage`'s and `makePage`'s
        /// frames: the read goes through a filesystem, which reads the
        /// device's pages through this cache again, and this lies under
        /// a page fault, deep in a copy to or from user memory.
        pub fn fill(c: *Self, o: *Object, index: u64) Error!void {
            const held = c.env.lock();
            defer c.env.unlock(held);
            const whole = o.backing.ops.read_pages == null;
            var waits: usize = 0;
            while (true) {
                const got = c.getPage(held, o, index, whole, 1) catch |e| {
                    if (!c.fillMayWait(e, &waits)) return e;
                    continue;
                };
                if (whole and isFresh(got)) c.readMade(held, got) catch |e| {
                    if (!c.fillMayWait(e, &waits)) return e;
                    continue;
                };
                c.unpin(got);
                return;
            }
        }

        /// For `fill`, whose page could not be had (`e`): whether to try
        /// again, after a wait for the write-back thread. No room, and
        /// pages that only the write-back thread may write (files' own,
        /// written through mappings): the caller holds no lock that thread
        /// needs, so it has the oldest written back and waits for them.
        /// The read itself may be what found no room (a file's page is
        /// read through its filesystem, which reads the device's pages and
        /// cannot wait for a file's: that comes back as a failed read).
        fn fillMayWait(c: *Self, e: Error, waits: *usize) bool {
            const no_room = e == error.OutOfMemory or (e == error.Io and c.short());
            if (!no_room or c.dirtyNow() == 0 or waits.* == FILL_WAITS) return false;
            waits.* += 1;
            c.starved = true;
            c.env.kick();
            c.env.wait();
            return true;
        }

        /// How often one `fill` waits for the write-back thread, and how
        /// many pages that thread writes back for a `fill` that waits.
        const FILL_WAITS = 64;
        const STARVED_PAGES = 32;

        /// The most pages one `copyIn` pins.
        pub const MAX_PINNED = 17;
        /// The pages one `copyIn` pinned, for `unpinAll`.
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
            return c.copyInAs(o, offset, data, out, false);
        }

        /// `copyIn` for a filesystem's `write` of a file whose pages alone
        /// it changes (delayed allocation), which then makes them written
        /// (`markWritten`), for the cache to write back later, once it has
        /// set the file's new size. The caller holds no lock its
        /// filesystem's write-back takes, so it may write back pages of
        /// any object itself, files' too (`Object.by_writers`): above the
        /// hard threshold the oldest dirty pages first, and when the cache
        /// is full of dirty pages.
        pub fn copyInDirty(c: *Self, o: *Object, offset: u64, data: []const u8, out: *Pinned) Error!void {
            return c.copyInAs(o, offset, data, out, true);
        }

        /// The pages `copyInDirty` pinned for the bytes `[offset, offset +
        /// len)` are written: dirty from now on (or again after the
        /// write-back under way). Returns how many of them were not
        /// written before (clean: what the filesystem keeps room for).
        pub fn markWritten(c: *Self, offset: u64, len: u64, p: *const Pinned) usize {
            const held = c.env.lock();
            defer c.env.unlock(held);
            var added: usize = 0;
            for (p.entries[0..p.n]) |e| {
                const start = e.index * PAGE_SIZE;
                const whole = offset <= start and offset + len >= start + PAGE_SIZE;
                if (e.state == .clean) added += 1;
                c.written(e, whole);
            }
            if (c.dirtyNow() > c.backgroundLimit()) c.env.kick();
            return added;
        }

        fn copyInAs(c: *Self, o: *Object, offset: u64, data: []const u8, out: *Pinned, any: bool) Error!void {
            std.debug.assert(data.len <= (MAX_PINNED - 1) * PAGE_SIZE);
            var done: usize = 0;
            while (done < data.len) {
                const pos = offset + done;
                const at: usize = @intCast(pos % PAGE_SIZE);
                const len = @min(PAGE_SIZE - at, data.len - done);
                const held = c.env.lock();
                if (any) c.balanceAny(held);
                var waits: usize = 0;
                const got = while (true) {
                    break c.getPage(held, o, pos / PAGE_SIZE, at == 0 and len == PAGE_SIZE, 1) catch |e| {
                        // A cache full of pages only the write-back thread
                        // may write (files' own): it writes the oldest back
                        // and this writer, which holds no filesystem's
                        // lock, waits for them (as `fill`).
                        const no_room = e == error.OutOfMemory or (e == error.Io and c.short());
                        if (any and no_room and c.dirtyNow() != 0 and waits < FILL_WAITS) {
                            waits += 1;
                            c.starved = true;
                            c.env.kick();
                            c.env.wait();
                            continue;
                        }
                        c.env.unlock(held);
                        return e;
                    };
                };
                const fresh = isFresh(got);
                c.env.unlock(held);
                @memcpy(c.env.bytes(got.page)[at..][0..len], data[done..][0..len]);
                if (fresh) {
                    const again = c.env.lock();
                    c.setState(got, .clean);
                    c.env.wake();
                    c.env.unlock(again);
                }
                out.entries[out.n] = got;
                out.n += 1;
                done += len;
            }
        }

        /// A writer that holds no filesystem's lock (`copyInDirty`) waits
        /// for room before it takes a page: above the hard threshold, or
        /// with the cache full and no clean page to drop, it has the
        /// write-back thread write the oldest dirty pages back, files'
        /// too, and sleeps until they are fewer (as Linux's writers have
        /// since 3.2, `balance_dirty_pages`). It writes none back itself:
        /// a file's page goes into its filesystem, whose write-back is too
        /// deep for the stack of a call already deep in `write`.
        fn balanceAny(c: *Self, held: Held) void {
            _ = held;
            var tries: usize = 0;
            while (tries < BALANCE_WAITS) : (tries += 1) {
                const over = c.dirtyNow() > c.hardLimit();
                const full = c.short() and c.lru.len == 0;
                if (!over and !full) break;
                if (c.dirty_list.head == null and c.counts.writeback == 0) break;
                if (full) c.starved = true;
                c.counts.throttled += 1;
                c.env.kick();
                c.env.wait();
            }
            if (c.dirtyNow() > c.backgroundLimit()) c.env.kick();
        }

        /// How often one writer waits in `balanceAny` before it goes on
        /// all the same (each wait ends at any change of a page's state).
        const BALANCE_WAITS = 4096;

        /// The pages of `o` in `[from, to)` but `skip` that are written and
        /// not yet in the object (dirty, being written back, failed),
        /// pinned into `out`, the lowest first, as many as it holds; the
        /// rest are those above the last one in it. For a filesystem
        /// writing page `skip` back, which grows the file past them: it
        /// writes them first, from their bytes as they are (`bytesOf`),
        /// so the file never grows over a page it does not have yet.
        /// Looks at each page of the range or at each page of `o`,
        /// whichever are fewer.
        pub fn pinUnwritten(c: *Self, o: *Object, from: u64, to: u64, skip: u64, out: *Pinned) void {
            const held = c.env.lock();
            defer c.env.unlock(held);
            if (from >= to) return;
            const wanted = struct {
                fn f(e: *const Entry, s: u64) bool {
                    return e.index != s and (e.state == .dirty or e.state == .writeback or e.state == .failed);
                }
            }.f;
            if (to - from <= o.entries.len) {
                var i = from;
                while (i < to and out.n < MAX_PINNED) : (i += 1) {
                    const e = c.find(o, i) orelse continue;
                    if (!wanted(e, skip)) continue;
                    _ = @atomicRmw(u32, &e.pins, .Add, 1, .seq_cst);
                    out.entries[out.n] = e;
                    out.n += 1;
                }
                return;
            }
            // The lowest `MAX_PINNED` of the object's pages in the range,
            // by insertion.
            var it = o.entries.head;
            while (it) |e| : (it = List("in_object").next(e)) {
                if (e.index < from or e.index >= to or !wanted(e, skip)) continue;
                if (out.n == MAX_PINNED and e.index > out.entries[out.n - 1].index) continue;
                var k = @min(out.n, MAX_PINNED - 1);
                while (k > 0 and out.entries[k - 1].index > e.index) : (k -= 1) out.entries[k] = out.entries[k - 1];
                out.entries[k] = e;
                if (out.n < MAX_PINNED) out.n += 1;
            }
            for (out.entries[0..out.n]) |e| _ = @atomicRmw(u32, &e.pins, .Add, 1, .seq_cst);
        }

        /// The bytes of a page pinned (`Pinned`).
        pub fn bytesOf(c: *Self, e: *const Entry) *Page {
            return c.env.bytes(e.page);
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
        /// failed), however often it is asked. An object written in runs
        /// has its pages written as requests of neighbours, up to
        /// `BATCH_IN_FLIGHT` in flight at once, all of them ended before
        /// the flush (which is a request too, done by the I/O threads).
        pub fn sync(c: *Self, o: *Object) Error!void {
            return c.syncWith(o, false);
        }

        /// `sync`, its writes made with Force Unit Access where the object
        /// has it (`Backing.Ops.write_pages_fua`), so that they need no
        /// flush: the flush is sent only if a page of `o` was written back
        /// without it since the last (by the write-back thread, or by
        /// another `sync`). For a few pages written after a flush that
        /// must not be on the medium before it (a filesystem's commit
        /// block): one request where `sync` would make two.
        pub fn syncDurable(c: *Self, o: *Object) Error!void {
            return c.syncWith(o, true);
        }

        fn syncWith(c: *Self, o: *Object, fua: bool) Error!void {
            const held = c.env.lock();
            defer c.env.unlock(held);
            const start = c.seq;
            var b: Batch = .{};
            while (true) {
                var it = o.dirty_list.head;
                const due = while (it) |e| : (it = List("in_object_dirty").next(e)) {
                    if (e.seq <= start) break e;
                } else null;
                if (due) |e| {
                    _ = c.batchWriteFua(held, &b, e, fua);
                    continue;
                }
                c.reap(&b);
                if (o.writeback != 0) {
                    c.env.wait();
                    continue;
                }
                break;
            }
            // Every request of the batch is done: its pages were in `o.writeback`.
            c.batchEnd(&b);
            if (o.needs_flush) {
                o.needs_flush = false;
                if (o.backing.ops.flush) |f| {
                    if (o.backing.ops.read_pages != null) {
                        const run = c.takeRunWait();
                        run.* = .{ .object = o, .kind = .flush };
                        c.startRun(held, run);
                        while (!run.done) c.env.wait();
                        c.releaseRun(run);
                    } else {
                        c.env.unlock(held);
                        const r = f(o.backing.ctx);
                        _ = c.env.lock();
                        const run: Run = .{ .object = o, .kind = .flush, .result = r };
                        c.flushed(&run);
                    }
                }
            }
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
            // A page pinned by a read of cached pages between the wait and
            // its removal is waited for again.
            c.pinWaitBegin();
            defer c.pinWaitEnd();
            while (true) {
                c.waitIdle(o, if (tail != 0) keep - 1 else keep);
                var pinned = false;
                var it = o.entries.head;
                while (it) |e| {
                    it = List("in_object").next(e);
                    if (e.index < keep) continue;
                    if (c.tryUnlink(e)) c.free(e) else pinned = true;
                }
                if (!pinned) break;
            }
            var it = o.entries.head;
            while (it) |e| : (it = List("in_object").next(e)) {
                if (e.state == .failed) c.makeDirty(e);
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

        /// The pages of `o` written and not yet in the object count for
        /// its group no longer, now or later: the object is of no file
        /// any more, and they will be thrown away, not written.
        pub fn ungroup(c: *Self, o: *Object) void {
            const held = c.env.lock();
            defer c.env.unlock(held);
            const g = o.group orelse return;
            o.group = null;
            _ = g.fetchSub(o.unwritten.load(.acquire), .release);
        }

        /// Drop the pages `first` to `first + count - 1` of `o` that are
        /// clean and that nobody holds; returns how many. For what was
        /// read through this object only to be kept elsewhere (a file's
        /// data read through its volume's device into the file's own
        /// pages): not twice in memory. A page that is dirty, being read
        /// or written, pinned or failed stays.
        pub fn forget(c: *Self, o: *Object, first: u64, count: u64) usize {
            const held = c.env.lock();
            defer c.env.unlock(held);
            var n: usize = 0;
            var i: u64 = 0;
            while (i < count) : (i += 1) {
                const e = c.find(o, first + i) orelse continue;
                if (e.state != .clean or !c.droppable(e) or !c.tryUnlink(e)) continue;
                c.free(e);
                n += 1;
            }
            return n;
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
                if (!c.droppable(e) or !c.tryUnlink(e)) continue;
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

        // Checking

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

        /// The device's pages as a backing: read-only if the device cannot be
        /// written.
        pub fn backing(d: *DeviceBackingT) Backing {
            return .{ .ctx = d, .ops = if (d.dev.ops.write == null) &read_only_ops else if (d.dev.hasFua()) &fua_ops else &ops };
        }

        const ops: Backing.Ops = .{ .read_page = readPage, .write_page = writePage, .flush = flush, .size = size, .read_pages = readPages, .write_pages = writePages, .start = startPages };
        /// A device that writes with Force Unit Access itself
        /// (`Device.hasFua`): its pages can be made durable without a
        /// flush (`Cache.syncDurable`).
        const fua_ops: Backing.Ops = .{ .read_page = readPage, .write_page = writePage, .flush = flush, .size = size, .read_pages = readPages, .write_pages = writePages, .start = startPages, .write_pages_fua = writePagesFua };
        const read_only_ops: Backing.Ops = .{ .read_page = readPage, .flush = flush, .size = size, .read_pages = readPages, .start = startPages };

        /// A request of whole pages, all of them on the device, started
        /// (`Device.startPages`); one that ends past the device or in the
        /// middle of a page is not (the waiting way fills in the zeroes).
        /// The device's `Ending` is this one (`Ending`).
        fn startPages(ctx: *anyopaque, index: u64, pages: []const *const Page, writing: bool, e: *Ending) IoError!void {
            const d: *DeviceBackingT = @ptrCast(@alignCast(ctx));
            if (!@hasDecl(Device, "startPages")) return error.NoDevice;
            const s = d.spanPages(index, pages.len);
            if (s.count == 0 or @as(u64, s.count) * d.dev.block_size != pages.len * PAGE_SIZE) return error.OutOfRange;
            return d.dev.startPages(s.lba, s.count, pages, writing, @ptrCast(e));
        }

        /// The blocks of pages `index ..` that `n` pages hold and are on the
        /// device: the first, and how many (0 past the end).
        fn spanPages(d: *const DeviceBackingT, index: u64, n: usize) struct { lba: u64, count: u32 } {
            const per: u64 = PAGE_SIZE / d.dev.block_size;
            const lba = std.math.mul(u64, index, per) catch return .{ .lba = 0, .count = 0 };
            if (lba >= d.dev.blocks) return .{ .lba = lba, .count = 0 };
            return .{ .lba = lba, .count = @intCast(@min(n * per, d.dev.blocks - lba)) };
        }

        /// The pages a span of blocks fills, the last perhaps in part.
        fn pagesOf(d: *const DeviceBackingT, count: u32) usize {
            return @intCast(std.math.divCeil(u64, @as(u64, count) * d.dev.block_size, PAGE_SIZE) catch unreachable);
        }

        fn readPages(ctx: *anyopaque, index: u64, pages: []const *Page) IoError!void {
            const d: *DeviceBackingT = @ptrCast(@alignCast(ctx));
            const s = d.spanPages(index, pages.len);
            const k = d.pagesOf(s.count);
            if (s.count != 0) try d.dev.readPages(s.lba, s.count, pages[0..k]);
            // Past the device's end: zeroes.
            const used: usize = @intCast(@as(u64, s.count) * d.dev.block_size % PAGE_SIZE);
            if (used != 0) @memset(pages[k - 1][used..], 0);
            for (pages[k..]) |p| @memset(p, 0);
        }

        fn writePages(ctx: *anyopaque, index: u64, pages: []const *const Page) IoError!void {
            const d: *DeviceBackingT = @ptrCast(@alignCast(ctx));
            const s = d.spanPages(index, pages.len);
            if (s.count == 0 or d.pagesOf(s.count) != pages.len) return error.OutOfRange;
            return d.dev.writePages(s.lba, s.count, pages);
        }

        fn writePagesFua(ctx: *anyopaque, index: u64, pages: []const *const Page) IoError!void {
            const d: *DeviceBackingT = @ptrCast(@alignCast(ctx));
            const s = d.spanPages(index, pages.len);
            if (s.count == 0 or d.pagesOf(s.count) != pages.len) return error.OutOfRange;
            return d.dev.writePagesFua(s.lba, s.count, pages);
        }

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
