//! `/test/blockdrv <node> <mode> [fresh]`: a disk's driver that runs as
//! a process, without a disk: the kernel's side of a disk whose driver
//! is a process (`kernel/pcblock.zig`) tested with QEMU's `edu` device
//! behind an IOMMU (the `userdriver` scenarios). Written against the
//! driver interface (`drivers/driver.zig`, its disks) with system calls
//! behind it (`drivers/driver_proc.zig`), as a disk's driver is.
//!
//! The disk is 4096 blocks of 512 bytes kept in `/tmp/blockdrv.img`, so
//! it outlives a driver that is killed (`fresh`: emptied first). Its
//! data moves by the device's DMA through the bus addresses each
//! request has: a page from the request's addresses to the device's
//! buffer and from there to a page of the driver's own, or back (QEMU
//! runs each DMA 100 ms after it is asked for). The modes:
//!
//! - `serve`: every request served.
//! - `nodata`: every request ended at once, nothing moved (for many
//!   requests, where the data is not what is tested).
//! - `hold-<n>`: the first `n` requests served, every one after them
//!   taken and never ended (a driver that dies, or is stuck, with them).
//! - `stray`: the first write's pages written by the device (they are
//!   only readable to it) and the page after them read (not mapped):
//!   both stopped and told as faults; then served, and its pages read
//!   again once it has ended (unmapped): stopped too. Ends with 0, or
//!   the failing check's number.
//! - `badtags`: two requests taken; ends with tags of no request it has
//!   (a slot there is not, an old generation, a slot not in flight), the
//!   first's end twice, the second's with a status that cannot be, and a
//!   counter that cannot be: each `BLOCK_KICK` that has one is `EINVAL`.
//!   Ends with 0, or the failing check's number.
//! - `geometry`: attaches saying another disk (one block more): refused.
//!   Ends with 0 if it was.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib;
}
const Sys = lib.Sys;
const proc = @import("driver_proc");
const driver = proc.driver;
const uapi = proc.uapi;

pub const BLOCK_SIZE = 512;
pub const BLOCKS = 4096;
/// A request's most blocks: 32 KiB, so the kernel cuts a larger one.
pub const MAX_BLOCKS = 64;
const STORE = "/tmp/blockdrv.img";
const EINVAL = 22;

// The edu device's registers (QEMU's `hw/misc/edu.c`).
const R_IDENT = 0x00;
const R_IRQ_STATUS = 0x24;
const R_IRQ_ACK = 0x64;
const R_DMA_SRC = 0x80;
const R_DMA_DST = 0x88;
const R_DMA_COUNT = 0x90;
const R_DMA_CMD = 0x98;
const EDU_BUFFER = 0x40000;
const IRQ_DMA = 0x100;

var regs: [*]volatile u32 = undefined;
var seen: u32 = 0;
var api: *const driver.Api = undefined;
var store: u64 = 0;
/// A page of the driver's own the data goes through, its bus address
/// and its address here.
var staging: u64 = 0;
var staging_mem: [*]u8 = undefined;

/// Requests taken and not yet handled.
var queue: [uapi.BLOCK_SLOTS]driver.BlockRequest = undefined;
var q_first: usize = 0;
var q_len: usize = 0;

fn reg(off: usize) *volatile u32 {
    return &regs[off / 4];
}

fn check(ok: bool, n: u8) void {
    if (!ok) {
        lib.print("blockdrv: check {d} failed\n", .{n});
        lib.exit(n);
    }
}

fn onIrq() callconv(.c) void {
    const status = reg(R_IRQ_STATUS).*;
    seen |= status;
    reg(R_IRQ_ACK).* = status;
}

fn dmaDone(_: ?*anyopaque) callconv(.c) bool {
    return seen & IRQ_DMA != 0;
}

/// A DMA of the device's, waited for: `count` bytes from `src` to `dst`,
/// into memory if `to_ram`.
fn dma(src: u64, dst: u64, count: u32, to_ram: bool) void {
    seen &= ~@as(u32, IRQ_DMA);
    reg(R_DMA_SRC).* = @intCast(src);
    reg(R_DMA_DST).* = @intCast(dst);
    reg(R_DMA_COUNT).* = count;
    reg(R_DMA_CMD).* = 1 | (if (to_ram) @as(u32, 2) else 0) | 4;
    api.wait_while(&dmaDone, null);
}

