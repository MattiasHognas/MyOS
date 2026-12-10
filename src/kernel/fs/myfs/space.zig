//! The free-space map of myfs: a bit for each block, set when the block
//! is used, kept on the device in two copies that take turns with the two
//! superblocks.
//!
//! The commit of generation `g` writes superblock `g % 2` and brings map
//! `g % 2` up to date first; so the map a superblock names is never the one
//! being written while that superblock is the newest. Only the bitmap
//! blocks that changed since that copy was last written are written, and
//! the index blocks that hold their checksums; the superblock holds the
//! index blocks' checksums. (A copy whose last state is not known, after
//! the volume is opened or made, is written whole the first time.)
//!
//! In memory there are two bitmaps: `working`, what the tree being built
//! uses, and `durable`, what the newest commit on the medium uses. A block
//! is handed out only if it is free in both: a block that the tree of the
//! last commit still uses is not overwritten before the next commit is on
//! the medium, so a crash in between finds the last commit whole. That is
//! the rule ZFS's deferred frees and btrfs's pinned extents keep, with the
//! simplest bookkeeping.

const std = @import("std");
const format = @import("format.zig");
const BLOCK = format.BLOCK;

pub const Error = error{ Corrupt, Io, NoSpace, OutOfMemory };

/// Reading and writing whole blocks of the volume.
pub const Io = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, block: u64, buf: *[BLOCK]u8) Error!void,
    write: *const fn (ctx: *anyopaque, block: u64, buf: *const [BLOCK]u8) Error!void,
};

