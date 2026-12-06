//! Host unit tests and a mutation fuzzer for `src/kernel/elf_image.zig`,
//! using ELF images built in memory.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const elf_image = @import("elf_image");
const parse = elf_image.parse;

/// The limits the kernel uses: from 64 KiB up to the stack's reserved region.
const limits: elf_image.Limits = .{
    .min_addr = 0x1_0000,
    .max_addr = 0x0000_7FFF_FF7F_0000,
    .max_bytes = 256 * 1024 * 1024,
};

/// One program header. Defaults: a read+execute `PT_LOAD` of 16 bytes at
/// 0x400000 with 0x2000 bytes of memory.
const Ph = struct {
    typ: u32 = 1,
    flags: u32 = 5,
    offset: u64 = 0x1000,
    vaddr: u64 = 0x40_0000,
    filesz: u64 = 16,
    memsz: u64 = 0x2000,
    alignment: u64 = 0x1000,
};

/// A read+write `PT_LOAD` segment at `vaddr`.
fn data(vaddr: u64) Ph {
    return .{ .flags = 6, .vaddr = vaddr };
}

/// An image to build. Defaults give a valid executable with one segment.
const Spec = struct {
    class: u8 = 2,
    data: u8 = 1,
    ident_version: u8 = 1,
    typ: u16 = 2,
    machine: u16 = 0x3E,
    version: u32 = 1,
    entry: u64 = 0x40_0000,
    phoff: u64 = 64,
    ehsize: u16 = 64,
    phentsize: u16 = 56,
    /// Program header count in the file header; defaults to `phdrs.len`.
    phnum: ?u16 = null,
    phdrs: []const Ph = &.{.{}},
    /// Length of the returned image.
    len: usize = 0x2000,
};

var image_buf: [0x2000]u8 = undefined;

/// Build an ELF64 image in `image_buf` from `spec`. The program headers
/// start at offset 64 whatever `spec.phoff` says.
fn build(spec: Spec) []const u8 {
    const b = &image_buf;
    @memset(b, 0);
    @memcpy(b[0..4], "\x7fELF");
    b[4] = spec.class;
    b[5] = spec.data;
    b[6] = spec.ident_version;
    std.mem.writeInt(u16, b[16..18], spec.typ, .little);
    std.mem.writeInt(u16, b[18..20], spec.machine, .little);
    std.mem.writeInt(u32, b[20..24], spec.version, .little);
    std.mem.writeInt(u64, b[24..32], spec.entry, .little);
    std.mem.writeInt(u64, b[32..40], spec.phoff, .little);
    std.mem.writeInt(u16, b[52..54], spec.ehsize, .little);
    std.mem.writeInt(u16, b[54..56], spec.phentsize, .little);
    std.mem.writeInt(u16, b[56..58], spec.phnum orelse @intCast(spec.phdrs.len), .little);
    for (spec.phdrs, 0..) |p, i| {
        const ph = b[64 + i * 56 ..][0..56];
        std.mem.writeInt(u32, ph[0..4], p.typ, .little);
        std.mem.writeInt(u32, ph[4..8], p.flags, .little);
        std.mem.writeInt(u64, ph[8..16], p.offset, .little);
        std.mem.writeInt(u64, ph[16..24], p.vaddr, .little);
        std.mem.writeInt(u64, ph[32..40], p.filesz, .little);
        std.mem.writeInt(u64, ph[40..48], p.memsz, .little);
        std.mem.writeInt(u64, ph[48..56], p.alignment, .little);
    }
    return b[0..spec.len];
}

/// Parse the image built from `spec` with the default limits.
fn check(spec: Spec) elf_image.Error!elf_image.Image {
    return parse(build(spec), limits);
}

var segment_buf: [elf_image.MAX_PHDRS]elf_image.Segment = undefined;

/// Collect the segments of `img` into `segment_buf`.
fn loads(img: *const elf_image.Image) []const elf_image.Segment {
    var n: usize = 0;
    var it = img.segments();
    while (it.next()) |seg| : (n += 1) segment_buf[n] = seg;
    return segment_buf[0..n];
}

