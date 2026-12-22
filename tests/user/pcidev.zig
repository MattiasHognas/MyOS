//! `/test/pcidev`: a driver that runs as a process, for QEMU's `edu`
//! device, written against the driver interface (`drivers/driver.zig`)
//! with system calls behind it (`drivers/driver_proc.zig`).
//!
//! `/test/pcidev none`: a node of a device that cannot be handed out
//! (made with `mknod`) is `ENXIO` to open; with no IOMMU that is every
//! one. Run in every suite.
//!
//! `/test/pcidev <node> [qemu-amd]`: the `userdriver` scenarios', with
//! the `edu` device behind an IOMMU (`qemu-amd`: QEMU's `amd-iommu`,
//! which tells neither a fault's address nor its kind, `qemu_amd`).
//! The driver claims the device, and a second open is `EBUSY`; what it
//! is (`INFO`) and its registers mapped: its identity, its liveness
//! register; its interrupt as events: a
//! factorial the device raises an interrupt for when done, read through
//! `wait_while`, and `poll` on the descriptor before it is read; DMA:
//! a page written to the device and read back into another, by bus
//! addresses the kernel gave, each ending in an interrupt; the IOMMU: a
//! write by the device just past its memory and a read from an address
//! it was never given, each stopped and told as a fault (where, which
//! kind), the pages it does have unchanged. Then the device given back
//! (`munmap`, `close`) and claimed by a child, which starts a DMA and is
//! killed with it running; the device claimed again after, its bus
//! mastering off as a new claim has it, and working: a factorial with
//! its interrupt. The DMA memory a process pins charged to its
//! `RLIMIT_MEMLOCK`: 8 MiB by default, more once raised (given out at
//! the high bus addresses), none at 0, and no limit with `CAP_IPC_LOCK`.
//! Then revoked: its calls `ENODEV`, its registers
//! answering no more, claimed again once they are unmapped. The
//! in-kernel case checks the device's configuration and the kernel's
//! own state are as before.
//!
//! Exits with 0, or with the number of the first failing check.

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

fn expect(ok: bool, check: u64) void {
    if (!ok) {
        lib.print("pcidev: check {d} failed\n", .{check});
        lib.exit(check);
    }
}

fn isErr(r: u64, e: u64) bool {
    return r == @as(u64, @bitCast(-@as(i64, @intCast(e))));
}

const ENXIO = 6;
const EBUSY = 16;
const ENODEV = 19;

// The edu device's registers (QEMU's `hw/misc/edu.c`).
const R_IDENT = 0x00;
const R_LIVENESS = 0x04;
const R_FACT = 0x08;
const R_STATUS = 0x20;
const R_IRQ_STATUS = 0x24;
const R_IRQ_ACK = 0x64;
const R_DMA_SRC = 0x80;
const R_DMA_DST = 0x88;
const R_DMA_COUNT = 0x90;
const R_DMA_CMD = 0x98;
/// The device's own buffer, as its DMA engine addresses it.
const EDU_BUFFER = 0x40000;
const IRQ_FACT = 0x1;
const IRQ_DMA = 0x100;

var regs: [*]volatile u32 = undefined;
/// The interrupt causes the handler has seen and acknowledged.
var seen: u32 = 0;
/// Set by `qemu-amd`, which the in-kernel case gives under QEMU's
/// AMD-Vi only (the `userdriver_amd` scenario says so through fw_cfg), for
/// two defects of QEMU's `amd-iommu` (11.1, hw/i386/amd_iommu.c): every
/// event's address is written as 0 (`amdvi_encode_event`, line 344,
/// `amdvi_setevent_bits(evt, addr, 64, 64)`, whose mask is a shift by
/// 64), and a page fault's access is put in bits 0 and 1 of its flags
/// with I set (`amdvi_page_fault`, line 355, `info |= perms`), not in
/// RW, so a write is told as a read. The kernel reads events as AMD's
/// specification has them; only these checks allow for that.
var qemu_amd = false;

fn reg(off: usize) *volatile u32 {
    return &regs[off / 4];
}

/// The interrupt's handler, called from `wait_while`: what the device
/// raised, acknowledged.
fn onIrq() callconv(.c) void {
    const status = reg(R_IRQ_STATUS).*;
    seen |= status;
    reg(R_IRQ_ACK).* = status;
}

