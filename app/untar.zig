//! A tar archive unpacked onto a directory tree, with what the files are
//! as well as what they hold: owners, modes (the setuid, setgid and
//! sticky bits too), hard links, symbolic links and times. What `seed`
//! (`app/bin/seed.zig`) unpacks Debian's first tree with, and `userland`
//! (`app/bin/userland.zig`) each of Debian's packages.
//!
//! The reader mirrors the kernel's (`src/kernel/fs/tar.zig`, which walks
//! an archive in memory for a filesystem) and reads what that one does
//! not need: the archive is read through a descriptor, a block at a time,
//! and a member's name may be longer than ustar's two fields hold, given
//! in a pax extended header (`x`, what GNU tar's `--format=pax` writes,
//! and so `mmdebstrap`) or a GNU long name (`L`, `K`). Pax's global
//! headers (`g`) give owners and times to the members after them. Extended
//! attributes (`SCHILY.xattr.*`) are counted and not kept: MyOS has none.
//!
//! The archive is not trusted to stay inside the tree it is unpacked
//! onto: a name with `..` in it ends the unpacking, nothing is made below
//! a symbolic link or a file already in the tree (a link `a -> /etc` and
//! then `a/x` does not write `/etc/x`), a name that is there already is
//! taken away first and never followed, and a hard link may only name a
//! file of the tree by a path without links in it. Device nodes and FIFOs
//! are not made (they are counted): MyOS's `/dev` is the kernel's.
//!
//! Only Linux's system calls, through the standard library's wrappers,
//! so the same code runs on MyOS and in the host's tests.

const std = @import("std");
const linux = std.os.linux;

/// The longest name a member may have (Linux's `PATH_MAX`, with its NUL).
pub const PATH_MAX = 4096;
/// The largest pax extended header read: its records, with the extended
/// attributes of one file.
pub const EXTENDED_MAX = 64 * 1024;

pub const Kind = enum { file, hard_link, symlink, directory, char_device, block_device, fifo, unknown };

/// One member of the archive, as its headers describe it.
pub const Member = struct {
    /// Normalized: no leading `./` or `/`, no trailing `/`; "" for the
    /// root of the tree.
    name: []const u8,
    /// A symbolic link's target, as stored; a hard link's file, normalized.
    link: []const u8 = "",
    kind: Kind,
    /// The permission bits, with setuid, setgid and sticky (07777).
    mode: u32 = 0o644,
    uid: u32 = 0,
    gid: u32 = 0,
    mtime: i64 = 0,
    mtime_ns: u32 = 0,
    /// The bytes of a file's data, and where in the archive they start.
    size: u64 = 0,
    data: u64 = 0,
    /// The type flag as stored, for what is not unpacked.
    typ: u8 = '0',
    /// Extended attributes its pax header gave, which are not kept.
    xattrs: u32 = 0,
};

pub const Error = error{
    /// The descriptor could not be read.
    Read,
    /// The archive ends inside a header or a member's data.
    Truncated,
    /// A header whose checksum is wrong: not a tar archive, or damaged.
    BadHeader,
    /// A name or link longer than `PATH_MAX`, or an extended header
    /// longer than `EXTENDED_MAX`.
    NameTooLong,
    /// A name with `..` in it, or one that is empty where it may not be.
    BadName,
    /// A pax record that is not one.
    BadExtended,
};

/// The values of a pax header for the member after it.
const Pending = struct {
    name: ?usize = null, // its length in `name_buf`
    link: ?usize = null, // in `link_buf`
    size: ?u64 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    mtime: ?i64 = null,
    mtime_ns: u32 = 0,
    xattrs: u32 = 0,
};

