//! The VFS's cache of names (Linux's dentry cache): what each name in each
//! directory of each mounted filesystem was when it was last asked, so
//! that a path is walked in memory, a name at a time, and a filesystem is
//! asked only about a name the cache does not have. The cache itself, with
//! no kernel dependencies (tested on the host); the kernel's environment
//! is `names.zig`, and the walk and the rules of when an entry goes are
//! `vfs.zig`'s.
//!
//! **What an entry is.** A name in a directory: the key is the parent's
//! id and the name's bytes, and the entry has an id of its own, which is
//! the parent of the names below it. A mount has an id too (`vfs.zig`,
//! a new one for every mount), the parent of its root's names. An entry
//! says what the filesystem said the name is: nothing (a negative entry:
//! `lookup` of a missing name answered without the filesystem), a file,
//! a directory, a symbolic link (its target too, up to `MAX_TARGET`
//! bytes), a FIFO or a socket's name (its number), or something the VFS
//! has no node for; and the filesystem's handle for it (`vfs.Fs.what`),
//! with which the VFS asks the filesystem for the file's node without a
//! path walk (`vfs.Fs.node_of`). It holds no reference to anything: no
//! node, no file, no mount, so it never makes a volume busy, and an entry
//! that is no longer right is simply removed.
//!
//! **When an entry goes** (the rules are `vfs.zig`'s, which every change
//! of a name goes through: there is no other way to change one). A change
//! of a name (`create`, `mkdir`, `symlink`, a FIFO made, `link`'s new
//! name, `unlink`, `rmdir`, both names of a `rename`) removes the entry of
//! each name it changes, after the filesystem has changed, whether or not
//! it succeeded (FAT32's `rename` is not atomic). A directory's entry
//! removed takes everything below it along: the names below it are keyed
//! by its id, which nothing finds again (a directory looked up again is a
//! new entry with a new id), so `rename` and `rmdir` of a directory are
//! one removal each, and the orphans below it are evicted as any other
//! entry is. A mount and an unmount change nothing here: a walk looks for
//! a mount at each path it reaches before it asks the cache (so a mount
//! point's name is never looked for in the filesystem it lies on: the
//! walk goes on under the mount's id), and a new mount has a new id. A
//! change of a file's data or metadata is not a change of
//! a name: the cache keeps neither (`stat` asks the node, and a
//! directory's metadata its filesystem).
//!
//! A change by a walk's answer removes the name's entry by the id of the
//! directory the walk found it in (`vfs.Walked.parent`), not by its path;
//! that id is the one walks find only while the directory's entry is
//! there, so the entries of directories that go other than by `remove`
//! (evicted, or replaced by an insert) are counted (`Interface.dropped`),
//! and an id noted before the count moved is not used.
//!
//! **Changes racing walks.** Each mount has a change count and a number of
//! changes in progress (`vfs.zig`'s slot). A change counts itself in, and
//! the change count up, before it asks the filesystem, and itself out
//! after it has removed the entries. A walk notes the change count when it
//! starts and goes to the filesystem for everything while a change is in
//! progress; what it puts in the cache it puts only if the count is still
//! what it noted, under the lock of the entry's group (`insert`), so an
//! answer the filesystem gave before a change never lands after the
//! change's removal. A node made from a handle (`node_of`) is taken only
//! if no change began meanwhile, so a handle that went stale (its inode
//! freed and given to another file) never gives another file's node.
//!
//! **Views** are not the cache's business: a process's view is checked on
//! every path a walk reaches, the parts a symbolic link leads to included
//! (`vfs.walk`, `syscall.zig`'s `Path`), before the VFS is
//! asked what is there; the cache only answers what is at a path, for
//! every process alike, as the filesystem would. A view hides names; it
//! never changes what exists, so an entry is right in every view.
//!
//! **Reading without locks.** The table is an array of hash chains. A
//! lookup (`find`) takes no lock and writes nothing shared (an entry's
//! "used" mark is set only if it is not set yet): it runs as a read
//! section of the environment (`Env.readBegin`, `readEnd`: in the kernel,
//! interrupts off and the CPU's count of read sections up, an odd count
//! while it is in one). Entries are put at the head of a chain with a
//! release store, after they are filled in, and never changed after (but
//! for the mark); an entry is taken out of its chain with its own `next`
//! left as it was, so a lookup standing on it walks on. A removed entry
//! is not freed at once: it waits in its group's list of retired entries
//! until every read section that began before it was removed has ended
//! (`Env.synchronize`: every CPU's count seen even, or changed), a batch
//! at a time. The store that takes an entry out, the loads of a lookup,
//! the count's increment that begins a read section and `synchronize`'s
//! first look at it are all sequentially consistent: with a release store,
//! `synchronize` could read a count before the store was seen and free an
//! entry a section just begun has found (`unlinkRetire`). This is
//! read-copy-update with its grace period in its simplest form; the read
//! sections are short and cannot sleep.
//!
//! **Writers** (`insert`, `remove`, eviction) take the lock of the
//! group the chain is in (`GROUPS` groups, the chains spread over them),
//! a spinlock of its own rank, innermost but for the allocators': nothing
//! is allocated or freed under it.
//!
//! **Memory.** An entry is 64 bytes and its name (and a link's
//! target), from the heap: less than Linux's dentry of 192 for the same
//! name, and there is no inode beside it. The cache holds at most `limit`
//! entries (`names.zig` sets it from the machine's memory, as the page
//! cache's limit is), spread evenly over the groups; a group past its
//! share, or any insert while memory is short (`Env.memoryLow`: below the
//! page cache's low watermark), evicts entries not used since the group's
//! hand last went by (the clock algorithm: a lookup marks an entry used,
//! the hand clears the mark, and takes an entry it finds unmarked). The
//! orphans of removed directories and of unmounted filesystems are never
//! marked again and go first.

