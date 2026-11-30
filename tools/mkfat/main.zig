//! Make a FAT32 filesystem in a disk image, or in a partition of one, and
//! put a directory tree of the host's into it: what `zig build` makes the
//! FAT32 partition of the QEMU tests' NVMe disk with
//! (`zig-out/disk/nvme-test.img`, its second partition), and what tests
//! and fixtures can make theirs with. `image.zig` says what is written
//! (and `mkfat` with no arguments prints how to ask for it); this is the
//! host's side: the command line, the directory read, the image file.
//!
//! The directory's entries are taken in the order of their names, and
//! every time on the volume is the one `--time` gives (or a fixed one)
//! unless `--host-times` asks for the host's: so the same command line
//! makes the same bytes. Regular files and directories are copied; a
//! symbolic link or a device is refused.
//!
//! Made with `--size` or `--base`, the image is sparse: what is zero is
//! not written. Linux only, with the system calls themselves, as
//! `tools/mkgpt`.

const std = @import("std");
const linux = std.os.linux;
const block = @import("block");
const image = @import("image.zig");

/// The value of a system call, or null if it failed.
fn ok(rc: usize) ?usize {
    return if (@as(isize, @bitCast(rc)) < 0 and @as(isize, @bitCast(rc)) > -4096) null else rc;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "mkfat: " ++ fmt ++ "\n", args) catch return;
    _ = linux.write(2, line.ptr, line.len);
}

/// The image file as a block device of 512-byte blocks.
const File = struct {
    fd: i32,

    const ops: block.Ops = .{ .read = read, .write = write, .flush = flush };

    fn read(ctx: *anyopaque, lba: u64, _: u32, buf: []u8) block.Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        try readAll(f.fd, buf, lba * 512);
    }

    fn write(ctx: *anyopaque, lba: u64, _: u32, data: []const u8) block.Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        try writeAll(f.fd, data, lba * 512);
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        _ = ok(linux.fsync(f.fd)) orelse return error.Io;
    }
};

fn readAll(fd: i32, buf: []u8, at: u64) block.Error!void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = ok(linux.pread(fd, buf[done..].ptr, buf.len - done, @intCast(at + done))) orelse return error.Io;
        if (n == 0) return error.Io; // shorter than it was
        done += n;
    }
}

fn writeAll(fd: i32, data: []const u8, at: u64) block.Error!void {
    var done: usize = 0;
    while (done < data.len) {
        const n = ok(linux.pwrite(fd, data[done..].ptr, data.len - done, @intCast(at + done))) orelse return error.Io;
        if (n == 0) return error.Io;
        done += n;
    }
}

fn sizeOf(fd: i32) ?u64 {
    var st: linux.Statx = undefined;
    _ = ok(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) orelse return null;
    return st.size;
}

fn z(arena: std.mem.Allocator, s: []const u8) ![:0]u8 {
    return arena.dupeSentinel(u8, s, 0);
}

const LoadError = error{ OutOfMemory, Unreadable, NotSupported };

/// The entries of the directory open as `dirfd`, in the order of their
/// names, files read whole.
fn loadDir(arena: std.mem.Allocator, dirfd: i32, host_times: bool) LoadError![]image.Node {
    var list: std.ArrayList(image.Node) = .empty;
    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const n = ok(linux.getdents64(dirfd, &buf, buf.len)) orelse return error.Unreadable;
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const d: *align(1) const linux.dirent64 = @ptrCast(&buf[at]);
            const name_ptr: [*:0]const u8 = @ptrCast(&buf[at + @offsetOf(linux.dirent64, "name")]);
            at += d.reclen;
            const name = std.mem.span(name_ptr);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            var st: linux.Statx = undefined;
            _ = ok(linux.statx(dirfd, name_ptr, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .SIZE = true, .MTIME = true }, &st)) orelse return error.Unreadable;
            const kind = st.mode & linux.S.IFMT;
            const mtime: ?i64 = if (host_times) st.mtime.sec else null;
            const own = try arena.dupe(u8, name);
            if (kind == linux.S.IFDIR) {
                const fd: i32 = @intCast(ok(linux.openat(dirfd, name_ptr, .{ .DIRECTORY = true, .CLOEXEC = true }, 0)) orelse return error.Unreadable);
                defer _ = linux.close(fd);
                try list.append(arena, .{ .name = own, .children = try loadDir(arena, fd, host_times), .mtime = mtime });
            } else if (kind == linux.S.IFREG) {
                const fd: i32 = @intCast(ok(linux.openat(dirfd, name_ptr, .{ .CLOEXEC = true }, 0)) orelse return error.Unreadable);
                defer _ = linux.close(fd);
                const data = try arena.alloc(u8, @intCast(st.size));
                readAll(fd, data, 0) catch return error.Unreadable;
                try list.append(arena, .{ .name = own, .data = data, .mtime = mtime });
            } else {
                say("{s}: not a regular file or a directory", .{name});
                return error.NotSupported;
            }
        }
    }
    std.mem.sort(image.Node, list.items, {}, struct {
        fn less(_: void, a: image.Node, b: image.Node) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.less);
    return list.items;
}