/// The members of the archive read from `fd`, one after the other.
pub const Reader = struct {
    fd: i32,
    /// Where the next header is.
    offset: u64 = 0,
    header: [512]u8 = undefined,
    name_buf: [PATH_MAX]u8 = undefined,
    link_buf: [PATH_MAX]u8 = undefined,
    extended: [EXTENDED_MAX]u8 = undefined,
    /// What pax's global headers said, for every member after them.
    global: Pending = .{},
    /// Where the archive ends: its length when the descriptor is a
    /// regular file's, found at the first header; otherwise as far as an
    /// offset of `pread` goes. Every size a header gives is held to it.
    end: ?u64 = null,

    /// The next member, or null at the end of the archive.
    pub fn next(r: *Reader) Error!?Member {
        var pending: Pending = .{};
        const end = r.end orelse r.findEnd();
        while (true) {
            try r.readAll(&r.header, r.offset);
            const h = &r.header;
            if (std.mem.allEqual(u8, h, 0)) return null;
            if (!checksumOk(h)) return error.BadHeader;
            const typ = h[156];
            const stored_size = number(h[124..136]);
            const data = try after(r.offset, 512, end);
            switch (typ) {
                'x', 'g' => {
                    if (stored_size > EXTENDED_MAX) return error.NameTooLong;
                    const text = r.extended[0..@intCast(stored_size)];
                    try r.readAll(text, data);
                    try parsePax(text, if (typ == 'x') &pending else &r.global, if (typ == 'x') &r.name_buf else null, if (typ == 'x') &r.link_buf else null);
                    r.offset = try after(data, stored_size, end);
                    continue;
                },
                'L', 'K' => {
                    if (stored_size > PATH_MAX) return error.NameTooLong;
                    const buf = if (typ == 'L') &r.name_buf else &r.link_buf;
                    const text = buf[0..@intCast(stored_size)];
                    try r.readAll(text, data);
                    const len = std.mem.indexOfScalar(u8, text, 0) orelse text.len;
                    if (typ == 'L') pending.name = len else pending.link = len;
                    r.offset = try after(data, stored_size, end);
                    continue;
                },
                else => {},
            }
            var m: Member = .{ .name = "", .kind = kindOf(typ), .typ = typ };
            // The name: pax's, GNU's long one, or ustar's two fields.
            var name: []const u8 = undefined;
            if (pending.name) |len| {
                name = r.name_buf[0..len];
            } else {
                const short = cstr(h[0..100]);
                // ustar's prefix field (POSIX's magic, "ustar" and a NUL:
                // GNU's old format has times in those bytes).
                const prefix = if (std.mem.eql(u8, h[257..263], "ustar\x00")) cstr(h[345..500]) else "";
                if (prefix.len != 0) {
                    @memcpy(r.name_buf[0..prefix.len], prefix);
                    r.name_buf[prefix.len] = '/';
                    @memcpy(r.name_buf[prefix.len + 1 ..][0..short.len], short);
                    name = r.name_buf[0 .. prefix.len + 1 + short.len];
                } else name = short;
            }
            // An old archive marks a directory by its slash alone.
            if ((typ == '0' or typ == 0) and name.len != 0 and name[name.len - 1] == '/') m.kind = .directory;
            m.name = try normalize(name);
            const link = if (pending.link) |len| r.link_buf[0..len] else cstr(h[157..257]);
            m.link = if (m.kind == .hard_link) try normalize(link) else link;
            if (m.kind == .hard_link and m.link.len == 0) return error.BadName;
            m.mode = @intCast(number(h[100..108]) & 0o7777);
            m.uid = pending.uid orelse r.global.uid orelse @truncate(number(h[108..116]));
            m.gid = pending.gid orelse r.global.gid orelse @truncate(number(h[116..124]));
            if (pending.mtime orelse r.global.mtime) |t| {
                m.mtime = t;
                m.mtime_ns = if (pending.mtime != null) pending.mtime_ns else r.global.mtime_ns;
            } else m.mtime = std.math.cast(i64, number(h[136..148])) orelse return error.BadHeader;
            m.size = pending.size orelse stored_size;
            m.xattrs = pending.xattrs;
            m.data = data;
            // A link or a directory has no data, whatever its size says
            // (pax: a hard link's size may be the file's).
            const has_data = m.kind == .file or m.kind == .unknown;
            r.offset = if (has_data) try after(data, m.size, end) else data;
            if (!has_data) m.size = 0;
            return m;
        }
    }

    /// Where the archive read from `r.fd` ends (`end`), found now.
    fn findEnd(r: *Reader) u64 {
        var st: linux.Statx = undefined;
        const whole: u64 = std.math.maxInt(i64);
        const asked = linux.statx(r.fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st);
        const e: u64 = if (linux.errno(asked) == .SUCCESS and linux.S.ISREG(st.mode)) @min(st.size, whole) else whole;
        r.end = e;
        return e;
    }

    /// `buf.len` bytes from `offset`, all of them.
    pub fn readAll(r: *Reader, buf: []u8, offset: u64) Error!void {
        // (No offset past what `pread` takes: the archive ends before.)
        if (offset > std.math.maxInt(i64) - buf.len) return error.Truncated;
        var done: usize = 0;
        while (done < buf.len) {
            const rc = linux.pread(r.fd, buf[done..].ptr, buf.len - done, @intCast(offset + done));
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.Read,
            }
            if (rc == 0) return error.Truncated;
            done += rc;
        }
    }
};