fn submit(req: *const driver.BlockRequest) callconv(.c) bool {
    if (q_len == queue.len) return false;
    queue[(q_first + q_len) % queue.len] = req.*;
    q_len += 1;
    return true;
}

fn hasAtLeast(arg: ?*anyopaque) callconv(.c) bool {
    return q_len >= @intFromPtr(arg);
}

fn next() driver.BlockRequest {
    api.wait_while(&hasAtLeast, @ptrFromInt(1));
    const r = queue[q_first];
    q_first = (q_first + 1) % queue.len;
    q_len -= 1;
    return r;
}

/// A request served: its data moved page by page through the device.
fn serve(r: *const driver.BlockRequest) u16 {
    switch (r.op) {
        .flush => return uapi.BLOCK_OK,
        .read, .write, .write_fua => {},
        _ => return uapi.BLOCK_IO,
    }
    if (r.lba > BLOCKS or r.count > BLOCKS - r.lba or r.bytes != r.count * BLOCK_SIZE) return uapi.BLOCK_OUT_OF_RANGE;
    var off: u32 = 0;
    while (off < r.bytes) : (off += 4096) {
        const n = @min(4096, r.bytes - off);
        const at = r.lba * BLOCK_SIZE + off;
        if (r.op == .read) {
            @memset(staging_mem[0..4096], 0);
            _ = lib.syscall6(Sys.pread64, store, @intFromPtr(staging_mem), n, at, 0, 0);
            dma(staging, EDU_BUFFER, n, false);
            dma(EDU_BUFFER, r.iova + off, n, true);
        } else {
            dma(r.iova + off, EDU_BUFFER, n, false);
            dma(EDU_BUFFER, staging, n, true);
            if (lib.syscall6(Sys.pwrite64, store, @intFromPtr(staging_mem), n, at, 0, 0) != n) return uapi.BLOCK_IO;
        }
    }
    return uapi.BLOCK_OK;
}

fn faults() u64 {
    var f: uapi.Faults = .{};
    _ = lib.syscall(Sys.ioctl, proc.descriptor(), uapi.FAULTS, @intFromPtr(&f));
    return f.count;
}

/// Whether the claim has more than `before` faults, waited for up to 2 s
/// (the fault's interrupt may come after the device's).
fn faultedPast(before: u64) bool {
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        if (faults() > before) return true;
        const ts = [2]u64{ 0, 10_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
    }
    return false;
}

fn isErr(r: u64, e: u64) bool {
    return r == @as(u64, @bitCast(-@as(i64, @intCast(e))));
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len < 3) lib.exit(100);
    const mode = std.mem.span(args[2]);
    const fresh = args.len > 3 and std.mem.eql(u8, std.mem.span(args[3]), "fresh");
    api = &proc.api;
    proc.name = "blockdrv";
    check(api.version == driver.VERSION, 1);
    const d = proc.openWaiting(args[1], 300) orelse lib.exit(2);
    check(d.vendor == 0x1234 and d.device == 0x11e8, 3);
    const at = api.map_registers(api.pci_bar(d, 0), 4096);
    check(at != 0, 4);
    regs = @ptrFromInt(at);
    check(reg(R_IDENT).* == 0x010000ED, 5);
    check(api.msix_setup(d, 0, &onIrq), 6);
    api.pci_bus_master(d);
    staging = api.alloc_page();
    check(staging != 0, 7);
    staging_mem = @ptrFromInt(api.page_address(staging));
    // O_RDWR | O_CREAT, and O_TRUNC when fresh.
    const flags: u64 = 2 | 0o100 | (if (fresh) @as(u64, 0o1000) else 0);
    store = lib.syscall(Sys.open, @intFromPtr(STORE), flags, 0o600);
    check(!lib.isError(store), 8);

    var desc: driver.BlockDescription = .{ .block_size = BLOCK_SIZE, .max_blocks = MAX_BLOCKS, .blocks = BLOCKS };
    @memcpy(desc.model[0..14], "MyOS fake disk");
    if (std.mem.eql(u8, mode, "geometry")) {
        desc.blocks += 1;
        lib.exit(if (api.block_register(&desc, &submit) == null) 0 else 9);
    }
    const disk = api.block_register(&desc, &submit);
    check(disk != null, 10);
    api.block_ready(disk);

    if (std.mem.eql(u8, mode, "badtags")) badTags(disk);
    if (std.mem.eql(u8, mode, "stray")) stray(disk);
    const nodata = std.mem.eql(u8, mode, "nodata");
    const hold: ?u64 = if (std.mem.startsWith(u8, mode, "hold-")) std.fmt.parseInt(u64, mode[5..], 10) catch lib.exit(11) else null;
    var served: u64 = 0;
    while (true) {
        const r = next();
        if (hold) |n| if (served >= n) continue; // taken, never ended
        const status = if (nodata) uapi.BLOCK_OK else serve(&r);
        api.block_complete(disk, r.tag, status);
        served += 1;
    }
}

