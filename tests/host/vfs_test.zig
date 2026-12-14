//! Host unit tests for `src/kernel/vfs.zig`, using an in-memory fake filesystem.

const std = @import("std");

const vfs = @import("vfs");

/// Fake filesystem with a single file, `/hello`, that records how it is called.
const FakeFs = struct {
    data: []const u8,
    lookups: usize = 0,
    reads: usize = 0,
    last_offset: u64 = 0,

    /// `vfs.Fs.lookup` implementation: only `/hello` exists. Counts calls.
    fn lookup(
        ctx: *anyopaque,
        path: []const u8,
    ) ?vfs.Node {
        const self: *FakeFs =
            @ptrCast(@alignCast(ctx));

        self.lookups += 1;

        if (!std.mem.eql(u8, path, "/hello")) {
            return null;
        }

        return .{
            .size = self.data.len,
            .ctx = @intFromPtr(self),
            .ops = &ops,
        };
    }

    /// `vfs.Ops.read` implementation over `data`. Counts calls and records the offset.
    fn read(
        node: *const vfs.Node,
        offset: u64,
        buf: []u8,
    ) usize {
        const self: *FakeFs = @ptrFromInt(node.ctx);

        self.reads += 1;
        self.last_offset = offset;

        if (offset >= self.data.len) return 0;

        const start: usize = @intCast(offset);
        const n = @min(
            buf.len,
            self.data.len - start,
        );

        @memcpy(
            buf[0..n],
            self.data[start..][0..n],
        );

        return n;
    }

    const ops = vfs.Ops{
        .read = read,
    };

    /// Mount this fake as the VFS root filesystem.
    fn mount(self: *FakeFs) void {
        vfs.mountRoot(.{
            .ctx = self,
            .lookup = lookup,
        });
    }
};

test "VFS delegates file lookup to fake filesystem" {
    var fake = FakeFs{
        .data = "hello from fake",
    };

    fake.mount();

    try std.testing.expect(
        vfs.lookup("/missing") == null,
    );

    const node = vfs.lookup("/hello") orelse
        return error.MissingFile;

    try std.testing.expectEqual(
        @as(usize, 2),
        fake.lookups,
    );

    try std.testing.expectEqual(
        @as(u64, fake.data.len),
        node.size,
    );
}

test "VFS forwards offset and contents to fake read" {
    var fake = FakeFs{
        .data = "hello from fake",
    };

    fake.mount();

    const node = vfs.lookup("/hello") orelse
        return error.MissingFile;

    var buf: [4]u8 = undefined;
    const n = vfs.read(&node, 6, &buf);

    try std.testing.expectEqual(
        @as(usize, 4),
        n,
    );

    try std.testing.expectEqualStrings(
        "from",
        buf[0..n],
    );

    try std.testing.expectEqual(
        @as(u64, 6),
        fake.last_offset,
    );

    try std.testing.expectEqual(
        @as(usize, 1),
        fake.reads,
    );
}

test "VFS passes short buffers and EOF correctly" {
    var fake = FakeFs{
        .data = "abc",
    };

    fake.mount();

    const node = vfs.lookup("/hello") orelse
        return error.MissingFile;

    var buf: [8]u8 = @splat(0xEE);

    try std.testing.expectEqual(
        @as(usize, 2),
        vfs.read(&node, 1, buf[0..2]),
    );

    try std.testing.expectEqualStrings(
        "bc",
        buf[0..2],
    );

    try std.testing.expectEqual(
        @as(u8, 0xEE),
        buf[2],
    );

    try std.testing.expectEqual(
        @as(usize, 0),
        vfs.read(&node, node.size, &buf),
    );

    try std.testing.expectEqual(
        @as(usize, 0),
        vfs.read(&node, node.size + 1, &buf),
    );
}

test "VFS mount switches the active filesystem" {
    var first = FakeFs{ .data = "first" };
    first.mount();

    var second = FakeFs{ .data = "second" };
    second.mount();

    const node = vfs.lookup("/hello") orelse
        return error.MissingFile;

    var buf: [16]u8 = undefined;
    const n = vfs.read(&node, 0, &buf);

    try std.testing.expectEqualStrings(
        "second",
        buf[0..n],
    );

    try std.testing.expectEqual(
        @as(usize, 0),
        first.lookups,
    );

    try std.testing.expectEqual(
        @as(usize, 1),
        second.lookups,
    );
}

/// A filesystem that is a list of file paths; a directory is whatever a
/// file is in. Reading a file gives its own path.
const ListFs = struct {
    files: []const []const u8,

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const self: *ListFs = @ptrCast(@alignCast(ctx));
        for (self.files) |f| {
            if (std.mem.eql(u8, f, path)) return .{ .size = f.len, .ctx = @intFromPtr(f.ptr), .ops = &ops };
        }
        return null;
    }

    fn isDir(ctx: *anyopaque, path: []const u8) bool {
        const self: *ListFs = @ptrCast(@alignCast(ctx));
        for (self.files) |f| {
            if (f.len > path.len and std.mem.startsWith(u8, f, path) and f[path.len] == '/') return true;
        }
        return false;
    }

    /// The cookie is the index of the next file to look at.
    fn next(ctx: *anyopaque, dir: []const u8, cookie: *u64, name_buf: []u8) ?vfs.DirEntry {
        const self: *ListFs = @ptrCast(@alignCast(ctx));
        const base: usize = if (dir.len == 1) 1 else dir.len + 1;
        while (cookie.* < self.files.len) {
            const index: usize = @intCast(cookie.*);
            cookie.* += 1;
            const f = self.files[index];
            if (f.len <= base or !std.mem.startsWith(u8, f, dir) or f[base - 1] != '/') continue;
            const rest = f[base..];
            const slash = std.mem.indexOfScalar(u8, rest, '/');
            const name = rest[0 .. slash orelse rest.len];
            // Once only: not if an earlier file gave the same name.
            var seen = false;
            for (self.files[0..index]) |earlier| {
                if (earlier.len > base and std.mem.startsWith(u8, earlier, dir) and earlier[base - 1] == '/' and
                    std.mem.startsWith(u8, earlier[base..], name) and
                    (earlier.len == base + name.len or earlier[base + name.len] == '/')) seen = true;
            }
            if (seen) continue;
            @memcpy(name_buf[0..name.len], name);
            return .{ .name = name_buf[0..name.len], .kind = if (slash == null) .file else .directory };
        }
        return null;
    }

    fn read(node: *const vfs.Node, offset: u64, buf: []u8) usize {
        const text: [*]const u8 = @ptrFromInt(node.ctx);
        if (offset >= node.size) return 0;
        const n = @min(buf.len, node.size - offset);
        @memcpy(buf[0..n], text[offset..][0..n]);
        return n;
    }

    const ops = vfs.Ops{ .read = read };

    fn fs(self: *ListFs) vfs.Fs {
        return .{ .ctx = self, .lookup = lookup, .is_dir = isDir, .next = next };
    }
};