const std = @import("std");

/// Longest link target kept in an entry; a longer one is read from the
/// filesystem each time (its entry still says it is a link).
pub const MAX_TARGET = 255;

/// The chains are spread over this many groups, a lock each.
pub const GROUPS = 64;

/// What a name is.
pub const Kind = enum(u8) {
    /// The filesystem could not say (a read failed): never kept.
    unknown,
    /// Nothing has the name (a negative entry).
    none,
    file,
    directory,
    symlink,
    /// A special file (a FIFO, a socket's name, a device node): `fifo` is
    /// its word (`devices.Special`).
    fifo,
    /// Something the VFS has no node for (a whiteout on a disk's volume).
    other,
};

/// What a filesystem said a name is, to be kept (`insert`).
pub const Found = struct {
    kind: Kind,
    /// The filesystem's own for it (`vfs.Fs.node_of`); 0: none.
    handle: u64 = 0,
    fifo: u64 = 0,
    /// A file of a read-only layer under a filesystem laid over others
    /// (`vfs.What.lower`): changed, it is copied first.
    lower: bool = false,
    /// A link's target, if it is to be kept (longer than `MAX_TARGET`:
    /// not kept).
    target: ?[]const u8 = null,
    /// The id the entry is to have, for a directory whose filesystem
    /// knows it by a handle that lasts (`vfs.Fs.dirs_last`): the same one
    /// every time it is kept, so the names below it are found again
    /// after its own entry went and came back, and from a directory held
    /// with no walk to it (`vfs.dirId`). Apart from the ids given here
    /// (the caller's business). 0: a new one.
    id: u64 = 0,
};

/// What `find` says of a name kept.
pub const Info = struct {
    kind: Kind,
    /// The entry's id: the parent of the names below it.
    id: u64,
    handle: u64,
    fifo: u64,
    /// As `Found.lower`.
    lower: bool,
    /// A link's whole target length, if its target is kept (and then
    /// copied into the caller's buffer as far as it fits); null if not.
    target_len: ?usize,
};