/// Ends that name no request the driver has, each refused.
fn badTags(disk: ?*anyopaque) noreturn {
    api.wait_while(&hasAtLeast, @ptrFromInt(2));
    const first = queue[q_first];
    const second = queue[(q_first + 1) % queue.len];
    const t = first.tag;
    const slot = uapi.blockTagSlot(t);
    const gen = uapi.blockTagGeneration(t);
    const wrong = [_]u32{
        uapi.blockTag(300, gen), // a slot there is not
        uapi.blockTag(slot, gen +% 1), // another generation
        uapi.blockTag(@intCast((@as(u32, slot) + 100) % uapi.BLOCK_SLOTS), 0), // a slot not in flight
    };
    for (wrong, 20..) |w, n| {
        api.block_complete(disk, w, uapi.BLOCK_OK);
        check(isErr(proc.tellEnded(), EINVAL), @intCast(n));
    }
    // The right one, once.
    api.block_complete(disk, t, uapi.BLOCK_OK);
    check(proc.tellEnded() == 0, 23);
    api.block_complete(disk, t, uapi.BLOCK_OK);
    check(isErr(proc.tellEnded(), EINVAL), 24);
    // A status that cannot be: the request ends (as an I/O error), the
    // call refused.
    api.block_complete(disk, second.tag, 0x77);
    check(isErr(proc.tellEnded(), EINVAL), 25);
    // A counter more than the ring holds ahead of the kernel's.
    const h = proc.blockHeader();
    const head = @atomicLoad(u32, &h.cq_head, .monotonic);
    @atomicStore(u32, &h.cq_head, head +% 1000, .release);
    check(isErr(lib.syscall(Sys.ioctl, proc.descriptor(), uapi.BLOCK_KICK, 0), EINVAL), 26);
    @atomicStore(u32, &h.cq_head, head, .release);
    check(lib.syscall(Sys.ioctl, proc.descriptor(), uapi.BLOCK_KICK, 0) == 0, 27);
    lib.exit(0);
}

/// DMA outside what the first write may be reached at, each stopped.
fn stray(disk: ?*anyopaque) noreturn {
    const r = next();
    check(r.op == .write and r.bytes == 4096, 30);
    // The device's buffer filled with what is not the data.
    @memset(staging_mem[0..4096], 0xEE);
    dma(staging, EDU_BUFFER, 4096, false);
    // Written into the request's page: it is only readable to the device.
    const f0 = faults();
    dma(EDU_BUFFER, r.iova, 4096, true);
    check(faultedPast(f0), 31);
    // Read from the page after its last: nothing is mapped there.
    const f1 = faults();
    dma(r.iova + 4096, EDU_BUFFER, 4096, false);
    check(faultedPast(f1), 32);
    // Served as it is, and ended: its page is unmapped by then.
    check(serve(&r) == uapi.BLOCK_OK, 33);
    api.block_complete(disk, r.tag, uapi.BLOCK_OK);
    check(proc.tellEnded() == 0, 34);
    const f2 = faults();
    dma(r.iova, EDU_BUFFER, 4096, false);
    check(faultedPast(f2), 35);
    lib.exit(0);
}