fn hasSeen(arg: ?*anyopaque) callconv(.c) bool {
    const want: u32 = @intCast(@intFromPtr(arg));
    return seen & want == want;
}

/// Wait until the handler saw `cause`.
fn waitFor(api: *const driver.Api, cause: u32) void {
    api.wait_while(&hasSeen, @ptrFromInt(cause));
    seen &= ~cause;
}

/// A DMA of the device's: `count` bytes from `src` to `dst`, `to_ram`
/// the direction, ending with an interrupt.
fn dma(api: *const driver.Api, src: u64, dst: u64, count: u32, to_ram: bool) void {
    reg(R_DMA_SRC).* = @intCast(src);
    reg(R_DMA_DST).* = @intCast(dst);
    reg(R_DMA_COUNT).* = count;
    reg(R_DMA_CMD).* = 1 | (if (to_ram) @as(u32, 2) else 0) | 4;
    waitFor(api, IRQ_DMA);
}

fn faults() uapi.Faults {
    var f: uapi.Faults = .{};
    _ = lib.syscall(Sys.ioctl, proc.descriptor(), uapi.FAULTS, @intFromPtr(&f));
    return f;
}

fn factorial(api: *const driver.Api, n: u32) u32 {
    reg(R_STATUS).* = 0x80; // an interrupt when it is done
    reg(R_FACT).* = n;
    waitFor(api, IRQ_FACT);
    return reg(R_FACT).*;
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len < 2) lib.exit(100);
    const what = std.mem.span(args[1]);
    if (std.mem.eql(u8, what, "none")) none();
    if (std.mem.eql(u8, what, "display")) {
        if (args.len < 4) lib.exit(100);
        display(args[2], std.mem.span(args[3]));
    }
    qemu_amd = args.len > 2 and std.mem.eql(u8, std.mem.span(args[2]), "qemu-amd");
    const path = args[1];
    const api = &proc.api;
    expect(api.version == driver.VERSION, 1);

    // Claimed; nobody else may have it meanwhile.
    const d = proc.open(path) orelse lib.exit(2);
    expect(d.vendor == 0x1234 and d.device == 0x11e8, 3);
    const again = lib.syscall(Sys.open, @intFromPtr(path), 2, 0);
    expect(isErr(again, EBUSY), 4);

    // The registers: what the device is, and that it answers.
    const bar0 = api.pci_bar(d, 0);
    expect(bar0 != 0, 5);
    const at = api.map_registers(bar0, 4096);
    expect(at != 0, 6);
    regs = @ptrFromInt(at);
    expect(reg(R_IDENT).* == 0x010000ED, 7);
    reg(R_LIVENESS).* = 0x1234_5678;
    expect(reg(R_LIVENESS).* == ~@as(u32, 0x1234_5678), 8);

    // The interrupt, as an event.
    expect(api.msix_setup(d, 0, &onIrq), 9);
    var count: u64 = 0;
    expect(isErr(lib.syscall(Sys.read, proc.descriptor(), @intFromPtr(&count), 4), 22), 10); // EINVAL: less than 8 bytes
    // Not readable yet; readable once the device raised it (`poll`).
    var pfd = [1]Pollfd{.{ .fd = @intCast(proc.descriptor()), .events = 1 }};
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 0) == 0, 11);
    reg(R_STATUS).* = 0x80;
    reg(R_FACT).* = 5;
    pfd[0].revents = 0;
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 5000) == 1 and pfd[0].revents & 1 != 0, 12);
    // Read as each entry's: the one MSI's, none of a second (the device
    // has MSI, no MSI-X, so no second is given and an entry beyond the
    // last there can be is refused).
    var counts = [2]u64{ 0, 9 };
    expect(lib.syscall(Sys.read, proc.descriptor(), @intFromPtr(&counts), 16) == 16 and counts[0] >= 1 and counts[1] == 0, 37);
    onIrq();
    expect(!api.msix_setup(d, 1, &onIrq), 38);
    expect(isErr(lib.syscall(Sys.ioctl, proc.descriptor(), uapi.IRQ_ENABLE, uapi.IRQ_MSIX | uapi.IRQ_ENTRIES << 8), 22), 39);
    waitFor(api, IRQ_FACT);
    expect(reg(R_FACT).* == 120, 13);
    expect(factorial(api, 10) == 3628800, 14);

    // DMA: a page to the device and back into another.
    api.pci_bus_master(d);
    const src = api.alloc_page();
    const dst = api.alloc_page();
    expect(src != 0 and dst != 0 and src != dst, 15);
    const src_mem: [*]u8 = @ptrFromInt(api.page_address(src));
    const dst_mem: [*]u8 = @ptrFromInt(api.page_address(dst));
    for (0..4096) |i| src_mem[i] = @truncate(i *% 7 +% 3);
    expect(dst_mem[0] == 0 and dst_mem[4095] == 0, 16); // zeroed
    dma(api, src, EDU_BUFFER, 4096, false);
    dma(api, EDU_BUFFER, dst, 4096, true);
    for (0..4096) |i| expect(dst_mem[i] == @as(u8, @truncate(i *% 7 +% 3)), 17);
    expect(faults().count == 0, 18);

    // The IOMMU: a write just past its memory (the page after the
    // first, which no allocation has), and a read from an address it
    // was never given: both stopped, both told. (A unit may tell one
    // DMA as many faults: VT-d keeps one record until it is read,
    // AMD-Vi logs each access stopped.) The fault told last is the
    // claim's address and kind.
    @memset(dst_mem[0..4096], 0x5A);
    dma(api, EDU_BUFFER, src + 4096, 4096, true);
    const f1 = waitFault(1);
    expect(f1.count >= 1, 19);
    expect(addressIs(f1.address, src + 4096) and (f1.write == 1 or qemu_amd), 20);
    dma(api, 0x0F00_0000, EDU_BUFFER, 4096, false);
    const f2 = waitFault(f1.count + 1);
    expect(f2.count > f1.count and addressIs(f2.address, 0x0F00_0000) and f2.write == 0, 21);
    // What it has is as it was: the source as written, the other page
    // as last set.
    for (0..4096) |i| expect(src_mem[i] == @as(u8, @truncate(i *% 7 +% 3)) and dst_mem[i] == 0x5A, 22);

    // Given back: the mapping of its registers and the descriptor gone.
    expect(lib.munmap(at, 4096) == 0, 23);
    expect(lib.close(proc.descriptor()) == 0, 24);

    // A child claims it, starts a DMA and is killed with it running.
    var p: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&p), 0, 0) == 0, 25);
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) child(path, @intCast(p[1]));
    var byte: [1]u8 = undefined;
    expect(lib.read(@intCast(p[0]), &byte) == 1 and byte[0] == 'r', 26);
    expect(lib.syscall(Sys.kill, pid, 9, 0) == 0, 27);
    var status: u32 = 0;
    expect(lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0) == pid, 28);
    expect(status & 0x7F == 9, 29); // killed

    // Taken back: claimed again, bus mastering off, and it works.
    const d2 = proc.open(path) orelse lib.exit(30);
    var cr: uapi.ConfigRead = .{ .offset = 4, .size = 2 };
    expect(lib.syscall(Sys.ioctl, proc.descriptor(), uapi.CONFIG_READ, @intFromPtr(&cr)) == 0, 31);
    expect(cr.value & 4 == 0, 32);
    const at2 = api.map_registers(api.pci_bar(d2, 0), 4096);
    expect(at2 != 0, 33);
    regs = @ptrFromInt(at2);
    expect(api.msix_setup(d2, 0, &onIrq), 34);
    seen = 0;
    expect(factorial(api, 6) == 720, 35);
    expect(faults().count == 0, 36); // a claim's own faults only

    // Pinned memory, charged to RLIMIT_MEMLOCK (as Linux's VFIO): in a
    // child, which shares the descriptor and is charged for what it pins.
    const lpid = lib.syscall(Sys.fork, 0, 0, 0);
    if (lpid == 0) memlock();
    var lstatus: u32 = 0;
    expect(lib.syscall6(Sys.wait4, lpid, @intFromPtr(&lstatus), 0, 0, 0, 0) == lpid, 45);
    expect(lstatus == 0, 46);

    // Revoked (`myos_revoke`, as whoever handed the descriptor on would):
    // its calls are `ENODEV`, the device stops decoding its registers at
    // once, and it is claimed again only once the mapping is gone.
    const fd = proc.descriptor();
    expect(lib.syscall(Sys.myos_revoke, fd, 0, 0) == 0, 37);
    var f: uapi.Faults = .{};
    expect(isErr(lib.syscall(Sys.ioctl, fd, uapi.FAULTS, @intFromPtr(&f)), ENODEV), 38);
    expect(isErr(lib.syscall(Sys.read, fd, @intFromPtr(&count), 8), ENODEV), 39);
    pfd[0] = .{ .fd = @intCast(fd), .events = 1 };
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 0) == 1 and pfd[0].revents == 0x18, 40); // POLLHUP | POLLERR
    expect(reg(R_IDENT).* != 0x010000ED, 41); // nothing answers there now
    expect(isErr(lib.syscall(Sys.open, @intFromPtr(path), 2, 0), EBUSY), 42);
    expect(lib.munmap(at2, 4096) == 0, 43);
    const third = lib.syscall(Sys.open, @intFromPtr(path), 2, 0);
    expect(!lib.isError(third), 44);
    _ = lib.close(third);
    _ = lib.close(fd);
    lib.exit(0);
}