/// The calls the VFS makes, as function pointers, so that `vfs.zig`
/// (tested on the host too) is bound to no environment.
pub const Interface = struct {
    ctx: *anyopaque,
    find: *const fn (ctx: *anyopaque, parent: u64, name: []const u8, fold: bool, target: []u8) ?Info,
    insert: *const fn (ctx: *anyopaque, parent: u64, name: []const u8, fold: bool, found: *const Found, gen: *const std.atomic.Value(u64), seen: u64) ?u64,
    remove: *const fn (ctx: *anyopaque, parent: u64, name: []const u8, fold: bool) void,
    /// How many entries of directories have gone other than by `remove`
    /// (evicted, or replaced by an insert): a walk notes it, and an id of
    /// a directory it found is used after it (`vfs.Walked.parent`) only
    /// if it has not moved. Null: not counted, such an id never used.
    dropped: ?*const fn (ctx: *anyopaque) u64 = null,
};

const NO_TARGET = std.math.maxInt(u16);

/// An entry; its name, and then its target, follow it in one block.
const Entry = struct {
    /// The next in its chain: read by lookups without a lock.
    next: std.atomic.Value(?*Entry) = .init(null),
    /// The next of its group's retired entries (out of the chain).
    retired_next: ?*Entry = null,
    parent: u64,
    id: u64,
    handle: u64,
    fifo: u64,
    hash: u32,
    /// A link's target length, `NO_TARGET` if none is kept.
    target_len: u16,
    name_len: u8,
    kind: Kind,
    /// As `Found.lower`.
    lower: bool,
    /// Used since the clock hand last went by.
    used: std.atomic.Value(bool) = .init(false),

    fn bytes(e: *Entry) [*]u8 {
        return @as([*]u8, @ptrCast(e)) + @sizeOf(Entry);
    }

    fn name(e: *Entry) []const u8 {
        return e.bytes()[0..e.name_len];
    }

    fn target(e: *Entry) []const u8 {
        return e.bytes()[e.name_len..][0..e.target_len];
    }

    fn size(name_len: usize, target_len: usize) usize {
        return @sizeOf(Entry) + name_len + target_len;
    }

    fn block(e: *Entry) []align(@alignOf(Entry)) u8 {
        const t: usize = if (e.target_len == NO_TARGET) 0 else e.target_len;
        return @as([*]align(@alignOf(Entry)) u8, @ptrCast(e))[0..size(e.name_len, t)];
    }

    /// With `fold`, ASCII letters are the same in either case (a
    /// filesystem that finds names so: FAT32, `vfs.Fs.fold_case`).
    fn same(e: *const Entry, hash: u32, parent: u64, name_bytes: []const u8, fold: bool) bool {
        if (e.hash != hash or e.parent != parent or e.name_len != name_bytes.len) return false;
        if (fold) return std.ascii.eqlIgnoreCase(@constCast(e).name(), name_bytes);
        return std.mem.eql(u8, @constCast(e).name(), name_bytes);
    }
};

comptime {
    // What the top of the file says an entry is, against Linux's 192.
    std.debug.assert(@sizeOf(Entry) == 64);
}

/// The parent's id and the name (its ASCII letters in lower case with
/// `fold`) hashed eight bytes at a time, each mixed in by a whole product
/// of 128 bits folded to 64 (as wyhash does), and folded to 32 bits at
/// the end: a multiply for the parent and one for every eight bytes of
/// the name, where FNV-1a took one for every byte, one after another (16
/// for a name of eight). Keyed with `seed`, a secret of the boot
/// (`Cache.seed`): what chain a name goes to is not known to a program,
/// which cannot make names that all go to one (FNV-1a was keyed with
/// nothing). (The standard library's hashes take kilobytes of stack
/// unoptimized.)
pub fn hashOf(seed: u64, parent: u64, name: []const u8, fold: bool) u32 {
    var h = mix(parent ^ seed ^ 0x2d358dccaa6c78a5, 0x8bb84b93962eacc9 ^ name.len);
    var at: usize = 0;
    while (name.len - at >= 8) : (at += 8) {
        const word = std.mem.readInt(u64, name[at..][0..8], .little);
        h = mix(h ^ (if (fold) lowerWord(word) else word), 0x4b33a62ed433d4a3);
    }
    if (at < name.len) {
        var tail: u64 = 0;
        for (name[at..], 0..) |c, i| tail |= @as(u64, c) << @intCast(8 * i);
        h = mix(h ^ (if (fold) lowerWord(tail) else tail), 0x4d5a2da51de1aa47);
    }
    return @truncate(h ^ (h >> 32));
}

