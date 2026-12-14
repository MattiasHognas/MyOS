//! The ustar archive format, as far as a read-only filesystem needs it:
//! walking the 512-byte headers of an archive in memory and comparing
//! names. No kernel dependencies, so it is tested on the host; `tarfs.zig`
//! makes a filesystem of it.

const std = @import("std");

/// Whether `a` and `b` are the same bytes. In a Debug build a loop of its
/// own: `std.mem.eql` takes over a kilobyte of stack there, and a name is
/// compared here at the bottom of a walk, whose depth is what the test
/// runs measure. A release build compares as the standard library does.
fn same(a: []const u8, b: []const u8) bool {
    if (comptime @import("builtin").mode != .debug) return std.mem.eql(u8, a, b);
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

/// Whether `text` begins with `prefix` (`same`).
fn begins(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and same(text[0..prefix.len], prefix);
}

/// One archive member: normalized name, ustar type flag and contents. A
/// name longer than 100 bytes is stored in two parts, `prefix` and `name`,
/// with a slash between them that is not stored.
pub const Entry = struct {
    prefix: []const u8,
    name: []const u8,
    typ: u8,
    data: []const u8,
    /// For a symbolic link (type '2'): what it points to, as stored.
    link: []const u8 = "",

    /// Whether the entry's full name is `want` (normalized).
    pub fn named(e: Entry, want: []const u8) bool {
        if (e.prefix.len == 0) return same(e.name, want);
        return want.len == e.prefix.len + 1 + e.name.len and
            begins(want, e.prefix) and want[e.prefix.len] == '/' and
            std.mem.endsWith(u8, want, e.name);
    }

    /// Whether the entry is somewhere below the directory `dir`
    /// (normalized, not empty): its full name starts with `dir` and a slash.
    pub fn below(e: Entry, dir: []const u8) bool {
        if (e.prefix.len == 0) return e.name.len > dir.len and begins(e.name, dir) and e.name[dir.len] == '/';
        // The full name is prefix + "/" + name.
        if (dir.len < e.prefix.len) return begins(e.prefix, dir) and e.prefix[dir.len] == '/';
        if (dir.len == e.prefix.len) return same(e.prefix, dir);
        const rest = dir[e.prefix.len..];
        return begins(dir, e.prefix) and rest[0] == '/' and
            e.name.len > rest.len - 1 and begins(e.name, rest[1..]) and e.name[rest.len - 1] == '/';
    }
};

/// The entry's whole name in `buf` (its two parts with a slash between
/// them), or null if it does not fit.
pub fn fullName(e: Entry, buf: []u8) ?[]const u8 {
    if (e.prefix.len == 0) {
        if (e.name.len > buf.len) return null;
        @memcpy(buf[0..e.name.len], e.name);
        return buf[0..e.name.len];
    }
    const len = e.prefix.len + 1 + e.name.len;
    if (len > buf.len) return null;
    @memcpy(buf[0..e.prefix.len], e.prefix);
    buf[e.prefix.len] = '/';
    @memcpy(buf[e.prefix.len + 1 ..][0..e.name.len], e.name);
    return buf[0..len];
}

/// What a name contributes to a listing of the directory `dir`
/// (normalized; empty for the root): the name of the entry of `dir` it is
/// or is below, and whether it is that entry itself (`exact`) or
/// something inside it, which makes the entry a directory. Null if the
/// name is not below `dir`.
pub fn childOf(full: []const u8, dir: []const u8) ?struct { name: []const u8, exact: bool } {
    var rest = full;
    if (dir.len != 0) {
        if (full.len <= dir.len + 1 or !begins(full, dir) or full[dir.len] != '/') return null;
        rest = full[dir.len + 1 ..];
    }
    if (rest.len == 0) return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return .{ .name = rest, .exact = true };
    return .{ .name = rest[0..slash], .exact = false };
}

/// Longest whole name `fullName` can give: both parts and the slash.
pub const MAX_NAME = 155 + 1 + 100;

/// The next entry of the directory `dir` (normalized; empty for the root)
/// in `archive`, starting at the header at `offset.*`, which is moved past
/// the member that gave it. Each name is given once, where it first
/// appears: as a file, as a directory with an entry of its own, or as a
/// directory that exists only because something is inside it. A file's
/// has its inode number (`inoOf`); 0 for anything else.
pub fn nextInDirectory(archive: []const u8, dir: []const u8, offset: *usize, name_buf: []u8) ?Listed {
    var full_buf: [MAX_NAME]u8 = undefined;
    var earlier_buf: [MAX_NAME]u8 = undefined;
    while (true) {
        const at = offset.*;
        const e = next(archive, offset) orelse return null;
        const full = fullName(e, &full_buf) orelse continue;
        const child = childOf(full, dir) orelse continue;
        // Seen before? Then an earlier member had the same name here.
        var seen = false;
        var scan: usize = 0;
        while (scan < at) {
            const other = next(archive, &scan) orelse break;
            const other_full = fullName(other, &earlier_buf) orelse continue;
            const other_child = childOf(other_full, dir) orelse continue;
            if (same(other_child.name, child.name)) {
                seen = true;
                break;
            }
        }
        if (seen or child.name.len > name_buf.len) continue;
        // A directory, unless it is a file itself. (A name that is a file
        // here and has something inside it there is a broken archive; the
        // first word on it stands.)
        var directory = !child.exact or !isFile(e);
        if (!directory) {
            // ... or a later member lies inside it.
            var ahead = offset.*;
            while (next(archive, &ahead)) |later| {
                const later_full = fullName(later, &earlier_buf) orelse continue;
                const later_child = childOf(later_full, dir) orelse continue;
                if (!later_child.exact and same(later_child.name, child.name)) directory = true;
            }
        }
        @memcpy(name_buf[0..child.name.len], child.name);
        const link = child.exact and isLink(e);
        const file = !directory and !link;
        return .{ .name = name_buf[0..child.name.len], .directory = directory and !link, .link = link, .ino = if (file) inoOf(archive, e) else 0 };
    }
}

/// The inode number of the member `e` of `archive`: the 512-byte block
/// its data starts at, counted from the archive's start. Never 0 (a
/// header comes first), the same however the member is found, and small:
/// no address of the kernel's, which it would tell to every program, and
/// below 2^56 for any archive that fits in memory, as a lower layer's
/// numbers must be (`overlay.zig`, `inoIn`).
pub fn inoOf(archive: []const u8, e: Entry) u64 {
    return (@intFromPtr(e.data.ptr) - @intFromPtr(archive.ptr)) / 512;
}

/// Whether `e` is a symbolic link (type flag '2').
pub fn isLink(e: Entry) bool {
    return e.typ == '2';
}

/// The target of the symbolic link `path` (normalized) in `archive`, or
/// null if no member of that name is one.
pub fn linkTarget(archive: []const u8, path: []const u8) ?[]const u8 {
    var off: usize = 0;
    while (next(archive, &off)) |e| {
        if (isLink(e) and e.named(path)) return e.link;
    }
    return null;
}

/// Parse an octal number from a tar header field, stopping at the first
/// non-octal character (NUL or space).
pub fn octal(field: []const u8) u64 {
    var v: u64 = 0;
    for (field) |c| {
        if (c < '0' or c > '7') break;
        v = v * 8 + (c - '0');
    }
    return v;
}

/// Return `field` up to its first NUL byte, or the whole field if it has none.
fn cstr(field: []const u8) []const u8 {
    return field[0 .. std.mem.indexOfScalar(u8, field, 0) orelse field.len];
}

/// Strip a leading "./" and any leading or trailing slashes, so that
/// "./bin/hello" and "/bin/hello" both become "bin/hello".
pub fn normalize(name: []const u8) []const u8 {
    var n = name;
    if (begins(n, "./")) n = n[2..];
    return std.mem.trim(u8, n, "/");
}

/// Return the entry of `archive` whose header starts at `off.*` and advance
/// `off` to the next header. Returns null at the end-of-archive marker or if the archive
/// is truncated.
pub fn next(archive: []const u8, off: *usize) ?Entry {
    if (off.* + 512 > archive.len) return null;
    const h = archive[off.*..][0..512];
    if (h[0] == 0) return null; // end-of-archive marker
    const size = octal(h[124..136]);
    const start = off.* + 512;
    if (start + size > archive.len) return null; // truncated archive
    off.* = start + std.mem.alignForward(u64, size, 512);
    // The prefix field belongs to the ustar format only ("ustar" at 257).
    const prefix = if (same(h[257..262], "ustar")) normalize(cstr(h[345..500])) else "";
    return .{ .prefix = prefix, .name = normalize(cstr(h[0..100])), .typ = h[156], .data = archive[start..][0..size], .link = cstr(h[157..257]) };
}

/// Return true if `e` is a regular file (type flag '0', or NUL in old archives).
pub fn isFile(e: Entry) bool {
    return e.typ == '0' or e.typ == 0;
}

/// The first regular file named `path` (normalized) in `archive`, found
/// by walking every header. The root is none (a member named "./" with
/// a file's type is no file of it).
pub fn scanFile(archive: []const u8, path: []const u8) ?Entry {
    if (path.len == 0) return null;
    var off: usize = 0;
    while (next(archive, &off)) |e| {
        if (isFile(e) and e.named(path)) return e;
    }
    return null;
}

/// Whether `path` (normalized) is a directory of `archive`, found by
/// walking every header: something is below it, or a directory entry has
/// its name.
pub fn scanIsDir(archive: []const u8, path: []const u8) bool {
    if (path.len == 0) return true;
    var off: usize = 0;
    while (next(archive, &off)) |e| {
        if (e.below(path)) return true;
        if (e.typ == '5' and e.named(path)) return true;
    }
    return false;
}

/// Byte `i` of the entry's whole name (`fullName`), which has `fullLen`.
fn fullAt(e: Entry, i: usize) u8 {
    if (e.prefix.len == 0) return e.name[i];
    if (i < e.prefix.len) return e.prefix[i];
    if (i == e.prefix.len) return '/';
    return e.name[i - e.prefix.len - 1];
}

fn fullLen(e: Entry) usize {
    return if (e.prefix.len == 0) e.name.len else e.prefix.len + 1 + e.name.len;
}

/// Whether the first `want.len` bytes of the entry's whole name are `want`.
fn fullStartsWith(e: Entry, want: []const u8) bool {
    if (want.len > fullLen(e)) return false;
    if (e.prefix.len == 0) return same(e.name[0..want.len], want);
    const p = @min(want.len, e.prefix.len);
    if (!same(e.prefix[0..p], want[0..p])) return false;
    if (want.len <= e.prefix.len) return true;
    if (want[e.prefix.len] != '/') return false;
    const rest = want[e.prefix.len + 1 ..];
    return same(e.name[0..rest.len], rest);
}

/// The names of an archive, found once (when it is mounted) and kept: a
/// lookup is one hash and one compare, not a walk of every header, and a
/// listing goes from one name of a directory to the next. Every name of
/// the archive has a record (`Name`): each member's whole name and each
/// directory above it, what a walk of the headers would say of it kept
/// (`scanFile`, `scanIsDir`, `linkTarget`, `nextInDirectory`), and its
/// text not copied: it is the first `len` bytes of the whole name of the
/// member it first appears in. 32 bytes a name and 8 to 16 bytes of hash table
/// for each (a slot of 4 bytes, the table at most half full), from the
/// heap.
pub const Index = struct {
    archive: []const u8,
    names: []Name,
    /// Open addressing, a power of two long: a name's index + 1, 0 free.
    slots: []u32,
    /// The secret the hash is keyed with (`hashOf`): which slots names go
    /// to is not known to whoever made the archive.
    seed: u64,
    /// The root's first name + 1 (0: none).
    root_child: u32,

    pub const Name = struct {
        /// The header of the member the name first appears in.
        first: u32,
        /// The header of the first regular file of this name + 1 (0: none),
        /// and of the first symbolic link.
        file: u32 = 0,
        link: u32 = 0,
        hash: u32,
        /// The first name in it + 1, and the next in its directory + 1, in
        /// the order they first appear in the archive.
        child: u32 = 0,
        sibling: u32 = 0,
        len: u16,
        /// Where its last part begins.
        base: u16,
        flags: u8 = 0,

        /// The member it first appears in has this name, not one below.
        pub const EXACT: u8 = 1;
        /// A member is below it.
        pub const BELOW: u8 = 2;
        /// A directory entry ('5') has this name.
        pub const DIR_ENTRY: u8 = 4;
    };

    /// A listing that has given every name.
    pub const END: u64 = 1 << 40;

    /// The index of `archive`, its memory from `gpa`. Fails without
    /// memory, or for an archive too large for its numbers (4 GiB).
    pub fn build(gpa: std.mem.Allocator, archive: []const u8, seed: u64) error{ OutOfMemory, TooLarge }!Index {
        if (archive.len > std.math.maxInt(u32)) return error.TooLarge;
        var x: Index = .{ .archive = archive, .names = &.{}, .slots = try gpa.alloc(u32, 64), .seed = seed, .root_child = 0 };
        @memset(x.slots, 0);
        var names: std.ArrayList(Name) = .empty;
        errdefer {
            names.deinit(gpa);
            gpa.free(x.slots);
        }
        // The last name in each directory, while names are added.
        var last: std.ArrayList(u32) = .empty;
        defer last.deinit(gpa);
        var root_last: u32 = 0;
        var off: usize = 0;
        while (true) {
            const at = off;
            const e = next(archive, &off) orelse break;
            const len = fullLen(e);
            if (len == 0 or len > std.math.maxInt(u16)) continue;
            var parent: u32 = 0; // + 1; 0: the root
            var start: usize = 0;
            var i: usize = 0;
            while (i <= len) : (i += 1) {
                if (i < len and fullAt(e, i) != '/') continue;
                const exact = i == len;
                const n = try x.getOrAdd(gpa, &names, &last, e, at, i, start, exact);
                if (n.added) {
                    const link = if (parent == 0) &root_last else &last.items[parent - 1];
                    if (link.* == 0) {
                        if (parent == 0) x.root_child = n.index + 1 else names.items[parent - 1].child = n.index + 1;
                    } else names.items[link.* - 1].sibling = n.index + 1;
                    link.* = n.index + 1;
                }
                const r = &names.items[n.index];
                if (!exact) {
                    r.flags |= Name.BELOW;
                } else {
                    if (isFile(e) and r.file == 0) r.file = @intCast(at + 1);
                    if (isLink(e) and r.link == 0) r.link = @intCast(at + 1);
                    if (e.typ == '5') r.flags |= Name.DIR_ENTRY;
                }
                parent = n.index + 1;
                start = i + 1;
            }
        }
        x.names = try names.toOwnedSlice(gpa);
        return x;
    }

    pub fn deinit(x: *Index, gpa: std.mem.Allocator) void {
        gpa.free(x.names);
        gpa.free(x.slots);
        x.* = undefined;
    }

    /// The bytes it holds.
    pub fn bytes(x: *const Index) usize {
        return x.names.len * @sizeOf(Name) + x.slots.len * @sizeOf(u32);
    }

    fn getOrAdd(x: *Index, gpa: std.mem.Allocator, names: *std.ArrayList(Name), last: *std.ArrayList(u32), e: Entry, at: usize, len: usize, base: usize, exact: bool) error{OutOfMemory}!struct { index: u32, added: bool } {
        var buf: [MAX_NAME]u8 = undefined;
        for (0..len) |k| buf[k] = fullAt(e, k);
        const text = buf[0..len];
        const h = hashOf(x.seed, text);
        if (x.find(names.items, text, h)) |i| return .{ .index = i, .added = false };
        if ((names.items.len + 1) * 2 > x.slots.len) try x.grow(gpa, names.items);
        const index: u32 = @intCast(names.items.len);
        try names.append(gpa, .{ .first = @intCast(at), .hash = h, .len = @intCast(len), .base = @intCast(base), .flags = if (exact) Name.EXACT else 0 });
        try last.append(gpa, 0);
        x.place(index, h);
        return .{ .index = index, .added = true };
    }

    fn place(x: *Index, index: u32, h: u32) void {
        const mask = x.slots.len - 1;
        var s: usize = h & mask;
        while (x.slots[s] != 0) s = (s + 1) & mask;
        x.slots[s] = index + 1;
    }

    fn grow(x: *Index, gpa: std.mem.Allocator, names: []const Name) error{OutOfMemory}!void {
        const old = x.slots;
        x.slots = try gpa.alloc(u32, old.len * 2);
        @memset(x.slots, 0);
        gpa.free(old);
        for (names, 0..) |n, i| x.place(@intCast(i), n.hash);
    }

    fn find(x: *const Index, names: []const Name, want: []const u8, h: u32) ?u32 {
        const mask = x.slots.len - 1;
        var s: usize = h & mask;
        while (x.slots[s] != 0) : (s = (s + 1) & mask) {
            const i = x.slots[s] - 1;
            const n = &names[i];
            if (n.hash != h or n.len != want.len) continue;
            if (fullStartsWith(x.memberAt(n.first), want)) return i;
        }
        return null;
    }

    fn memberAt(x: *const Index, header: u32) Entry {
        var at: usize = header;
        return next(x.archive, &at).?;
    }

    /// The record of `path` (normalized, not empty), if the archive has
    /// that name.
    pub fn get(x: *const Index, path: []const u8) ?*const Name {
        if (path.len == 0 or path.len > std.math.maxInt(u16)) return null;
        const i = x.find(x.names, path, hashOf(x.seed, path)) orelse return null;
        return &x.names[i];
    }

    /// Where `n`, one of `get`'s records, is in the index: the same for
    /// as long as the index is there.
    pub fn indexOf(x: *const Index, n: *const Name) usize {
        return (@intFromPtr(n) - @intFromPtr(x.names.ptr)) / @sizeOf(Name);
    }

    /// `scanFile` from the index.
    pub fn file(x: *const Index, path: []const u8) ?Entry {
        const n = x.get(path) orelse return null;
        return if (n.file == 0) null else x.memberAt(n.file - 1);
    }

    /// `scanIsDir` from the index.
    pub fn isDir(x: *const Index, path: []const u8) bool {
        if (path.len == 0) return true;
        const n = x.get(path) orelse return false;
        return n.flags & (Name.BELOW | Name.DIR_ENTRY) != 0;
    }

    /// `linkTarget` from the index.
    pub fn linkTarget(x: *const Index, path: []const u8) ?[]const u8 {
        const n = x.get(path) orelse return null;
        return if (n.link == 0) null else x.memberAt(n.link - 1).link;
    }

    /// `nextInDirectory` from the index, the same names in the same order
    /// and kinds; `cookie` 0 to begin, then what the last call left
    /// (`END` once every name was given).
    pub fn nextIn(x: *const Index, dir: []const u8, cookie: *u64, name_buf: []u8) ?Listed {
        var at: u64 = cookie.*;
        if (at == 0) {
            if (dir.len == 0) {
                at = x.root_child;
            } else {
                const d = x.get(dir) orelse return x.ended(cookie);
                at = d.child;
            }
        }
        while (at != 0 and at <= x.names.len) {
            const n = &x.names[@intCast(at - 1)];
            at = n.sibling;
            const name_len = n.len - n.base;
            if (name_len > name_buf.len) continue;
            const e = x.memberAt(n.first);
            for (0..name_len) |k| name_buf[k] = fullAt(e, n.base + k);
            const exact = n.flags & Name.EXACT != 0;
            const link = exact and isLink(e);
            const directory = !exact or !isFile(e) or n.flags & Name.BELOW != 0;
            const plain = !directory and !link;
            cookie.* = if (at == 0) END else at;
            return .{ .name = name_buf[0..name_len], .directory = directory and !link, .link = link, .ino = if (plain) inoOf(x.archive, e) else 0 };
        }
        return x.ended(cookie);
    }

    fn ended(_: *const Index, cookie: *u64) ?Listed {
        cookie.* = END;
        return null;
    }
};

/// What a listing gives of a name (`nextInDirectory`, `Index.nextIn`).
pub const Listed = struct { name: []const u8, directory: bool, link: bool = false, ino: u64 = 0 };

/// A name hashed, keyed with `seed`: as the VFS's cache of names hashes
/// (`name_hash.hashOf`).
fn hashOf(seed: u64, name: []const u8) u32 {
    return @import("name_hash").hashOf(seed, name, false);
}