/// The names in the directory `dir`, directories with a slash, joined
/// with spaces.
fn list(dir: []const u8, out: []u8) []const u8 {
    var cookie: u64 = 0;
    var len: usize = 0;
    var name_buf: [64]u8 = undefined;
    while (vfs.next(dir, &cookie, &name_buf)) |e| {
        if (len != 0) {
            out[len] = ' ';
            len += 1;
        }
        @memcpy(out[len..][0..e.name.len], e.name);
        len += e.name.len;
        if (e.kind == .directory) {
            out[len] = '/';
            len += 1;
        }
    }
    return out[0..len];
}

test "VFS: paths are made absolute and plain" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { base: []const u8, path: []const u8, want: []const u8 }{
        .{ .base = "/", .path = "/", .want = "/" },
        .{ .base = "/", .path = "/etc/motd", .want = "/etc/motd" },
        .{ .base = "/", .path = "etc/motd", .want = "/etc/motd" },
        .{ .base = "/home/me", .path = "notes", .want = "/home/me/notes" },
        .{ .base = "/home/me", .path = "/notes", .want = "/notes" }, // absolute: the base does not count
        .{ .base = "/home/me", .path = ".", .want = "/home/me" },
        .{ .base = "/home/me", .path = "..", .want = "/home" },
        .{ .base = "/home/me", .path = "../../..", .want = "/" }, // not above the root
        .{ .base = "/home/me", .path = "../you/./x//y/", .want = "/home/you/x/y" },
        .{ .base = "/", .path = "//etc///motd", .want = "/etc/motd" },
        .{ .base = "/", .path = "/a/b/../../c", .want = "/c" },
        .{ .base = "/", .path = "/..", .want = "/" },
        .{ .base = "/", .path = "...", .want = "/..." }, // three dots are a name
        .{ .base = "/", .path = "/.hidden/..x", .want = "/.hidden/..x" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c.want, try vfs.normalize(&buf, c.base, c.path));

    try std.testing.expectError(error.NotFound, vfs.normalize(&buf, "/", ""));
    // What does not fit, in whole or in one part.
    var small: [8]u8 = undefined;
    try std.testing.expectEqualStrings("/abc/def", try vfs.normalize(&small, "/", "/abc/def"));
    try std.testing.expectError(error.NameTooLong, vfs.normalize(&small, "/", "/abc/defg"));
    try std.testing.expectError(error.NameTooLong, vfs.normalize(&small, "/abc/def", "x"));
    try std.testing.expectEqualStrings("/abc", try vfs.normalize(&small, "/abc/def", "..")); // the base alone fits
    var long: [600]u8 = undefined;
    const name = "/" ++ &@as([vfs.NAME_MAX]u8, @splat('n'));
    try std.testing.expectEqualStrings(name, try vfs.normalize(&long, "/", name));
    try std.testing.expectError(error.NameTooLong, vfs.normalize(&long, "/", name ++ "n"));
}

