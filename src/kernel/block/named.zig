//! How the kernel's command line names a partition (`root=`, `state=`),
//! read without the kernel's lock: `disks.zig` (`find`) holds what is
//! found against the partitions it registered. No kernel dependencies.
//!
//!   PARTUUID=<guid>   the partition whose unique GUID in its table is
//!                     that one, as Linux reads it (the hex digits in
//!                     either case): one partition in the machine, even
//!                     with two disks of the same layout in it
//!   LABEL=<name>      the first partition with that name in its table
//!   <device>          a device's name in the registry (`nvme0n1p2`),
//!                     with or without `/dev/` before it

const std = @import("std");
const gpt = @import("gpt.zig");

pub const Name = union(enum) {
    label: []const u8,
    partuuid: gpt.Guid,
    device: []const u8,
};

/// What `what` names; null if it names nothing (`LABEL=` with no name,
/// `PARTUUID=` with no GUID).
pub fn parse(what: []const u8) ?Name {
    if (std.mem.startsWith(u8, what, "PARTUUID=")) {
        return .{ .partuuid = gpt.parseGuid(what["PARTUUID=".len..]) orelse return null };
    }
    if (std.mem.startsWith(u8, what, "LABEL=")) {
        const label = what["LABEL=".len..];
        return if (label.len == 0) null else .{ .label = label };
    }
    const name = if (std.mem.startsWith(u8, what, "/dev/")) what["/dev/".len..] else what;
    return if (name.len == 0) null else .{ .device = name };
}

/// Whether the partition with the name `label` in its table and the
/// unique GUID `unique` is the one `n` names. A device's name is the
/// registry's to match.
pub fn matches(n: Name, label: []const u8, unique: gpt.Guid) bool {
    return switch (n) {
        .label => |l| std.mem.eql(u8, l, label),
        .partuuid => |g| std.mem.eql(u8, &g, &unique),
        .device => false,
    };
}
