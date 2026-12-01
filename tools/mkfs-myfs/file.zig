//! An image file, or a window of one (a partition), as a block device:
//! blocks read and written with `pread` and `pwrite`, flushed with
//! `fsync`. Shared by `tools/mkfs-myfs` and `tools/fsck-myfs`. Linux only,
//! with the system calls themselves, as `tools/mkgpt`.

const std = @import("std");
const linux = std.os.linux;
const block = @import("block");

/// The value of a system call, or null if it failed.
pub fn ok(rc: usize) ?usize {
    return if (@as(isize, @bitCast(rc)) < 0 and @as(isize, @bitCast(rc)) > -4096) null else rc;
}

/// The image file, read and written in whole blocks at an offset.
pub const File = struct {
    fd: i32,
    block_size: u32,
    /// Where the window starts in the file, in bytes.
    offset: u64,

    pub const ops: block.Ops = .{ .read = read, .write = write, .flush = flush };
    pub const read_only_ops: block.Ops = .{ .read = read };

    /// The device for `blocks` blocks of the file from `offset`.
    pub fn device(f: *File, blocks: u64, writable: bool) block.Device {
        return .{ .name = "image", .block_size = f.block_size, .blocks = blocks, .ctx = f, .ops = if (writable) &ops else &read_only_ops };
    }

    fn read(ctx: *anyopaque, lba: u64, _: u32, buf: []u8) block.Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        const at = f.offset + lba * f.block_size; // checked by `Device` against the window
        var done: usize = 0;
        while (done < buf.len) {
            const n = ok(linux.pread(f.fd, buf[done..].ptr, buf.len - done, @intCast(at + done))) orelse return error.Io;
            if (n == 0) return error.Io; // the file shrank
            done += n;
        }
    }

    fn write(ctx: *anyopaque, lba: u64, _: u32, data: []const u8) block.Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        const at = f.offset + lba * f.block_size;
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

/// `path` with a NUL after it, in `buf`.
pub fn cPath(buf: []u8, path: []const u8) ?[:0]const u8 {
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

/// The size of the open file `fd`, in bytes.
pub fn fileSize(fd: i32) ?u64 {
    var st: linux.Statx = undefined;
    _ = ok(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) orelse return null;
    return st.size;
}

/// Make the open file `dst` a copy of the file at `path`: as long, with
/// what is not zero written (in 64 KiB pieces) and the rest left a hole,
/// so that a sparse image stays sparse.
pub fn copyFile(path: []const u8, dst: i32) error{Io}!void {
    var pb: [4096]u8 = undefined;
    const cpath = cPath(&pb, path) orelse return error.Io;
    const in: i32 = @intCast(ok(linux.open(cpath, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) orelse return error.Io);
    defer _ = linux.close(in);
    const size = fileSize(in) orelse return error.Io;
    _ = ok(linux.ftruncate(dst, @intCast(size))) orelse return error.Io;
    var chunk: [1 << 16]u8 = undefined;
    var at: u64 = 0;
    while (at < size) {
        const n: usize = @intCast(@min(chunk.len, size - at));
        var done: usize = 0;
        while (done < n) {
            const got = ok(linux.pread(in, chunk[done..n].ptr, n - done, @intCast(at + done))) orelse return error.Io;
            if (got == 0) return error.Io;
            done += got;
        }
        if (!std.mem.allEqual(u8, chunk[0..n], 0)) {
            done = 0;
            while (done < n) {
                const put = ok(linux.pwrite(dst, chunk[done..n].ptr, n - done, @intCast(at + done))) orelse return error.Io;
                if (put == 0) return error.Io;
                done += put;
            }
        }
        at += n;
    }
}

/// `<tool>: <message>` on standard error.
pub fn say(comptime tool: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, tool ++ ": " ++ fmt ++ "\n", args) catch return;
    _ = linux.write(2, line.ptr, line.len);
}

/// A message on standard output.
pub fn out(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    _ = linux.write(1, line.ptr, line.len);
}