test "elf image: a valid executable" {
    const img = try check(.{ .phdrs = &.{ .{}, data(0x40_2000) } });
    try expectEqual(0x40_0000, img.entry);
    try expectEqual(2, loads(&img).len);
    try expectEqual(4, img.pages);

    const text = loads(&img)[0];
    try expectEqual(0x40_0000, text.vaddr);
    try expectEqual(0x2000, text.memsz);
    try expectEqual(0x1000, text.file_off);
    try expectEqual(16, text.filesz);
    try expect(text.executable and !text.writable);

    const rw = loads(&img)[1];
    try expectEqual(0x40_2000, rw.start());
    try expectEqual(0x40_4000, rw.end());
    try expect(rw.writable and !rw.executable);
}

test "elf image: header fields" {
    try expectError(error.BadMagic, parse("", limits));
    try expectError(error.BadMagic, parse("not an ELF", limits));
    try expectError(error.BadMagic, check(.{ .len = 63 }));
    try expectError(error.NotX86_64, check(.{ .class = 1 })); // 32-bit
    try expectError(error.NotX86_64, check(.{ .data = 2 })); // big endian
    try expectError(error.NotX86_64, check(.{ .machine = 3 })); // i386
    try expectError(error.NotX86_64, check(.{ .machine = 0xB7 })); // aarch64
    try expectError(error.BadHeader, check(.{ .ident_version = 0 }));
    try expectError(error.BadHeader, check(.{ .version = 2 }));
    try expectError(error.BadHeader, check(.{ .ehsize = 52 }));
    try expectError(error.NotExecutable, check(.{ .typ = 1 })); // ET_REL
    try expectError(error.NotExecutable, check(.{ .typ = 4 })); // ET_CORE
}

test "elf image: program header table" {
    try expectError(error.BadHeader, check(.{ .phentsize = 55 }));
    try expectError(error.BadHeader, check(.{ .phentsize = 64 }));
    try expectError(error.BadHeader, check(.{ .phnum = 0 }));
    try expectError(error.BadHeader, check(.{ .phnum = elf_image.MAX_PHDRS + 1 }));
    try expectError(error.BadHeader, check(.{ .phnum = 0xFFFF })); // PN_XNUM
    try expectError(error.BadHeader, check(.{ .phoff = 0x2000 })); // at the end of the file
    try expectError(error.BadHeader, check(.{ .phoff = 0x2000 - 55 })); // one byte short
    try expectError(error.BadHeader, check(.{ .phoff = std.math.maxInt(u64) }));
    try expectError(error.BadHeader, check(.{ .len = 64 + 55 })); // table cut off
    try expectError(error.BadHeader, check(.{ .phdrs = &.{.{ .typ = 4 }} })); // no PT_LOAD at all

    // A table that ends exactly at the end of the file is fine.
    _ = try check(.{ .phdrs = &.{.{ .offset = 0, .filesz = 0 }}, .len = 64 + 56 });
    // As many headers as allowed, all but one of another type.
    var many: [elf_image.MAX_PHDRS]Ph = @splat(.{ .typ = 4 });
    many[elf_image.MAX_PHDRS - 1] = .{};
    _ = try check(.{ .phdrs = &many });
}

test "elf image: segment sizes and file bounds" {
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .filesz = 0x2001 }} })); // filesz > memsz
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .filesz = 0x1001 }} })); // past the end of the file
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .offset = 0x3000 }} }));
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .offset = std.math.maxInt(u64) - 0xFFF, .filesz = 0x1000, .vaddr = 0x40_0000 }} })); // offset + filesz wraps
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .vaddr = 0xFFFF_FFFF_FFFF_F000 }} })); // vaddr + memsz wraps
    _ = try check(.{ .phdrs = &.{.{ .filesz = 0x1000 }} }); // data up to the last byte of the file
}

