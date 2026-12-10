//! Loader for x86-64 ELF executables.
//!
//! `elf_image.parse` validates the whole image first; `loadAt` then puts
//! each `PT_LOAD` segment into a user address space, moved up by a base
//! the caller chose if the image is position independent: copied into
//! pages of its own, or, for a file the page cache has an object of,
//! mapped private from the cache's pages (`loadAt`). Nothing is allocated
//! for an image that fails validation.
//! Relocating a position-independent image is its own business (a static
//! PIE does it in its startup code, the dynamic loader for itself and
//! then for the program).

const std = @import("std");
const vmm = @import("../arch/x86_64/vmm.zig");
const vfs = @import("vfs.zig");
const elf_image = @import("elf_image.zig");
const heap = @import("heap.zig");
const pmm = @import("pmm.zig");
const vm_regions = @import("vm_regions.zig");

/// Ways `load` can fail.
pub const Error = elf_image.Error || error{OutOfMemory};

/// What `load` put into the address space.
pub const Loaded = struct {
    /// Entry point of the program.
    entry: u64,
    /// What was added to the image's addresses (0 unless it is position
    /// independent).
    bias: u64 = 0,
    /// Pages allocated for its segments.
    pages: u64,
    /// Address of its program headers in memory (0 if they are not
    /// loaded), and how many there are.
    phdr: u64,
    phnum: u64,
    /// First address past its highest segment, page aligned: where its
    /// `brk` heap starts.
    end: u64,
};

/// Load the ELF executable `image` into the address space `root` and return
/// its entry point and size. `limits` says where segments may go and how much memory
/// they may take (see `elf_image.parse` for everything that is checked).
///
/// Each page gets user access, plus write access and/or NX according to the
/// segment flags. A segment need not start on a page boundary; bytes of its
/// pages outside the file data (`.bss`, and the parts of the first and last
/// page the segment does not cover) are zero. x86-64 pages are always
/// readable, so a segment without the read flag is readable too. `image` is
/// copied, so it may be freed afterwards.
///
/// Fails with `error.OutOfMemory`, before allocating anything, when the
/// image needs more pages than are free (with some left over for page
/// tables). If memory still runs out part-way (another thread took it), the
/// address space is left partly filled; the caller destroys it.
///
/// Each segment is also recorded in `regions`, if given, as a region with
/// the segment's permissions.
pub fn load(root: u64, image: []const u8, limits: elf_image.Limits, regions: ?*vm_regions.Regions) Error!Loaded {
    const img = try elf_image.parse(image, limits);
    // A position-independent image goes to the lowest address allowed,
    // or stays where it is if that is higher.
    const bias = if (img.dynamic and img.lowest < limits.min_addr) limits.min_addr - img.lowest else 0;
    if (!img.fitsAt(bias, limits)) return error.BadSegment;
    return loadAt(root, &img, bias, regions, null);
}

/// `load` for an image that is parsed already, with `bias` added to all
/// its addresses: 0 for an image linked for fixed addresses, otherwise a
/// base for which `img.fitsAt` holds.
///
/// With `object` (the node of the file's object in the page cache,
/// `filemap.zig`), the segments are not copied: each is a private mapping
/// of the file (a region of kind `.file` that holds the object), whose
/// pages are the cache's until the program writes one, as `mmap` makes
/// for a dynamic loader's libraries. So every process running the
/// program shares one copy of its code. Only the page where a segment's
/// file data ends inside it is given now, if the segment is writable or
/// has zeroes after its data (`.bss`): a copy of its own, with zeroes
/// past the data; the rest of `.bss` is zeroed memory given as touched.
/// (Linux maps the segments of a program so, and zeroes the same page.)
/// The caller makes the process one of the object's mappers before the
/// program runs.
pub fn loadAt(root: u64, img: *const elf_image.Image, bias: u64, regions: ?*vm_regions.Regions, object: ?vfs.Node) Error!Loaded {
    const image = img.bytes;
    var image_end: u64 = 0;
    var given: u64 = 0;

    if (img.pages + img.pages / 256 + 128 > pmm.free_pages) return error.OutOfMemory;

    var it = img.segments();
    while (it.next()) |unmoved| {
        var seg = unmoved;
        seg.vaddr += bias;
        var pte: u64 = vmm.USER;
        if (seg.writable) pte |= vmm.WRITABLE;
        if (!seg.executable) pte |= vmm.NX;
        const prot: vm_regions.Prot = .{ .read = true, .write = seg.writable, .exec = seg.executable };

        image_end = @max(image_end, seg.end());
        const data_end = seg.vaddr + seg.filesz;
        if (object) |n| if (regions) |r| {
            given += try mapSegment(root, r, &seg, prot, pte, image, n);
            continue;
        };
        if (regions) |r| try addRegion(r, seg.start(), seg.end(), prot, .image, .{});

        var va = seg.start();
        while (va < seg.end()) : (va += pmm.PAGE_SIZE) {
            try copyPage(root, va, pte, &seg, data_end, image);
            given += 1;
        }
    }
    return .{
        .entry = img.entry + bias,
        .bias = bias,
        .pages = given,
        .phdr = if (img.phdr_vaddr != 0) img.phdr_vaddr + bias else 0,
        .phnum = img.phnum,
        .end = image_end,
    };
}

