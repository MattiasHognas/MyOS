//! The seed: Debian's first tree, a tar archive the boot loader put in
//! memory beside the image (`seed.tar`, a module as the initrd is), as
//! the read-only block device `seed`: `/dev/seed` to programs
//! (`devnode.zig`). MyOS's `seed` (`app/bin/seed.zig`) unpacks it onto
//! the state volume at the first boot.
//!
//! Its memory is the kernel's until a process of user 0 asks for it to be
//! given back, with `BLKFLSBUF` on the device (what `freeramdisk` asks of
//! Linux's RAM disk); then it goes to the page allocator (`pmm.giveBack`,
//! as Linux frees its initrd's), and the device has nothing more to read:
//! a read of it fails (`EIO`). It stays in the registry, which never
//! takes a device away, with the size it had.

const std = @import("std");
const blk = @import("device.zig");
const registry = @import("registry.zig");
const pmm = @import("../pmm.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;

const log = std.log.scoped(.seed);

/// The archive's bytes, in the direct map; empty once given back.
var bytes: []const u8 = &.{};
/// Reads take it, and giving the memory back: no read copies from pages
/// the allocator has handed to someone else.
var lock: Mutex = .{};
/// The device, once registered.
var device: ?*const blk.Device = null;

const ops: blk.Ops = .{ .read = read };

/// Offer `module` (the boot module `seed.tar`) as `/dev/seed`. Once, at
/// boot, after the disks: so their numbers are what they were without it.
pub fn register(module: []const u8) void {
    if (module.len < 512) return log.warn("seed.tar: {d} bytes, no archive; left out", .{module.len});
    bytes = module;
    device = registry.register(.{ .name = "seed", .block_size = 512, .blocks = module.len / 512, .ctx = @ptrCast(&bytes), .ops = &ops }) catch |e| {
        bytes = &.{};
        return log.warn("seed.tar: {s}; left out", .{@errorName(e)});
    };
    log.info("seed.tar: {d} KiB in memory, as /dev/seed", .{module.len >> 10});
}

fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) blk.Error!void {
    _ = ctx;
    lock.lock();
    defer lock.unlock();
    if (bytes.len == 0) return error.NoDevice;
    @memcpy(buf, bytes[@intCast(lba * 512)..][0 .. @as(usize, count) * 512]);
}

/// `BLKFLSBUF` on `d`: if it is the seed, its memory given back (once;
/// again is nothing). False if `d` is another device.
pub fn giveBack(d: *const blk.Device) bool {
    if (device != d) return false;
    lock.lock();
    defer lock.unlock();
    if (bytes.len == 0) return true;
    const pages = pmm.giveBack(pmm.virtToPhys(@intFromPtr(bytes.ptr)), bytes.len);
    log.info("seed.tar: {d} KiB of memory given back", .{pages * 4});
    bytes = &.{};
    return true;
}

/// Whether the seed's memory is still the kernel's (for tests).
pub fn held() bool {
    lock.lock();
    defer lock.unlock();
    return bytes.len != 0;
}
