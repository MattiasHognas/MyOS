//! `/test/nodedrv <node>`: a driver that runs as a process and serves a
//! device node of its own (`/dev/edunode`), whose `ioctl`s the kernel
//! does not know and forwards to it (`kernel/pcnode.zig`): QEMU's `edu`
//! device behind an IOMMU (the `userdriver` scenarios), driven through
//! the driver interface (`drivers/driver.zig`) with system calls behind
//! it (`drivers/driver_proc.zig`), the node's calls made directly.
//!
//! Its `ioctl`s (`/test/nodeuse` makes them), each through the device:
//!
//! - `FACT` (`_IOWR`, a `u32`): its factorial, by the device.
//! - `ECHO` (`_IOWR`, 64 bytes): the bytes through the device's buffer
//!   and back by its DMA, each one more.
//! - `REVERSE` (`_IOWR`, a `Reverse`): pointers in the argument. The first
//!   answer asks for `len` bytes at `src` (`NODE_RETRY`); the second puts
//!   them through the device, and gives them back reversed at `dst`, with
//!   `done` set to `len` and `len` as the result.
//! - `STATS` (`_IOR`): the opens it said yes to, and the releases told.
//! - `HOLD` (`_IO`): taken and never answered (a driver that dies, or is
//!   stuck, with a call).
//! - `STRAY` (`_IOW`, a bus address): the device's buffer written there
//!   by its DMA, which was never given that address: 1 if the IOMMU
//!   stopped it (a fault told for the device), 0 if not.
//! - any other: `ENOTTY`.
//!
//! An `open` for writing only is refused with `EACCES`. Runs until it is
//! killed; ends with the number of a failing check before it serves.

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

pub const NAME = "edunode";

// The node's `ioctl`s: Linux's encoding, a type byte of their own.
const T: u32 = 0xED;
fn ioc(dir: u32, nr: u32, size: u32) u32 {
    return (dir << 30) | (size << 16) | (T << 8) | nr;
}
pub const Reverse = extern struct { src: u64, len: u64, dst: u64, done: u64 = 0 };
pub const Stats = extern struct { opens: u64 = 0, releases: u64 = 0 };
pub const FACT = ioc(3, 1, 4);
pub const ECHO = ioc(3, 2, 64);
pub const REVERSE = ioc(3, 3, @sizeOf(Reverse));
pub const STATS = ioc(2, 4, @sizeOf(Stats));
pub const HOLD = ioc(0, 5, 0);
pub const STRAY = ioc(1, 6, 8);

const EIO = 5;
const EACCES = 13;
const EINVAL = 22;
const ENOTTY = 25;

// The edu device's registers (QEMU's `hw/misc/edu.c`).
const R_IDENT = 0x00;
const R_FACT = 0x08;
const R_STATUS = 0x20;
const R_IRQ_STATUS = 0x24;
const R_IRQ_ACK = 0x64;
const R_DMA_SRC = 0x80;
const R_DMA_DST = 0x88;
const R_DMA_COUNT = 0x90;
const R_DMA_CMD = 0x98;
const EDU_BUFFER = 0x40000;
const IRQ_FACT = 0x1;
const IRQ_DMA = 0x100;

var api: *const driver.Api = undefined;
var regs: [*]volatile u32 = undefined;
var seen: u32 = 0;
/// A page of the driver's own the data goes through, its bus address and
/// its address here.
var staging: u64 = 0;
var staging_mem: [*]u8 = undefined;
/// The memory shared with the kernel.
var shared: [*]u8 = undefined;
var stats: Stats = .{};

fn reg(off: usize) *volatile u32 {
    return &regs[off / 4];
}

fn check(ok: bool, n: u8) void {
    if (!ok) {
        lib.print("nodedrv: check {d} failed\n", .{n});
        lib.exit(n);
    }
}