/// The child: the device claimed, a DMA started into its memory, then
/// it says it is ready and waits to be killed.
fn child(path: [*:0]const u8, ready: u64) noreturn {
    const api = &proc.api;
    const d = proc.open(path) orelse lib.exit(50);
    const at = api.map_registers(api.pci_bar(d, 0), 4096);
    if (at == 0) lib.exit(51);
    regs = @ptrFromInt(at);
    if (!api.msix_setup(d, 0, &onIrq)) lib.exit(52);
    api.pci_bus_master(d);
    const page = api.alloc_page();
    if (page == 0) lib.exit(53);
    reg(R_DMA_SRC).* = EDU_BUFFER;
    reg(R_DMA_DST).* = @intCast(page);
    reg(R_DMA_COUNT).* = 4096;
    reg(R_DMA_CMD).* = 1 | 2 | 4;
    _ = lib.syscall(Sys.write, ready, @intFromPtr("r"), 1);
    while (true) _ = lib.syscall(Sys.pause, 0, 0, 0);
}

/// Whether the address a fault told is `want` (or 0, `qemu-amd`).
fn addressIs(address: u64, want: u64) bool {
    return address == want or (qemu_amd and address == 0);
}

/// The claim's faults once there are `n`, waited for up to 2 s (the
/// fault's interrupt may come after the device's).
fn waitFault(n: u64) uapi.Faults {
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        const f = faults();
        if (f.count >= n) return f;
        const ts = [2]u64{ 0, 10_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
    }
    return faults();
}