test "VFS: a path goes to the filesystem mounted nearest above it" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    var root: ListFs = .{ .files = &.{ "/etc/motd", "/bin/sh", "/tmp/shadowed", "/mnt/usb/README" } };
    var tmp: ListFs = .{ .files = &.{ "/note", "/dir/inner" } };
    var deep: ListFs = .{ .files = &.{"/file"} };
    vfs.mountRoot(root.fs());
    try vfs.mount("/tmp", tmp.fs());
    try vfs.mount("/srv/data/deep", deep.fs());

    var buf: [32]u8 = undefined;
    const read = struct {
        fn all(path: []const u8, out: []u8) ?[]const u8 {
            const node = vfs.lookup(path) orelse return null;
            return out[0..vfs.read(&node, 0, out)];
        }
    }.all;
    // Each filesystem is asked with the path inside it.
    try std.testing.expectEqualStrings("/etc/motd", read("/etc/motd", &buf).?);
    try std.testing.expectEqualStrings("/note", read("/tmp/note", &buf).?);
    try std.testing.expectEqualStrings("/dir/inner", read("/tmp/dir/inner", &buf).?);
    try std.testing.expectEqualStrings("/file", read("/srv/data/deep/file", &buf).?);
    // What the mount covers is gone; what only looks like its path is not it.
    try std.testing.expectEqual(null, read("/tmp/shadowed", &buf));
    try std.testing.expectEqual(null, read("/tmpfile", &buf));
    try std.testing.expectEqual(null, read("/note", &buf));
    try std.testing.expectEqual(null, read("tmp/note", &buf)); // not absolute

    // Directories: mount points, what leads to one, and each filesystem's own.
    for ([_][]const u8{ "/", "/etc", "/tmp", "/tmp/dir", "/srv", "/srv/data", "/srv/data/deep", "/mnt/usb" }) |d| try std.testing.expect(vfs.isDirectory(d));
    for ([_][]const u8{ "/etc/motd", "/tmp/note", "/nothing", "/srv/other", "/tmp/shadowed", "/sr", "" }) |d| try std.testing.expect(!vfs.isDirectory(d));

    // Listings: a filesystem's entries, then the mount points it does not
    // have itself ("/tmp" is in the root's own list, "/srv" is not).
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings("etc/ bin/ tmp/ mnt/ srv/", list("/", &out));
    try std.testing.expectEqualStrings("note dir/", list("/tmp", &out));
    try std.testing.expectEqualStrings("inner", list("/tmp/dir", &out));
    try std.testing.expectEqualStrings("file", list("/srv/data/deep", &out));
    // A directory that is only the way to a mount point holds the next
    // step of that way, once however many mounts lie beyond it.
    try std.testing.expectEqualStrings("data/", list("/srv", &out));
    try std.testing.expectEqualStrings("deep/", list("/srv/data", &out));
    var beside: ListFs = .{ .files = &.{"/other"} };
    try vfs.mount("/srv/data/beside", beside.fs());
    try vfs.mount("/srv/more", beside.fs());
    try std.testing.expectEqualStrings("data/ more/", list("/srv", &out));
    try std.testing.expectEqualStrings("deep/ beside/", list("/srv/data", &out));
    try std.testing.expectEqualStrings("", list("/etc/motd", &out));
    try std.testing.expectEqualStrings("", list("/nothing", &out));

    // The table is small and says so when it is full.
    var extra: ListFs = .{ .files = &.{} };
    var failed = false;
    for (0..vfs.MAX_MOUNTS) |_| vfs.mount("/x", extra.fs()) catch {
        failed = true;
    };
    try std.testing.expect(failed);
}

/// A filesystem that can say it is in use, and that tries to unmount
/// itself from inside a lookup (a call that is using it).
const BusyFs = struct {
    list: ListFs,
    busy: bool = false,
    /// What `unmount` said from inside the lookup.
    inside: ?vfs.UnmountError!vfs.Fs = null,
    at: []const u8 = "",

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const self: *BusyFs = @ptrCast(@alignCast(ctx));
        self.inside = vfs.unmount(self.at);
        return ListFs.lookup(&self.list, path);
    }

    fn isBusy(ctx: *anyopaque) bool {
        const self: *BusyFs = @ptrCast(@alignCast(ctx));
        return self.busy;
    }

    fn fs(self: *BusyFs) vfs.Fs {
        return .{ .ctx = self, .lookup = lookup, .busy = isBusy };
    }
};

test "VFS: unmounting, when nothing uses the filesystem and nothing is mounted below it" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    var root: ListFs = .{ .files = &.{ "/mnt/under", "/etc/motd" } };
    var usb: BusyFs = .{ .list = .{ .files = &.{"/README"} }, .at = "/mnt" };
    var inner: ListFs = .{ .files = &.{"/deeper"} };
    vfs.mountRoot(root.fs());
    try vfs.mount("/mnt", usb.fs());
    try std.testing.expect(exists("/mnt/README"));
    try std.testing.expect(!exists("/mnt/under"));
    // Not while a call is inside it: the lookup above tried.
    try std.testing.expectError(error.Busy, usb.inside.?);
    // Not while it says it is in use; then the mount is still there.
    usb.busy = true;
    try std.testing.expectError(error.Busy, vfs.unmount("/mnt"));
    usb.busy = false;
    try std.testing.expect(vfs.isDirectory("/mnt"));
    // Not with another filesystem mounted below it.
    try vfs.mount("/mnt/sub", inner.fs());
    try std.testing.expectError(error.Busy, vfs.unmount("/mnt"));
    const got = try vfs.unmount("/mnt/sub");
    try std.testing.expectEqual(@as(*anyopaque, &inner), got.ctx);
    // Then it goes, and what it covered is seen again; its slot is free.
    const fs = try vfs.unmount("/mnt");
    try std.testing.expectEqual(@as(*anyopaque, &usb), fs.ctx);
    try std.testing.expect(!exists("/mnt/README"));
    try std.testing.expect(exists("/mnt/under"));
    try std.testing.expectError(error.NotMounted, vfs.unmount("/mnt"));
    try std.testing.expectError(error.NotMounted, vfs.unmount("/mn"));
    for (0..vfs.MAX_MOUNTS - 1) |_| try vfs.mount("/again", inner.fs());
    try std.testing.expectError(error.TooManyMounts, vfs.mount("/again", inner.fs()));
    // The root has everything below it.
    try std.testing.expectError(error.Busy, vfs.unmount("/"));
}

/// `ListFs` with symbolic links: `links` pairs a path with its target.
const LinkFs = struct {
    list: ListFs,
    links: []const [2][]const u8,

    fn readlink(ctx: *anyopaque, path: []const u8, buf: []u8) ?usize {
        const self: *LinkFs = @ptrCast(@alignCast(ctx));
        for (self.links) |l| {
            if (!std.mem.eql(u8, l[0], path)) continue;
            const n = @min(l[1].len, buf.len);
            @memcpy(buf[0..n], l[1][0..n]);
            return l[1].len;
        }
        return null;
    }

    fn lookup(ctx: *anyopaque, path: []const u8) ?vfs.Node {
        const self: *LinkFs = @ptrCast(@alignCast(ctx));
        return ListFs.lookup(&self.list, path);
    }

    fn isDir(ctx: *anyopaque, path: []const u8) bool {
        const self: *LinkFs = @ptrCast(@alignCast(ctx));
        return ListFs.isDir(&self.list, path);
    }

    fn fs(self: *LinkFs) vfs.Fs {
        return .{ .ctx = self, .lookup = lookup, .is_dir = isDir, .readlink = readlink };
    }
};

