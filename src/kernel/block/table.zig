//! The table of block devices by name, without its lock (`registry.zig`
//! is the kernel's, with the lock).
//!
//! A fixed number of entries, added and never removed: a device found once
//! stays where it is, so a pointer to it can be kept without holding the
//! lock. A device is checked as it is added: a name of letters, digits,
//! '-' and '_' that no other device has, and a geometry `Device.valid`
//! accepts. No kernel dependencies.

const std = @import("std");
const blk = @import("device.zig");

/// Longest device name, in bytes.
pub const MAX_NAME = 32;

pub const AddError = error{
    /// Every entry is taken.
    Full,
    /// Another device has the name.
    Exists,
    /// Empty, too long, or a character other than a letter, a digit, '-' or '_'.
    BadName,
    /// A block size that is not a power of two of at least 512 bytes.
    BadGeometry,
};

/// True if `name` may name a device.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_NAME) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

/// The name of partition `number` (from 1) of the disk named `disk`, as
/// Linux names it, in `buf`: the disk's name and the number, with a 'p'
/// between them when the disk's name ends in a digit (`nvme0n1p1`,
/// `sda1`). Null if it would be longer than a device name may be.
pub fn partitionName(buf: *[MAX_NAME]u8, disk: []const u8, number: usize) ?[]const u8 {
    const sep: []const u8 = if (disk.len > 0 and std.ascii.isDigit(disk[disk.len - 1])) "p" else "";
    return std.fmt.bufPrint(buf, "{s}{s}{d}", .{ disk, sep, number }) catch null;
}

/// A table of up to `capacity` devices, by name.
pub fn Table(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        entries: [capacity]Entry = undefined,
        /// Entries in use: the first `len`.
        len: usize = 0,

        const Entry = struct {
            dev: blk.Device,
            /// The name's bytes: the device's `name` points here, so the
            /// caller's copy need not live on.
            name: [MAX_NAME]u8,
        };

        /// Add `d` under its name and return where the table keeps it.
        pub fn add(t: *Self, d: blk.Device) AddError!*const blk.Device {
            if (!validName(d.name)) return error.BadName;
            if (!d.valid()) return error.BadGeometry;
            if (t.find(d.name) != null) return error.Exists;
            if (t.len == capacity) return error.Full;
            const e = &t.entries[t.len];
            @memcpy(e.name[0..d.name.len], d.name);
            e.dev = d;
            e.dev.name = e.name[0..d.name.len];
            t.len += 1;
            return &e.dev;
        }

        /// The device named `name`, or null.
        pub fn find(t: *const Self, name: []const u8) ?*const blk.Device {
            for (t.entries[0..t.len]) |*e| {
                if (std.mem.eql(u8, e.dev.name, name)) return &e.dev;
            }
            return null;
        }

        /// The `i`th device added, or null past the last.
        pub fn at(t: *const Self, i: usize) ?*const blk.Device {
            if (i >= t.len) return null;
            return &t.entries[i].dev;
        }
    };
}