/// Where what follows `size` bytes at `at` starts, padded to a whole
/// block of 512: `Truncated` past `end`, or past what a `u64` holds (a
/// size the archive gives can be anything up to 2^64).
pub fn after(at: u64, size: u64, end: u64) Error!u64 {
    const padded = std.math.add(u64, size, 511) catch return error.Truncated;
    const next = std.math.add(u64, at, padded & ~@as(u64, 511)) catch return error.Truncated;
    if (next > end) return error.Truncated;
    return next;
}

fn kindOf(typ: u8) Kind {
    return switch (typ) {
        '0', 0, '7' => .file,
        '1' => .hard_link,
        '2' => .symlink,
        '3' => .char_device,
        '4' => .block_device,
        '5' => .directory,
        '6' => .fifo,
        else => .unknown,
    };
}

/// Whether the header's checksum is right: the sum of its bytes with the
/// checksum's own eight counted as spaces (unsigned, as POSIX has it, or
/// signed, as some old programs wrote it).
pub fn checksumOk(h: *const [512]u8) bool {
    var unsigned: u64 = 0;
    var signed: i64 = 0;
    for (h, 0..) |c, i| {
        const b: u8 = if (i >= 148 and i < 156) ' ' else c;
        unsigned += b;
        signed += @as(i8, @bitCast(b));
    }
    const stored = number(h[148..156]);
    return stored == unsigned or @as(i64, @bitCast(stored)) == signed;
}

/// A number field: octal digits after any spaces, up to the first that
/// is not one; or, with the top bit of its first byte set, GNU's
/// big-endian binary (for what octal cannot hold).
pub fn number(field: []const u8) u64 {
    if (field.len != 0 and field[0] & 0x80 != 0) {
        var v: u64 = field[0] & 0x3F;
        for (field[1..]) |c| v = (v << 8) | c;
        return v;
    }
    var i: usize = 0;
    while (i < field.len and field[i] == ' ') i += 1;
    var v: u64 = 0;
    while (i < field.len and field[i] >= '0' and field[i] <= '7') : (i += 1) v = v * 8 + (field[i] - '0');
    return v;
}

fn cstr(field: []const u8) []const u8 {
    return field[0 .. std.mem.indexOfScalar(u8, field, 0) orelse field.len];
}

/// A member's name as a path below the tree's root: without leading `./`
/// and slashes and trailing slashes, with `//` and `/./` as one slash.
/// Refused: a `..` anywhere in it. The result is a part of `name`, or
/// `name` rewritten in place (it is in a buffer of the reader's or the
/// header's).
pub fn normalize(name: []const u8) Error![]const u8 {
    var it = std.mem.tokenizeScalar(u8, name, '/');
    var simple = true;
    var first = true;
    var start: usize = 0;
    var end: usize = 0;
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.BadName;
        if (std.mem.eql(u8, part, ".")) {
            if (!first) simple = false;
            continue;
        }
        const at = @intFromPtr(part.ptr) - @intFromPtr(name.ptr);
        if (first) start = at else if (at != end + 1) simple = false;
        end = at + part.len;
        first = false;
    }
    if (first) return name[0..0];
    if (simple) return name[start..end];
    // Rare: put the parts together again, over the name itself (the
    // result is never longer than what it is made from).
    const out: []u8 = @constCast(name);
    var len: usize = 0;
    it.reset();
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (len != 0) {
            out[len] = '/';
            len += 1;
        }
        std.mem.copyForwards(u8, out[len..][0..part.len], part);
        len += part.len;
    }
    return out[0..len];
}