fn follow(path: []const u8, follow_last: bool) ![]const u8 {
    const S = struct {
        var out: [256]u8 = undefined;
        var scratch: [256]u8 = undefined;
    };
    return vfs.followLinks(&S.out, &S.scratch, path, follow_last);
}

test "VFS: symbolic links are followed in every part of a path" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    // The layout of a merged /usr, with a chain for the loader as Debian
    // has it, a link to a link, one pointing upwards, one absolute.
    var root: LinkFs = .{
        .list = .{ .files = &.{ "/usr/bin/sh", "/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2", "/etc/motd", "/tmp/note" } },
        .links = &.{
            .{ "/bin", "usr/bin" },
            .{ "/lib", "usr/lib" },
            .{ "/lib64", "usr/lib64" },
            .{ "/usr/lib64", "lib" },
            .{ "/usr/lib/ld.so", "x86_64-linux-gnu/ld-linux-x86-64.so.2" },
            .{ "/usr/lib/x86_64-linux-gnu/loader", "../ld.so" },
            .{ "/etc/welcome", "/etc/motd" },
            .{ "/etc/self", "self" },
            .{ "/etc/a", "b" },
            .{ "/etc/b", "a" },
            .{ "/etc/nowhere", "does/not/exist" },
            .{ "/etc/empty", "" },
        },
    };
    vfs.mountRoot(root.fs());

    try std.testing.expectEqualStrings("/usr/bin/sh", try follow("/bin/sh", true));
    try std.testing.expectEqualStrings("/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2", try follow("/lib64/x86_64-linux-gnu/ld-linux-x86-64.so.2", true)); // two links
    try std.testing.expectEqualStrings("/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2", try follow("/lib/x86_64-linux-gnu/loader", true)); // three, one upwards
    try std.testing.expectEqualStrings("/etc/motd", try follow("/etc/welcome", true));
    try std.testing.expectEqualStrings("/usr/bin", try follow("/bin", true));
    // The last part is left alone when asked: what lstat and readlink see.
    try std.testing.expectEqualStrings("/bin", try follow("/bin", false));
    try std.testing.expectEqualStrings("/usr/lib/ld.so", try follow("/lib/ld.so", false));
    // Paths without links, and links to what does not exist (followed: it
    // is for the caller to find nothing there).
    try std.testing.expectEqualStrings("/etc/motd", try follow("/etc/motd", true));
    try std.testing.expectEqualStrings("/", try follow("/", true));
    try std.testing.expectEqualStrings("/etc/does/not/exist", try follow("/etc/nowhere", true));
    try std.testing.expectEqualStrings("/etc", try follow("/etc/empty", true));
    // Loops end.
    try std.testing.expectError(error.Loop, follow("/etc/self", true));
    try std.testing.expectError(error.Loop, follow("/etc/a", true));
    try std.testing.expectError(error.Loop, follow("/etc/a/x", false)); // a loop in the middle, too
    try std.testing.expectEqualStrings("/etc/a", try follow("/etc/a", false));
    // What does not fit.
    var small_out: [8]u8 = undefined;
    var small_scratch: [8]u8 = undefined;
    try std.testing.expectError(error.NameTooLong, vfs.followLinks(&small_out, &small_scratch, "/bin/sh", true));
    var target: [16]u8 = undefined;
    const len = vfs.readLink("/bin", &target);
    try std.testing.expectEqual(@as(?usize, 7), len);
    try std.testing.expectEqualStrings("usr/bin", target[0..7]);
    try std.testing.expectEqual(@as(?usize, 7), vfs.readLink("/bin", target[0..2])); // the whole length, what fits copied
    try std.testing.expectEqual(@as(?usize, null), vfs.readLink("/etc/motd", &target));
    try std.testing.expect(vfs.isLink("/bin") and !vfs.isLink("/etc/motd"));
}

test "VFS: a link may lead into another filesystem" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    var root: LinkFs = .{ .list = .{ .files = &.{"/etc/motd"} }, .links = &.{ .{ "/var/tmp", "/tmp" }, .{ "/scratch", "tmp/inner" } } };
    var tmp: LinkFs = .{ .list = .{ .files = &.{"/inner/file"} }, .links = &.{.{ "/up", "../etc" }} };
    vfs.mountRoot(root.fs());
    try vfs.mount("/tmp", tmp.fs());
    try std.testing.expectEqualStrings("/tmp/inner/file", try follow("/var/tmp/inner/file", true));
    try std.testing.expectEqualStrings("/tmp/inner/file", try follow("/scratch/file", true));
    try std.testing.expectEqualStrings("/etc/motd", try follow("/tmp/up/motd", true)); // and out of it again
    try std.testing.expect(vfs.lookup("/tmp/inner/file") != null);
}

fn exists(path: []const u8) bool {
    const node = vfs.lookup(path) orelse return false;
    vfs.release(&node);
    return true;
}

/// A filesystem in a mount listing, for `eachMount`.
const Lines = struct {
    text: std.ArrayList(u8) = .empty,

    fn add(l: *Lines, m: *const vfs.MountLine) error{OutOfMemory}!void {
        try l.text.print(std.testing.allocator, "{d}<{d} {s} {s} {d}{s};", .{ m.id, m.parent, m.path, m.kind, m.dev, if (m.read_only) " ro" else "" });
    }
};

