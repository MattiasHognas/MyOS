//! Host tests for what `myos-install` puts on a disk (`app/disk_layout.zig`):
//! the layout on small and large disks of either block size, a disk too
//! small refused, the table it makes written by the kernel's GPT writer
//! and read back by the kernel's parser (both copies, their checksums, the
//! protective MBR) with Limine's boot sector put over block 0, the boot
//! sector itself, and the checks that keep the program from the wrong
//! disk.

const std = @import("std");
const block = @import("block");
const gpt = block.gpt;
const layout = @import("disk_layout");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;

const MiB: u64 = 1 << 20;
const GiB: u64 = 1 << 30;

/// A disk of any size whose blocks are zeros until written: the written
/// ones are kept in a map, so a disk of terabytes costs only its table.
const Sparse = struct {
    block_size: u32,
    blocks: u64,
    written: std.AutoHashMap(u64, []u8),

    fn init(block_size: u32, bytes: u64) Sparse {
        return .{ .block_size = block_size, .blocks = bytes / block_size, .written = .init(std.testing.allocator) };
    }

    fn deinit(s: *Sparse) void {
        var it = s.written.valueIterator();
        while (it.next()) |b| std.testing.allocator.free(b.*);
        s.written.deinit();
    }

    fn device(s: *Sparse) block.Device {
        return .{ .name = "sparse", .block_size = s.block_size, .blocks = s.blocks, .ctx = s, .ops = &ops };
    }

    const ops: block.Ops = .{ .read = read, .write = write };

    fn read(ctx: *anyopaque, lba: u64, count: u32, buf: []u8) block.Error!void {
        const s: *Sparse = @ptrCast(@alignCast(ctx));
        for (0..count) |i| {
            const out = buf[i * s.block_size ..][0..s.block_size];
            if (s.written.get(lba + i)) |b| @memcpy(out, b) else @memset(out, 0);
        }
    }

    fn write(ctx: *anyopaque, lba: u64, count: u32, data: []const u8) block.Error!void {
        const s: *Sparse = @ptrCast(@alignCast(ctx));
        for (0..count) |i| {
            const in = data[i * s.block_size ..][0..s.block_size];
            const r = s.written.getOrPut(lba + i) catch return error.Io;
            if (!r.found_existing) r.value_ptr.* = std.testing.allocator.alloc(u8, s.block_size) catch return error.Io;
            @memcpy(r.value_ptr.*, in);
        }
    }
};

/// Every partition on a whole MiB, in order, next to each other, inside
/// the blocks the table leaves, the sizes the layout gives.
fn checkLayout(l: *const layout.Layout) !void {
    const per_mib = MiB / l.block_size;
    const h = gpt.layout(l.block_size, l.blocks).?;
    var next: u64 = layout.START_BYTES / l.block_size;
    for (0..layout.COUNT) |i| {
        const r = l.parts[i];
        try expectEqual(next, r.first);
        try expectEqual(0, r.first % per_mib);
        try expectEqual(0, (r.last + 1) % per_mib);
        try expect(r.first >= h.first_usable and r.last <= h.last_usable);
        next = r.last + 1;
    }
    const bs = l.block_size;
    try expectEqual(layout.BIOS_BYTES, l.of(.bios_boot).blocks() * bs);
    try expectEqual(layout.ESP_BYTES, l.of(.esp).blocks() * bs);
    try expectEqual(layout.ROOT_BYTES, l.of(.root_a).blocks() * bs);
    try expectEqual(layout.ROOT_BYTES, l.of(.root_b).blocks() * bs);
    try expect(l.of(.state).blocks() * bs >= layout.MIN_STATE_BYTES);
    // The state takes what is left, to the last whole MiB.
    try expect((h.last_usable + 1) - (l.of(.state).last + 1) < per_mib);
}

test "the layout on the smallest disk, on a test's 4 GiB and on large disks, either block size" {
    for ([_]u32{ 512, 4096 }) |bs| {
        for ([_]u64{ layout.MIN_BYTES, 4 * GiB, 500 * GiB, 2 << 40, 16 << 40 }) |bytes| {
            const l = try layout.plan(bs, bytes / bs);
            try checkLayout(&l);
        }
        const smallest = try layout.plan(bs, layout.MIN_BYTES / bs);
        try expectEqual(layout.MIN_STATE_BYTES, smallest.of(.state).blocks() * bs);
    }
    // 4 GiB of 512-byte blocks: what the QEMU scenario's disk gets.
    const l = try layout.plan(512, 4 * GiB / 512);
    try expectEqual(2048, l.of(.bios_boot).first);
    try expectEqual(4096, l.of(.esp).first);
    try expectEqual(528384, l.of(.root_a).first);
    try expectEqual(4722688, l.of(.state).first);
    try expectEqual(8386559, l.of(.state).last);
}