/// `/test/pcidev display <node> none|busy|ok|two|held|taken`: the device
/// claimed and a display asked for it (`GPU_ATTACH`, one output, nothing
/// more). `none`: the device is no display, `ENODEV`. `busy`: the
/// firmware's card is open, `EBUSY`. `ok`: it is given one, with the
/// memory the two share (its counters at zero, its request slots within
/// it); what it says must be a display (`EINVAL` for no output, or a
/// device whose DMA does not reach a display's bus addresses), a second
/// attach of the claim is `EBUSY`, and DRM's card becomes the device's,
/// with its one connector. `two`: the same device said with two outputs
/// (after `ok` ended and the card was the firmware's again): the card
/// has two connectors. `held`: the card is kept open past the claim's
/// end, and stays the device's. `taken`: the attach goes ahead whoever
/// has the firmware's card open (the display made the kernel's own
/// driver's by the test).
fn display(path: [*:0]const u8, how: []const u8) noreturn {
    _ = proc.open(path) orelse lib.exit(80);
    const fd = proc.descriptor();
    const two = std.mem.eql(u8, how, "two");
    var a: uapi.GpuAttach = .{ .outputs = if (two) 2 else 1, .features = 0, .n_capsets = 0, .dma_bits = 64 };
    if (std.mem.eql(u8, how, "none")) {
        expect(isErr(lib.syscall(Sys.ioctl, fd, uapi.GPU_ATTACH, @intFromPtr(&a)), ENODEV), 81);
        lib.exit(0);
    }
    if (std.mem.eql(u8, how, "busy")) {
        expect(isErr(lib.syscall(Sys.ioctl, fd, uapi.GPU_ATTACH, @intFromPtr(&a)), EBUSY), 82);
        lib.exit(0);
    }
    var bad: uapi.GpuAttach = .{ .outputs = 0, .features = 0, .n_capsets = 0, .dma_bits = 64 };
    expect(isErr(lib.syscall(Sys.ioctl, fd, uapi.GPU_ATTACH, @intFromPtr(&bad)), 22), 83);
    bad = .{ .outputs = 1, .features = 0, .n_capsets = 0, .dma_bits = uapi.GPU_DMA_BITS_MIN - 1 };
    expect(isErr(lib.syscall(Sys.ioctl, fd, uapi.GPU_ATTACH, @intFromPtr(&bad)), 22), 89);
    expect(lib.syscall(Sys.ioctl, fd, uapi.GPU_ATTACH, @intFromPtr(&a)) == 0, 84);
    expect(a.size == uapi.GPU_SIZE and a.offset == uapi.GPU_OFFSET, 85);
    const at = lib.syscall6(Sys.mmap, 0, a.size, 3, 1, fd, a.offset);
    expect(!lib.isError(at), 86);
    const h: *const uapi.GpuHeader = @ptrFromInt(at);
    expect(h.cq_head == 0 and h.sq_tail == 0, 87);
    expect(isErr(lib.syscall(Sys.ioctl, fd, uapi.GPU_ATTACH, @intFromPtr(&a)), EBUSY), 88);
    // The card made of the display by the kernel's thread.
    const card = deviceCard() orelse lib.exit(90);
    expect(connectors(card) == a.outputs, 91);
    if (std.mem.eql(u8, how, "held")) {
        // The claim ends with the card open: it stays the device's.
        expect(lib.close(fd) == 0, 92);
        const ts = [2]u64{ 0, 300_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
        expect(cardIsDevice(card), 93);
        expect(connectors(card) == 1, 94);
    }
    lib.exit(0);
}

/// `drm_version` and `drm_mode_card_res` (Linux's `drm.h`, `drm_mode.h`).
const DrmVersion = extern struct { major: i32 = 0, minor: i32 = 0, patch: i32 = 0, name_len: u64 = 0, name: u64 = 0, date_len: u64 = 0, date: u64 = 0, desc_len: u64 = 0, desc: u64 = 0 };
const DrmCardRes = extern struct { ptrs: [4]u64 = @splat(0), count_fbs: u32 = 0, count_crtcs: u32 = 0, count_connectors: u32 = 0, count_encoders: u32 = 0, sizes: [4]u32 = @splat(0) };
const DRM_IOCTL_VERSION = 0xC040_6400;
const DRM_IOCTL_MODE_GETRESOURCES = 0xC040_64A0;

/// Whether the open card says it is a display's of a driver process
/// (`virtio_gpu`), not the firmware's (`simpledrm`).
fn cardIsDevice(card: u64) bool {
    var name: [32]u8 = @splat(0);
    var v: DrmVersion = .{ .name_len = name.len, .name = @intFromPtr(&name) };
    if (lib.isError(lib.syscall(Sys.ioctl, card, DRM_IOCTL_VERSION, @intFromPtr(&v)))) return false;
    return std.mem.eql(u8, name[0..@min(v.name_len, name.len)], "virtio_gpu");
}

fn connectors(card: u64) u32 {
    var r: DrmCardRes = .{};
    if (lib.isError(lib.syscall(Sys.ioctl, card, DRM_IOCTL_MODE_GETRESOURCES, @intFromPtr(&r)))) return 0;
    return r.count_connectors;
}

/// DRM's card once it is the device's, open: waited for up to 5 s
/// (`ENODEV` to open while it changes hands).
fn deviceCard() ?u64 {
    var tries: usize = 0;
    while (tries < 500) : (tries += 1) {
        const card = lib.syscall(Sys.open, @intFromPtr("/dev/dri/card0"), 2, 0);
        if (!lib.isError(card)) {
            if (cardIsDevice(card)) return card;
            _ = lib.close(card);
        }
        const ts = [2]u64{ 0, 10_000_000 };
        _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
    }
    return null;
}

const Pollfd = extern struct { fd: i32, events: i16, revents: i16 = 0 };

/// A node of a device that cannot be handed out is `ENXIO` to open.
fn none() noreturn {
    const node = "/tmp/pcidev-none";
    _ = lib.syscall(Sys.unlink, @intFromPtr(node), 0, 0);
    const dev: u64 = (uapi.MAJOR << 8) | 0xFF | (0xFF00 << 12); // minor 0xFFFF: bus 0xFF, device 31, function 7 (Linux's `new_encode_dev`)
    expect(lib.syscall(Sys.mknod, @intFromPtr(node), 0o20600, dev) == 0, 60);
    const r = lib.syscall(Sys.open, @intFromPtr(node), 2, 0);
    expect(isErr(r, ENXIO), 61);
    _ = lib.syscall(Sys.unlink, @intFromPtr(node), 0, 0);
    lib.exit(0);
}

const CAP_IPC_LOCK = 14;
const RLIMIT_MEMLOCK = 8;
const ENOMEM = 12;
const MiB = 1 << 20;

const CapHeader = extern struct { version: u32 = 0x2008_0522, pid: i32 = 0 };
const CapData = extern struct { effective: u32, permitted: u32, inheritable: u32 };

/// The caller's effective capabilities set to `effective` (permitted and
/// inheritable kept): whether it could.
fn setEffective(effective: u64) bool {
    var h: CapHeader = .{};
    var d: [2]CapData = undefined;
    if (lib.syscall(Sys.capget, @intFromPtr(&h), @intFromPtr(&d), 0) != 0) return false;
    d[0].effective = @truncate(effective);
    d[1].effective = @truncate(effective >> 32);
    return lib.syscall(Sys.capset, @intFromPtr(&h), @intFromPtr(&d), 0) == 0;
}

fn permitted() u64 {
    var h: CapHeader = .{};
    var d: [2]CapData = undefined;
    if (lib.syscall(Sys.capget, @intFromPtr(&h), @intFromPtr(&d), 0) != 0) return 0;
    return @as(u64, d[1].permitted) << 32 | d[0].permitted;
}

fn setMemlock(bytes: u64) bool {
    const r = [2]u64{ bytes, bytes };
    return lib.syscall(Sys.setrlimit, RLIMIT_MEMLOCK, @intFromPtr(&r), 0) == 0;
}

/// `DMA_ALLOC` of `size` bytes: its bus address, or the error.
fn dmaAlloc(size: u64) union(enum) { iova: u64, err: u64 } {
    var req: uapi.DmaAlloc = .{ .size = size };
    const r = lib.syscall(Sys.ioctl, proc.descriptor(), uapi.DMA_ALLOC, @intFromPtr(&req));
    if (lib.isError(r)) return .{ .err = r };
    return .{ .iova = req.iova };
}

fn refused(r: anytype) bool {
    return switch (r) {
        .err => |e| isErr(e, ENOMEM),
        .iova => false,
    };
}

/// The child of the limit's checks: without `CAP_IPC_LOCK` the default
/// 8 MiB is all it may pin (the first 8 MiB at the low bus addresses);
/// a raised limit lets it pin more, given out at the high ones; a limit
/// of 0 nothing; with `CAP_IPC_LOCK` no limit holds.
fn memlock() noreturn {
    const all = permitted();
    if (!setEffective(all & ~(@as(u64, 1) << CAP_IPC_LOCK))) lib.exit(70);
    if (!refused(dmaAlloc(9 * MiB))) lib.exit(71);
    const low = dmaAlloc(4 * MiB);
    if (low != .iova or low.iova >= uapi.DMA_HIGH_BASE) lib.exit(72);
    if (!refused(dmaAlloc(5 * MiB))) lib.exit(73);
    if (!setMemlock(16 * MiB)) lib.exit(74);
    const high = dmaAlloc(9 * MiB);
    if (high != .iova or high.iova < uapi.DMA_HIGH_BASE) lib.exit(75);
    if (!refused(dmaAlloc(4 * MiB))) lib.exit(76);
    if (!setMemlock(0) or !refused(dmaAlloc(4096))) lib.exit(77);
    if (!setEffective(all)) lib.exit(78);
    const free = dmaAlloc(4 * MiB);
    if (free != .iova) lib.exit(79);
    lib.exit(0);
}