test "VFS: a device number for each mount, on what it hands out, and the mounts listed" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    var root: ListFs = .{ .files = &.{ "/etc/motd", "/tmp/shadowed" } };
    var tmp: ListFs = .{ .files = &.{"/note"} };
    var deep: ListFs = .{ .files = &.{"/note"} };
    var root_fs = root.fs();
    root_fs.kind = "tarfs";
    var tmp_fs = tmp.fs();
    tmp_fs.kind = "tmpfs";
    vfs.mountRoot(root_fs);
    try vfs.mount("/tmp/deep", deep.fs());
    try vfs.mount("/tmp", tmp_fs);
    const motd = vfs.lookup("/etc/motd").?;
    const note = vfs.lookup("/tmp/note").?;
    const deep_note = vfs.lookup("/tmp/deep/note").?;
    // Each mount's own, none 0, and what a path is in says the same.
    try std.testing.expect(motd.dev != 0 and note.dev != 0 and deep_note.dev != 0);
    try std.testing.expect(motd.dev != note.dev and note.dev != deep_note.dev and motd.dev != deep_note.dev);
    try std.testing.expectEqual(motd.dev, vfs.devAt("/etc"));
    try std.testing.expectEqual(note.dev, vfs.devAt("/tmp"));
    try std.testing.expectEqual(deep_note.dev, vfs.devAt("/tmp/deep/x"));
    try std.testing.expectEqual(vfs.devOfSlot(0), motd.dev);
    // Anonymous numbers (major 0) above the kernel's own filesystems'.
    try std.testing.expect(motd.dev >= vfs.FIRST_MOUNT_MINOR and motd.dev < 256);
    // The table, a mount before those in it, each with the one it is in.
    var lines: Lines = .{};
    defer lines.text.deinit(std.testing.allocator);
    try vfs.eachMount(&lines, Lines.add);
    try std.testing.expectEqualStrings("1<0 / tarfs 32 ro;3<1 /tmp tmpfs 34 ro;2<3 /tmp/deep none 33 ro;", lines.text.items);
}

/// For the test below: a reader of the table of mounts that stays in it
/// a moment, holding every mount (`eachMount`).
const SlowReader = struct {
    inside: std.atomic.Value(bool) = .init(false),

    fn add(r: *SlowReader, _: *const vfs.MountLine) error{OutOfMemory}!void {
        if (r.inside.load(.acquire)) return;
        r.inside.store(true, .release);
        // (A tenth of what `unmount` waits, `UNMOUNT_SPINS`.)
        for (0..1 << 17) |_| std.atomic.spinLoopHint();
    }

    fn run(r: *SlowReader) void {
        vfs.eachMount(r, add) catch {};
    }
};

test "VFS: an unmount while another thread reads the table of mounts waits for the reading, and is not Busy; one from a call inside the mount is" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    var root: ListFs = .{ .files = &.{"/mnt/under"} };
    var usb: BusyFs = .{ .list = .{ .files = &.{"/README"} }, .at = "/mnt" };
    vfs.mountRoot(root.fs());
    try vfs.mount("/mnt", usb.fs());
    var reader: SlowReader = .{};
    const t = try std.Thread.spawn(.{}, SlowReader.run, .{&reader});
    while (!reader.inside.load(.acquire)) std.atomic.spinLoopHint();
    // The reader holds /mnt now, for a moment: waited for.
    const got = try vfs.unmount("/mnt");
    t.join();
    try std.testing.expectEqual(@as(*anyopaque, &usb), got.ctx);
    try std.testing.expect(exists("/mnt/under"));
    // A call that stays inside (the unmount made from its own lookup)
    // is never waited out.
    try vfs.mount("/mnt", usb.fs());
    try std.testing.expect(exists("/mnt/README"));
    try std.testing.expectError(error.Busy, usb.inside.?);
}

test "VFS: mount points with one key in the table's index are told apart, in a table filled to its last slot" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    var root: ListFs = .{ .files = &.{"/etc/motd"} };
    var a: ListFs = .{ .files = &.{"/in-a"} };
    var b: ListFs = .{ .files = &.{"/in-b"} };
    var rest: ListFs = .{ .files = &.{"/in-rest"} };
    vfs.mountRoot(root.fs());
    // The key is of a path's length and last eight bytes: these share one.
    try std.testing.expectEqual(vfs.mountpoints.keyOf("/a/12345678"), vfs.mountpoints.keyOf("/b/12345678"));
    try vfs.mount("/a/12345678", a.fs());
    try vfs.mount("/b/12345678", b.fs());
    try std.testing.expectEqual(@as(*anyopaque, &a), vfs.fsMountedAt("/a/12345678").?.ctx);
    try std.testing.expectEqual(@as(*anyopaque, &b), vfs.fsMountedAt("/b/12345678").?.ctx);
    try std.testing.expect(vfs.fsMountedAt("/c/12345678") == null);
    try std.testing.expect(exists("/a/12345678/in-a") and exists("/b/12345678/in-b") and !exists("/c/12345678/in-a"));
    // The rest of the table, all at one path with that key too.
    var mounted: usize = 3;
    while (vfs.mount("/c/12345678", rest.fs())) |_| mounted += 1 else |e| try std.testing.expectEqual(error.TooManyMounts, e);
    try std.testing.expectEqual(vfs.MAX_MOUNTS, mounted);
    try std.testing.expectEqual(32, vfs.MAX_MOUNTS);
    try std.testing.expectEqual(@as(*anyopaque, &a), vfs.fsMountedAt("/a/12345678").?.ctx);
    try std.testing.expectEqual(@as(*anyopaque, &b), vfs.fsMountedAt("/b/12345678").?.ctx);
    try std.testing.expectEqual(@as(*anyopaque, &rest), vfs.fsMountedAt("/c/12345678").?.ctx);
    try std.testing.expectEqual(@as(*anyopaque, &root), vfs.fsMountedAt("/").?.ctx);
    // One goes: the others with its key stay, and its slot is taken again.
    _ = try vfs.unmount("/a/12345678");
    try std.testing.expect(vfs.fsMountedAt("/a/12345678") == null and !vfs.isMountPoint("/a/12345678"));
    try std.testing.expectEqual(@as(*anyopaque, &b), vfs.fsMountedAt("/b/12345678").?.ctx);
    try vfs.mount("/d/12345678", a.fs());
    try std.testing.expectError(error.TooManyMounts, vfs.mount("/e/12345678", a.fs()));
    try std.testing.expect(exists("/d/12345678/in-a") and exists("/b/12345678/in-b") and exists("/c/12345678/in-rest"));
    // All go, the last mounted first; the root alone is left.
    _ = try vfs.unmount("/d/12345678");
    _ = try vfs.unmount("/b/12345678");
    for (3..vfs.MAX_MOUNTS) |_| _ = try vfs.unmount("/c/12345678");
    try std.testing.expectError(error.NotMounted, vfs.unmount("/c/12345678"));
    try std.testing.expect(vfs.fsMountedAt("/c/12345678") == null and !exists("/b/12345678/in-b") and exists("/etc/motd"));
}