/// `loadAt` for a segment `seg` (moved already) of a file with an object
/// (`object`): its regions, and the one page given now. Returns the pages
/// given.
fn mapSegment(root: u64, regions: *vm_regions.Regions, seg: *const elf_image.Segment, prot: vm_regions.Prot, pte: u64, image: []const u8, object: vfs.Node) Error!u64 {
    const start = seg.start();
    const end = seg.end();
    if (seg.filesz == 0) {
        try addRegion(regions, start, end, prot, .image, .{});
        return 0;
    }
    const data_end = seg.vaddr + seg.filesz;
    const file_end = std.mem.alignForward(u64, data_end, pmm.PAGE_SIZE); // <= end
    // (The address and the offset are the same modulo a page: `parse`.)
    const backing: vm_regions.Backing = .{
        .file = .{ object.size, object.ctx, @intFromPtr(object.ops) },
        .offset = seg.file_off - (seg.vaddr - start),
        .counted = object.ops.hold_map != null,
    };
    try addRegion(regions, start, file_end, prot, .file, backing);
    if (file_end < end) try addRegion(regions, file_end, end, prot, .image, .{});
    if (data_end % pmm.PAGE_SIZE == 0 or !(seg.writable or seg.memsz > seg.filesz)) return 0;
    try copyPage(root, data_end & ~@as(u64, pmm.PAGE_SIZE - 1), pte, seg, data_end, image);
    return 1;
}

fn addRegion(regions: *vm_regions.Regions, start: u64, end: u64, prot: vm_regions.Prot, kind: vm_regions.Kind, backing: vm_regions.Backing) Error!void {
    regions.addBacked(heap.allocator, start, end - start, prot, kind, backing) catch |e| return switch (e) {
        error.OutOfMemory, error.TooManyRegions => error.OutOfMemory,
        else => error.Overlap, // `parse` has ruled the others out
    };
}

/// The page at `va` of the segment `seg`, whose file data ends at
/// `data_end`: a page of its own, with the part of the file data that
/// falls inside it and zeroes around, mapped with `pte`.
fn copyPage(root: u64, va: u64, pte: u64, seg: *const elf_image.Segment, data_end: u64, image: []const u8) Error!void {
    const phys = pmm.allocZeroed() orelse return error.OutOfMemory;
    const dst = pmm.physToVirt(phys)[0..pmm.PAGE_SIZE];
    const lo = @max(va, seg.vaddr);
    const hi = @min(va + pmm.PAGE_SIZE, data_end);
    if (lo < hi) @memcpy(dst[lo - va ..][0 .. hi - lo], image[seg.file_off + (lo - seg.vaddr) ..][0 .. hi - lo]);
    vmm.map(root, va, phys, pte, false) catch |e| {
        pmm.free(phys); // not mapped, so destroying the address space would not free it
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.AlreadyMapped => error.Overlap, // something else already lives there
        };
    };
}
