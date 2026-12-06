//! Loading a driver that is a binary of its own.
//!
//! A driver built as a position-independent ELF (`ET_DYN`) is read from the
//! initrd before the root is mounted, checked against the driver interface
//! it was written for, mapped into a window of the kernel half of its own
//! under the same W^X rules as the kernel image, relocated, and handed back
//! as an entry point and the match the PCI core binds it by.
//!
//! Nothing is resolved by name: the entry point is the image's own, and the
//! descriptor in `.myos_driver` (`driver.Descriptor`) says what the driver
//! is, the interface version it was written for, and the devices it matches.
//! An image or a version that does not fit is refused here, with a log line.

const std = @import("std");
const elf_image = @import("elf_image.zig");
const elf_reloc = @import("elf_reloc.zig");
const driver = @import("../drivers/driver.zig");
const tarfs = @import("fs/tarfs.zig");
const vmm = @import("../arch/x86_64/vmm.zig");
const pmm = @import("pmm.zig");

const log = std.log.scoped(.driver_load);

/// The window loaded drivers are mapped into: a stretch of the kernel half
/// between the heap's 1 GiB and the MMIO window, clear of both, with room
/// for a machine's worth of drivers.
const WINDOW_BASE: u64 = 0xFFFF_9800_0000_0000;
/// How much of that window loaded drivers may take.
const WINDOW_SIZE: u64 = 256 * 1024 * 1024;

/// What a loaded image must fit within: the driver window.
const limits: elf_image.Limits = .{
    .min_addr = WINDOW_BASE,
    .max_addr = WINDOW_BASE + WINDOW_SIZE,
    .max_bytes = WINDOW_SIZE,
};

/// The section a driver's descriptor lives in.
const DESCRIPTOR_SECTION = ".myos_driver";

/// Ways `load` can refuse a driver.
pub const Error = error{
    /// The initrd has no such file.
    NotFound,
    /// No descriptor, or one that is not a driver's: wrong magic, or too
    /// short to hold one.
    BadDescriptor,
    /// The driver was written for a different interface version.
    BadVersion,
    /// The image is not one that can be loaded.
    BadImage,
    /// No physical page or page table for it.
    OutOfMemory,
    /// It does not fit the driver window, or the window is taken.
    OutOfSpace,
    /// Its relocations are not ones the loader applies.
    BadRelocation,
};

/// The entry point of a loaded driver, as the image exports it.
pub const Entry = *const fn (api: *const driver.Api, d: driver.Device, boot: driver.Boot) callconv(.c) void;

/// A loaded driver: the entry point to bring the card up, and the match the
/// PCI core binds it by.
pub const Loaded = struct {
    entry: Entry,
    match: driver.Match,
};

/// Read the driver at `path` from the initrd `tar`, check it, map it and
/// relocate it, and return what to call and bind. The image's bytes are
/// served from the initrd, which stays; nothing is copied out of it but the
/// segments, into the driver window.
pub fn load(tar: []const u8, path: []const u8) Error!Loaded {
    const fs = tarfs.use(tar);
    const node = fs.lookup(fs.ctx, path) orelse return error.NotFound;
    const binary: []const u8 = @as([*]const u8, @ptrFromInt(node.ctx))[0..node.size];

    // The descriptor, before anything is mapped: what the driver is, the
    // interface version it was written for, and what it matches.
    const sec = elf_image.findSection(binary, DESCRIPTOR_SECTION) orelse return error.BadDescriptor;
    const dsize: usize = @sizeOf(driver.Descriptor);
    if (sec.size < dsize or sec.offset > binary.len or binary.len - sec.offset < dsize) return error.BadDescriptor;
    const desc: *const driver.Descriptor = @ptrCast(@alignCast(binary[@intCast(sec.offset)..][0..dsize]));
    if (desc.magic != driver.DESCRIPTOR_MAGIC) return error.BadDescriptor;
    if (desc.version != driver.VERSION) {
        log.err("{s}: written for interface version {d}, the kernel runs {d}: not loading it", .{ path, desc.version, driver.VERSION });
        return error.BadVersion;
    }

    const img = elf_image.parse(binary, limits) catch |e| {
        log.err("{s}: not a loadable image: {s}", .{ path, @errorName(e) });
        return error.BadImage;
    };
    if (!img.fitsAt(WINDOW_BASE, limits)) {
        log.err("{s}: does not fit the driver window", .{path});
        return error.OutOfSpace;
    }

    // Map every segment into the window and copy its bytes in.
    var it = img.segments();
    while (it.next()) |seg| {
        mapSegment(binary, seg) catch |e| {
            log.err("{s}: cannot map: {s}", .{ path, @errorName(e) });
            return e;
        };
    }

    // Fix up the absolute addresses the image holds in its data.
    const base: []u8 = @as([*]u8, @ptrFromInt(WINDOW_BASE))[0..@intCast(img.highest)];
    elf_reloc.apply(binary, base) catch |e| {
        log.err("{s}: cannot relocate: {s}", .{ path, @errorName(e) });
        return error.BadRelocation;
    };

    log.info("loaded {s}", .{path});
    return .{
        .entry = @ptrFromInt(WINDOW_BASE + img.entry),
        .match = matchOf(desc),
    };
}

/// The match a descriptor declares, for the PCI core to bind by. The device
/// ids are the descriptor's own, in the initrd, which stays.
fn matchOf(desc: *const driver.Descriptor) driver.Match {
    return switch (desc.kind) {
        .ids => .{ .ids = .{ .vendor = desc.vendor, .ids = desc.ids[0..desc.n_ids] } },
        .class => .{ .class = .{ .class = desc.class, .subclass = desc.subclass, .progif = desc.progif } },
    };
}

/// Map one segment of the image into the driver window and copy its bytes
/// in: each page is a fresh physical page, mapped with the segment's own
/// permissions -- readable and executable for code, readable for constants,
/// readable and writable for data, never both at once -- and filled from the
/// image through the direct map, which can write a page the kernel-half
/// mapping will not.
fn mapSegment(binary: []const u8, seg: elf_image.Segment) Error!void {
    const flags: u64 = if (seg.executable) 0 else if (seg.writable) vmm.WRITABLE | vmm.NX else vmm.NX;
    var v = seg.start();
    const end = seg.end();
    while (v < end) : (v += pmm.PAGE_SIZE) {
        const phys = pmm.alloc() orelse return error.OutOfMemory;
        vmm.map(vmm.kernel_root, WINDOW_BASE + v, phys, flags, false) catch |e| {
            pmm.free(phys);
            return if (e == error.AlreadyMapped) error.OutOfSpace else error.OutOfMemory;
        };
        const dest = pmm.physToVirt(phys);
        @memset(dest[0..pmm.PAGE_SIZE], 0);
        // The part of this page the segment's file data covers; the rest
        // (before the segment's first byte, or past its file data into its
        // zero-filled tail) stays zero.
        const data_start = @max(v, seg.vaddr);
        const data_end = @min(v + pmm.PAGE_SIZE, seg.vaddr + seg.filesz);
        if (data_start < data_end) {
            const file_off = seg.file_off + (data_start - seg.vaddr);
            const n: usize = @intCast(data_end - data_start);
            @memcpy(dest[@intCast(data_start - v)..][0..n], binary[@intCast(file_off)..][0..n]);
        }
    }
}