/// The table the VFS takes for the caller's in the tests of mount tables
/// (`vfs.useTables`).
var caller_table: *vfs.mounttable.Table = undefined;

fn callerTable() *vfs.mounttable.Table {
    return caller_table;
}

/// The mount points `eachMount` lists for the caller, one after another.
const Points = struct {
    text: std.ArrayList(u8) = .empty,

    fn add(l: *Points, m: *const vfs.MountLine) error{OutOfMemory}!void {
        try l.text.print(std.testing.allocator, "{s};", .{m.path});
    }
};

fn pointsOf(table: *const vfs.mounttable.Table) ![]u8 {
    var p: Points = .{};
    try vfs.eachMountIn(table, &p, Points.add);
    return p.text.toOwnedSlice(std.testing.allocator);
}

/// What `reapGone` took apart: the paths given to `Release.free`.
var freed: usize = 0;

fn freeMount(_: []const u8, _: *const vfs.Fs) void {
    freed += 1;
}

const counted: vfs.Release = .{ .free = freeMount };

test "VFS: each view's mount table, seen by its own walks alone" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    caller_table = vfs.machineTable();
    vfs.useTables(callerTable);
    defer vfs.useTables(null);
    var root: ListFs = .{ .files = &.{ "/etc/motd", "/mnt/.keep", "/srv/.keep" } };
    var shared: ListFs = .{ .files = &.{"/shared"} };
    var in_a: ListFs = .{ .files = &.{"/only-a"} };
    var in_b: ListFs = .{ .files = &.{"/only-b"} };
    var later: ListFs = .{ .files = &.{"/later"} };
    vfs.mountRoot(root.fs());
    try vfs.mount("/srv", shared.fs());

    // Two views, each with a table of its own, a copy of the machine's.
    var a: vfs.mounttable.Table = .{};
    var b: vfs.mounttable.Table = .{};
    try std.testing.expect(vfs.copyTable(vfs.machineTable(), &a));
    try std.testing.expect(vfs.copyTable(vfs.machineTable(), &b));
    // Each mounts something else at one path.
    caller_table = &a;
    try vfs.mountOwned("/mnt", in_a.fs(), .{}, &counted);
    caller_table = &b;
    try vfs.mountOwned("/mnt", in_b.fs(), .{}, &counted);
    try std.testing.expect(exists("/mnt/only-b") and !exists("/mnt/only-a") and vfs.isMountPoint("/mnt"));
    caller_table = &a;
    try std.testing.expect(exists("/mnt/only-a") and !exists("/mnt/only-b"));
    try std.testing.expect(exists("/srv/shared") and exists("/etc/motd"));
    // The machine sees neither, and what it mounts now neither view does.
    caller_table = vfs.machineTable();
    try std.testing.expect(!exists("/mnt/only-a") and !exists("/mnt/only-b") and exists("/mnt/.keep"));
    try std.testing.expect(!vfs.isMountPoint("/mnt"));
    try vfs.mount("/etc", later.fs());
    try std.testing.expect(exists("/etc/later"));
    caller_table = &a;
    try std.testing.expect(!exists("/etc/later") and exists("/etc/motd"));

    // A mount point its filesystem does not have shows in the listing,
    // and leads a path, in the table it is in alone.
    var deep: ListFs = .{ .files = &.{"/deep"} };
    try vfs.mountOwned("/opt/a", deep.fs(), .{}, &counted);
    var dir_out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("etc/ mnt/ srv/ opt/", list("/", &dir_out));
    try std.testing.expect(vfs.isDirectory("/opt"));
    caller_table = &b;
    try std.testing.expectEqualStrings("etc/ mnt/ srv/", list("/", &dir_out));
    try std.testing.expect(!vfs.isDirectory("/opt"));
    caller_table = &a;
    try std.testing.expect((try vfs.unmountFrom("/opt/a")).last);

    // Each table's listing is its own.
    const machine_text = try pointsOf(vfs.machineTable());
    defer std.testing.allocator.free(machine_text);
    try std.testing.expectEqualStrings("/;/srv;/etc;", machine_text);
    const a_text = try pointsOf(&a);
    defer std.testing.allocator.free(a_text);
    try std.testing.expectEqualStrings("/;/srv;/mnt;", a_text);

    // `a` unmounts the machine's `/srv`: gone from `a`, there for `b`
    // and the machine; `unmount`, which takes apart, says it is busy.
    try std.testing.expectError(error.Busy, vfs.unmount("/srv"));
    // `unmountShared` takes out only what another table holds too.
    try std.testing.expectError(error.NotMounted, vfs.unmountShared("/mnt"));
    try std.testing.expect(exists("/mnt/only-a"));
    const out = try vfs.unmountFrom("/srv");
    try std.testing.expect(!out.last and out.ctx == @as(*anyopaque, &shared));
    try std.testing.expect(!exists("/srv/shared"));
    caller_table = &b;
    try std.testing.expect(exists("/srv/shared"));
    // `b`'s own mount, out of its last table: emptied at once.
    const own = try vfs.unmountFrom("/mnt");
    try std.testing.expect(own.last and own.ctx == @as(*anyopaque, &in_b));
    try std.testing.expect(!exists("/mnt/only-b"));

    // `a` goes: its own mount is no table's, and is taken apart by
    // `reapGone`; `b` and the machine see what they saw.
    freed = 0;
    vfs.dropTable(&a);
    caller_table = vfs.machineTable();
    try std.testing.expect(!exists("/mnt/only-a"));
    try std.testing.expectEqual(@as(usize, 0), vfs.reapGone());
    try std.testing.expectEqual(@as(usize, 1), freed);
    try std.testing.expectEqual(@as(usize, 0), vfs.reapGone());
    try std.testing.expectEqual(@as(usize, 1), freed);
    vfs.dropTable(&b);
    try std.testing.expect(exists("/srv/shared") and exists("/etc/later"));
    // All the slots back: the table can be filled again.
    var n: usize = 3;
    while (vfs.mount("/x", later.fs())) |_| n += 1 else |e| try std.testing.expectEqual(error.TooManyMounts, e);
    try std.testing.expectEqual(vfs.MAX_MOUNTS, n);
}