fn onIrq() callconv(.c) void {
    const status = reg(R_IRQ_STATUS).*;
    seen |= status;
    reg(R_IRQ_ACK).* = status;
}

fn hasSeen(arg: ?*anyopaque) callconv(.c) bool {
    const want: u32 = @intCast(@intFromPtr(arg));
    return seen & want == want;
}

fn waitFor(cause: u32) void {
    api.wait_while(&hasSeen, @ptrFromInt(cause));
    seen &= ~cause;
}

/// A DMA of the device's, waited for: `count` bytes from `src` to `dst`,
/// into memory if `to_ram`.
fn dma(src: u64, dst: u64, count: u32, to_ram: bool) void {
    reg(R_DMA_SRC).* = @intCast(src);
    reg(R_DMA_DST).* = @intCast(dst);
    reg(R_DMA_COUNT).* = count;
    reg(R_DMA_CMD).* = 1 | (if (to_ram) @as(u32, 2) else 0) | 4;
    waitFor(IRQ_DMA);
}

/// `len` bytes through the device: from the staging page to its buffer
/// and back into the staging page at 2048.
fn throughDevice(len: u32) void {
    dma(staging, EDU_BUFFER, len, false);
    dma(EDU_BUFFER, staging + 2048, len, true);
}

fn faults() u64 {
    var f: uapi.Faults = .{};
    _ = lib.syscall(Sys.ioctl, proc.descriptor(), uapi.FAULTS, @intFromPtr(&f));
    return f.count;
}

/// Whether the claim has more than `before` faults, waited for up to 2 s.
fn faultedPast(before: u64) bool {
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        if (faults() > before) return true;
        const ts = [2]u64{ 0, 10_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
    }
    return false;
}

fn header() *uapi.NodeHeader {
    return @ptrCast(@alignCast(shared));
}

/// The releases the kernel has told, counted.
fn takeReleases(h: *uapi.NodeHeader) void {
    while (@atomicLoad(u32, &h.rel_head, .acquire) != h.rel_tail) {
        stats.releases += 1;
        @atomicStore(u32, &h.rel_tail, h.rel_tail +% 1, .release);
    }
}

fn request(i: u32) *uapi.NodeRequest {
    return @ptrCast(@alignCast(shared + uapi.nodeSlot(i)));
}

fn data(i: u32) [*]u8 {
    return shared + uapi.nodeData(i);
}

fn hasWork(_: ?*anyopaque) callconv(.c) bool {
    const h = header();
    return @atomicLoad(u32, &h.sq_head, .acquire) != h.sq_tail or
        @atomicLoad(u32, &h.rel_head, .acquire) != h.rel_tail;
}

/// The answer to the request `tag` put in, the kernel told.
fn answer(tag: u32, how: u32, result: i64) void {
    const q = request(tag & 0xFFFF);
    q.answer = how;
    q.result = result;
    const h = header();
    @atomicStore(u32, &h.cq[h.cq_head % uapi.NODE_SLOTS], tag, .monotonic);
    @atomicStore(u32, &h.cq_head, h.cq_head +% 1, .release);
    _ = lib.syscall(Sys.ioctl, proc.descriptor(), uapi.NODE_KICK, 0);
}

fn errno(e: u64) i64 {
    return -@as(i64, @intCast(e));
}

