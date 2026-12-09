//! The tree of myfs: one B+tree of items sorted by key, copied on write.
//!
//! Nodes are read when a search reaches them, checked whole (checksum
//! against the parent's pointer, header, level, every key ordered and
//! within the range the parent gives it, values laid out as an encoder
//! lays them), and kept decoded in memory. A node that is changed becomes
//! dirty: its old block goes back to the store (which does not hand it out
//! again before the next commit is on the medium) and the node gets a new
//! block when it is written, at the commit. So the tree on the device is
//! never changed in place; a commit writes the dirty nodes, children
//! before parents, each parent holding its children's new blocks and
//! checksums, and the root's pointer goes into the superblock.
//!
//! An internal node's entry `i` holds a key `k_i` and a child whose keys
//! lie in `[k_i, k_{i+1})` (the last up to the node's own upper bound).
//! A key inserted below `k_0` lowers `k_0` on the way down; removing an
//! entry changes no other key.
//!
//! Depth is bounded (`format.MAX_LEVEL`), so every walk down is bounded,
//! and the few recursive functions recurse at most that deep.

const std = @import("std");
const format = @import("format.zig");
const Key = format.Key;
const Ptr = format.Ptr;
const BLOCK = format.BLOCK;

pub const Error = error{
    Corrupt,
    Io,
    NoSpace,
    OutOfMemory,
};

/// Where nodes come from and go to: the volume.
pub const Store = struct {
    ctx: *anyopaque,
    /// Read block `block` of the volume into `buf`.
    read: *const fn (ctx: *anyopaque, block: u64, buf: *[BLOCK]u8) Error!void,
    /// Write `buf` to block `block`.
    write: *const fn (ctx: *anyopaque, block: u64, buf: *const [BLOCK]u8) Error!void,
    /// A free block for a node.
    alloc: *const fn (ctx: *anyopaque) Error!u64,
    /// A node's old block is no longer in the tree being built.
    free: *const fn (ctx: *anyopaque, block: u64) Error!void,
    /// The range of blocks nodes may be in.
    first: u64,
    end: u64,
};

/// An item of a leaf: its key and its value.
pub const Item = struct {
    key: Key,
    value: []u8,
};

/// A child of an inner node: its first key, where it is on the device,
/// and the node itself once it is read.
pub const Child = struct {
    key: Key,
    /// Where the child is on the device; meaningless while `node` is dirty.
    ptr: Ptr,
    node: ?*Node = null,
};

/// A tree node in memory: a leaf's items or an inner node's children.
pub const Node = struct {
    level: u8,
    /// Changed since it was read: its old block is freed, and it gets a
    /// new one at the commit.
    dirty: bool,
    items: std.ArrayList(Item) = .empty,
    children: std.ArrayList(Child) = .empty,
    /// For a leaf: the bytes its items take in a block (headers and values).
    bytes: usize = 0,
    /// The block it was read from, while it is clean.
    block: u64 = 0,
    /// When it was last walked through, by the tree's clock (`Tree.trim`).
    used: u32 = 0,

    fn fits(n: *const Node) bool {
        return if (n.level == 0) n.bytes <= format.NODE_ROOM else n.children.items.len <= format.MAX_CHILDREN;
    }

    fn underfull(n: *const Node) bool {
        return if (n.level == 0) n.bytes < format.NODE_ROOM / 4 else n.children.items.len < format.MAX_CHILDREN / 4;
    }

    fn empty(n: *const Node) bool {
        return if (n.level == 0) n.items.items.len == 0 else n.children.items.len == 0;
    }
};

/// An item found: its key, and its value, which stays valid until the tree
/// is next changed or trimmed.
pub const Found = struct {
    key: Key,
    value: []const u8,
};

/// Nodes kept in memory before `trim` lets go of the clean ones.
pub const KEEP_NODES = 256;

