//! The kernel's block devices, by name: the table of `table.zig` behind
//! a spinlock.
//!
//! Devices are added (by drivers at boot, and for the partitions found on
//! them) and never removed, so a device found stays valid: the lock is
//! held only while one is added or looked up, never across I/O. The
//! iterator reads the count under the lock once; the entries below it do
//! not change after they are added.

const std = @import("std");
const blk = @import("device.zig");
const table = @import("table.zig");
const SpinLock = @import("../sync/spinlock.zig").SpinLock;

/// How many devices there can be: a few disks and their partitions.
pub const CAPACITY = 32;

pub const AddError = table.AddError;

var lock: SpinLock = .{ .rank = .block_registry };
var devices: table.Table(CAPACITY) = .{};

/// Add `d` (its name is copied) and return where the registry keeps it.
/// Fails if the name is taken or not a valid name, the geometry is not
/// one the layer accepts, or the table is full.
pub fn register(d: blk.Device) AddError!*const blk.Device {
    const added = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        break :blk try devices.add(d);
    };
    if (on_added) |f| f(added);
    return added;
}

/// Told of each device added from when it is set (`/dev`'s node for it:
/// `fs/devtmpfs.zig`), without the lock. Set once.
pub var on_added: ?*const fn (d: *const blk.Device) void = null;

/// The device named `name`, or null.
pub fn find(name: []const u8) ?*const blk.Device {
    const held = lock.acquire();
    defer lock.release(held);
    return devices.find(name);
}

/// The devices registered when it was made, in the order they were added.
pub const Iterator = struct {
    i: usize = 0,
    len: usize,

    /// The next device, or null after the last.
    pub fn next(it: *Iterator) ?*const blk.Device {
        if (it.i >= it.len) return null;
        defer it.i += 1;
        // Written before `len` grew past it, under the lock `iterator` took.
        return &devices.entries[it.i].dev;
    }
};

/// The devices registered now.
pub fn iterator() Iterator {
    const held = lock.acquire();
    defer lock.release(held);
    return .{ .len = devices.len };
}
