//! `/test/nodeuse <mode> [address]`: a program that uses the node a
//! driver process serves (`/dev/edunode`, `/test/nodedrv`) as any
//! program uses a device's node: `open`, `ioctl`, `close`, nothing of
//! the device's own. The in-kernel case (`tests/kernel/pcnode_cases.zig`)
//! starts the driver, and runs this.
//!
//! - `use <address>`: an `open` for writing only refused by the driver
//!   (`EACCES`); a factorial and 64 bytes through the device; 2000 bytes
//!   reversed by pointers in the argument, read and written by the
//!   kernel for the driver; a source and a destination that are no
//!   memory (`EFAULT`); a request the driver does not know (`ENOTTY`);
//!   `read` and `write` refused (`EINVAL`); a second file opened and
//!   closed, its release told to the driver; a write of the device's DMA
//!   to the bus address `address` (hexadecimal), which the driver was
//!   never given: stopped.
//! - `pending`: a call the driver never answers, ended with `ENODEV`
//!   when the driver is killed; the file's next call `ENODEV` too; the
//!   node opened again, which waits for the next driver, and used.
//!
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib;
}
const Sys = lib.Sys;
const drv = @import("nodedrv.zig");

const PATH = "/dev/" ++ drv.NAME;

const EFAULT = 14;
const EACCES = 13;
const ENODEV = 19;
const EINVAL = 22;
const ENOTTY = 25;

fn expect(ok: bool, n: u64) void {
    if (!ok) {
        lib.print("nodeuse: check {d} failed\n", .{n});
        lib.exit(n);
    }
}

fn isErr(r: u64, e: u64) bool {
    return r == @as(u64, @bitCast(-@as(i64, @intCast(e))));
}

fn openNode(flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(PATH.ptr), flags, 0);
}

fn ioctl(fd: u64, cmd: u32, arg: u64) u64 {
    return lib.syscall(Sys.ioctl, fd, cmd, arg);
}

fn fact(fd: u64, n: u32) u64 {
    var v: u32 = n;
    const r = ioctl(fd, drv.FACT, @intFromPtr(&v));
    return if (r == 0) v else r;
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len < 2) lib.exit(100);
    const mode = std.mem.span(args[1]);
    if (std.mem.eql(u8, mode, "pending")) pending();
    if (!std.mem.eql(u8, mode, "use") or args.len < 3) lib.exit(101);
    const stray = std.fmt.parseInt(u64, std.mem.span(args[2]), 16) catch lib.exit(102);

    // The node: a character device of the local major, root's 0600.
    var st: [144]u8 align(8) = undefined;
    expect(lib.syscall(Sys.stat, @intFromPtr(PATH.ptr), @intFromPtr(&st), 0) == 0, 1);
    const mode_bits = std.mem.readInt(u32, st[24..28], .little);
    const rdev = std.mem.readInt(u64, st[40..48], .little);
    expect(mode_bits == 0o20600, 2);
    expect((rdev >> 8) & 0xFFF == 241, 3);

    // Opened, and refused by the driver for writing only.
    const fd = openNode(2); // O_RDWR
    expect(!lib.isError(fd), 4);
    expect(isErr(openNode(1), EACCES), 5);

    // Through the device.
    expect(fact(fd, 10) == 3628800, 6);
    var echo: [64]u8 = undefined;
    for (&echo, 0..) |*b, i| b.* = @truncate(i * 3);
    expect(ioctl(fd, drv.ECHO, @intFromPtr(&echo)) == 0, 7);
    for (echo, 0..) |b, i| expect(b == @as(u8, @truncate(i * 3 + 1)), 8);

    // Pointers in the argument: read for the driver, written for it.
    var src: [2000]u8 = undefined;
    var dst: [2000]u8 = @splat(0);
    for (&src, 0..) |*b, i| b.* = @truncate(i *% 7 +% 1);
    var rev: drv.Reverse = .{ .src = @intFromPtr(&src), .len = src.len, .dst = @intFromPtr(&dst) };
    expect(ioctl(fd, drv.REVERSE, @intFromPtr(&rev)) == src.len, 9);
    expect(rev.done == src.len, 10);
    for (dst, 0..) |b, i| expect(b == src[src.len - 1 - i], 11);
    rev = .{ .src = 8, .len = 100, .dst = @intFromPtr(&dst) };
    expect(isErr(ioctl(fd, drv.REVERSE, @intFromPtr(&rev)), EFAULT), 12);
    rev = .{ .src = @intFromPtr(&src), .len = 100, .dst = 8 };
    expect(isErr(ioctl(fd, drv.REVERSE, @intFromPtr(&rev)), EFAULT), 13);
    // The argument itself no memory.
    expect(isErr(ioctl(fd, drv.FACT, 8), EFAULT), 14);

    // What the driver does not know, and what the node does not have.
    expect(isErr(ioctl(fd, 0xED77, 0), ENOTTY), 15);
    var byte: [8]u8 = undefined;
    expect(isErr(lib.syscall(Sys.read, fd, @intFromPtr(&byte), 8), EINVAL), 16);
    expect(isErr(lib.syscall(Sys.write, fd, @intFromPtr(&byte), 8), EINVAL), 17);

    // A second file, closed: its release told before the next request.
    var stats: drv.Stats = .{};
    expect(ioctl(fd, drv.STATS, @intFromPtr(&stats)) == 0, 18);
    const before = stats;
    const fd2 = openNode(0); // O_RDONLY
    expect(!lib.isError(fd2), 19);
    expect(fact(fd2, 5) == 120, 20);
    expect(lib.close(fd2) == 0, 21);
    expect(ioctl(fd, drv.STATS, @intFromPtr(&stats)) == 0, 22);
    expect(stats.opens == before.opens + 1 and stats.releases == before.releases + 1, 23);

    // The device's DMA where it was never given: stopped.
    const to: u64 = stray;
    expect(ioctl(fd, drv.STRAY, @intFromPtr(&to)) == 1, 24);
    expect(lib.close(fd) == 0, 25);
    lib.exit(0);
}

fn pending() noreturn {
    const fd = openNode(2);
    expect(!lib.isError(fd), 40);
    // Never answered: ended when the driver is killed.
    expect(isErr(ioctl(fd, drv.HOLD, 0), ENODEV), 42);
    // The file is of the driver that ended.
    expect(isErr(fact(fd, 4), ENODEV), 43);
    expect(lib.close(fd) == 0, 44);
    // Opened again: of the next driver, which it waits for.
    const again = openNode(2);
    expect(!lib.isError(again), 45);
    expect(fact(again, 6) == 720, 46);
    expect(lib.close(again) == 0, 47);
    lib.exit(0);
}