test "elf image: empty and foreign segments are ignored" {
    const img = try check(.{
        .phdrs = &.{
            .{ .typ = 0x6474e551, .flags = 6, .offset = 0, .vaddr = 0, .filesz = 0, .memsz = 0x100_0000, .alignment = 0 }, // GNU_STACK
            .{ .typ = 7, .flags = 4, .vaddr = 0xFFFF_8000_0000_0000 }, // PT_TLS
            .{ .memsz = 0, .filesz = 0, .vaddr = 0, .flags = 7 }, // empty PT_LOAD
            .{},
        },
    });
    try expectEqual(1, loads(&img).len);
    // An empty segment must still not claim more file data than memory.
    try expectError(error.BadSegment, check(.{ .phdrs = &.{ .{}, .{ .memsz = 0, .filesz = 1 } } }));
}

test "elf image: alignment" {
    // The address need not be page aligned, only congruent with the file offset.
    const img = try check(.{ .entry = 0x40_0123, .phdrs = &.{.{ .offset = 0x1123, .vaddr = 0x40_0123, .memsz = 0x1000 }} });
    try expectEqual(0x40_0000, loads(&img)[0].start());
    try expectEqual(0x40_2000, loads(&img)[0].end()); // 0x123 + 0x1000 spills into a second page
    try expectEqual(2, img.pages);

    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .vaddr = 0x40_0100 }} })); // offset 0x1000: not congruent
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .alignment = 0x1800 }} })); // not a power of two
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .alignment = 3 }} }));
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .alignment = 0x20_0000 }} })); // 0x400000 vs 0x1000 modulo 2 MiB
    // A small alignment does not excuse a mismatch within the page.
    try expectError(error.BadSegment, check(.{ .entry = 0x40_0010, .phdrs = &.{.{ .vaddr = 0x40_0010, .alignment = 16 }} }));

    _ = try check(.{ .phdrs = &.{.{ .alignment = 0 }} });
    _ = try check(.{ .phdrs = &.{.{ .alignment = 1 }} });
    _ = try check(.{ .phdrs = &.{.{ .offset = 0, .alignment = 0x20_0000 }} });
    try expectError(error.BadSegment, check(.{ .entry = 0x1_1000, .phdrs = &.{.{ .alignment = 1 << 63, .vaddr = 0x1_1000, .memsz = 0x1000 }} })); // huge alignment, not congruent
}

test "elf image: address range" {
    const min = limits.min_addr;
    const max = limits.max_addr;
    try expectError(error.BadSegment, check(.{ .entry = 0, .phdrs = &.{.{ .vaddr = 0 }} })); // page zero
    try expectError(error.BadSegment, check(.{ .entry = min - 0x1000, .phdrs = &.{.{ .vaddr = min - 0x1000 }} }));
    try expectError(error.BadSegment, check(.{ .entry = min - 1, .phdrs = &.{.{ .offset = 0xFFF, .vaddr = min - 1 }} })); // one byte below
    _ = try check(.{ .entry = min, .phdrs = &.{.{ .vaddr = min }} });

    _ = try check(.{ .entry = max - 0x2000, .phdrs = &.{.{ .vaddr = max - 0x2000 }} }); // ends exactly at the limit
    try expectError(error.BadSegment, check(.{ .entry = max - 0x1000, .phdrs = &.{.{ .vaddr = max - 0x1000 }} })); // one page too far
    try expectError(error.BadSegment, check(.{ .entry = max - 0x2000, .phdrs = &.{.{ .vaddr = max - 0x2000, .memsz = 0x2001 }} })); // one byte too far
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .vaddr = 0x0000_7FFF_FFFF_0000 - 0x4000 }} })); // the user stack
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .vaddr = 0x0000_7FFF_FFFF_F000, .memsz = 0x1000 }} })); // the last user page
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .vaddr = 0x0000_8000_0000_0000 }} })); // non-canonical
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .vaddr = 0xFFFF_8000_0000_0000 }} })); // kernel half
    try expectError(error.BadSegment, check(.{ .phdrs = &.{.{ .vaddr = 0xFFFF_FFFF_8000_0000 }} })); // kernel image
    try expectError(error.BadSegment, check(.{ .phdrs = &.{ .{}, data(0xFFFF_8000_0000_0000) } })); // a later segment
}

