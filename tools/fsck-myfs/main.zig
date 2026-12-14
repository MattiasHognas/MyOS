//! Check a myfs volume (`docs/persistence.md`) on a disk image or a
//! partition of one, read-only, with the kernel's own checker
//! (`src/kernel/fs/myfs/check.zig`): every structure and every rule of
//! the format. Each kind of damage found is said once, with how many times
//! it was found and its first case. Nothing is repaired.
//!
//! Exit status: 0 the volume is whole, 1 damage was found, 2 a command
//! line that is not one, 3 the image cannot be read, 4 the volume's newest
//! superblock is of a version, block size or incompatible feature this
//! checker does not know (a newer MyOS wrote it): not checked.

const std = @import("std");
const linux = std.os.linux;
const block = @import("block");
const myfs = @import("myfs");
const file = @import("image_file");

const usage =
    \\usage: fsck-myfs [--offset <bytes>] [--length <bytes>] [--block-size 512|4096] <image>
    \\  Checks the myfs volume on <image> (or on the part of it from --offset, of
    \\  --length bytes: a partition), without changing it.
;

const say = struct {
    fn f(comptime fmt: []const u8, args: anytype) void {
        file.say("fsck-myfs", fmt, args);
    }
}.f;

/// `<digits>[K|M|G]`, as `mkfs-myfs` takes them.
fn number(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    const shift: u6 = switch (text[text.len - 1]) {
        'K' => 10,
        'M' => 20,
        'G' => 30,
        else => 0,
    };
    const digits = if (shift == 0) text else text[0 .. text.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    return std.math.shlExact(u64, n, shift) catch null;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    var offset: u64 = 0;
    var length: ?u64 = null;
    var block_size: u32 = 512;
    var path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = std.mem.span(argv[i]);
        if (std.mem.startsWith(u8, a, "--")) {
            i += 1;
            if (i == argv.len) break;
            const val = std.mem.span(argv[i]);
            if (std.mem.eql(u8, a, "--offset")) {
                offset = number(val) orelse break;
            } else if (std.mem.eql(u8, a, "--length")) {
                length = number(val) orelse break;
            } else if (std.mem.eql(u8, a, "--block-size")) {
                const bs = number(val) orelse break;
                if (bs != 512 and bs != 4096) break;
                block_size = @intCast(bs);
            } else break;
        } else if (path == null) path = a else {
            path = null;
            break;
        }
    } else if (path != null and offset % block_size == 0 and (length orelse 0) % block_size == 0) {
        return run(path.?, offset, length, block_size);
    }
    say("not a command line\n{s}", .{usage});
    return 2;
}

fn run(image: []const u8, offset: u64, length: ?u64, block_size: u32) u8 {
    var pb: [4096]u8 = undefined;
    const cpath = file.cPath(&pb, image) orelse return 2;
    const fd: i32 = @intCast(file.ok(linux.open(cpath, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) orelse {
        say("cannot open {s}", .{image});
        return 3;
    });
    defer _ = linux.close(fd);
    const size = file.fileSize(fd) orelse return 3;
    if (offset > size or (length != null and length.? > size - offset)) {
        say("{s}: the partition is not all in the image", .{image});
        return 3;
    }
    var f: file.File = .{ .fd = fd, .block_size = block_size, .offset = offset };
    const dev = f.device((length orelse size - offset) / block_size, false);
    var r: myfs.check.Report = undefined;
    myfs.check.check(std.heap.page_allocator, &dev, &r) catch {
        say("{s}: no memory for the check", .{image});
        return 3;
    };
    if (r.refused) |rf| {
        var text: [160]u8 = undefined;
        file.out("{s}: not checked: {s}: a newer MyOS wrote it", .{ image, rf.describe(&text) });
        return exitStatus(&r);
    }
    if (r.slot) |slot| {
        file.out("{s}: generation {d} (superblock {d}), {d} blocks, {d} used, {d} inodes, {d} tree nodes", .{ image, r.generation, slot, r.blocks, r.used_blocks, r.inodes, r.nodes });
        if (!r.other_valid) file.out("{s}: note: the other superblock is not valid (a crash while it was written leaves it so)", .{image});
        if (r.whiteouts != 0 or r.opaque_dirs != 0) file.out("{s}: {d} whiteouts, {d} opaque directories", .{ image, r.whiteouts, r.opaque_dirs });
        if (r.tree_links != 0) file.out("{s}: {d} links with their targets in the tree", .{ image, r.tree_links });
    }
    for (r.counts, 0..) |c, n| {
        if (c == 0) continue;
        const p: myfs.check.Problem = @fromBackingInt(@intCast(n));
        file.out("{s}: {s} ({d} found; first: {s})", .{ image, p.message(), c, r.first(p) });
    }
    const status = exitStatus(&r);
    if (status == 0) file.out("{s}: clean", .{image});
    return status;
}

/// The exit status for what the check found (see the top of the file):
/// "clean" only for a volume checked whole that has nothing wrong.
pub fn exitStatus(r: *const myfs.check.Report) u8 {
    if (r.refused != null) return 4;
    return if (r.ok()) 0 else 1;
}