/// How often the VFS told the reaper (`vfs.useReaper`) that a mount no
/// table holds waits to be taken apart. The tests' reaper takes them
/// apart at once, as the kernel's thread does when it is woken.
var told: usize = 0;

fn reapAtOnce() void {
    told += 1;
    _ = vfs.reapGone();
}

test "VFS: a table that goes has the mounts only it held taken apart at once by the reaper it tells; one still held, when the last of it is let go of" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    vfs.dirs.use(.{ .gpa = std.testing.allocator });
    defer vfs.dirs.use(null);
    caller_table = vfs.machineTable();
    vfs.useTables(callerTable);
    defer vfs.useTables(null);
    vfs.useReaper(reapAtOnce);
    defer vfs.useReaper(null);
    var root: ListFs = .{ .files = &.{ "/mnt/.keep", "/srv/.keep", "/opt/.keep" } };
    var one: ListFs = .{ .files = &.{"/sub/file"} };
    var two: ListFs = .{ .files = &.{"/other"} };
    var three: ListFs = .{ .files = &.{"/third"} };
    vfs.mountRoot(root.fs());
    const before = vfs.slotsInUse();

    // A view's table with three mounts of its own.
    var a: vfs.mounttable.Table = .{};
    try std.testing.expect(vfs.copyTable(vfs.machineTable(), &a));
    caller_table = &a;
    try vfs.mountOwned("/mnt", one.fs(), .{}, &counted);
    try vfs.mountOwned("/srv", two.fs(), .{}, &counted);
    try vfs.mountOwned("/opt", three.fs(), .{}, &counted);
    try std.testing.expectEqual(before + 3, vfs.slotsInUse());
    // A directory of one of them held (a working directory, an open one).
    const held = vfs.holdDirAt("/mnt/sub") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), vfs.heldIn("/mnt/sub"));

    // The view goes: the reaper is told at once, and the two mounts
    // nothing holds are taken apart then, with no other call; the held
    // one stays, out of every walk, and waits.
    caller_table = vfs.machineTable();
    freed = 0;
    told = 0;
    vfs.dropTable(&a);
    try std.testing.expectEqual(@as(usize, 1), told);
    try std.testing.expectEqual(@as(usize, 2), freed);
    try std.testing.expectEqual(before + 1, vfs.slotsInUse());
    try std.testing.expect(vfs.goneWaiting());
    try std.testing.expect(!exists("/mnt/sub/file") and exists("/mnt/.keep"));

    // Its last directory let go of: told again, and taken apart then.
    vfs.dirs.release(held);
    try std.testing.expectEqual(@as(usize, 2), told);
    try std.testing.expectEqual(@as(usize, 3), freed);
    try std.testing.expectEqual(before, vfs.slotsInUse());
    try std.testing.expect(!vfs.goneWaiting());

    // A table that held nothing of its own: nobody is told.
    var b: vfs.mounttable.Table = .{};
    try std.testing.expect(vfs.copyTable(vfs.machineTable(), &b));
    vfs.dropTable(&b);
    try std.testing.expectEqual(@as(usize, 2), told);
    try std.testing.expectEqual(@as(usize, 3), freed);
}

/// What `eachMount` says of each mount's flags (`MountLine`).
const FlagLines = struct {
    text: std.ArrayList(u8) = .empty,

    fn add(l: *FlagLines, m: *const vfs.MountLine) error{OutOfMemory}!void {
        try l.text.print(std.testing.allocator, "{s} {s}{s}{s}{s} {s};", .{
            m.path,
            if (m.read_only) "ro" else "rw",
            if (m.flags.nosuid) ",nosuid" else "",
            if (m.flags.nodev) ",nodev" else "",
            if (m.flags.noexec) ",noexec" else "",
            if (m.fs_read_only) "ro" else "rw",
        });
    }
};

fn flagsOf(table: *const vfs.mounttable.Table) ![]u8 {
    var l: FlagLines = .{};
    try vfs.eachMountIn(table, &l, FlagLines.add);
    return l.text.toOwnedSlice(std.testing.allocator);
}

/// `Fs.create` of a filesystem that the VFS is to take for one that can
/// be changed (nothing is made: the tests ask what may be changed).
fn createNothing(_: *anyopaque, _: *const vfs.Name) vfs.ChangeError!vfs.Node {
    return error.ReadOnly;
}

/// The flags of a mount as one byte, for comparing.
fn byte(f: vfs.MountFlags) u8 {
    return @bitCast(f);
}