test "elf image: permissions" {
    try expectError(error.WritableExecutable, check(.{ .phdrs = &.{.{ .flags = 7 }} }));
    try expectError(error.WritableExecutable, check(.{ .phdrs = &.{.{ .flags = 3 }} }));
    try expectError(error.WritableExecutable, check(.{ .phdrs = &.{ .{}, .{ .flags = 7, .vaddr = 0x50_0000 } } }));
    try expectError(error.BadSegment, check(.{ .phdrs = &.{ .{}, .{ .flags = 0, .vaddr = 0x50_0000 } } })); // no access at all
    try expectError(error.BadSegment, check(.{ .phdrs = &.{ .{}, .{ .flags = 0xFFFF_FFF8, .vaddr = 0x50_0000 } } })); // only OS-specific bits

    const img = try check(.{ .phdrs = &.{ .{ .flags = 1 }, .{ .flags = 4, .vaddr = 0x50_0000 }, .{ .flags = 2, .vaddr = 0x60_0000 } } });
    try expect(loads(&img)[0].executable and !loads(&img)[0].writable);
    try expect(!loads(&img)[1].executable and !loads(&img)[1].writable);
    try expect(!loads(&img)[2].executable and loads(&img)[2].writable);
}

test "elf image: overlapping segments" {
    try expectError(error.Overlap, check(.{ .phdrs = &.{ .{}, data(0x40_0000) } })); // the same range
    try expectError(error.Overlap, check(.{ .phdrs = &.{ .{}, data(0x40_1000) } })); // second page of the first
    try expectError(error.Overlap, check(.{ .phdrs = &.{ data(0x40_1000), .{} } })); // either order
    try expectError(error.Overlap, check(.{ .phdrs = &.{ .{}, .{ .flags = 6, .vaddr = 0x3F_F000, .memsz = 0x4000 } } })); // one inside the other
    // Different bytes of one page still overlap: a page has one set of permissions.
    try expectError(error.Overlap, check(.{ .phdrs = &.{
        .{ .memsz = 0x800 },
        .{ .flags = 6, .offset = 0x1800, .vaddr = 0x40_0800, .memsz = 0x800 },
    } }));

    _ = try check(.{ .phdrs = &.{ .{}, data(0x40_2000) } }); // adjacent
    _ = try check(.{ .phdrs = &.{ data(0x3F_E000), .{} } });
}

test "elf image: memory limit" {
    const cap = limits.max_bytes;
    _ = try check(.{ .phdrs = &.{.{ .memsz = cap }} });
    try expectError(error.TooLarge, check(.{ .phdrs = &.{.{ .memsz = cap + 1 }} }));
    try expectError(error.TooLarge, check(.{ .phdrs = &.{.{ .memsz = 1 << 40 }} }));
    // The limit is on the sum, in whole pages.
    try expectError(error.TooLarge, check(.{ .phdrs = &.{ .{ .memsz = cap }, .{ .flags = 6, .vaddr = 0x4000_0000, .filesz = 1, .memsz = 1 } } }));
    _ = try check(.{ .phdrs = &.{ .{ .memsz = cap - 0x1000 }, .{ .flags = 6, .vaddr = 0x4000_0000, .filesz = 1, .memsz = 1 } } });

    // Every program header may be a segment to load.
    var many: [elf_image.MAX_PHDRS]Ph = undefined;
    for (&many, 0..) |*p, i| p.* = .{ .vaddr = 0x40_0000 + i * 0x10_0000 };
    const img = try check(.{ .phdrs = &many });
    try expectEqual(elf_image.MAX_PHDRS, loads(&img).len);
    try expectEqual(elf_image.MAX_PHDRS * 2, img.pages);
}