/// Add a file of `size` pattern bytes at `path` (slash-separated) to the
/// tree `nodes`, making the directories on the way.
fn addPattern(arena: std.mem.Allocator, nodes: []const image.Node, path: []const u8, size: u64) error{ OutOfMemory, Usage }![]const image.Node {
    const slash = std.mem.indexOfScalar(u8, path, '/');
    const first = path[0 .. slash orelse path.len];
    if (first.len == 0) return error.Usage;
    var list: std.ArrayList(image.Node) = .empty;
    try list.appendSlice(arena, nodes);
    if (slash) |s| {
        for (list.items) |*n| {
            if (n.isDir() and std.mem.eql(u8, n.name, first)) {
                n.children = try addPattern(arena, n.children, path[s + 1 ..], size);
                return list.items;
            }
        }
        try list.append(arena, .{ .name = first, .children = try addPattern(arena, &.{}, path[s + 1 ..], size) });
        return list.items;
    }
    if (size > 1 << 30) return error.Usage;
    const data = try arena.alloc(u8, @intCast(size));
    for (data, 0..) |*b, i| b.* = image.patternByte(i);
    try list.append(arena, .{ .name = first, .data = data });
    return list.items;
}

var plan: image.Plan = .{};

pub fn main(init: std.process.Init.Minimal) u8 {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv = init.args.vector;
    const args = arena.alloc([]const u8, argv.len) catch return 3;
    for (argv, 0..) |a, i| args[i] = std.mem.span(a);
    image.parseArgs(args[1..], &plan) catch |e| {
        say("{s}\n{s}", .{ @errorName(e), image.usage });
        return 2;
    };

    // The tree.
    var tree: []const image.Node = &.{};
    if (plan.tree) |dir| {
        const fd: i32 = @intCast(ok(linux.open((z(arena, dir) catch return 3).ptr, .{ .DIRECTORY = true, .CLOEXEC = true }, 0)) orelse {
            say("cannot open the directory {s}", .{dir});
            return 3;
        });
        defer _ = linux.close(fd);
        tree = loadDir(arena, fd, plan.host_times) catch |e| {
            say("{s}: {s}", .{ dir, @errorName(e) });
            return 3;
        };
    }
    for (plan.patterns[0..plan.pattern_count]) |p| {
        tree = addPattern(arena, tree, p.path, p.size) catch |e| {
            say("--pattern {s}: {s}", .{ p.path, @errorName(e) });
            return 2;
        };
    }

    // The image.
    var flags: linux.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true };
    const fresh = plan.size != null or plan.base != null;
    if (fresh) {
        flags.CREAT = true;
        flags.TRUNC = true;
    }
    const fd: i32 = @intCast(ok(linux.open((z(arena, plan.image) catch return 3).ptr, flags, 0o644)) orelse {
        say("cannot open {s}", .{plan.image});
        return 3;
    });
    defer _ = linux.close(fd);
    if (plan.base) |base| {
        copyBase(arena, base, fd) catch {
            say("cannot copy {s} to {s}", .{ base, plan.image });
            return 3;
        };
    } else if (plan.size) |size| {
        _ = ok(linux.ftruncate(fd, @intCast(size))) orelse {
            say("{s}: cannot make it {d} bytes", .{ plan.image, size });
            return 3;
        };
    }
    const total = sizeOf(fd) orelse return 3;
    if (total % 512 != 0 or plan.offset % 512 != 0 or plan.offset >= total) {
        say("{s}: the image ({d} bytes) and the offset must be whole 512-byte blocks, the offset inside it", .{ plan.image, total });
        return 3;
    }
    const length = plan.length orelse total - plan.offset;
    if (length % 512 != 0 or length > total - plan.offset) {
        say("{s}: --length must be whole 512-byte blocks and inside the image", .{plan.image});
        return 3;
    }

    var file: File = .{ .fd = fd };
    const disk: block.Device = .{ .name = "image", .block_size = 512, .blocks = total / 512, .ctx = &file, .ops = &File.ops };
    var part = block.partition.Partition.init(&disk, plan.offset / 512, length / 512) catch return 3;
    const dev = part.device("fat");
    var options = plan.options;
    options.hidden = @intCast(@min(plan.offset / options.sector_size, std.math.maxInt(u32)));
    // A new image is zeros, but for what a base put in it.
    options.zeroed = plan.size != null and plan.base == null;
    const summary = image.make(arena, &dev, tree, options) catch |e| {
        say("{s}: {s}", .{ plan.image, @errorName(e) });
        return 1;
    };
    _ = summary;
    return 0;
}

/// Copy the image `path` into `out` (empty), leaving out what is zero so
/// that the copy stays sparse.
fn copyBase(arena: std.mem.Allocator, path: []const u8, out: i32) !void {
    const in: i32 = @intCast(ok(linux.open((try z(arena, path)).ptr, .{ .CLOEXEC = true }, 0)) orelse return error.Io);
    defer _ = linux.close(in);
    const size = sizeOf(in) orelse return error.Io;
    _ = ok(linux.ftruncate(out, @intCast(size))) orelse return error.Io;
    const chunk = try arena.alloc(u8, 1 << 16);
    var at: u64 = 0;
    while (at < size) {
        const n: usize = @intCast(@min(chunk.len, size - at));
        try readAll(in, chunk[0..n], at);
        if (!std.mem.allEqual(u8, chunk[0..n], 0)) try writeAll(out, chunk[0..n], at);
        at += n;
    }
}
