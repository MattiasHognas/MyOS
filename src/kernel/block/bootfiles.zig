//! What the machine was started with, as read-only block devices: the
//! files the boot loader put in memory, for `myos-install`
//! (`app/bin/myos-install.zig`) to copy onto a disk, and for the kernel
//! to mount its root from.
//!
//!   boot-kernel   the kernel's own ELF file (the boot loader's copy,
//!                 which the kernel keeps for its backtraces)
//!   boot-initrd   the archive the kernel reads its drivers from
//!                 (`initrd.tar`)
//!   boot-image    the system's image, an EROFS volume (`system.erofs`),
//!                 if the boot loader brought one: what the install ISO's
//!                 command line names as the root (`root=boot-image`,
//!                 `fs/sysdisk.zig`)
//!
//! `/dev/boot-kernel` and the others to programs (`devnode.zig`). Blocks
//! of 512 bytes; a file whose size is not a multiple of that reads as
//! zeros after its end, to the end of its last block (harmless to an ELF
//! file and a tar archive, and an EROFS image is whole blocks). The
//! memory stays the kernel's for as long as it runs; none of it is
//! written. No device is registered for a file that is not there.

const std = @import("std");
const blk = @import("device.zig");
const registry = @import("registry.zig");

const log = std.log.scoped(.block);

const BLOCK = 512;

/// One file's bytes, as a device's context.
const File = struct { bytes: []const u8 };

var files: [3]File = undefined;
var count: usize = 0;

const ops: blk.Ops = .{ .read = read };

/// Offer `bytes` (in memory for good) as the device `name`. At boot,
/// after the disks: so their numbers are what they are without these.
pub fn register(name: []const u8, bytes: []const u8) void {
    if (bytes.len == 0) return;
    if (count == files.len) return log.warn("{s}: no room; left out", .{name});
    const f = &files[count];
    f.* = .{ .bytes = bytes };
    _ = registry.register(.{
        .name = name,
        .block_size = BLOCK,
        .blocks = std.math.divCeil(usize, bytes.len, BLOCK) catch unreachable,
        .ctx = f,
        .ops = &ops,
    }) catch |e| return log.warn("{s}: {s}; left out", .{ name, @errorName(e) });
    count += 1;
    log.info("{s}: {d} KiB in memory, read-only", .{ name, bytes.len >> 10 });
}

fn read(ctx: *anyopaque, lba: u64, n: u32, buf: []u8) blk.Error!void {
    const f: *const File = @ptrCast(@alignCast(ctx));
    _ = n;
    const at: usize = @intCast(lba * BLOCK);
    const have = if (at >= f.bytes.len) 0 else @min(buf.len, f.bytes.len - at);
    @memcpy(buf[0..have], f.bytes[at..][0..have]);
    @memset(buf[have..], 0); // past the file's end
}