test "elf image: entry point" {
    _ = try check(.{ .entry = 0x40_1FFF }); // last byte of the segment
    try expectError(error.BadEntry, check(.{ .entry = 0x40_2000 })); // just past it
    try expectError(error.BadEntry, check(.{ .entry = 0x3F_FFFF }));
    try expectError(error.BadEntry, check(.{ .entry = 0 }));
    try expectError(error.BadEntry, check(.{ .entry = 0xFFFF_FFFF_8000_0000 }));
    try expectError(error.BadEntry, check(.{ .phdrs = &.{.{ .flags = 4 }} })); // read-only segment
    try expectError(error.BadEntry, check(.{ .entry = 0x40_2000, .phdrs = &.{ .{}, data(0x40_2000) } })); // in the data segment
    // In the page of an unaligned segment, but before its first byte.
    try expectError(error.BadEntry, check(.{ .entry = 0x40_0000, .phdrs = &.{.{ .offset = 0x1123, .vaddr = 0x40_0123 }} }));
}

/// A `PT_INTERP` header for `size` bytes of the file at 0x1800.
fn interpHeader(size: u64) Ph {
    return .{ .typ = 3, .flags = 4, .offset = 0x1800, .vaddr = 0x40_0800, .filesz = size, .memsz = size };
}

/// The image of `spec` with `path` at 0x1800, where `interpHeader` points.
fn withInterp(spec: Spec, path: []const u8) []const u8 {
    const image = build(spec);
    @memcpy(image_buf[0x1800..][0..path.len], path);
    return image;
}

test "elf image: the interpreter a program names" {
    const path = "/lib64/ld-linux-x86-64.so.2";
    const img = try parse(withInterp(.{ .phdrs = &.{ .{}, interpHeader(path.len + 1) } }, path), limits);
    try std.testing.expectEqualStrings(path, img.interp.?);
    try expectEqual(1, loads(&img).len); // the header itself loads nothing
    try expectEqual(null, (try check(.{})).interp);

    // The longest path, and one more.
    const long = "/" ++ &@as([elf_image.MAX_INTERP - 1]u8, @splat('a'));
    try std.testing.expectEqualStrings(long, (try parse(withInterp(.{ .phdrs = &.{ .{}, interpHeader(long.len + 1) } }, long), limits)).interp.?);
    try expectError(error.BadInterpreter, parse(withInterp(.{ .phdrs = &.{ .{}, interpHeader(long.len + 2) } }, long ++ "a"), limits));
    // Not a string: no NUL at its end, one in the middle, empty.
    try expectError(error.BadInterpreter, parse(withInterp(.{ .phdrs = &.{ .{}, interpHeader(path.len) } }, path), limits));
    try expectError(error.BadInterpreter, parse(withInterp(.{ .phdrs = &.{ .{}, interpHeader(path.len + 1) } }, "/lib\x00/ld.so.1234567890123456789"), limits));
    try expectError(error.BadInterpreter, check(.{ .phdrs = &.{ .{}, interpHeader(1) } }));
    try expectError(error.BadInterpreter, check(.{ .phdrs = &.{ .{}, interpHeader(0) } }));
    // Outside the file, with and without overflow.
    try expectError(error.BadInterpreter, check(.{ .phdrs = &.{ .{}, .{ .typ = 3, .offset = 0x1FF0, .filesz = 0x20 } } }));
    try expectError(error.BadInterpreter, check(.{ .phdrs = &.{ .{}, .{ .typ = 3, .offset = 0x2001, .filesz = 4 } } }));
    try expectError(error.BadInterpreter, check(.{ .phdrs = &.{ .{}, .{ .typ = 3, .offset = ~@as(u64, 0) - 2, .filesz = 8 } } }));
    // Two of them.
    try expectError(error.BadInterpreter, parse(withInterp(.{ .phdrs = &.{ .{}, interpHeader(path.len + 1), interpHeader(path.len + 1) } }, path), limits));
}