/// One pax header's records, "<length> <key>=<value>\n", into `p`. A
/// path or link is copied into its buffer (when given: a global header's
/// are not kept).
fn parsePax(text: []const u8, p: *Pending, name_buf: ?*[PATH_MAX]u8, link_buf: ?*[PATH_MAX]u8) Error!void {
    var rest = text;
    while (rest.len != 0) {
        // Padding after the last record, as some writers leave.
        if (rest[0] == 0) break;
        const space = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.BadExtended;
        const len = std.fmt.parseInt(usize, rest[0..space], 10) catch return error.BadExtended;
        if (len <= space + 1 or len > rest.len or rest[len - 1] != '\n') return error.BadExtended;
        const record = rest[space + 1 .. len - 1];
        rest = rest[len..];
        const eq = std.mem.indexOfScalar(u8, record, '=') orelse return error.BadExtended;
        const key = record[0..eq];
        const value = record[eq + 1 ..];
        if (std.mem.eql(u8, key, "path")) {
            if (name_buf) |b| {
                if (value.len > b.len) return error.NameTooLong;
                @memcpy(b[0..value.len], value);
                p.name = value.len;
            }
        } else if (std.mem.eql(u8, key, "linkpath")) {
            if (link_buf) |b| {
                if (value.len > b.len) return error.NameTooLong;
                @memcpy(b[0..value.len], value);
                p.link = value.len;
            }
        } else if (std.mem.eql(u8, key, "size")) {
            p.size = std.fmt.parseInt(u64, value, 10) catch return error.BadExtended;
        } else if (std.mem.eql(u8, key, "uid")) {
            p.uid = std.fmt.parseInt(u32, value, 10) catch return error.BadExtended;
        } else if (std.mem.eql(u8, key, "gid")) {
            p.gid = std.fmt.parseInt(u32, value, 10) catch return error.BadExtended;
        } else if (std.mem.eql(u8, key, "mtime")) {
            const t = try paxTime(value);
            p.mtime = t.sec;
            p.mtime_ns = t.ns;
        } else if (std.mem.startsWith(u8, key, "SCHILY.xattr.") or std.mem.startsWith(u8, key, "LIBARCHIVE.xattr.")) {
            p.xattrs += 1;
        }
        // Anything else (atime, ctime, uname, gname, ...) is not kept.
    }
}

/// A pax time: seconds, maybe negative, maybe with a fraction.
pub fn paxTime(value: []const u8) Error!struct { sec: i64, ns: u32 } {
    const dot = std.mem.indexOfScalar(u8, value, '.') orelse value.len;
    const sec = std.fmt.parseInt(i64, value[0..dot], 10) catch return error.BadExtended;
    var ns: u32 = 0;
    if (dot < value.len) {
        var digits: u32 = 0;
        for (value[dot + 1 ..]) |c| {
            if (c < '0' or c > '9') return error.BadExtended;
            if (digits < 9) {
                ns = ns * 10 + (c - '0');
                digits += 1;
            }
        }
        while (digits < 9) : (digits += 1) ns *= 10;
    }
    // "-1.5" is a second and a half before the epoch.
    if (ns != 0 and value.len != 0 and value[0] == '-') return .{ .sec = std.math.sub(i64, sec, 1) catch return error.BadExtended, .ns = 1_000_000_000 - ns };
    return .{ .sec = sec, .ns = ns };
}

/// What was unpacked, and what was not.
pub const Counts = struct {
    files: u64 = 0,
    directories: u64 = 0,
    symlinks: u64 = 0,
    hard_links: u64 = 0,
    bytes: u64 = 0,
    /// Device nodes and FIFOs, which are not made.
    devices: u64 = 0,
    /// Members of a type there is nothing to make for.
    unknown: u64 = 0,
    /// Below `dev`, `proc` and `sys`: the kernel's.
    kernel_dirs: u64 = 0,
    /// Directories something is mounted on (`/tmp`): left as they are.
    mount_points: u64 = 0,
    /// Extended attributes, which are not kept.
    xattrs: u64 = 0,
    /// Members that could not be made, or not given what they are.
    problems: u64 = 0,
};

