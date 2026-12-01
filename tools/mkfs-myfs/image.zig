//! What `tools/mkfs-myfs` does to a disk, apart from the files: its
//! command line read into a `Plan`, the volume made on a block device with
//! the kernel's own myfs code (`src/kernel/fs/myfs/`), and files put into
//! it. Kept apart from `main.zig` so that the host tests
//! (`tests/host/myfs_test.zig`) run it on a disk in memory.
//!
//! The volume's identity and the key of its names' hash are worked out
//! from its size and `--seed`, and every file gets the time `--time`, so
//! the same command line (and the same files) makes the same bytes.

const std = @import("std");
const block = @import("block");
const myfs = @import("myfs");

pub const usage =
    \\usage: mkfs-myfs [--size <bytes>[K|M|G]] [--offset <bytes>[K|M|G]] [--length <bytes>[K|M|G]]
    \\                 [--block-size 512|4096] [--seed <n>] [--time <seconds>] [--from <dir>]
    \\                 [--base <image>] <image>
    \\  Makes a myfs volume on <image> (or on the part of it from --offset, of
    \\  --length bytes: a partition), with an empty root directory owned by root,
    \\  mode 755.
    \\  --size        make the image, of that many bytes (else it must exist)
    \\  --block-size  the device's block size (default 512)
    \\  --seed        varies the volume's identity and its names' hash (default 0)
    \\  --time        the time of every file (seconds since 1970, default 0)
    \\  --from        copy the files below <dir> in: files, directories and
    \\                symbolic links, with their modes; owned by root
    \\  --base        make <image> as a copy of another first (its blocks of
    \\                zeroes left as holes), then the volume in it
;

pub const MAX_SIZE: u64 = 1 << 40;

/// What the command line asks for.
pub const Plan = struct {
    image: []const u8 = "",
    size: ?u64 = null,
    offset: u64 = 0,
    length: ?u64 = null,
    block_size: u32 = 512,
    seed: u64 = 0,
    time: i64 = 0,
    from: ?[]const u8 = null,
    base: ?[]const u8 = null,
};

pub const ArgError = error{ Usage, BadSize, BadBlockSize, BadNumber };

/// Read the command line into `plan`.
pub fn parseArgs(args: []const []const u8, plan: *Plan) ArgError!void {
    plan.* = .{};
    var i: usize = 0;
    while (i < args.len and std.mem.startsWith(u8, args[i], "--")) : (i += 1) {
        const a = args[i];
        i += 1;
        if (i == args.len) return error.Usage;
        const val = args[i];
        if (std.mem.eql(u8, a, "--size")) {
            plan.size = parseSize(val) orelse return error.BadSize;
        } else if (std.mem.eql(u8, a, "--offset")) {
            plan.offset = parseSize(val) orelse return error.BadSize;
        } else if (std.mem.eql(u8, a, "--length")) {
            plan.length = parseSize(val) orelse return error.BadSize;
        } else if (std.mem.eql(u8, a, "--block-size")) {
            const bs = std.fmt.parseInt(u32, val, 10) catch return error.BadBlockSize;
            if (bs != 512 and bs != 4096) return error.BadBlockSize;
            plan.block_size = bs;
        } else if (std.mem.eql(u8, a, "--seed")) {
            plan.seed = std.fmt.parseInt(u64, val, 0) catch return error.BadNumber;
        } else if (std.mem.eql(u8, a, "--time")) {
            plan.time = std.fmt.parseInt(i64, val, 10) catch return error.BadNumber;
        } else if (std.mem.eql(u8, a, "--from")) {
            plan.from = val;
        } else if (std.mem.eql(u8, a, "--base")) {
            plan.base = val;
        } else return error.Usage;
    }
    if (i + 1 != args.len) return error.Usage;
    plan.image = args[i];
    if (plan.size) |s| if (s % plan.block_size != 0) return error.BadSize;
    if (plan.offset % plan.block_size != 0) return error.BadSize;
    if (plan.length) |l| if (l % plan.block_size != 0) return error.BadSize;
}

/// `<digits>[K|M|G]`, in bytes, at most `MAX_SIZE` (0 allowed, for an offset).
pub fn parseSize(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    const shift: u6 = switch (text[text.len - 1]) {
        'K' => 10,
        'M' => 20,
        'G' => 30,
        else => 0,
    };
    const digits = if (shift == 0) text else text[0 .. text.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    const bytes = std.math.shlExact(u64, n, shift) catch return null;
    if (bytes > MAX_SIZE) return null;
    return bytes;
}

/// 16 bytes from `seed`, the device's size and `what`.
pub fn madeKey(seed: u64, size: u64, what: []const u8) [16]u8 {
    var k: [16]u8 = undefined;
    std.mem.writeInt(u64, k[0..8], std.hash.Wyhash.hash(seed ^ size, what), .little);
    std.mem.writeInt(u64, k[8..16], std.hash.Wyhash.hash((seed ^ size) +% 1, what), .little);
    return k;
}

/// Make the volume on `dev` as `plan` says. Returns it open, to be filled
/// and committed.
pub fn make(gpa: std.mem.Allocator, dev: *const block.Device, plan: *const Plan) myfs.OpenError!*myfs.Volume {
    const size = dev.bytes() orelse 0;
    var uuid = madeKey(plan.seed, size, "uuid");
    uuid[6] = (uuid[6] & 0x0F) | 0x40; // a random (version 4) UUID
    uuid[8] = (uuid[8] & 0x3F) | 0x80;
    return myfs.Volume.make(gpa, dev, .{
        .uuid = uuid,
        .hash_key = madeKey(plan.seed, size, "names"),
        .time = .{ .sec = plan.time },
    });
}

/// A file to put into the volume, found below `--from`.
pub const Source = struct {
    /// Within the volume: absolute, normalized.
    path: []const u8,
    kind: enum { file, directory, symlink },
    /// Permission bits.
    mode: u32,
    /// A file's contents or a link's target.
    data: []const u8 = "",
};

/// Put `s` into `v` (its directory must be there already), owned by root.
pub fn add(v: *myfs.Volume, s: Source) myfs.Error!void {
    const at = try v.parentOf(s.path);
    switch (s.kind) {
        .directory => _ = try v.mkdir(at.dir, at.name, s.mode, 0, 0),
        .symlink => _ = try v.symlink(at.dir, at.name, s.data, 0, 0),
        .file => {
            const ino = try v.create(at.dir, at.name, .{ .mode = s.mode });
            var done: usize = 0;
            while (done < s.data.len) done += try v.write(ino, done, s.data[done..]);
        },
    }
}
