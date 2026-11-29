//! Write a GUID Partition Table onto a disk image, with the kernel's own
//! GPT code: what `zig build` makes the QEMU tests' NVMe disk with
//! (`zig-out/disk/nvme-test.img`), and what tests and fixtures can make
//! theirs with, where a machine has no `sgdisk`. `image.zig` says what is
//! written (and `mkgpt` with no arguments prints how to ask for it); this
//! is the file it is written to.
//!
//! The image is read and written with `pread` and `pwrite`, and `fsync`ed
//! at the end. Made with `--size`, it is sparse: only the blocks of the
//! table (and the marks) take room on the host's disk. Without it, the rest
//! of an existing image is left as it was, the boot code at the start of
//! block 0 too.
//!
//! Linux only, with the system calls themselves, as `tools/net-peer`.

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
    const line = std.fmt.bufPrint(&buf, "mkgpt: " ++ fmt ++ "\n", args) catch return;
    _ = linux.write(2, line.ptr, line.len);
}

/// The image file as a block device: blocks read and written with
/// `pread` and `pwrite`, flushed with `fsync`.
const File = struct {
    fd: i32,
    block_size: u32,

    const ops: block.Ops = .{ .read = read, .write = write, .flush = flush };

    fn read(ctx: *anyopaque, lba: u64, _: u32, buf: []u8) block.Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        const at = lba * f.block_size; // checked by `Device` against the image's size
        var done: usize = 0;
        while (done < buf.len) {
            const n = ok(linux.pread(f.fd, buf[done..].ptr, buf.len - done, @intCast(at + done))) orelse return error.Io;
            if (n == 0) return error.Io; // the file shrank
            done += n;
        }
    }

    fn write(ctx: *anyopaque, lba: u64, _: u32, data: []const u8) block.Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        const at = lba * f.block_size;
        var done: usize = 0;
        while (done < data.len) {
            const n = ok(linux.pwrite(f.fd, data[done..].ptr, data.len - done, @intCast(at + done))) orelse return error.Io;
            if (n == 0) return error.Io;
            done += n;
        }
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        _ = ok(linux.fsync(f.fd)) orelse return error.Io;
    }
};

var plan: image.Plan = .{};
var table: block.gpt.Table = .{};
var scratch: [4096]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    var args: [1 + 3 + 3 + block.gpt.MAX_PARTITIONS + 1][]const u8 = undefined;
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
    if (plan.size != null) {
        flags.CREAT = true;
        flags.TRUNC = true;
    }
    var path: [4096]u8 = undefined;
    if (plan.image.len >= path.len) return 2;
    @memcpy(path[0..plan.image.len], plan.image);
    path[plan.image.len] = 0;
    const fd: i32 = @intCast(ok(linux.open(path[0..plan.image.len :0], flags, 0o644)) orelse {
        say("cannot open {s}", .{plan.image});
        return 3;
    });
    defer _ = linux.close(fd);
    if (plan.size) |size| {
        _ = ok(linux.ftruncate(fd, @intCast(size))) orelse {
            say("{s}: cannot make it {d} bytes", .{ plan.image, size });
            return 3;
        };
    }
    var st: linux.Statx = undefined;
    _ = ok(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) orelse return 3;
    if (st.size % plan.block_size != 0) {
        say("{s}: {d} bytes is not a whole number of {d}-byte blocks", .{ plan.image, st.size, plan.block_size });
        return 3;
    }

    var file: File = .{ .fd = fd, .block_size = plan.block_size };
    const disk: block.Device = .{
        .name = "image",
        .block_size = plan.block_size,
        .blocks = st.size / plan.block_size,
        .ctx = &file,
        .ops = &File.ops,
    };
    image.make(&disk, scratch[0..plan.block_size], &table, plan.specs(), plan.mark) catch |e| {
        say("{s}: {s}", .{ plan.image, @errorName(e) });
        return 1;
    };
    return 0;
}