/// What `Unpacker` does with what it finds, besides counting it.
pub const Options = struct {
    /// Owners kept (`fchown`): as user 0. Anyone else keeps their own,
    /// as GNU tar does.
    owners: bool = true,
    /// Where each thing not made, and each problem, is said; -1: nowhere.
    log_fd: i32 = 2,
    /// The program that says it, at the head of each line.
    prefix: []const u8 = "seed",
};

/// Unpacks members onto the tree whose root is `root` (a descriptor of
/// a directory), in two passes over the archive: `member` makes each
/// thing, `finishDirectory` gives the directories their modes, owners and
/// times, after everything in them is made (making a name changes its
/// directory's time).
pub const Unpacker = struct {
    root: i32,
    /// The archive, for a file's data.
    src: i32,
    options: Options = .{},
    counts: Counts = .{},
    /// What a file's data is copied through.
    buf: []u8,
    /// The last directory found to be one, with no link on its way: the
    /// next member is mostly in it too.
    checked: [PATH_MAX]u8 = undefined,
    checked_len: ?usize = null,
    path: [PATH_MAX + 1]u8 = undefined,
    second_path: [PATH_MAX + 1]u8 = undefined,

    /// Make what the first pass meets.
    pub fn member(u: *Unpacker, m: Member) void {
        u.counts.xattrs += m.xattrs;
        if (m.name.len == 0) return; // the root: the tree's own
        if (underKernel(m.name)) {
            u.counts.kernel_dirs += 1;
            return;
        }
        switch (m.kind) {
            .char_device, .block_device, .fifo => {
                u.counts.devices += 1;
                u.say("{s}: a device node or FIFO; not made (the kernel's /dev has the devices)", .{m.name});
                return;
            },
            .unknown => {
                u.counts.unknown += 1;
                u.say("{s}: a member of type '{c}'; not made", .{ m.name, printable(m.typ) });
                return;
            },
            else => {},
        }
        if (!u.parentsReady(m.name, true, true)) return;
        const z = u.zpath(&u.path, m.name) orelse return;
        switch (m.kind) {
            .directory => u.makeDirectory(m, z),
            .file => u.makeFile(m, z),
            .symlink => u.makeSymlink(m, z),
            .hard_link => u.makeHardLink(m, z),
            else => unreachable,
        }
    }

    /// Give a directory of the second pass its mode, owner and times.
    pub fn finishDirectory(u: *Unpacker, m: Member) void {
        if (m.kind != .directory or m.name.len == 0 or underKernel(m.name)) return;
        if (!u.parentsReady(m.name, false, false)) return;
        const z = u.zpath(&u.path, m.name) orelse return;
        // Still a directory, not something a later member put there.
        if (u.typeAt(z) != linux.S.IFDIR) return u.problem("{s}: not a directory any more; its mode, owner and times not given", .{m.name});
        // Something mounted there (`/tmp`) is not the archive's: what it
        // gives that directory is hidden under the mount, and left.
        if (u.mountPoint(m.name, z)) {
            u.counts.mount_points += 1;
            return;
        }
        // The mode before the owner as well as after: MyOS's state over
        // the image copies a directory of the image up when it is given a
        // mode, and when given an owner only where the image has owners
        // (the initrd has none); after, as a change of owner may take
        // the setgid bit away.
        _ = u.check(linux.fchmodat(u.root, z, m.mode), "chmod", m.name);
        if (u.options.owners) {
            _ = u.check(linux.fchownat(u.root, z, m.uid, m.gid, linux.AT.SYMLINK_NOFOLLOW), "chown", m.name);
            _ = u.check(linux.fchmodat(u.root, z, m.mode), "chmod", m.name);
        }
        _ = u.check(linux.utimensat(u.root, z, &times(m), linux.AT.SYMLINK_NOFOLLOW), "utimensat", m.name);
    }

    /// Whether the directory `name` (`z`) is on another filesystem than
    /// the directory it is in: something is mounted on it.
    fn mountPoint(u: *Unpacker, name: []const u8, z: [*:0]const u8) bool {
        const here = u.deviceOf(z, 0) orelse return false;
        const parent = if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash|
            u.deviceOf(u.zpath(&u.second_path, name[0..slash]) orelse return false, 0)
        else
            u.deviceOf("", linux.AT.EMPTY_PATH);
        return if (parent) |p| p != here else false;
    }

    fn deviceOf(u: *Unpacker, z: [*:0]const u8, flags: u32) ?u64 {
        var st: linux.Statx = undefined;
        const rc = linux.statx(u.root, z, flags | linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
        if (linux.errno(rc) != .SUCCESS) return null;
        return (@as(u64, st.dev_major) << 32) | st.dev_minor;
    }

    fn makeDirectory(u: *Unpacker, m: Member, z: [*:0]const u8) void {
        var rc = linux.mkdirat(u.root, z, 0o700);
        if (linux.errno(rc) == .EXIST) {
            if (u.typeAt(z) == linux.S.IFDIR) {
                u.counts.directories += 1;
                return;
            }
            if (!u.remove(z, m.name)) return;
            rc = linux.mkdirat(u.root, z, 0o700);
        }
        if (!u.check(rc, "mkdir", m.name)) return;
        u.counts.directories += 1;
    }

    fn makeFile(u: *Unpacker, m: Member, z: [*:0]const u8) void {
        const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
        var rc = linux.openat(u.root, z, flags, 0o600);
        if (linux.errno(rc) == .EXIST) {
            if (!u.remove(z, m.name)) return;
            rc = linux.openat(u.root, z, flags, 0o600);
        }
        if (!u.check(rc, "open", m.name)) return;
        const fd: i32 = @intCast(rc);
        defer _ = linux.close(fd);
        var done: u64 = 0;
        while (done < m.size) {
            const want: usize = @intCast(@min(m.size - done, u.buf.len));
            const got = linux.pread(u.src, u.buf.ptr, want, @intCast(m.data + done));
            if (linux.errno(got) == .INTR) continue;
            if (linux.errno(got) != .SUCCESS or got == 0) return u.problem("{s}: the archive could not be read", .{m.name});
            var written: usize = 0;
            while (written < got) {
                const w = linux.write(fd, u.buf[written..].ptr, got - written);
                if (linux.errno(w) == .INTR) continue;
                if (!u.check(w, "write", m.name)) return;
                written += w;
            }
            done += got;
        }
        u.counts.bytes += m.size;
        // The owner first: a change of owner takes setuid and setgid away.
        if (u.options.owners) _ = u.check(linux.fchown(fd, m.uid, m.gid), "chown", m.name);
        _ = u.check(linux.fchmod(fd, m.mode), "chmod", m.name);
        _ = u.check(linux.utimensat(fd, null, &times(m), 0), "utimensat", m.name);
        u.counts.files += 1;
    }

    fn makeSymlink(u: *Unpacker, m: Member, z: [*:0]const u8) void {
        const target = u.zpath(&u.second_path, m.link) orelse return;
        var rc = linux.symlinkat(target, u.root, z);
        if (linux.errno(rc) == .EXIST) {
            if (!u.remove(z, m.name)) return;
            rc = linux.symlinkat(target, u.root, z);
        }
        if (!u.check(rc, "symlink", m.name)) return;
        if (u.options.owners) _ = u.check(linux.fchownat(u.root, z, m.uid, m.gid, linux.AT.SYMLINK_NOFOLLOW), "chown", m.name);
        _ = u.check(linux.utimensat(u.root, z, &times(m), linux.AT.SYMLINK_NOFOLLOW), "utimensat", m.name);
        u.counts.symlinks += 1;
    }

    fn makeHardLink(u: *Unpacker, m: Member, z: [*:0]const u8) void {
        // What it names is in the tree, by a path without links on it.
        if (!u.parentsReady(m.link, false, true)) return;
        const target = u.zpath(&u.second_path, m.link) orelse return;
        var rc = linux.linkat(u.root, target, u.root, z, 0);
        if (linux.errno(rc) == .EXIST) {
            if (!u.remove(z, m.name)) return;
            rc = linux.linkat(u.root, target, u.root, z, 0);
        }
        if (!u.check(rc, "link", m.name)) return;
        u.counts.hard_links += 1;
    }

    /// Take away what is at `z` (never followed): a directory only if it
    /// is empty.
    fn remove(u: *Unpacker, z: [*:0]const u8, name: []const u8) bool {
        // What was checked may be what goes (a directory replaced by a
        // link): checked again.
        u.checked_len = null;
        const dir = u.typeAt(z) == linux.S.IFDIR;
        return u.check(linux.unlinkat(u.root, z, if (dir) linux.AT.REMOVEDIR else 0), "unlink", name);
    }

    /// Whether every directory on the way to `name` is one, and no link:
    /// made where missing (with mode 0755, as GNU tar does) when `make`.
    /// What is not is a problem, and said, when `report` (the second
    /// pass has said it once already).
    fn parentsReady(u: *Unpacker, name: []const u8, make: bool, report: bool) bool {
        const slash = std.mem.lastIndexOfScalar(u8, name, '/') orelse return true;
        const parent = name[0..slash];
        if (u.checked_len) |len| {
            if (std.mem.eql(u8, u.checked[0..len], parent)) return true;
        }
        var end: usize = 0;
        while (end < parent.len) {
            end = std.mem.indexOfScalarPos(u8, parent, end + 1, '/') orelse parent.len;
            const z = u.zpath(&u.second_path, parent[0..end]) orelse return false;
            const t = u.typeAt(z);
            if (t == linux.S.IFDIR) continue;
            if (t == null and make) {
                if (u.check(linux.mkdirat(u.root, z, 0o755), "mkdir", parent[0..end])) continue;
                return false;
            }
            u.checked_len = null;
            if (!report) return false;
            u.counts.problems += 1;
            if (t == null) {
                u.say("{s}: {s} is not there; not made", .{ name, parent[0..end] });
            } else {
                u.say("{s}: {s} is a {s}, not a directory; nothing is made through it", .{ name, parent[0..end], if (t == linux.S.IFLNK) "symbolic link" else "file" });
            }
            u.checked_len = null;
            return false;
        }
        @memcpy(u.checked[0..parent.len], parent);
        u.checked_len = parent.len;
        return true;
    }

    /// The type bits of what `z` names (not followed), or null if nothing.
    fn typeAt(u: *Unpacker, z: [*:0]const u8) ?u32 {
        var st: linux.Statx = undefined;
        const rc = linux.statx(u.root, z, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
        if (linux.errno(rc) != .SUCCESS) return null;
        return @as(u32, st.mode) & linux.S.IFMT;
    }

    fn zpath(u: *Unpacker, buf: *[PATH_MAX + 1]u8, name: []const u8) ?[*:0]const u8 {
        if (name.len > PATH_MAX or std.mem.indexOfScalar(u8, name, 0) != null) {
            u.problem("{s}: a name too long, or with a NUL in it", .{name});
            return null;
        }
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        return buf[0..name.len :0];
    }

    /// Whether `rc` is no error; if it is one, it is a problem, said.
    fn check(u: *Unpacker, rc: usize, what: []const u8, name: []const u8) bool {
        const e = linux.errno(rc);
        if (e == .SUCCESS) return true;
        u.problem("{s}: {s}: {s}", .{ name, what, @tagName(e) });
        return false;
    }

    fn problem(u: *Unpacker, comptime fmt: []const u8, args: anytype) void {
        u.counts.problems += 1;
        u.say(fmt, args);
    }

    fn say(u: *Unpacker, comptime fmt: []const u8, args: anytype) void {
        if (u.options.log_fd < 0) return;
        var line: [PATH_MAX + 256]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "{s}: " ++ fmt ++ "\n", .{u.options.prefix} ++ args) catch return;
        _ = linux.write(u.options.log_fd, text.ptr, text.len);
    }
};

/// Whether `name` is `dev`, `proc` or `sys`, or below one: what the
/// kernel makes, and the archive's are not unpacked over.
pub fn underKernel(name: []const u8) bool {
    for ([_][]const u8{ "dev", "proc", "sys" }) |d| {
        if (std.mem.eql(u8, name, d)) return true;
        if (name.len > d.len and std.mem.startsWith(u8, name, d) and name[d.len] == '/') return true;
    }
    return false;
}

fn times(m: Member) [2]linux.timespec {
    const t: linux.timespec = .{ .sec = @intCast(m.mtime), .nsec = @intCast(m.mtime_ns) };
    return .{ t, t };
}

fn printable(c: u8) u8 {
    return if (c >= 0x20 and c < 0x7F) c else '?';
}