test "elf image: position-independent executables" {
    // Addresses count from zero; the loader adds a base.
    const pie: Spec = .{ .typ = 3, .entry = 0x1000, .phdrs = &.{ .{ .vaddr = 0x1000 }, data(0x3000) } };
    const img = try check(pie);
    try expect(img.dynamic);
    try expectEqual(0x1000, img.entry);
    try expectEqual(0x1000, img.lowest);
    try expectEqual(0x5000, img.highest);
    try expectEqual(0x1000, loads(&img)[0].vaddr);
    try expect(!(try check(.{})).dynamic);

    // Where it may go: page-aligned bases that keep it inside the limits.
    try expect(img.fitsAt(0x5555_5555_4000, limits));
    try expect(!img.fitsAt(0x5555_5555_4800, limits)); // not a page
    try expect(!img.fitsAt(0, limits)); // below the lowest address allowed
    try expect(img.fitsAt(limits.min_addr - 0x1000, limits));
    try expect(img.fitsAt(limits.max_addr - 0x5000, limits));
    try expect(!img.fitsAt(limits.max_addr - 0x4000, limits));
    try expect(!img.fitsAt(~@as(u64, 0xFFF), limits)); // the sum overflows
    // One linked for fixed addresses fits where it is and nowhere else.
    const fixed = try check(.{});
    try expect(fixed.fitsAt(0, limits) and !fixed.fitsAt(limits.max_addr, limits));

    // The same rules as for any image, in its own terms.
    try expectError(error.BadEntry, check(.{ .typ = 3, .entry = 0x40_0000, .phdrs = &.{.{ .vaddr = 0x1000 }} }));
    try expectError(error.Overlap, check(.{ .typ = 3, .entry = 0x1000, .phdrs = &.{ .{ .vaddr = 0x1000 }, data(0x2000) } }));
    try expectError(error.WritableExecutable, check(.{ .typ = 3, .entry = 0x1000, .phdrs = &.{.{ .vaddr = 0x1000, .flags = 7 }} }));
    // Longer than the addresses there are: no base could fit it.
    const span = limits.max_addr - limits.min_addr;
    try expectError(error.BadSegment, check(.{ .typ = 3, .entry = 0x1000, .phdrs = &.{ .{ .vaddr = 0x1000 }, data(span) } }));
    try expectError(error.BadSegment, check(.{ .typ = 3, .entry = 0x1000, .phdrs = &.{ .{ .vaddr = 0x1000 }, data(~@as(u64, 0xFFF)) } }));
    _ = try check(.{ .typ = 3, .entry = 0x1000, .phdrs = &.{ .{ .vaddr = 0x1000 }, data(span - 0x2000) } });
    // A segment at address zero is fine here.
    _ = try check(.{ .typ = 3, .entry = 0, .phdrs = &.{.{ .vaddr = 0 }} });
}

/// Check everything `parse` promises about an image it accepted.
fn expectSound(img: *const elf_image.Image, image: []const u8) !void {
    const segs = loads(img);
    try expect(segs.len >= 1);
    var total: u64 = 0;
    var entry_ok = false;
    for (segs, 0..) |*s, i| {
        try expect(s.memsz > 0 and s.filesz <= s.memsz);
        try expect(s.file_off <= image.len and s.filesz <= image.len - s.file_off);
        if (img.dynamic) {
            try expect(s.end() <= limits.max_addr - limits.min_addr);
            try expect(s.start() >= img.lowest and s.end() <= img.highest);
        } else try expect(s.start() >= limits.min_addr and s.end() <= limits.max_addr);
        try expect(s.start() <= s.vaddr and s.vaddr + s.memsz <= s.end());
        try expect(!(s.writable and s.executable));
        for (segs[0..i]) |*o| try expect(s.end() <= o.start() or o.end() <= s.start());
        total += s.end() - s.start();
        if (s.executable and img.entry >= s.vaddr and img.entry < s.vaddr + s.memsz) entry_ok = true;
    }
    try expect(total <= limits.max_bytes);
    try expectEqual(total / elf_image.PAGE_SIZE, img.pages);
    try expect(entry_ok);
    if (img.interp) |path| {
        try expect(path.len >= 1 and path.len <= elf_image.MAX_INTERP);
        try expect(@intFromPtr(path.ptr) >= @intFromPtr(image.ptr) and @intFromPtr(path.ptr) + path.len < @intFromPtr(image.ptr) + image.len);
        try expect(std.mem.indexOfScalar(u8, path, 0) == null and path.ptr[path.len] == 0);
    }
}