test "a disk too small, or of a block size no disk has, is refused" {
    for ([_]u32{ 512, 4096 }) |bs| {
        try expectError(error.TooSmall, layout.plan(bs, (layout.MIN_BYTES - MiB) / bs));
        try expectError(error.TooSmall, layout.plan(bs, (layout.MIN_BYTES - bs) / bs));
        try expectError(error.TooSmall, layout.plan(bs, 3 * GiB / bs));
        try expectError(error.TooSmall, layout.plan(bs, 10));
        try expectError(error.TooSmall, layout.plan(bs, 0));
    }
    try expectError(error.BadBlockSize, layout.plan(1000, 1 << 30));
    try expectError(error.BadBlockSize, layout.plan(256, 1 << 30));
    try expectError(error.BadBlockSize, layout.plan(8192, 1 << 30));
    var buf: [32]u8 = undefined;
    try expectEqualStrings("3.2 GiB", layout.sizeText(&buf, layout.MIN_BYTES));
}

test "the table written with the kernel's GPT code reads back whole, with Limine's boot sector over block 0" {
    for ([_]u32{ 512, 4096 }) |bs| {
        for ([_]u64{ layout.MIN_BYTES, 4 * GiB, 2 << 40 }) |bytes| {
            var s = Sparse.init(bs, bytes);
            defer s.deinit();
            const dev = s.device();
            const l = try layout.plan(bs, dev.blocks);
            var guids: [layout.COUNT]gpt.Guid = undefined;
            for (&guids, 0..) |*g, i| g.* = @splat(@intCast(i + 1));
            const parts = l.table(&guids);
            const scratch = try std.testing.allocator.alloc(u8, bs);
            defer std.testing.allocator.free(scratch);
            try gpt.write(&dev, scratch, @splat(0xAB), &parts);

            // Limine's first stage over block 0, as the installer puts it.
            var head: [512]u8 = undefined;
            for (&head, 0..) |*b, i| b.* = @truncate(i *% 7 +% 1);
            var old: [512]u8 = undefined;
            try dev.read(0, 1, scratch);
            @memcpy(&old, scratch[0..512]);
            const sector = layout.bootSector(&head, &old, l.of(.bios_boot).first * bs);
            @memcpy(scratch[0..512], &sector);
            try dev.write(0, 1, scratch);

            // The protective MBR: one record of type 0xEE from block 1.
            try dev.read(0, 1, scratch);
            try expectEqual(0x55, scratch[510]);
            try expectEqual(0xAA, scratch[511]);
            try expectEqual(0xEE, scratch[446 + 4]);
            try expectEqual(1, std.mem.readInt(u32, scratch[446 + 8 ..][0..4], .little));
            try expectEqual(@min(dev.blocks - 1, std.math.maxInt(u32)), std.mem.readInt(u32, scratch[446 + 12 ..][0..4], .little));

            // Both copies good (their checksums are checked), the
            // partitions as planned.
            const t = try std.testing.allocator.create(gpt.Table);
            defer std.testing.allocator.destroy(t);
            try gpt.parse(&dev, scratch, t);
            try expectEqual(gpt.Source.primary, t.source);
            try expect(t.backup_error == null);
            try expectEqual(layout.COUNT, t.count);
            for (t.slice(), 0..) |*p, i| {
                const part: layout.Part = @fromBackingInt(@intCast(i));
                try expectEqualStrings(part.label(), p.name());
                try expect(std.mem.eql(u8, &part.typeGuid(), &p.type_guid));
                try expectEqual(l.parts[i].first, p.first_lba);
                try expectEqual(l.parts[i].last, p.last_lba);
            }
            try expect(std.mem.eql(u8, &gpt.BIOS_BOOT, &t.partitions[0].type_guid));
            try expect(std.mem.eql(u8, &gpt.EFI_SYSTEM, &t.partitions[1].type_guid));
            // The backup header in the last block.
            try dev.read(dev.blocks - 1, 1, scratch);
            try expectEqualStrings(gpt.SIGNATURE, scratch[0..8]);
        }
    }
}

test "Limine's boot sector: its code, the disk's table and stamp kept, the second stage's place" {
    var head: [512]u8 = @splat(0x90);
    var old: [512]u8 = @splat(0);
    for (old[440..], 440..) |*b, i| b.* = @truncate(i);
    @memcpy(old[218..224], "STAMP!");
    const s = layout.bootSector(&head, &old, 1 << 20);
    try expect(std.mem.allEqual(u8, s[0..218], 0x90));
    try expectEqualStrings("STAMP!", s[218..224]);
    try expect(std.mem.allEqual(u8, s[224..0x1A4], 0x90));
    try expectEqual(1 << 20, std.mem.readInt(u64, s[0x1A4..][0..8], .little));
    try expect(std.mem.allEqual(u8, s[0x1AC..440], 0x90));
    try expect(std.mem.eql(u8, s[440..], old[440..]));
}