fn handle(tag: u32) void {
    const i = tag & 0xFFFF;
    const q = request(i);
    const d = data(i);
    q.n_ranges = 0;
    if (q.op == uapi.NODE_OPEN) {
        if (q.flags & 3 == 1) return answer(tag, uapi.NODE_DONE, errno(EACCES)); // O_WRONLY
        stats.opens += 1;
        return answer(tag, uapi.NODE_DONE, 0);
    }
    switch (q.cmd) {
        FACT => {
            const v = std.mem.bytesAsValue(u32, d[0..4]);
            reg(R_STATUS).* = 0x80;
            reg(R_FACT).* = v.*;
            waitFor(IRQ_FACT);
            v.* = reg(R_FACT).*;
            answer(tag, uapi.NODE_DONE, 0);
        },
        ECHO => {
            @memcpy(staging_mem[0..64], d[0..64]);
            throughDevice(64);
            for (d[0..64], staging_mem[2048..][0..64]) |*o, b| o.* = b +% 1;
            answer(tag, uapi.NODE_DONE, 0);
        },
        REVERSE => {
            const r = std.mem.bytesAsValue(Reverse, d[0..@sizeOf(Reverse)]);
            if (r.len > 2048) return answer(tag, uapi.NODE_DONE, errno(EINVAL));
            const len: u32 = @intCast(r.len);
            if (q.round == 0) {
                q.ranges[0] = .{ .address = r.src, .len = len };
                q.n_ranges = 1;
                return answer(tag, uapi.NODE_RETRY, 0);
            }
            var at: [1]u64 = undefined;
            const ranges = [1]uapi.NodeRange{.{ .address = r.src, .len = len }};
            if (uapi.nodeLayout(@sizeOf(Reverse), &ranges, &at) != q.in_len) return answer(tag, uapi.NODE_DONE, errno(EIO));
            @memcpy(staging_mem[0..len], d[at[0]..][0..len]);
            throughDevice(len);
            for (0..len) |k| d[at[0] + k] = staging_mem[2048 + len - 1 - k];
            r.done = len;
            q.ranges[0] = .{ .address = r.dst, .len = len };
            q.n_ranges = 1;
            answer(tag, uapi.NODE_DONE, len);
        },
        STATS => {
            @memcpy(d[0..@sizeOf(Stats)], std.mem.asBytes(&stats));
            answer(tag, uapi.NODE_DONE, 0);
        },
        HOLD => {}, // never answered
        STRAY => {
            const to = std.mem.bytesAsValue(u64, d[0..8]).*;
            @memset(staging_mem[0..4096], 0xEE);
            dma(staging, EDU_BUFFER, 4096, false);
            const before = faults();
            dma(EDU_BUFFER, to, 4096, true);
            answer(tag, uapi.NODE_DONE, @intFromBool(faultedPast(before)));
        },
        else => answer(tag, uapi.NODE_DONE, errno(ENOTTY)),
    }
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len < 2) lib.exit(100);
    api = &proc.api;
    proc.name = "nodedrv";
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

    // A name that is no name, refused; then the node.
    var bad: uapi.NodeAttach = .{ .name = @splat(0) };
    @memcpy(bad.name[0..4], "a/..");
    check(lib.syscall(Sys.ioctl, proc.descriptor(), uapi.NODE_ATTACH, @intFromPtr(&bad)) == @as(u64, @bitCast(errno(EINVAL))), 8);
    var na: uapi.NodeAttach = .{ .name = @splat(0) };
    @memcpy(na.name[0..NAME.len], NAME);
    check(lib.syscall(Sys.ioctl, proc.descriptor(), uapi.NODE_ATTACH, @intFromPtr(&na)) == 0, 9);
    check(na.size == uapi.NODE_SIZE and na.offset == uapi.NODE_OFFSET, 10);
    const m = lib.syscall6(Sys.mmap, 0, na.size, 3, 1, proc.descriptor(), na.offset); // read, write; shared
    check(!lib.isError(m), 11);
    shared = @ptrFromInt(m);

    while (true) {
        api.wait_while(&hasWork, null);
        const h = header();
        takeReleases(h);
        while (@atomicLoad(u32, &h.sq_head, .acquire) != h.sq_tail) {
            // Releases first, before each request: one told before a
            // request is counted before the request is answered, also
            // when it came while this loop ran.
            takeReleases(h);
            const tag = h.sq[h.sq_tail % uapi.NODE_SLOTS];
            @atomicStore(u32, &h.sq_tail, h.sq_tail +% 1, .release);
            handle(tag);
        }
    }
}