test "elf image: fuzz with mutated and random images" {
    // Values that sit on the edges the checks care about.
    const edges = [_]u64{
        0,                        1,                     2,                     0xFFF,                0x1000,               0x1001,
        0x2000,                   0x40_0000,             0x40_1000,             0x40_2000,            limits.min_addr - 1,  limits.min_addr,
        limits.max_addr - 0x1000, limits.max_addr,       limits.max_addr + 1,   limits.max_bytes,     limits.max_bytes + 1, 0x0000_7FFF_FFFF_F000,
        0x0000_8000_0000_0000,    0xFFFF_8000_0000_0000, 0xFFFF_FFFF_FFFF_F000, std.math.maxInt(u64), 1 << 63,              56,
    };
    var prng: std.Random.DefaultPrng = .init(0x4d794f53); // fixed seed: the same images in every run
    const random = prng.random();
    var buf: [0x2000]u8 = undefined;
    var accepted: usize = 0;
    var rejected: usize = 0;

    for (0..200_000) |round| {
        var len: usize = buf.len;
        if (round % 8 == 7) {
            random.bytes(&buf); // pure noise, sometimes behind a valid magic number and class
            if (random.boolean()) @memcpy(buf[0..7], "\x7fELF\x02\x01\x01");
        } else {
            // A valid three-segment image with a few fields overwritten.
            @memcpy(&buf, build(.{ .phdrs = &.{ .{}, data(0x40_2000), .{ .flags = 4, .vaddr = 0x50_0000 } } }));
            for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
                const header_bytes = 64 + 3 * 56;
                switch (random.uintLessThan(u8, 4)) {
                    0 => buf[random.uintLessThan(usize, header_bytes)] = random.int(u8),
                    1 => buf[random.uintLessThan(usize, header_bytes)] ^= @as(u8, 1) << random.int(u3),
                    2 => std.mem.writeInt(u64, buf[random.uintLessThan(usize, header_bytes / 8) * 8 ..][0..8], edges[random.uintLessThan(usize, edges.len)], .little),
                    else => std.mem.writeInt(u64, buf[random.uintLessThan(usize, header_bytes / 8) * 8 ..][0..8], random.int(u64), .little),
                }
            }
        }
        if (random.uintLessThan(u8, 16) == 0) len = random.uintLessThan(usize, buf.len + 1);

        const image = buf[0..len];
        if (parse(image, limits)) |img| {
            try expectSound(&img, image);
            accepted += 1;
        } else |_| rejected += 1;
    }
    // Both outcomes must be common, or the fuzzer is not testing much.
    try expect(accepted > 1000 and rejected > 1000);
}

/// One coverage-guided fuzz case: a valid three-segment image with fields
/// of its headers overwritten as the fuzzer chooses, possibly cut short.
fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [0x2000]u8 = undefined;
    @memcpy(&buf, build(.{ .phdrs = &.{ .{}, data(0x40_2000), .{ .flags = 4, .vaddr = 0x50_0000 } } }));
    const header_bytes = 64 + 3 * 56;
    while (!smith.eosWeightedSimple(4, 1)) {
        const at = smith.index(header_bytes);
        if (smith.boolWeighted(1, 1)) {
            buf[at] = smith.value(u8);
        } else {
            std.mem.writeInt(u64, buf[at / 8 * 8 ..][0..8], smith.value(u64), .little);
        }
    }
    const len = if (smith.boolWeighted(8, 1)) smith.index(buf.len + 1) else buf.len;
    const image = buf[0..len];
    if (parse(image, limits)) |img| try expectSound(&img, image) else |_| {}
}

// In an ordinary test run this executes once. `zig build test-host --fuzz`
// runs it for as long as it is left to, steering the changes by which code
// they reach (docs/testing.md).
test "elf image: coverage-guided fuzz" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

// ---- findSection ----

var sect_image: [1024]u8 = undefined;