/// The volume's B+tree, copied on write: nodes read as they are needed,
/// changed in memory, and written to new blocks at the commit.
pub const Tree = struct {
    gpa: std.mem.Allocator,
    store: Store,
    root: Child,
    root_level: u8,
    /// The generation of the commit the tree on the device is from: no node
    /// read can be newer.
    generation: u64,
    /// Nodes in memory, and how many of them are dirty (each needs a block
    /// at the commit).
    loaded: usize = 0,
    /// Nodes read and decoded (`load`): for tests of what is kept.
    loads: u64 = 0,
    dirty: usize = 0,
    /// Counts the changes made to the tree (`put`, `delete`): what was
    /// found in it holds for as long as this stands still.
    changes: u64 = 0,
    /// For `trim`: the clock nodes' last use is told by (it counts
    /// calls), how many nodes are kept, how many there must be before
    /// the next pass, and how long unused a node is let go of.
    clock: u32 = 0,
    keep: usize = KEEP_NODES,
    trim_at: usize = KEEP_NODES,
    trim_age: u32 = 64,
    scratch: *[BLOCK]u8,
    /// The way down to the leaf a change is made in (`walkDirty`), for
    /// what the change does on the way back up (`splitUp`, `mergeUp`).
    /// Here, not in the frame of `put` or `delete` (a third of each): one
    /// change is made at a time, and the frames are deep below a system
    /// call.
    path: *[format.MAX_LEVEL + 1]Step,
    /// Readers walk the tree in parallel (`Volume.shared_readers`): `load`
    /// and `touch` change only what they share atomically, and `trim`
    /// is left to the caller (`wantsTrim`).
    shared: bool = false,

    /// The tree whose root is at `root`, at `level` (0: a leaf), as the commit
    /// of `generation` wrote it.
    pub fn init(gpa: std.mem.Allocator, store: Store, root: Ptr, level: u8, generation: u64) Error!Tree {
        const scratch = try gpa.create([BLOCK]u8);
        errdefer gpa.destroy(scratch);
        const path = try gpa.create([format.MAX_LEVEL + 1]Step);
        return .{
            .path = path,
            .gpa = gpa,
            .store = store,
            .root = .{ .key = Key.min, .ptr = root },
            .root_level = level,
            .generation = generation,
            .scratch = scratch,
        };
    }

    /// An empty tree (a leaf with nothing in it), for a new volume.
    pub fn initEmpty(gpa: std.mem.Allocator, store: Store) Error!Tree {
        var t = try init(gpa, store, .{ .block = 0, .csum = 0 }, 0, 0);
        errdefer t.deinit();
        const n = try t.newNode(0);
        t.root.node = n;
        return t;
    }

    /// Free the nodes held in memory.
    pub fn deinit(t: *Tree) void {
        if (t.root.node) |n| t.freeSubtree(n);
        t.root.node = null;
        t.gpa.destroy(t.scratch);
        t.gpa.destroy(t.path);
    }

    fn newNode(t: *Tree, level: u8) Error!*Node {
        const n = try t.gpa.create(Node);
        n.* = .{ .level = level, .dirty = true, .used = t.clock };
        _ = @atomicRmw(usize, &t.loaded, .Add, 1, .monotonic);
        t.dirty += 1;
        return n;
    }

    /// Free a node and what it holds in memory (not on the device).
    fn freeNode(t: *Tree, n: *Node) void {
        for (n.items.items) |it| t.gpa.free(it.value);
        n.items.deinit(t.gpa);
        n.children.deinit(t.gpa);
        if (n.dirty) t.dirty -= 1;
        _ = @atomicRmw(usize, &t.loaded, .Sub, 1, .monotonic);
        t.gpa.destroy(n);
    }

    fn freeSubtree(t: *Tree, n: *Node) void {
        for (n.children.items) |c| if (c.node) |cn| t.freeSubtree(cn);
        t.freeNode(n);
    }

    /// Let go of clean nodes in memory when there are more than `keep`
    /// (`KEEP_NODES`, or what `keepNodes` said). A clean node has only
    /// clean nodes below it (a change dirties the whole path to the root).
    ///
    /// Not every clean node, as it was (then a tree of more nodes than may
    /// be kept, a directory of 10 000 names, was read, checked and decoded
    /// again at every call: `load` and the allocator were half of a
    /// lookup's time): the ones used longest ago. Each node says when it
    /// was last walked through (`Node.used`, by the tree's clock, which
    /// counts calls); a pass lets go of the clean nodes not used for
    /// `trim_age` calls, from the leaves up. If that leaves too many, the
    /// age is halved for the next pass, which comes when a quarter more
    /// have been read; with few left it doubles again.
    /// More nodes in memory than kept: `trim` would let some go.
    pub fn wantsTrim(t: *const Tree) bool {
        return @atomicLoad(usize, &t.loaded, .monotonic) > @atomicLoad(usize, &t.trim_at, .monotonic);
    }

    pub fn trim(t: *Tree) void {
        t.clock +%= 1;
        if (t.loaded <= t.trim_at) return;
        _ = t.trimOld(&t.root);
        if (t.loaded > t.keep) {
            t.trim_age = @max(t.trim_age / 2, 1);
            @atomicStore(usize, &t.trim_at, t.loaded + t.keep / 4, .monotonic);
        } else {
            @atomicStore(usize, &t.trim_at, t.keep, .monotonic);
            if (t.loaded < t.keep / 2) t.trim_age = @min(t.trim_age * 2, 1 << 20);
        }
    }

    /// Let go of what is below `c` and old (`trim`), and of its node if
    /// that leaves it with nothing in memory below it and it is old and
    /// clean itself. True if nothing of it is in memory any more.
    fn trimOld(t: *Tree, c: *Child) bool {
        const n = c.node orelse return true;
        var all = true;
        for (n.children.items) |*below| {
            if (!t.trimOld(below)) all = false;
        }
        if (!all or n.dirty or t.clock -% n.used <= t.trim_age) return false;
        t.freeNode(n);
        c.node = null;
        return true;
    }

    /// Let go of every clean node in memory with nothing dirty below it,
    /// old or not (for tests: the next walk reads the tree in again).
    pub fn dropClean(t: *Tree) void {
        _ = t.dropBelow(&t.root);
    }

    fn dropBelow(t: *Tree, c: *Child) bool {
        const n = c.node orelse return true;
        var all = true;
        for (n.children.items) |*below| {
            if (!t.dropBelow(below)) all = false;
        }
        if (!all or n.dirty) return false;
        t.freeNode(n);
        c.node = null;
        return true;
    }

    /// Keep about `n` nodes in memory (at least `KEEP_NODES`): for a
    /// caller that knows how much memory there is.
    pub fn keepNodes(t: *Tree, n: usize) void {
        t.keep = @max(n, KEEP_NODES);
        t.trim_at = t.keep;
    }

    // -----------------------------------------------------------------
    // Reading nodes

    /// `n` was walked through now (`trim`'s clock). With readers in
    /// parallel its last use is written only when it moved, so readers of
    /// the nodes in memory write nothing they share.
    fn touch(t: *Tree, n: *Node) void {
        if (!t.shared) {
            n.used = t.clock;
            return;
        }
        const now = @atomicLoad(u32, &t.clock, .monotonic);
        if (@atomicLoad(u32, &n.used, .monotonic) != now) @atomicStore(u32, &n.used, now, .monotonic);
    }

    /// The node `c` points to, read and checked if it is not in memory:
    /// it must have level `level` and keys in `[lo, hi)` (`hi` null: no
    /// bound above). With readers in parallel (`shared`) it is read into
    /// a buffer of the caller's own, and hung on `c` only if no other
    /// reader did first (else the other's is taken, and this one freed).
    fn load(t: *Tree, c: *Child, level: u8, hi: ?*const Key, is_root: bool) Error!*Node {
        if (@atomicLoad(?*Node, &c.node, .acquire)) |n| {
            t.touch(n);
            return n;
        }
        const ptr = c.ptr;
        if (ptr.block < t.store.first or ptr.block >= t.store.end) return error.Corrupt;
        const buf = if (t.shared) try t.gpa.create([BLOCK]u8) else t.scratch;
        defer if (t.shared) t.gpa.destroy(buf);
        try t.store.read(t.store.ctx, ptr.block, buf);
        const n = try t.readNode(buf, ptr, level);
        errdefer t.freeNode(n);
        try t.decodeNode(n, buf, ptr.block, &c.key, hi, is_root);
        return t.hang(c, n);
    }

    /// For `load`: an empty node of `level` for the block `ptr` points
    /// to, read into `buf`, if its checksum is right. (The node's making
    /// and its hanging are functions of their own: `load`'s frame is on
    /// the stack while the block is read, deep through the page cache.)
    noinline fn readNode(t: *Tree, buf: *const [BLOCK]u8, ptr: Ptr, level: u8) Error!*Node {
        if (format.crc(buf) != ptr.csum) return error.Corrupt;
        const n = try t.gpa.create(Node);
        n.* = .{ .level = level, .dirty = false, .block = ptr.block, .used = @atomicLoad(u32, &t.clock, .monotonic) };
        _ = @atomicRmw(u64, &t.loads, .Add, 1, .monotonic);
        _ = @atomicRmw(usize, &t.loaded, .Add, 1, .monotonic);
        return n;
    }

    /// For `load`: the node `n`, decoded, hung on `c`; or the one another
    /// reader hung there first.
    noinline fn hang(t: *Tree, c: *Child, n: *Node) *Node {
        if (!t.shared) {
            c.node = n;
            return n;
        }
        if (@cmpxchgStrong(?*Node, &c.node, null, n, .acq_rel, .acquire)) |got| {
            const first = got.?;
            t.freeNode(n);
            t.touch(first);
            return first;
        }
        // The clock moves with what is read in: nodes not walked through
        // while many others were read are the old ones.
        _ = @atomicRmw(u32, &t.clock, .Add, 1, .monotonic);
        return n;
    }

    fn decodeNode(t: *Tree, n: *Node, b: *const [BLOCK]u8, block: u64, lo: *const Key, hi: ?*const Key, is_root: bool) Error!void {
        const h = try format.NodeHeader.decode(b, block, n.level, @atomicLoad(u64, &t.generation, .acquire));
        const count: usize = h.count;
        // Each kind in a function of its own: a node is read deep below a
        // system call, and the two together made one large frame.
        // The memory for what it holds is taken here, not in them: the
        // allocator goes as deep under this frame as the block's read
        // went under `load`'s, and theirs are the larger.
        if (n.level == 0) {
            if (count == 0 and !is_root) return error.Corrupt;
            try n.items.ensureTotalCapacity(t.gpa, count);
            return t.decodeLeaf(n, b, count, lo, hi);
        }
        if (count == 0 or (is_root and count < 2)) return error.Corrupt;
        try n.children.ensureTotalCapacity(t.gpa, count);
        return t.decodeInternal(n, b, count, lo, hi);
    }

    /// Where `decodeLeaf` is in a block: the end of the values not yet
    /// seen, and the last key.
    const LeafAt = struct { end: usize = BLOCK, prev: ?Key = null };

    noinline fn decodeLeaf(t: *Tree, n: *Node, b: *const [BLOCK]u8, count: usize, lo: *const Key, hi: ?*const Key) Error!void {
        var at: LeafAt = .{};
        for (0..count) |i| {
            // (The item looked at in a function of its own: the copy of
            // its value is made under this frame, which so holds no more
            // than the loop.)
            const item = n.items.addOneAssumeCapacity();
            const value = leafItem(b, i, count, &at, lo, hi, &item.key) catch |e| {
                n.items.items.len -= 1;
                return e;
            };
            const v = t.gpa.alloc(u8, value.len) catch |e| {
                n.items.items.len -= 1;
                return e;
            };
            @memcpy(v, value);
            item.value = v;
            n.bytes += format.ITEM_SIZE + value.len;
        }
    }

    /// For `decodeLeaf`: item `i` of the `count` in block `b`, checked:
    /// its key into `key`, its value (in `b`) returned, `at` moved on.
    fn leafItem(b: *const [BLOCK]u8, i: usize, count: usize, at: *LeafAt, lo: *const Key, hi: ?*const Key, key: *Key) Error![]const u8 {
        const headers_end = format.NODE_HEADER + count * format.ITEM_SIZE;
        const head = format.NODE_HEADER + i * format.ITEM_SIZE;
        const k = Key.decode(b[head..][0..Key.SIZE]);
        const voff: usize = format.get(u16, b, head + Key.SIZE);
        const vsize: usize = format.get(u16, b, head + Key.SIZE + 2);
        // Values are packed from the end of the block down, in the
        // order of the items, with nothing between them.
        if (voff + vsize != at.end or voff < headers_end) return error.Corrupt;
        at.end = voff;
        try checkKey(k, at.prev, lo, hi);
        at.prev = k;
        key.* = k;
        return b[voff..][0..vsize];
    }

    noinline fn decodeInternal(t: *Tree, n: *Node, b: *const [BLOCK]u8, count: usize, lo: *const Key, hi: ?*const Key) Error!void {
        var prev: ?Key = null;
        {
            for (0..count) |i| {
                const at = format.NODE_HEADER + i * format.CHILD_SIZE;
                const key = Key.decode(b[at..][0..Key.SIZE]);
                try checkKey(key, prev, lo, hi);
                prev = key;
                const blk = format.get(u64, b, at + Key.SIZE);
                if (blk < t.store.first or blk >= t.store.end) return error.Corrupt;
                n.children.appendAssumeCapacity(.{
                    .key = key,
                    .ptr = .{ .block = blk, .csum = format.get(u32, b, at + Key.SIZE + 8) },
                });
            }
        }
    }

    fn checkKey(key: Key, prev: ?Key, lo: *const Key, hi: ?*const Key) Error!void {
        if (key.lt(lo.*)) return error.Corrupt;
        if (hi) |h| if (!key.lt(h.*)) return error.Corrupt;
        if (prev) |p| if (!p.lt(key)) return error.Corrupt;
    }

    fn rootNode(t: *Tree) Error!*Node {
        return t.load(&t.root, t.root_level, null, true);
    }

    /// The index of the child of `n` whose range holds `key`.
    fn childIndex(n: *const Node, key: Key) usize {
        const ch = n.children.items;
        var lo: usize = 0;
        var hi: usize = ch.len;
        // The last entry whose key is at most `key` (or the first).
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (key.lt(ch[mid].key)) hi = mid else lo = mid;
        }
        return lo;
    }

    /// The index of the first item of leaf `n` not below `key`.
    fn itemIndex(n: *const Node, key: Key) usize {
        const it = n.items.items;
        var lo: usize = 0;
        var hi: usize = it.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (it[mid].key.lt(key)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// The first item whose key is `key` or after it, or null.
    pub fn findGE(t: *Tree, key_in: Key) Error!?Found {
        var key = key_in;
        // Each round walks down once; a round that finds nothing in its
        // leaf starts again at the leaf's upper bound, which is further
        // on, so there are at most as many rounds as leaves.
        var hi: ?Key = null;
        while (true) {
            const n = try t.leafFor(&key, &hi);
            const i = itemIndex(n, key);
            if (i < n.items.items.len) {
                const it = n.items.items[i];
                return .{ .key = it.key, .value = it.value };
            }
            key = hi orelse return null;
        }
    }

    /// The items from `key_in` on, in order, each handed to `each` until
    /// it says no more (false) or the tree ends: `findGE` for each, with
    /// one walk down the tree a leaf, not one an item. `each` changes
    /// nothing of the tree; an item's value is good while it runs.
    pub fn scan(t: *Tree, key_in: Key, ctx: anytype, comptime each: anytype) !void {
        var key = key_in;
        var hi: ?Key = null;
        while (true) {
            const n = try t.leafFor(&key, &hi);
            var i = itemIndex(n, key);
            while (i < n.items.items.len) : (i += 1) {
                const it = &n.items.items[i];
                const f: Found = .{ .key = it.key, .value = it.value };
                if (!try each(ctx, &f)) return;
            }
            key = hi orelse return;
        }
    }

    /// `findGE` into `out`: true if there is one. For the lookups deep
    /// under a path walk: the key comes by pointer, and the answer is not
    /// carried back through optionals and error unions, each a copy in a
    /// frame.
    pub fn findInto(t: *Tree, key_in: *const Key, out: *Found) Error!bool {
        var key = key_in.*;
        var hi: ?Key = null;
        while (true) {
            const n = try t.leafFor(&key, &hi);
            if (leafItemFrom(n, &key, out)) return true;
            key = hi orelse return false;
        }
    }

    /// For `findInto`: the first item of leaf `n` not below `key`, if it
    /// has one.
    fn leafItemFrom(n: *const Node, key: *const Key, out: *Found) bool {
        const i = itemIndex(n, key.*);
        if (i >= n.items.items.len) return false;
        const it = &n.items.items[i];
        out.* = .{ .key = it.key, .value = it.value };
        return true;
    }

    /// The leaf whose range holds `key.*`, read as needed; its upper bound
    /// into `hi` (null: none). By pointer and on its own: `findGE` is in
    /// every lookup, deep below a system call.
    noinline fn leafFor(t: *Tree, key: *const Key, hi: *?Key) Error!*Node {
        var n = try t.rootNode();
        // The bound above, where it is kept: a key of a node on the way
        // down (nothing changes them while a reader walks).
        var above: ?*const Key = null;
        while (n.level > 0) {
            const i = childIndex(n, key.*);
            const ch = n.children.items;
            if (i + 1 < ch.len) above = &ch[i + 1].key;
            n = try t.load(&ch[i], n.level - 1, above, false);
        }
        hi.* = if (above) |k| k.* else null;
        return n;
    }

    /// The value of the item with key `key`, or null.
    pub fn get(t: *Tree, key: Key) Error!?[]const u8 {
        var f: Found = undefined;
        if (!try t.findInto(&key, &f)) return null;
        return if (f.key.eql(key)) f.value else null;
    }

    // -----------------------------------------------------------------
    // Changing the tree

    fn makeDirty(t: *Tree, n: *Node) Error!void {
        if (n.dirty) return;
        try t.store.free(t.store.ctx, n.block);
        n.dirty = true;
        t.dirty += 1;
    }

    const Step = struct { node: *Node, index: usize, hi: ?Key };
    const no_key: ?Key = null;

    /// Walk down to the leaf for `key`, making every node on the way
    /// dirty. `path[l]` is the node at level `l`, the index of the child
    /// taken (for the leaf: unused) and the node's upper bound. Returns
    /// the root's level.
    fn walkDirty(t: *Tree, key: *const Key) Error!u8 {
        // (What is noted of each step is noted in `stepDown`, not here:
        // this frame is on the stack while a node is read, deep through
        // the page cache.)
        var n = try t.rootNode();
        try t.makeDirty(n);
        const top = n.level;
        var hi: ?*const Key = null;
        while (n.level > 0) {
            const c = t.stepDown(n, key, &hi);
            const below = try t.load(c, n.level - 1, hi, false);
            try t.makeDirty(below);
            // A key below every key of the node: the first entry's key
            // comes down to it, so that no child holds a key below its
            // entry's.
            if (key.lt(c.key)) c.key = key.*;
            n = below;
        }
        t.path[0] = .{ .node = n, .index = 0, .hi = if (hi) |k| k.* else null };
        return top;
    }

    /// For `walkDirty`: the child of `n` that `key` is under, with `n`'s
    /// step noted in the path (its upper bound is `hi.*`), and `hi` moved
    /// to the child's.
    fn stepDown(t: *Tree, n: *Node, key: *const Key, hi: *?*const Key) *Child {
        const i = childIndex(n, key.*);
        t.path[n.level] = .{ .node = n, .index = i, .hi = if (hi.*) |k| k.* else null };
        const ch = n.children.items;
        if (i + 1 < ch.len) hi.* = &ch[i + 1].key;
        return &ch[i];
    }

    /// Insert `value` at `key`, or replace the value there.
    pub fn put(t: *Tree, key: Key, value: []const u8) Error!void {
        std.debug.assert(format.ITEM_SIZE + value.len <= format.NODE_ROOM / 4);
        t.changes +%= 1; // (also if it fails halfway: nothing found before is trusted)
        const v = try t.gpa.dupe(u8, value);
        errdefer t.gpa.free(v);
        const top = try t.walkDirty(&key);
        // (The item put in a function of its own, as `stepDown`.)
        return t.putIn(&key, v, top);
    }

    /// For `put`: `v` (the tree's now) at `key` in the leaf the walk came
    /// to, and what no longer fits split.
    fn putIn(t: *Tree, key_in: *const Key, v: []u8, top: u8) Error!void {
        const key = key_in.*;
        const leaf = t.path[0].node;
        const i = itemIndex(leaf, key);
        if (i < leaf.items.items.len and leaf.items.items[i].key.eql(key)) {
            const old = leaf.items.items[i].value;
            leaf.bytes = leaf.bytes - old.len + v.len;
            leaf.items.items[i].value = v;
            t.gpa.free(old);
        } else {
            try leaf.items.insert(t.gpa, i, .{ .key = key, .value = v });
            leaf.bytes += format.ITEM_SIZE + v.len;
        }
        try t.splitUp(t.path, top);
    }

    /// Split every node on the path that no longer fits, from the leaf up;
    /// a root that splits gets a new root above it.
    fn splitUp(t: *Tree, path: *[format.MAX_LEVEL + 1]Step, top: u8) Error!void {
        var l: u8 = 0;
        while (true) : (l += 1) {
            const n = path[l].node;
            if (n.fits()) return;
            const right = try t.splitNode(n);
            const right_key = if (right.level == 0) right.items.items[0].key else right.children.items[0].key;
            if (l == top) {
                if (top == format.MAX_LEVEL) return error.NoSpace;
                const root = try t.newNode(top + 1);
                try root.children.append(t.gpa, .{ .key = Key.min, .ptr = undefined, .node = n });
                try root.children.append(t.gpa, .{ .key = right_key, .ptr = undefined, .node = right });
                t.root = .{ .key = Key.min, .ptr = undefined, .node = root };
                t.root_level = top + 1;
                return;
            }
            const p = path[l + 1];
            try p.node.children.insert(t.gpa, p.index + 1, .{ .key = right_key, .ptr = undefined, .node = right });
        }
    }

    /// Move the upper half of `n` into a new node, returned.
    fn splitNode(t: *Tree, n: *Node) Error!*Node {
        const right = try t.newNode(n.level);
        errdefer t.freeNode(right);
        if (n.level == 0) {
            // Split by bytes: each half then fits, since no item is more
            // than a quarter of a node.
            // A node that does not fit holds at least two items.
            const items = n.items.items;
            var acc: usize = format.ITEM_SIZE + items[0].value.len;
            var at: usize = 1;
            while (at + 1 < items.len) : (at += 1) {
                const s = format.ITEM_SIZE + items[at].value.len;
                if (acc + s > n.bytes / 2) break;
                acc += s;
            }
            try right.items.appendSlice(t.gpa, items[at..]);
            n.items.shrinkRetainingCapacity(at);
            right.bytes = n.bytes - acc;
            n.bytes = acc;
        } else {
            const at = n.children.items.len / 2;
            try right.children.appendSlice(t.gpa, n.children.items[at..]);
            n.children.shrinkRetainingCapacity(at);
        }
        return right;
    }

    /// Remove the item at `key`. False if there is none (nothing changes).
    pub fn delete(t: *Tree, key: Key) Error!bool {
        if ((try t.get(key)) == null) return false;
        t.changes +%= 1;
        const top = try t.walkDirty(&key);
        const leaf = t.path[0].node;
        const i = itemIndex(leaf, key);
        std.debug.assert(i < leaf.items.items.len and leaf.items.items[i].key.eql(key));
        const it = leaf.items.orderedRemove(i);
        leaf.bytes -= format.ITEM_SIZE + it.value.len;
        t.gpa.free(it.value);
        try t.mergeUp(t.path, top);
        return true;
    }

    /// From the leaf up: a node left empty goes from its parent; one left
    /// small is merged with a neighbour when both fit in one node. Then a
    /// root with a single child gives way to it.
    fn mergeUp(t: *Tree, path: *[format.MAX_LEVEL + 1]Step, top: u8) Error!void {
        var l: u8 = 0;
        while (l < top) : (l += 1) {
            // (What is looked at before the neighbours are read, and
            // what is done with them after, in `mergeWhich` and
            // `mergeTwo`: a neighbour not in memory is read from this
            // frame, the deepest a change of the tree goes.)
            const p = &path[l + 1];
            var left_i: usize = 0;
            switch (t.mergeWhich(path[l].node, p, &left_i)) {
                .emptied => continue,
                .stop => break,
                .merge => {},
            }
            const left = try t.loadSibling(p.node, left_i, &p.hi);
            const right = try t.loadSibling(p.node, left_i + 1, &p.hi);
            if (!try t.mergeTwo(p.node, left, right, left_i + 1)) break;
        }
        // A root with one child: the child is the root.
        while (t.root_level > 0) {
            const root = t.root.node.?;
            if (root.children.items.len != 1) break;
            const c = root.children.items[0];
            const child = c.node orelse try t.loadSibling(root, 0, &no_key);
            root.children.items[0].node = null;
            t.freeNode(root);
            t.root = .{ .key = Key.min, .ptr = c.ptr, .node = child };
            t.root_level -= 1;
        }
    }

    /// For `mergeUp`: node `n`, whose place in its parent is `p`. Empty,
    /// it goes from the parent (`emptied`); small, with a neighbour, the
    /// two to merge are children `left_i` and the next (`merge`); else
    /// nothing is to be done here or above (`stop`).
    fn mergeWhich(t: *Tree, n: *Node, p: *const Step, left_i: *usize) enum { emptied, stop, merge } {
        const siblings = &p.node.children;
        if (n.empty()) {
            _ = siblings.orderedRemove(p.index);
            t.freeNode(n);
            return .emptied;
        }
        if (!n.underfull()) return .stop;
        // Merge with the right neighbour, else the left one.
        if (p.index + 1 < siblings.items.len) {
            left_i.* = p.index;
        } else if (p.index > 0) {
            left_i.* = p.index - 1;
        } else return .stop;
        return .merge;
    }

    /// For `mergeUp`: `right`, child `right_i` of `parent`, emptied into
    /// `left`, the child before it, and freed, if the two fit in one
    /// node; false if they do not.
    fn mergeTwo(t: *Tree, parent: *Node, left: *Node, right: *Node, right_i: usize) Error!bool {
        const fits = if (left.level == 0)
            left.bytes + right.bytes <= format.NODE_ROOM
        else
            left.children.items.len + right.children.items.len <= format.MAX_CHILDREN;
        if (!fits) return false;
        try t.makeDirty(left);
        try t.makeDirty(right);
        if (left.level == 0) {
            try left.items.appendSlice(t.gpa, right.items.items);
            left.bytes += right.bytes;
            right.items.clearRetainingCapacity();
        } else {
            try left.children.appendSlice(t.gpa, right.children.items);
            right.children.clearRetainingCapacity();
        }
        _ = parent.children.orderedRemove(right_i);
        t.freeNode(right);
        return true;
    }

    /// Child `i` of `p`, read if it is not in memory, with the range `p`
    /// gives it; `p_hi` is `p`'s own upper bound.
    fn loadSibling(t: *Tree, p: *Node, i: usize, p_hi: *const ?Key) Error!*Node {
        const ch = p.children.items;
        if (ch[i].node) |n| return n;
        const hi: ?*const Key = if (i + 1 < ch.len) &ch[i + 1].key else if (p_hi.*) |*k| k else null;
        return t.load(&ch[i], p.level - 1, hi, false);
    }

    // -----------------------------------------------------------------
    // Writing

    /// Write every dirty node, children first, to blocks from the store,
    /// stamped with `generation`; the root's new pointer is `t.root.ptr`.
    pub fn writeDirty(t: *Tree, generation: u64) Error!void {
        const root = t.root.node orelse return;
        if (!root.dirty) return;
        t.root.ptr = try t.writeNode(root, generation);
    }

    fn writeNode(t: *Tree, n: *Node, generation: u64) Error!Ptr {
        for (n.children.items) |*c| {
            const cn = @atomicLoad(?*Node, &c.node, .acquire) orelse continue;
            if (cn.dirty) c.ptr = try t.writeNode(cn, generation);
        }
        const block = try t.store.alloc(t.store.ctx);
        const b = t.scratch;
        @memset(b, 0);
        if (n.level == 0) {
            var end: usize = BLOCK;
            for (n.items.items, 0..) |it, i| {
                const at = format.NODE_HEADER + i * format.ITEM_SIZE;
                var kb: [Key.SIZE]u8 = undefined;
                it.key.encode(&kb);
                @memcpy(b[at..][0..Key.SIZE], &kb);
                end -= it.value.len;
                format.put(u16, b, at + Key.SIZE, @intCast(end));
                format.put(u16, b, at + Key.SIZE + 2, @intCast(it.value.len));
                @memcpy(b[end..][0..it.value.len], it.value);
            }
            format.NodeHeader.encode(.{ .level = 0, .count = @intCast(n.items.items.len), .generation = generation, .block = block }, b);
        } else {
            for (n.children.items, 0..) |c, i| {
                const at = format.NODE_HEADER + i * format.CHILD_SIZE;
                var kb: [Key.SIZE]u8 = undefined;
                c.key.encode(&kb);
                @memcpy(b[at..][0..Key.SIZE], &kb);
                format.put(u64, b, at + Key.SIZE, c.ptr.block);
                format.put(u32, b, at + Key.SIZE + 8, c.ptr.csum);
            }
            format.NodeHeader.encode(.{ .level = n.level, .count = @intCast(n.children.items.len), .generation = generation, .block = block }, b);
        }
        const csum = format.crc(b);
        try t.store.write(t.store.ctx, block, b);
        n.dirty = false;
        n.block = block;
        t.dirty -= 1;
        return .{ .block = block, .csum = csum };
    }

    /// After a commit: the tree on the device is the one just written.
    /// What is in memory stays, clean.
    pub fn committed(t: *Tree, generation: u64) void {
        std.debug.assert(t.dirty == 0);
        // The nodes in memory stay: each is clean now, and the one its
        // block on the device holds (`writeNode` gave the dirty ones
        // theirs). Readers may be walking them meanwhile. (They were all
        // let go of here once, and read again by the next call.)
        @atomicStore(u64, &t.generation, generation, .release);
    }

    /// Blocks that removing or shrinking items with keys in `[lo, hi]` can
    /// need at the commit, at most: every clean node whose range meets
    /// those keys may be copied, and at each level a neighbour on either
    /// side may be merged into. Removing splits nothing. Reads the nodes
    /// it counts.
    pub fn removalCost(t: *Tree, lo: Key, hi: Key) Error!usize {
        const root = try t.rootNode();
        const height: usize = @as(usize, t.root_level) + 1;
        return try t.countRange(root, null, lo, hi) + 2 * height;
    }

    fn countRange(t: *Tree, n: *Node, n_hi: ?Key, lo: Key, hi: Key) Error!usize {
        var count: usize = @intFromBool(!n.dirty);
        if (n.level == 0) return count;
        for (n.children.items, 0..) |*c, i| {
            const c_hi: ?Key = if (i + 1 < n.children.items.len) n.children.items[i + 1].key else n_hi;
            // The child holds keys in [c.key, c_hi): does that meet [lo, hi]?
            if (hi.lt(c.key)) break;
            if (c_hi) |h| if (!lo.lt(h)) continue;
            const child = try t.load(c, n.level - 1, if (c_hi) |*k| k else null, false);
            count += try t.countRange(child, c_hi, lo, hi);
        }
        return count;
    }

    /// Dirty nodes, at most, that changing `items` items more can add
    /// before the next commit: each change dirties a path from the root,
    /// may split a node at each level, and may add a root.
    pub fn worstCase(t: *const Tree, items: usize) usize {
        const height: usize = @as(usize, t.root_level) + 1;
        return items * (2 * height + 2);
    }
};