test "VFS: each mount's own flags: one filesystem shown read-only, nodev, noexec and nosuid in one table and not in another" {
    vfs.unmountAll();
    defer vfs.unmountAll();
    caller_table = vfs.machineTable();
    vfs.useTables(callerTable);
    defer vfs.useTables(null);
    var root: ListFs = .{ .files = &.{"/mnt/.keep"} };
    var shared: ListFs = .{ .files = &.{ "/dir/file", "/node" } };
    var root_fs = root.fs();
    root_fs.create = createNothing;
    var shared_fs = shared.fs();
    shared_fs.create = createNothing;
    vfs.mountRoot(root_fs);

    // Two views, each with a table of its own, mount the same filesystem
    // at one place: one with every flag, the other with none.
    var a: vfs.mounttable.Table = .{};
    var b: vfs.mounttable.Table = .{};
    try std.testing.expect(vfs.copyTable(vfs.machineTable(), &a));
    try std.testing.expect(vfs.copyTable(vfs.machineTable(), &b));
    const all: vfs.MountFlags = .{ .read_only = true, .nodev = true, .noexec = true, .nosuid = true };
    caller_table = &a;
    try vfs.mountOwned("/mnt", shared_fs, all, null);
    caller_table = &b;
    try vfs.mountOwned("/mnt", shared_fs, .{}, null);

    // In `a` nothing changes through it, by a path, by a walk's answer,
    // and for a name in it; the mount point's own name is the root's,
    // which can (an `rmdir` of it is `Busy`, not read-only).
    caller_table = &a;
    var out: [256]u8 = undefined;
    var scratch: [256]u8 = undefined;
    var w_a: vfs.Walked = .{};
    _ = try vfs.walk(&out, &scratch, "/mnt/dir/file", true, null, &w_a, false, null);
    try std.testing.expect(!vfs.isWritablePath("/mnt/dir/file"));
    try std.testing.expect(!vfs.isWritableWalked("/mnt/dir/file", &w_a));
    try std.testing.expect(!vfs.isWritableWalked("/mnt/dir/new", null));
    try std.testing.expect(vfs.nameMountFlagsWalked("/mnt/dir/file", &w_a).read_only);
    try std.testing.expect(!vfs.nameMountFlagsWalked("/mnt", null).read_only and !vfs.isWritablePath("/mnt"));
    try std.testing.expectEqual(byte(all), byte(vfs.mountFlagsWalked("/mnt/dir/file", &w_a)));
    try std.testing.expectEqual(byte(all), byte(vfs.mountFlagsAt("/mnt/node")));
    try std.testing.expect(vfs.nosuidAt("/mnt/node"));
    // What an open file keeps of its mount says the flags later.
    const ref_a = vfs.mountRefWalked("/mnt/dir/file", &w_a);
    try std.testing.expectEqual(byte(all), byte(vfs.mountFlagsOf(ref_a)));

    // In `b` the same filesystem at the same place: everything goes.
    caller_table = &b;
    var w_b: vfs.Walked = .{};
    _ = try vfs.walk(&out, &scratch, "/mnt/dir/file", true, null, &w_b, false, null);
    try std.testing.expect(w_b.slot != w_a.slot);
    try std.testing.expect(vfs.isWritablePath("/mnt/dir/file") and vfs.isWritableWalked("/mnt/dir/file", &w_b));
    try std.testing.expect(!vfs.nameMountFlagsWalked("/mnt/dir/file", &w_b).read_only);
    try std.testing.expectEqual(@as(u8, 0), byte(vfs.mountFlagsWalked("/mnt/dir/file", &w_b)));
    try std.testing.expect(!vfs.nosuidAt("/mnt/node"));
    const ref_b = vfs.mountRefWalked("/mnt/dir/file", null);
    try std.testing.expectEqual(@as(u8, 0), byte(vfs.mountFlagsOf(ref_b)));
    // `a`'s answer stays `a`'s, whoever asks.
    try std.testing.expectEqual(byte(all), byte(vfs.mountFlagsWalked("/mnt/dir/file", &w_a)));
    try std.testing.expectEqual(byte(all), byte(vfs.mountFlagsOf(ref_a)));

    // Each table's listing says its own mount's flags; the filesystem's
    // own (the super-options) can be changed in both.
    const a_text = try flagsOf(&a);
    defer std.testing.allocator.free(a_text);
    try std.testing.expectEqualStrings("/ rw rw;/mnt ro,nosuid,nodev,noexec rw;", a_text);
    const b_text = try flagsOf(&b);
    defer std.testing.allocator.free(b_text);
    try std.testing.expectEqualStrings("/ rw rw;/mnt rw rw;", b_text);

    // The machine's table has neither; its root has no flags.
    caller_table = vfs.machineTable();
    try std.testing.expectEqual(@as(u8, 0), byte(vfs.mountFlagsAt("/mnt")));
    try std.testing.expect(vfs.isWritablePath("/mnt/.keep"));

    // `a`'s mount gone: what was kept of it says nothing, and a walk's
    // answer of it goes by the path (the root's now); its slot taken by
    // another mount, with flags of its own, is not taken for it.
    caller_table = &a;
    try std.testing.expect((try vfs.unmountFrom("/mnt")).last);
    try std.testing.expectEqual(@as(u8, 0), byte(vfs.mountFlagsOf(ref_a)));
    try std.testing.expectEqual(@as(u8, 0), byte(vfs.mountFlagsWalked("/mnt/dir/file", &w_a)));
    try vfs.mountOwned("/mnt", shared_fs, .{ .noexec = true }, null);
    try std.testing.expectEqual(@as(u8, 0), byte(vfs.mountFlagsOf(ref_a)));
    try std.testing.expect(vfs.mountFlagsAt("/mnt/dir").noexec and vfs.isWritablePath("/mnt/dir"));
}