/// Build an ELF image in `sect_image` with a section header table for
/// `findSection` to search: a null section, the section name string table,
/// then one section per name in `names`, each holding `payload_len` bytes
/// at address `0x1000 + i * 0x100`. Returns the image.
fn buildSections(names: []const []const u8, payload_len: u64) []u8 {
    const buf = &sect_image;
    @memset(buf, 0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    buf[6] = 1;
    std.mem.writeInt(u16, buf[16..18], 3, .little); // ET_DYN
    std.mem.writeInt(u16, buf[18..20], 0x3E, .little); // EM_X86_64
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u64, buf[40..48], 64, .little); // e_shoff
    std.mem.writeInt(u16, buf[52..54], 64, .little); // e_ehsize
    std.mem.writeInt(u16, buf[54..56], 56, .little); // e_phentsize
    std.mem.writeInt(u16, buf[56..58], 0, .little); // e_phnum
    const shnum: u16 = @intCast(names.len + 2);
    std.mem.writeInt(u16, buf[58..60], 64, .little); // e_shentsize
    std.mem.writeInt(u16, buf[60..62], shnum, .little); // e_shnum
    std.mem.writeInt(u16, buf[62..64], 1, .little); // e_shstrndx

    // The section name string table: a leading NUL, then each name
    // NUL-terminated. Its own header is section 1.
    const str_off: u64 = 64 + @as(u64, shnum) * 64;
    var cur: u64 = str_off + 1;
    var name_offs = std.mem.zeroes([8]u64);
    for (names, 0..) |nm, i| {
        name_offs[i] = cur - str_off;
        @memcpy(buf[@intCast(cur)..][0..nm.len], nm);
        cur += nm.len + 1;
    }
    const str_size = cur - str_off;
    const shstrtab = buf[@intCast(64 + 1 * 64)..][0..64];
    std.mem.writeInt(u32, shstrtab[4..8], 3, .little); // SHT_STRTAB
    std.mem.writeInt(u64, shstrtab[24..32], str_off, .little); // sh_offset
    std.mem.writeInt(u64, shstrtab[32..40], str_size, .little); // sh_size

    // The named sections: their headers, then their payloads after the
    // string table.
    var data_off = (cur + 15) & ~@as(u64, 15);
    for (names, 0..) |_, i| {
        const sh = buf[@intCast(64 + (i + 2) * 64)..][0..64];
        std.mem.writeInt(u32, sh[0..4], @intCast(name_offs[i]), .little); // sh_name
        std.mem.writeInt(u32, sh[4..8], 1, .little); // SHT_PROGBITS
        std.mem.writeInt(u64, sh[16..24], 0x1000 + i * 0x100, .little); // sh_addr
        std.mem.writeInt(u64, sh[24..32], data_off, .little); // sh_offset
        std.mem.writeInt(u64, sh[32..40], payload_len, .little); // sh_size
        data_off += payload_len;
    }
    return buf[0..];
}

test "elf image: findSection finds each named section" {
    const names = [_][]const u8{ ".myos_driver", ".text", ".data" };
    const img = buildSections(&names, 36);
    try expectEqual(@as(u64, 0x1000), elf_image.findSection(img, ".myos_driver").?.vaddr);
    try expectEqual(@as(u64, 0x1100), elf_image.findSection(img, ".text").?.vaddr);
    try expectEqual(@as(u64, 0x1200), elf_image.findSection(img, ".data").?.vaddr);
    try expectEqual(@as(u64, 36), elf_image.findSection(img, ".text").?.size);
}

test "elf image: findSection returns null for an absent name" {
    const names = [_][]const u8{ ".myos_driver", ".text" };
    const img = buildSections(&names, 16);
    try expectEqual(null, elf_image.findSection(img, ".nope"));
}

test "elf image: findSection returns null for a malformed table" {
    const names = [_][]const u8{ ".myos_driver" };
    const img = buildSections(&names, 16);
    std.mem.writeInt(u16, img[62..64], 99, .little); // e_shstrndx out of range
    try expectEqual(null, elf_image.findSection(img, ".myos_driver"));
}