/// The free-space map: `working` as the changes since the last commit
/// have it, `durable` as the last commit left it (a block freed is not
/// handed out until the commit that freed it is on the medium).
pub const Space = struct {
    gpa: std.mem.Allocator,
    layout: format.Layout,
    working: []u8,
    durable: []u8,
    /// For each bitmap block, the generation that last changed it in
    /// `working`, and its checksum as it was when last written.
    changed: []u64,
    csums: []u32,
    /// The checksums of each copy's index blocks as they are on the device.
    index_csums: [2][]u32,
    /// The generation whose state each copy holds; 0: not known.
    region_gen: [2]u64 = .{ 0, 0 },
    /// The generation being built.
    generation: u64,
    /// Bits set in `working`.
    used: u64,
    /// Blocks free in both bitmaps: what can be handed out now.
    free_now: u64,
    /// Where the next search for a free block starts.
    cursor: u64,
    /// The bitmap blocks of a commit on its way to the medium, as it
    /// wrote them (`pin`, `landed`).
    flight: std.ArrayList(Pinned) = .empty,

    pub const Pinned = struct { index: u32, bits: *[BLOCK]u8 };

    /// `s` made, its memory allocated (in place: a `Space` copied in and out
    /// of frames is large for a kernel stack).
    fn alloc(s: *Space, gpa: std.mem.Allocator, layout: format.Layout, generation: u64) Error!void {
        const bytes: usize = @intCast(@as(u64, layout.bitmap_blocks) * BLOCK);
        const working = try gpa.alloc(u8, bytes);
        errdefer gpa.free(working);
        const durable = try gpa.alloc(u8, bytes);
        errdefer gpa.free(durable);
        const changed = try gpa.alloc(u64, layout.bitmap_blocks);
        errdefer gpa.free(changed);
        const csums = try gpa.alloc(u32, layout.bitmap_blocks);
        errdefer gpa.free(csums);
        const ix0 = try gpa.alloc(u32, layout.index_blocks);
        errdefer gpa.free(ix0);
        const ix1 = try gpa.alloc(u32, layout.index_blocks);
        @memset(changed, 0);
        @memset(ix0, 0);
        @memset(ix1, 0);
        s.* = .{
            .gpa = gpa,
            .layout = layout,
            .working = working,
            .durable = durable,
            .changed = changed,
            .csums = csums,
            .index_csums = .{ ix0, ix1 },
            .generation = generation,
            .used = 0,
            .free_now = 0,
            .cursor = layout.dataStart(),
        };
    }

    /// Free the maps.
    pub fn deinit(s: *Space) void {
        s.unpinCopies();
        s.flight.deinit(s.gpa);
        s.gpa.free(s.working);
        s.gpa.free(s.durable);
        s.gpa.free(s.changed);
        s.gpa.free(s.csums);
        s.gpa.free(s.index_csums[0]);
        s.gpa.free(s.index_csums[1]);
    }

    /// The map of a new volume: the fixed blocks used, nothing else. Both
    /// copies are written whole by the first commit (generation 1).
    pub fn initEmpty(s: *Space, gpa: std.mem.Allocator, layout: format.Layout) Error!void {
        try s.alloc(gpa, layout, 1);
        @memset(s.working, 0);
        var b: u64 = 0;
        while (b < layout.dataStart()) : (b += 1) setBit(s.working, b);
        s.used = layout.dataStart();
        @memcpy(s.durable, s.working);
        s.free_now = layout.blocks - s.used;
    }

    /// The map of superblock `sb`, read from its copy and checked: each
    /// index block against the superblock, each bitmap block against its
    /// index block; the fixed blocks marked used, nothing past the end
    /// marked, and as many blocks marked as the superblock says.
    pub fn load(s: *Space, gpa: std.mem.Allocator, sb: *const format.Superblock, io: Io, buf: *[BLOCK]u8) Error!void {
        const l = sb.layout;
        try s.alloc(gpa, l, sb.generation + 1);
        errdefer s.deinit();
        const r = sb.slot;
        var i: u32 = 0;
        while (i < l.index_blocks) : (i += 1) {
            try io.read(io.ctx, l.indexBlock(r, i), buf);
            if (format.crc(buf) != sb.index_csums[i]) return error.Corrupt;
            const first = i * format.PER_INDEX;
            const count = @min(format.PER_INDEX, l.bitmap_blocks - first);
            try format.checkIndexHeader(buf, r, i, count, sb.generation);
            for (0..count) |j| s.csums[first + j] = format.get(u32, buf, format.INDEX_HEADER + 4 * j);
            s.index_csums[r][i] = sb.index_csums[i];
        }
        i = 0;
        while (i < l.bitmap_blocks) : (i += 1) {
            const dst = s.working[@as(usize, i) * BLOCK ..][0..BLOCK];
            try io.read(io.ctx, l.bitmapBlock(r, i), dst);
            if (format.crc(dst) != s.csums[i]) return error.Corrupt;
        }
        // Nothing marked past the last block.
        var b = l.blocks;
        while (b < @as(u64, l.bitmap_blocks) * format.BITS_PER_BITMAP) : (b += 1) {
            if (testBit(s.working, b)) return error.Corrupt;
        }
        b = 0;
        while (b < l.dataStart()) : (b += 1) if (!testBit(s.working, b)) return error.Corrupt;
        var used: u64 = 0;
        for (s.working) |byte| used += @popCount(byte);
        if (used != sb.used_blocks) return error.Corrupt;
        s.used = used;
        s.free_now = l.blocks - used;
        @memcpy(s.durable, s.working);
        s.region_gen[r] = sb.generation;
    }

    /// Whether block `b` is in use now.
    pub fn isUsed(s: *const Space, b: u64) bool {
        return testBit(s.working, b);
    }

    fn touch(s: *Space, b: u64) void {
        s.changed[@intCast(b / format.BITS_PER_BITMAP)] = s.generation;
    }

    /// A block free in both bitmaps, now marked used; next fit from where
    /// the last one was found, so that a file written in order gets blocks
    /// in order.
    pub fn allocBlock(s: *Space) Error!u64 {
        if (s.free_now == 0) return error.NoSpace;
        const start = s.layout.dataStart();
        const end = s.layout.blocks;
        var b = if (s.cursor >= start and s.cursor < end) s.cursor else start;
        var seen: u64 = 0;
        const span = end - start;
        while (seen < span) {
            // A whole byte of used blocks at once.
            if (b % 8 == 0 and b + 8 <= end) {
                const i: usize = @intCast(b / 8);
                if (s.working[i] | s.durable[i] == 0xFF) {
                    b += 8;
                    seen += 8;
                    if (b >= end) b = start;
                    continue;
                }
            }
            if (!testBit(s.working, b) and !testBit(s.durable, b)) {
                setBit(s.working, b);
                s.touch(b);
                s.used += 1;
                s.free_now -= 1;
                s.cursor = b + 1;
                return b;
            }
            b += 1;
            seen += 1;
            if (b >= end) b = start;
        }
        return error.NoSpace; // `free_now` was wrong: not reached
    }

    /// Block `b` is no longer used by the tree being built. A block that
    /// is not marked, or is one of the fixed ones, means the volume lied.
    pub fn freeBlock(s: *Space, b: u64) Error!void {
        if (b < s.layout.dataStart() or b >= s.layout.blocks) return error.Corrupt;
        if (!testBit(s.working, b)) return error.Corrupt;
        clearBit(s.working, b);
        s.touch(b);
        s.used -= 1;
        if (!testBit(s.durable, b)) s.free_now += 1;
    }

    /// Bring copy `r` of the map up to date for the commit of `generation`
    /// (which is `s.generation`): the bitmap blocks changed since it was
    /// last written, then the index blocks over them. Returns the copy's
    /// index checksums, for the superblock.
    pub fn writeRegion(s: *Space, r: u1, io: Io, buf: *[BLOCK]u8) Error![]const u32 {
        const l = s.layout;
        const since = s.region_gen[r];
        var i: u32 = 0;
        while (i < l.index_blocks) : (i += 1) {
            const first = i * format.PER_INDEX;
            const count = @min(format.PER_INDEX, l.bitmap_blocks - first);
            var any = since == 0;
            for (first..first + count) |j| {
                if (since != 0 and s.changed[j] <= since) continue;
                const src = s.working[j * BLOCK ..][0..BLOCK];
                s.csums[j] = format.crc(src);
                try io.write(io.ctx, l.bitmapBlock(r, @intCast(j)), src);
                any = true;
            }
            if (!any) continue;
            @memset(buf, 0);
            format.encodeIndexHeader(.{ .region = r, .number = i, .generation = s.generation }, buf);
            for (0..count) |j| format.put(u32, buf, format.INDEX_HEADER + 4 * j, s.csums[first + j]);
            s.index_csums[r][i] = format.crc(buf);
            try io.write(io.ctx, l.indexBlock(r, i), buf);
        }
        return s.index_csums[r];
    }

    /// The commit of `s.generation` is on the medium, in copy `r`: what
    /// the tree uses now is what the medium's newest commit uses, and the
    /// blocks it freed can be handed out. (Nothing changed since its map
    /// was written: else `pin` and `landed`.)
    pub fn committed(s: *Space, r: u1) void {
        std.debug.assert(s.flight.items.len == 0);
        for (s.changed, 0..) |g, j| {
            if (g == s.generation) @memcpy(s.durable[j * BLOCK ..][0..BLOCK], s.working[j * BLOCK ..][0..BLOCK]);
        }
        s.region_gen[r] = s.generation;
        s.generation += 1;
        s.free_now = s.layout.blocks - s.used;
    }

    /// The map of the commit of `s.generation` is written, and the commit
    /// goes on to the medium while the next one's changes come in: the
    /// blocks this commit uses are kept from being handed out (added to
    /// `durable`, which so holds the last commit's and this one's) until
    /// it is there (`landed`), and changes from now on are the next
    /// generation's. A block this commit uses and a later change frees
    /// is the next commit's to give back, as any freed block is. The
    /// bitmap blocks this commit changed are copied, for `landed`.
    /// `error.OutOfMemory` changes nothing: the caller lets no change in
    /// until the commit is there, and ends it with `committed`.
    pub fn pin(s: *Space) error{OutOfMemory}!void {
        std.debug.assert(s.flight.items.len == 0);
        var n: usize = 0;
        for (s.changed) |g| n += @intFromBool(g == s.generation);
        try s.flight.ensureTotalCapacity(s.gpa, n);
        errdefer s.unpinCopies();
        for (s.changed, 0..) |g, j| {
            if (g != s.generation) continue;
            const copy = try s.gpa.create([BLOCK]u8);
            @memcpy(copy, s.working[j * BLOCK ..][0..BLOCK]);
            s.flight.appendAssumeCapacity(.{ .index = @intCast(j), .bits = copy });
        }
        // A block free in both maps is free in `working`: `free_now` is
        // what it was.
        for (s.flight.items) |f| {
            const at = @as(usize, f.index) * BLOCK;
            for (s.durable[at..][0..BLOCK], f.bits) |*d, w| d.* |= w;
        }
        s.generation += 1;
    }

    /// The copies `pin` made let go of (a commit that failed).
    pub fn unpinCopies(s: *Space) void {
        for (s.flight.items) |f| s.gpa.destroy(f.bits);
        s.flight.clearRetainingCapacity();
    }

    /// The commit `pin` kept the blocks of is on the medium, in copy `r`:
    /// `durable` is its map now, and the blocks it freed (and the last
    /// commit used) can be handed out.
    pub fn landed(s: *Space, r: u1) void {
        for (s.flight.items) |f| {
            const at = @as(usize, f.index) * BLOCK;
            const d = s.durable[at..][0..BLOCK];
            const w = s.working[at..][0..BLOCK];
            // Free in both now, less free in both before (bits past the
            // last block are clear in all three: they count in neither).
            var gained: u64 = 0;
            var lost: u64 = 0;
            for (d, w, f.bits) |*db, wb, nb| {
                gained += @popCount(~(wb | nb));
                lost += @popCount(~(wb | db.*));
                db.* = nb;
            }
            s.free_now = s.free_now + gained - lost;
        }
        s.unpinCopies();
        s.region_gen[r] = s.generation - 1;
    }

    /// Whether a commit's blocks are kept (`pin`) and not yet `landed`.
    pub fn pinned(s: *const Space) bool {
        return s.flight.items.len != 0;
    }
};

/// Whether bit `b` of `map` is set.
pub fn testBit(map: []const u8, b: u64) bool {
    return map[@intCast(b / 8)] & (@as(u8, 1) << @intCast(b % 8)) != 0;
}

/// Set bit `b` of `map`.
pub fn setBit(map: []u8, b: u64) void {
    map[@intCast(b / 8)] |= @as(u8, 1) << @intCast(b % 8);
}

fn clearBit(map: []u8, b: u64) void {
    map[@intCast(b / 8)] &= ~(@as(u8, 1) << @intCast(b % 8));
}