/// The two halves of `a * b`, one over the other.
inline fn mix(a: u64, b: u64) u64 {
    const product = @as(u128, a) * b;
    return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
}

/// The ASCII capitals of the eight bytes of `w` in lower case (what
/// `std.ascii.toLower` does to each).
fn lowerWord(w: u64) u64 {
    var out: u64 = 0;
    for (0..8) |i| {
        const c: u8 = @truncate(w >> @intCast(8 * i));
        out |= @as(u64, std.ascii.toLower(c)) << @intCast(8 * i);
    }
    return out;
}

/// The cache, for an environment `Env` that has:
///
/// - `Lock`, a type whose default value is a lock ready to use, with
///   `acquire() Held` and `release(Held)` (a group's);
/// - `readBegin() Token` and `readEnd(Token)`: a read section, begun with
///   a sequentially consistent read-modify-write of what `synchronize`
///   reads, and ended with a release (or stronger) one;
/// - `synchronize()`: returns once every read section that began before
///   it was called has ended, reading the sections' counts with
///   sequentially consistent loads first (`unlinkRetire` says why);
/// - `allocator() std.mem.Allocator`;
/// - `memoryLow() bool`: memory is short, entries are to go;
/// - optionally `seed() u64`: a secret the hashes are keyed with (none:
///   0, for tests).
pub fn Cache(comptime Env: type) type {
    return struct {
        const Self = @This();

        const Group = struct {
            lock: Env.Lock = .{},
            /// Entries in its chains.
            count: usize = 0,
            /// The clock hand: the next of its chains to look at.
            hand: usize = 0,
            /// Out of their chains, waiting for the read sections that
            /// may still see them (`Entry.retired_next`).
            retired: ?*Entry = null,
            retired_count: usize = 0,
            // (Each on cache lines of its own: the groups' locks are
            // taken by different CPUs at once.)
            _pad: [64]u8 = undefined,
        };

        /// Retired entries are freed in batches of this many a group.
        pub const RETIRE_BATCH = 32;

        chains: []std.atomic.Value(?*Entry),
        groups: [GROUPS]Group = @splat(.{}),
        /// Most entries a group holds.
        group_limit: usize,
        next_id: std.atomic.Value(u64) = .init(1),
        /// What every hash is keyed with (`hashOf`): the environment's
        /// secret of the boot (`Env.seed`), so that a program cannot
        /// choose names that pile into one chain (Linux salts its
        /// dentry hash the same way).
        seed: u64 = 0,
        /// Entries of directories gone other than by `remove`
        /// (`Interface.dropped`): written under a group's lock, read by
        /// anyone.
        dropped_dirs: std.atomic.Value(u64) = .init(0),

        /// A cache of at most about `limit` entries (at least one a
        /// group), with a chain for every two.
        pub fn init(self: *Self, limit: usize) error{OutOfMemory}!void {
            const per_group = @max(1, limit / GROUPS);
            const want = std.math.ceilPowerOfTwo(usize, @max(GROUPS, per_group * GROUPS / 2)) catch return error.OutOfMemory;
            const chains = try Env.allocator().alloc(std.atomic.Value(?*Entry), want);
            for (chains) |*c| c.* = .init(null);
            self.* = .{ .chains = chains, .group_limit = per_group, .seed = if (@hasDecl(Env, "seed")) Env.seed() else 0 };
        }

        /// Everything given back: nothing may use the cache any more.
        pub fn deinit(self: *Self) void {
            self.clear();
            Env.allocator().free(self.chains);
        }

        /// The calls the VFS makes (`vfs.useNames`).
        pub fn interface(self: *Self) Interface {
            return .{ .ctx = self, .find = findOpaque, .insert = insertOpaque, .remove = removeOpaque, .dropped = droppedOpaque };
        }

        fn droppedOpaque(ctx: *anyopaque) u64 {
            return of(ctx).dropped();
        }

        /// `Interface.dropped`: entries of directories gone other than by
        /// `remove`. The count goes up before the entry is out, and is
        /// read sequentially consistent: a reader that reads it as it was
        /// read before reads it before the entry went.
        pub fn dropped(self: *Self) u64 {
            return self.dropped_dirs.load(.seq_cst);
        }

        /// `e`, which `at` points to, out (`unlinkRetire`) other than by
        /// `remove`: counted if it is a directory's.
        fn dropLocked(self: *Self, g: *Group, at: *std.atomic.Value(?*Entry), e: *Entry) void {
            if (e.kind == .directory) _ = self.dropped_dirs.fetchAdd(1, .seq_cst);
            unlinkRetire(g, at, e);
        }

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn findOpaque(ctx: *anyopaque, parent: u64, name: []const u8, fold: bool, target: []u8) ?Info {
            return of(ctx).find(parent, name, fold, target);
        }

        fn insertOpaque(ctx: *anyopaque, parent: u64, name: []const u8, fold: bool, found: *const Found, gen: *const std.atomic.Value(u64), seen: u64) ?u64 {
            return of(ctx).insert(parent, name, fold, found, gen, seen);
        }

        fn removeOpaque(ctx: *anyopaque, parent: u64, name: []const u8, fold: bool) void {
            of(ctx).remove(parent, name, fold);
        }

        fn chainOf(self: *const Self, hash: u32) usize {
            return hash & (self.chains.len - 1);
        }

        fn groupOf(self: *Self, chain: usize) *Group {
            return &self.groups[chain % GROUPS];
        }

        /// A new id, never 0, never given twice.
        pub fn newId(self: *Self) u64 {
            return self.next_id.fetchAdd(1, .monotonic);
        }

        /// What the name `name` in the directory `parent` is, if kept, and
        /// a link's target, if kept, copied into `target` as far as it
        /// fits. Takes no lock.
        pub fn find(self: *Self, parent: u64, name: []const u8, fold: bool, target: []u8) ?Info {
            const h = hashOf(self.seed, parent, name, fold);
            const token = Env.readBegin();
            defer Env.readEnd(token);
            var it = self.chains[self.chainOf(h)].load(.seq_cst);
            while (it) |e| : (it = e.next.load(.seq_cst)) {
                if (!e.same(h, parent, name, fold)) continue;
                // Written only when it changes: a name every CPU looks up
                // stays in every CPU's cache.
                if (!e.used.load(.monotonic)) e.used.store(true, .monotonic);
                var target_len: ?usize = null;
                if (e.target_len != NO_TARGET) {
                    const t = e.target();
                    const n = @min(t.len, target.len);
                    @memcpy(target[0..n], t[0..n]);
                    target_len = t.len;
                }
                return .{ .kind = e.kind, .id = e.id, .handle = e.handle, .fifo = e.fifo, .lower = e.lower, .target_len = target_len };
            }
            return null;
        }

        /// Keep what `found` says of `name` in `parent`, if `gen` is still
        /// `seen` (no change of a name began since the caller asked the
        /// filesystem: the top of the file). The id of the entry for it,
        /// or null if nothing was kept (a change came between, no memory,
        /// a name too long, nothing known).
        pub fn insert(self: *Self, parent: u64, name: []const u8, fold: bool, found: *const Found, gen: *const std.atomic.Value(u64), seen: u64) ?u64 {
            if (found.kind == .unknown or name.len == 0 or name.len > std.math.maxInt(u8)) return null;
            const e = makeEntry(if (found.id != 0) found.id else self.newId(), hashOf(self.seed, parent, name, fold), parent, name, found) orelse return null;
            const chain = self.chainOf(e.hash);
            const g = self.groupOf(chain);
            var kept: ?u64 = null;
            var unused: ?*Entry = e;
            var batch: ?*Entry = null;
            {
                const held = g.lock.acquire();
                defer g.lock.release(held);
                if (gen.load(.acquire) == seen) {
                    if (self.replaceLocked(g, chain, e, fold)) |same_id| {
                        kept = same_id; // the entry there says as much
                    } else {
                        // Room made before the entry is put in: the hand
                        // takes others, never the one just asked for (an
                        // unmarked entry, which it found first where it
                        // stood at the entry's chain).
                        const after = g.count + 1;
                        if (Env.memoryLow()) {
                            self.evictLocked(g, chain % GROUPS, after / 2);
                        } else if (after > self.group_limit) {
                            self.evictLocked(g, chain % GROUPS, after - self.group_limit);
                        }
                        e.next.store(self.chains[chain].load(.monotonic), .monotonic);
                        self.chains[chain].store(e, .release);
                        g.count += 1;
                        unused = null;
                        kept = e.id;
                    }
                }
                batch = takeBatch(g, false);
            }
            if (unused) |x| Env.allocator().free(x.block());
            freeBatch(batch);
            return kept;
        }

        fn makeEntry(id: u64, hash: u32, parent: u64, name: []const u8, found: *const Found) ?*Entry {
            const target: ?[]const u8 = if (found.target) |t| (if (t.len <= MAX_TARGET) t else null) else null;
            const target_len: usize = if (target) |t| t.len else 0;
            const mem = Env.allocator().alignedAlloc(u8, .of(Entry), Entry.size(name.len, target_len)) catch return null;
            const e: *Entry = @ptrCast(mem.ptr);
            e.* = .{
                .parent = parent,
                .id = id,
                .handle = found.handle,
                .fifo = found.fifo,
                .hash = hash,
                .target_len = if (target) |t| @intCast(t.len) else NO_TARGET,
                .name_len = @intCast(name.len),
                .kind = found.kind,
                .lower = found.lower,
            };
            @memcpy(e.bytes()[0..name.len], name);
            if (target) |t| @memcpy(e.bytes()[name.len..][0..t.len], t);
            return e;
        }

        /// Under the lock of `g`, the group of `chain`: the id of an entry
        /// there for the name of `new` that says no less (so `new` is not
        /// needed); else the entry there for it, if any, retired, and null.
        fn replaceLocked(self: *Self, g: *Group, chain: usize, new: *Entry, fold: bool) ?u64 {
            var at = &self.chains[chain];
            while (at.load(.monotonic)) |e| : (at = &e.next) {
                if (!e.same(new.hash, new.parent, new.name(), fold)) continue;
                if (e.kind == new.kind and e.handle == new.handle and e.fifo == new.fifo and e.lower == new.lower and
                    (e.target_len != NO_TARGET or new.target_len == NO_TARGET)) return e.id;
                self.dropLocked(g, at, e);
                return null;
            }
            return null;
        }

        /// The entry for `name` in `parent` goes, if there is one.
        pub fn remove(self: *Self, parent: u64, name: []const u8, fold: bool) void {
            const h = hashOf(self.seed, parent, name, fold);
            const chain = self.chainOf(h);
            const g = self.groupOf(chain);
            var batch: ?*Entry = null;
            {
                const held = g.lock.acquire();
                defer g.lock.release(held);
                var at = &self.chains[chain];
                while (at.load(.monotonic)) |e| : (at = &e.next) {
                    if (!e.same(h, parent, name, fold)) continue;
                    unlinkRetire(g, at, e);
                    break;
                }
                batch = takeBatch(g, false);
            }
            freeBatch(batch);
        }

        /// `e`, which `at` points to, out of its chain (its own `next`
        /// left for a lookup standing on it), and freed after the read
        /// sections that may see it.
        ///
        /// The store is sequentially consistent, as `find`'s loads and the
        /// environment's `readBegin` and `synchronize` are: a release store
        /// would let `synchronize` read a CPU's count before the store is
        /// seen (x86 lets a load pass an earlier store to another address,
        /// the store still in the CPU's store buffer), and a read section
        /// begun just then would still find `e` after it is freed. In the
        /// one order of all four, either `synchronize` sees the section, or
        /// the section begins after the store and does not find `e`
        /// (`tests/models/names_grace.zig`).
        fn unlinkRetire(g: *Group, at: *std.atomic.Value(?*Entry), e: *Entry) void {
            at.store(e.next.load(.monotonic), .seq_cst);
            g.count -= 1;
            e.retired_next = g.retired;
            g.retired = e;
            g.retired_count += 1;
        }

        /// The retired entries of `g` (locked) to free, if there are enough
        /// of them (or any, with `all`).
        fn takeBatch(g: *Group, all: bool) ?*Entry {
            if (g.retired_count == 0 or (!all and g.retired_count < RETIRE_BATCH)) return null;
            const list = g.retired;
            g.retired = null;
            g.retired_count = 0;
            return list;
        }

        /// Free `list` once no read section can see its entries. With no
        /// lock held.
        fn freeBatch(list: ?*Entry) void {
            var it = list orelse return;
            Env.synchronize();
            while (true) {
                const next = it.retired_next;
                Env.allocator().free(it.block());
                it = next orelse return;
            }
        }

        /// Under the lock of group `gi` (`g`): up to `want` entries not used
        /// since the hand last came by retired, the hand going round the
        /// group's chains at most twice.
        fn evictLocked(self: *Self, g: *Group, gi: usize, want: usize) void {
            const n = self.chains.len / GROUPS;
            var evicted: usize = 0;
            var looked: usize = 0;
            while (evicted < want and looked < 2 * n) : (looked += 1) {
                const chain = gi + GROUPS * g.hand;
                g.hand = (g.hand + 1) % n;
                var at = &self.chains[chain];
                while (at.load(.monotonic)) |e| {
                    if (e.used.load(.monotonic)) {
                        e.used.store(false, .monotonic);
                        at = &e.next;
                        continue;
                    }
                    self.dropLocked(g, at, e);
                    evicted += 1;
                    if (evicted >= want) return;
                }
            }
        }

        /// Half of every group's entries let go of, those not used lately
        /// first: when memory is short.
        pub fn shrink(self: *Self) void {
            for (&self.groups, 0..) |*g, gi| {
                var batch: ?*Entry = null;
                {
                    const held = g.lock.acquire();
                    defer g.lock.release(held);
                    self.evictLocked(g, gi, (g.count + 1) / 2);
                    batch = takeBatch(g, true);
                }
                freeBatch(batch);
            }
        }

        /// Every entry let go of.
        pub fn clear(self: *Self) void {
            for (&self.groups, 0..) |*g, gi| {
                var batch: ?*Entry = null;
                {
                    const held = g.lock.acquire();
                    defer g.lock.release(held);
                    var chain = gi;
                    while (chain < self.chains.len) : (chain += GROUPS) {
                        while (self.chains[chain].load(.monotonic)) |e| {
                            self.dropLocked(g, &self.chains[chain], e);
                        }
                    }
                    batch = takeBatch(g, true);
                }
                freeBatch(batch);
            }
        }

        /// How many entries are kept.
        pub fn count(self: *Self) usize {
            var n: usize = 0;
            for (&self.groups) |*g| {
                const held = g.lock.acquire();
                defer g.lock.release(held);
                n += g.count;
            }
            return n;
        }

        /// Retired entries not yet freed: for tests.
        pub fn retiredCount(self: *Self) usize {
            var n: usize = 0;
            for (&self.groups) |*g| {
                const held = g.lock.acquire();
                defer g.lock.release(held);
                n += g.retired_count;
            }
            return n;
        }
    };
}
