//! Disks, and the partitions on them.
//!
//! A driver that has found a disk calls `addDisk` with its device: it is
//! registered under its name, and if it has a GPT that checks out
//! (`gpt.zig`), each partition is registered too, named as Linux names
//! it: the disk's name and the entry's number from 1, with a 'p' between
//! them when the disk's name ends in a digit (`nvme0n1p1`, `sda1`). The
//! partitions found are listed in the log. A disk with no partition
//! table, or with one that is damaged in both copies, is still a disk:
//! that is logged, not an error.

const std = @import("std");
const blk = @import("device.zig");
const gpt = @import("gpt.zig");
const named = @import("named.zig");
const table = @import("table.zig");
const Partition = @import("partition.zig").Partition;
const registry = @import("registry.zig");
const heap = @import("../heap.zig");
const Mutex = @import("../sync/mutex.zig").Mutex;

const log = std.log.scoped(.block);

/// The partitions' state, for as long as the kernel runs: there are at
/// most as many partitions as the registry has room for. Taken in order,
/// under `lock`.
var partitions: [registry.CAPACITY]Partition = undefined;
var partition_count: usize = 0;
/// Each partition's name in its table (its GPT label) and its unique
/// GUID there, for `find`: as `partitions`, by the same index.
var labels: [registry.CAPACITY][gpt.MAX_NAME]u8 = undefined;
var label_lens: [registry.CAPACITY]u8 = @splat(0);
var uniques: [registry.CAPACITY]gpt.Guid = undefined;
var partition_devs: [registry.CAPACITY]?*const blk.Device = @splat(null);
/// One disk is added at a time: a mutex, since reading its table is I/O.
var lock: Mutex = .{};

/// Register `d` and the partitions of its GPT, and return the disk's
/// device. Fails only if the disk itself cannot be registered.
pub fn addDisk(d: blk.Device) registry.AddError!*const blk.Device {
    lock.lock();
    defer lock.unlock();
    const disk = try registry.register(d);
    log.info("{s}: {d} blocks of {d} bytes ({d} MiB)", .{ disk.name, disk.blocks, disk.block_size, mib(disk.blocks, disk.block_size) });
    addPartitions(disk);
    return disk;
}

fn addPartitions(disk: *const blk.Device) void {
    // About 22 KiB and one block: the heap's, for as long as this takes.
    const t = heap.allocator.create(gpt.Table) catch return log.warn("{s}: no memory to read the partition table", .{disk.name});
    defer heap.allocator.destroy(t);
    const scratch = heap.allocator.alloc(u8, disk.block_size) catch return log.warn("{s}: no memory to read the partition table", .{disk.name});
    defer heap.allocator.free(scratch);

    gpt.parse(disk, scratch, t) catch |e| switch (e) {
        error.NotGpt => return log.info("{s}: no partition table", .{disk.name}),
        else => return log.warn("{s}: partition table rejected ({s}); no partitions", .{ disk.name, @errorName(e) }),
    };
    if (t.primary_error) |e| log.warn("{s}: primary GPT damaged ({s}); using the backup", .{ disk.name, @errorName(e) });
    if (t.backup_error) |e| log.warn("{s}: backup GPT damaged ({s}); using the primary", .{ disk.name, @errorName(e) });
    log.info("{s}: GPT, {d} partitions", .{ disk.name, t.count });

    for (t.slice()) |*p| {
        if (partition_count == partitions.len) return log.warn("{s}: no room for more partitions", .{disk.name});
        var name_buf: [table.MAX_NAME]u8 = undefined;
        const name = table.partitionName(&name_buf, disk.name, p.index + 1) orelse {
            log.warn("{s}: partition {d}: its name would be too long", .{ disk.name, p.index + 1 });
            continue;
        };
        const slot = &partitions[partition_count];
        slot.* = Partition.init(disk, p.first_lba, p.blocks()) catch continue; // checked by `gpt.parse`
        const dev = registry.register(slot.device(name)) catch |e| {
            log.warn("{s}: not registered ({s})", .{ name, @errorName(e) });
            continue;
        };
        // Its label, as it is in the table (compared byte for byte).
        const text = p.name();
        const kept = @min(text.len, gpt.MAX_NAME);
        @memcpy(labels[partition_count][0..kept], text[0..kept]);
        label_lens[partition_count] = @intCast(kept);
        uniques[partition_count] = p.unique_guid;
        partition_devs[partition_count] = dev;
        partition_count += 1;
        var type_text: [36]u8 = undefined;
        var label: [gpt.MAX_NAME]u8 = undefined;
        log.info("{s}: blocks {d}..{d} ({d} MiB) \"{s}\" type {s}", .{
            dev.name,                              p.first_lba, p.last_lba, mib(p.blocks(), disk.block_size), printable(p.name(), &label),
            gpt.guidText(p.type_guid, &type_text),
        });
    }
}

/// The device `what` names (`named.zig`): `PARTUUID=<a partition's
/// unique GUID in its table>`, `LABEL=<a partition's name in its table>`
/// (the first partition with that label), or a device's name in the
/// registry (`nvme0n1p2`), with or without `/dev/` before it. Null if
/// there is none. How the kernel's command line names the system's
/// partitions (`root=`, `state=`).
pub fn find(what: []const u8) ?*const blk.Device {
    const n = named.parse(what) orelse return null;
    switch (n) {
        .device => |name| return registry.find(name),
        .label, .partuuid => {
            lock.lock();
            defer lock.unlock();
            for (0..partition_count) |i| {
                if (named.matches(n, labels[i][0..label_lens[i]], uniques[i])) return partition_devs[i];
            }
            return null;
        },
    }
}

/// The unique GUID in its table of the partition `dev`, or null if it is
/// not a partition of a table.
pub fn uniqueGuidOf(dev: *const blk.Device) ?gpt.Guid {
    lock.lock();
    defer lock.unlock();
    for (0..partition_count) |i| {
        if (partition_devs[i] == dev) return uniques[i];
    }
    return null;
}

/// `text` (read from a disk) with every byte that is not printable ASCII
/// replaced by '?', in `buf`: a partition's name must not send escape
/// sequences to the console.
fn printable(text: []const u8, buf: *[gpt.MAX_NAME]u8) []const u8 {
    const n = @min(text.len, buf.len);
    for (text[0..n], buf[0..n]) |c, *o| o.* = if (c >= 0x20 and c < 0x7F) c else '?';
    return buf[0..n];
}

/// `blocks` blocks of `block_size` bytes, in MiB (rounded down).
fn mib(blocks: u64, block_size: u32) u64 {
    return (std.math.mul(u64, blocks, block_size) catch std.math.maxInt(u64)) >> 20;
}
