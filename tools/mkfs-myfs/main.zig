//! Make a myfs volume (`docs/persistence.md`) on a disk image, or on a
//! partition of one, with the kernel's own myfs code; optionally filled
//! from a directory of this machine. `image.zig` says what is made (and
//! `mkfs-myfs` with no arguments prints how to ask for it); this is the
//! file it is made in, and the directory it is filled from.
//!
//! The files below `--from` are added in the order of their names, each
//! directory's before what is in it, so that the same files make the same
//! volume. Files, directories and symbolic links are copied with their
//! permission bits; anything else (devices, sockets, FIFOs) is skipped
//! and said so. Everything is owned by root and has the time `--time`.

const std = @import("std");
const linux = std.os.linux;
const block = @import("block");
const myfs = @import("myfs");
const image = @import("image.zig");
const file = @import("image_file");

const say = struct {
    fn f(comptime fmt: []const u8, args: anytype) void {
        file.say("mkfs-myfs", fmt, args);
    }
}.f;

/// Deepest directory copied from `--from`.
const MAX_DEPTH = 64;

var plan: image.Plan = .{};

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    var args: [32][]const u8 = undefined;
    if (argv.len > args.len) {
        say("too many arguments", .{});
        return 2;
    }
    for (argv, 0..) |a, i| args[i] = std.mem.span(a);
    image.parseArgs(args[1..argv.len], &plan) catch |e| {
        say("{s}\n{s}", .{ @errorName(e), image.usage });
        return 2;
    };

    var flags: linux.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true };
    if (plan.size != null or plan.base != null) {
        flags.CREAT = true;
        flags.TRUNC = true;
    }
    var pb: [4096]u8 = undefined;
    const path = file.cPath(&pb, plan.image) orelse return 2;
    const fd: i32 = @intCast(file.ok(linux.open(path, flags, 0o644)) orelse {
        say("cannot open {s}", .{plan.image});
        return 3;
    });
    defer _ = linux.close(fd);
    if (plan.base) |base| {
        file.copyFile(base, fd) catch {
            say("cannot copy {s} to {s}", .{ base, plan.image });
            return 3;
        };
    }
    if (plan.size) |size| {
        _ = file.ok(linux.ftruncate(fd, @intCast(size))) orelse {
            say("{s}: cannot make it {d} bytes", .{ plan.image, size });
            return 3;
        };
    }
    const size = file.fileSize(fd) orelse return 3;
    if (plan.offset > size) {
        say("{s}: the offset is past its end", .{plan.image});
        return 3;
    }
    const length = plan.length orelse size - plan.offset;
    if (length > size - plan.offset) {
        say("{s}: the partition does not fit in it", .{plan.image});
        return 3;
    }
    var f: file.File = .{ .fd = fd, .block_size = plan.block_size, .offset = plan.offset };
    const dev = f.device(length / plan.block_size, true);

    const gpa = std.heap.page_allocator;
    const v = image.make(gpa, &dev, &plan) catch |e| {
        say("{s}: {s}", .{ plan.image, @errorName(e) });
        return 1;
    };
    defer v.close();
    if (plan.from) |from| {
        var vpath: std.ArrayList(u8) = .empty;
        defer vpath.deinit(gpa);
        var hpath: std.ArrayList(u8) = .empty;
        defer hpath.deinit(gpa);
        hpath.appendSlice(gpa, from) catch return 1;
        copyDir(gpa, v, &hpath, &vpath, 0) catch |e| {
            say("{s}: {s}: {s}", .{ plan.image, hpath.items, @errorName(e) });
            return 1;
        };
    }
    v.commit() catch |e| {
        say("{s}: {s}", .{ plan.image, @errorName(e) });
        return 1;
    };
    const st = v.stats();
    file.out("mkfs-myfs: {s}: {d} blocks of {d} bytes, {d} free, {d} inodes", .{ plan.image, st.blocks, myfs.BLOCK, st.free, st.inodes });
    return 0;
}

const Entry = struct { name: []u8, type: u8 };

fn lessThan(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Copy what is in the host's directory `host` to the volume's `vol` (both
/// paths are changed and put back).
fn copyDir(gpa: std.mem.Allocator, v: *myfs.Volume, host: *std.ArrayList(u8), vol: *std.ArrayList(u8), depth: usize) !void {
    if (depth > MAX_DEPTH) return error.TooDeep;
    try host.append(gpa, 0);
    const fd_rc = linux.open(host.items[0 .. host.items.len - 1 :0], .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    _ = host.pop();
    const fd: i32 = @intCast(file.ok(fd_rc) orelse return error.CannotOpen);
    defer _ = linux.close(fd);

    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| gpa.free(e.name);
        entries.deinit(gpa);
    }
    var buf: [8192]u8 align(8) = undefined;
    while (true) {
        const n = file.ok(linux.getdents64(fd, &buf, buf.len)) orelse return error.CannotList;
        if (n == 0) break;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const dtype = buf[at + 18];
            const name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            try entries.append(gpa, .{ .name = try gpa.dupe(u8, name), .type = dtype });
        }
    }
    std.mem.sort(Entry, entries.items, {}, lessThan);

    for (entries.items) |e| {
        const host_len = host.items.len;
        const vol_len = vol.items.len;
        defer host.shrinkRetainingCapacity(host_len);
        defer vol.shrinkRetainingCapacity(vol_len);
        try host.append(gpa, '/');
        try host.appendSlice(gpa, e.name);
        try vol.append(gpa, '/');
        try vol.appendSlice(gpa, e.name);
        try host.append(gpa, 0);
        const hz = host.items[0 .. host.items.len - 1 :0];
        var st: linux.Statx = undefined;
        _ = file.ok(linux.statx(linux.AT.FDCWD, hz, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true, .SIZE = true }, &st)) orelse return error.CannotStat;
        const perm: u32 = st.mode & 0o7777;
        switch (st.mode & 0o170000) {
            0o040000 => {
                try image.add(v, .{ .path = vol.items, .kind = .directory, .mode = perm });
                _ = host.pop();
                try copyDir(gpa, v, host, vol, depth + 1);
            },
            0o100000 => {
                const data = try gpa.alloc(u8, @intCast(st.size));
                defer gpa.free(data);
                const ffd: i32 = @intCast(file.ok(linux.open(hz, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) orelse return error.CannotOpen);
                defer _ = linux.close(ffd);
                var done: usize = 0;
                while (done < data.len) {
                    const got = file.ok(linux.pread(ffd, data[done..].ptr, data.len - done, @intCast(done))) orelse return error.CannotRead;
                    if (got == 0) return error.CannotRead;
                    done += got;
                }
                try image.add(v, .{ .path = vol.items, .kind = .file, .mode = perm, .data = data });
            },
            0o120000 => {
                var target: [myfs.format.SYMLINK_MAX + 1]u8 = undefined;
                const len = file.ok(linux.readlink(hz, &target, target.len)) orelse return error.CannotRead;
                if (len > myfs.format.SYMLINK_MAX) return error.NameTooLong;
                try image.add(v, .{ .path = vol.items, .kind = .symlink, .mode = 0o777, .data = target[0..len] });
            },
            else => say("{s}: skipped: not a file, directory or link", .{host.items[0 .. host.items.len - 1]}),
        }
    }
}