test "the boot sector cleared first: no code of the system that was there, the table and stamp kept" {
    // Block 0 of a disk with Limine's first stage on it already.
    var head: [512]u8 = @splat(0x90);
    var blank: [512]u8 = @splat(0);
    for (blank[440..], 440..) |*b, i| b.* = @truncate(i);
    @memcpy(blank[218..224], "STAMP!");
    const before = layout.bootSector(&head, &blank, 1 << 20);
    const c = layout.clearedBootSector(&before);
    try expect(std.mem.allEqual(u8, c[0..218], 0));
    try expectEqualStrings("STAMP!", c[218..224]);
    try expect(std.mem.allEqual(u8, c[224..440], 0));
    try expect(std.mem.eql(u8, c[440..], before[440..]));
}

test "partitions are told from disks by name, as the kernel names them" {
    try expect(layout.isPartitionOf("nvme0n1p1", "nvme0n1"));
    try expect(layout.isPartitionOf("nvme0n1p12", "nvme0n1"));
    try expect(layout.isPartitionOf("sda1", "sda"));
    try expect(!layout.isPartitionOf("nvme0n1", "nvme0n1"));
    try expect(!layout.isPartitionOf("nvme0n12", "nvme0n1")); // another disk's name
    try expect(!layout.isPartitionOf("nvme0n1p", "nvme0n1"));
    try expect(!layout.isPartitionOf("nvme0n1p0", "nvme0n1"));
    try expect(!layout.isPartitionOf("nvme0n1px", "nvme0n1"));
    try expect(!layout.isPartitionOf("sdab", "sda"));
    try expect(!layout.isPartitionOf("sdap1", "sda"));
    const names = [_][]const u8{ "nvme0n1", "nvme0n1p1", "nvme0n1p2", "seed", "boot-image" };
    try expect(!layout.isPartition("nvme0n1", &names));
    try expect(layout.isPartition("nvme0n1p2", &names));
    try expect(!layout.isPartition("seed", &names));
    try expect(!layout.isPartition("boot-image", &names));
}

test "the confirmation is the disk's name typed, and nothing else" {
    try expect(layout.confirmed("nvme0n1", "nvme0n1"));
    try expect(layout.confirmed("nvme0n1\n", "nvme0n1"));
    try expect(layout.confirmed("nvme0n1\r\n", "nvme0n1"));
    try expect(!layout.confirmed("", "nvme0n1"));
    try expect(!layout.confirmed("\n", "nvme0n1"));
    try expect(!layout.confirmed("y", "nvme0n1"));
    try expect(!layout.confirmed("yes", "nvme0n1"));
    try expect(!layout.confirmed("nvme0n", "nvme0n1"));
    try expect(!layout.confirmed("nvme0n1p1", "nvme0n1"));
    try expect(!layout.confirmed(" nvme0n1", "nvme0n1"));
    try expect(!layout.confirmed("NVME0N1", "nvme0n1"));
    try expect(!layout.confirmed("", ""));
}

test "limine.conf names the partitions by their unique GUIDs, and the kernel and its archive on its own partition" {
    const root = gpt.guid("0FC63DAF-8483-4772-8E79-3D69D8477DE4");
    const state = gpt.guid("01234567-89AB-CDEF-0123-456789ABCDEF");
    var buf: [layout.LIMINE_CONF_MAX]u8 = undefined;
    const conf = layout.limineConf(&buf, root, state);
    const line = "    cmdline: root=PARTUUID=0fc63daf-8483-4772-8e79-3d69d8477de4 state=PARTUUID=01234567-89ab-cdef-0123-456789abcdef";
    // The system as it is, first, and started after a second's menu.
    try expect(std.mem.startsWith(u8, conf, "timeout: 1\n\n/MyOS\n"));
    try expect(std.mem.indexOf(u8, conf, line ++ "\n") != null);
    // MyOS alone, second: the same, with no userland laid over the image.
    const alone = std.mem.indexOf(u8, conf, "\n/MyOS alone (no userland)\n") orelse return error.NoSecondEntry;
    try expect(std.mem.indexOf(u8, conf[alone..], line ++ " userland=none\n") != null);
    try expect(std.mem.indexOf(u8, conf[0..alone], "userland=") == null);
    try expectEqual(@as(usize, 2), std.mem.count(u8, conf, "    path: boot():/boot/kernel.elf\n"));
    try expectEqual(@as(usize, 2), std.mem.count(u8, conf, "    module_path: boot():/boot/initrd.tar\n"));
    try expect(std.mem.indexOf(u8, conf, "LABEL=") == null);
    // The GUID's text is what the kernel reads back.
    var text: [36]u8 = undefined;
    try expectEqualSlices(u8, &state, &(gpt.parseGuid(layout.partuuid(&text, state)) orelse return error.NotAGuid));
}

test "sizes for a person" {
    var buf: [32]u8 = undefined;
    try expectEqualStrings("0 bytes", layout.sizeText(&buf, 0));
    try expectEqualStrings("512 bytes", layout.sizeText(&buf, 512));
    try expectEqualStrings("4 GiB", layout.sizeText(&buf, 4 * GiB));
    try expectEqualStrings("1.7 GiB", layout.sizeText(&buf, 1788 * MiB));
    try expectEqualStrings("256 MiB", layout.sizeText(&buf, 256 * MiB));
    try expectEqualStrings("2 TiB", layout.sizeText(&buf, 2 << 40));
}
