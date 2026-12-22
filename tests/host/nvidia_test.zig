//! The NVIDIA GB20x driver (`src/drivers/nvidia_driver.zig`) against the
//! card's model (`nvidia_model.zig`): the boot write by write as nova-core
//! and nouveau make it, the firmware files parsed (made here, and the
//! real pinned files when `firmware/` has them), the rings and their RPC
//! framing, the bounded waits where the card never answers, the chips
//! and setups refused, and the write path's list: random writes over
//! the ranges that outlive a reset and over all of BAR 0, none of which
//! reaches the card, and no FSP message but the Chain of Trust.

const std = @import("std");
const nv = @import("nvidia");
const model = @import("nvidia_model.zig");
const regs = nv.regs;
const io = nv.io;
const gsp = nv.gsp;
const fw = nv.fw;
const fsp = nv.fsp;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

const Model = model.Model;
pub const Drv = nv.Driver(Model);
const IoM = io.Io(Model);

// Firmware files of the real files' shape, made here.

pub const Made = struct {
    fmc: []u8,
    bootloader: []u8,
    gsp: []u8,
    fmc_image: []const u8,

    pub fn files(m: *const Made) nv.Files {
        return .{ .fmc = m.fmc, .bootloader = m.bootloader, .gsp = m.gsp };
    }
    pub fn deinit(m: *Made) void {
        gpa.free(m.fmc);
        gpa.free(m.bootloader);
        gpa.free(m.gsp);
    }
};

const FMC_HEADER = [_]u8{
    0x7f, 'E', 'L', 'F', 1, 1, 1, 0, 0,  0, 0, 0, 0, 0, 0,  0,
    0,    0,   0,   0,   1, 0, 0, 0, 0,  0, 0, 0, 0, 0, 0,  0,
    52,   0,   0,   0,   0, 0, 0, 0, 52, 0, 0, 0, 0, 0, 40, 0,
    6,    0,   1,   0,
};

fn put32(b: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, b[off..][0..4], v, .little);
}
fn put64(b: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, b[off..][0..8], v, .little);
}
fn put16(b: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, b[off..][0..2], v, .little);
}

/// An FMC file: the four sections, each with its CRC, the image signed
/// with a key made from `seed`.
fn makeFmc(image_len: usize, seed: u8) ![]u8 {
    const E = std.crypto.sign.ecdsa.EcdsaP384Sha384;
    var s: [E.KeyPair.seed_length]u8 = @splat(seed);
    s[0] = 1;
    const kp = try E.KeyPair.generateDeterministic(s);
    const names = "\x00hash\x00signature\x00publickey\x00image\x00";
    const first: usize = 52 + 6 * 40;
    const total = first + names.len + 48 + 96 + 97 + image_len;
    const f = try gpa.alloc(u8, total);
    @memset(f, 0);
    @memcpy(f[0..52], &FMC_HEADER);
    var at = first;
    const image = f[total - image_len ..];
    for (image, 0..) |*b, i| b.* = @truncate(i *% 31 +% seed);
    var hash: [48]u8 = undefined;
    std.crypto.hash.sha2.Sha384.hash(image, &hash, .{});
    const sig = (try kp.sign(image, null)).toBytes();
    const pk = kp.public_key.toUncompressedSec1();
    const parts = [_]struct { name: u32, bytes: []const u8 }{
        .{ .name = 0, .bytes = names },
        .{ .name = 1, .bytes = &hash },
        .{ .name = 6, .bytes = &sig },
        .{ .name = 16, .bytes = &pk },
    };
    for (parts, 1..) |p, i| {
        const sh = 52 + i * 40;
        @memcpy(f[at..][0..p.bytes.len], p.bytes);
        put32(f, sh, p.name);
        put32(f, sh + 4, if (i == 1) 3 else 1);
        put32(f, sh + 8, if (i == 1) 0x20 else 0xfff0_0102);
        put32(f, sh + 16, @intCast(at));
        put32(f, sh + 20, @intCast(p.bytes.len));
        put32(f, sh + 28, std.hash.Crc32.hash(p.bytes));
        at += p.bytes.len;
    }
    const sh = 52 + 5 * 40;
    put32(f, sh, 26);
    put32(f, sh + 4, 1);
    put32(f, sh + 8, 0xfff0_0102);
    put32(f, sh + 16, @intCast(at));
    put32(f, sh + 20, @intCast(image_len));
    put32(f, sh + 28, std.hash.Crc32.hash(image));
    return f;
}

const APP_VERSION: u32 = 0x5701_4400;

fn makeBootloader(data_len: usize) ![]u8 {
    const f = try gpa.alloc(u8, 0x6c + data_len);
    @memset(f, 0);
    put32(f, 0, 0x10de);
    put32(f, 4, 1);
    put32(f, 8, @intCast(f.len));
    put32(f, 12, 0x18);
    put32(f, 16, 0x6c);
    put32(f, 20, @intCast(data_len));
    put32(f, 0x18 + 28, APP_VERSION);
    put32(f, 0x18 + 32, 0);
    put32(f, 0x18 + 40, 0x100);
    put32(f, 0x18 + 48, 0x200);
    for (f[0x6c..], 0..) |*b, i| b.* = @truncate(i);
    return f;
}

fn makeGsp(image_len: usize) ![]u8 {
    const names = "\x00.shstrtab\x00.fwimage\x00.fwsignature_gb20x\x00";
    const img_off: usize = 0x40;
    const sig_off = img_off + image_len;
    const sig_len: usize = 0x1000;
    const names_off = sig_off + sig_len;
    const sh_off = std.mem.alignForward(usize, names_off + names.len, 8);
    const f = try gpa.alloc(u8, sh_off + 4 * 64);
    @memset(f, 0);
    @memcpy(f[0..4], "\x7fELF");
    f[4] = 2;
    f[5] = 1;
    put64(f, 0x28, sh_off);
    put16(f, 0x3a, 64);
    put16(f, 0x3c, 4);
    put16(f, 0x3e, 1);
    for (f[img_off..][0..image_len], 0..) |*b, i| b.* = @truncate(i *% 7);
    @memset(f[sig_off..][0..sig_len], 0x5a);
    @memcpy(f[names_off..][0..names.len], names);
    const secs = [_]struct { name: u32, off: usize, len: usize }{
        .{ .name = 1, .off = names_off, .len = names.len },
        .{ .name = 11, .off = img_off, .len = image_len },
        .{ .name = 20, .off = sig_off, .len = sig_len },
    };
    for (secs, 1..) |s, i| {
        const sh = sh_off + i * 64;
        put32(f, sh, s.name);
        put64(f, sh + 0x18, s.off);
        put64(f, sh + 0x20, s.len);
    }
    return f;
}

pub fn made() !Made {
    const fmc = try makeFmc(5000, 7);
    const parsed = try fw.parseFmc(fmc);
    return .{
        .fmc = fmc,
        .bootloader = try makeBootloader(0x3000),
        .gsp = try makeGsp(0x2_3456),
        .fmc_image = parsed.image,
    };
}

pub const Rig = struct {
    m: Model,
    scratch: []u8,

    pub fn init() !*Rig {
        const r = try gpa.create(Rig);
        r.* = .{ .m = Model.init(gpa), .scratch = try gpa.alloc(u8, gsp.MAX_ELEMENT) };
        return r;
    }
    pub fn deinit(r: *Rig) void {
        r.m.deinit();
        gpa.free(r.scratch);
        gpa.destroy(r);
    }
    pub fn driver(r: *Rig) Drv {
        return Drv.init(&r.m, .{ .bar0 = 0xf000_0000, .bar1 = 0x40_0000_0000, .bar3 = 0x42_0000_0000, .bus = 1, .devfn = 0 }, r.scratch);
    }
};

pub fn clean(m: *const Model) !void {
    if (m.violations.items.len != 0) {
        for (m.violations.items) |v| std.debug.print("violation: {s}\n", .{v});
        return error.Violations;
    }
    try expectEqual(@as(u32, 0), m.persistent_writes);
    try expectEqual(@as(u32, 0), m.other_messages);
}

// The boot.

test "nvidia: the boot, write by write, to GSP-RM running and unloaded again" {
    var f = try made();
    defer f.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m.fmc_image = f.fmc_image;
    var d = r.driver();
    try d.start(f.files());
    try expectEqual(nv.Stage.running, d.report.stage);
    try std.testing.expectEqualStrings("NVIDIA GeForce RTX 5070 Ti", d.report.name());
    try std.testing.expectEqualStrings("gb203", d.report.chip);
    try expectEqual(@as(u32, 3), d.report.events); // GSP-RM's prints, taken on the way
    try expect(r.m.cot_ok and r.m.radix3_ok and r.m.libos_ok);
    try expectEqual(@as(?u32, APP_VERSION), r.m.os_version);
    try d.unload();
    try expectEqual(nv.Stage.unloaded, d.report.stage);
    try expectEqual(@as(u32, 0), d.x.refused);
    try clean(&r.m);

    // The writes, each as nova-core makes them for a GB20x.
    const mem = d.mem.?;
    const flush = mem.ctrl.iova;
    var want: std.ArrayList(model.Write) = .empty;
    defer want.deinit(gpa);
    try want.append(gpa, .{ .off = regs.FBHUB0_FLUSH_SYSMEM_ADDR_HI, .value = @intCast(flush >> 32) });
    try want.append(gpa, .{ .off = regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO, .value = @truncate(flush) });
    try want.append(gpa, .{ .off = regs.GSP_QUEUE_HEAD, .value = 0 }); // the system's description
    try want.append(gpa, .{ .off = regs.GSP_QUEUE_HEAD, .value = 0 }); // the registry
    try want.append(gpa, .{ .off = regs.FSP_EMEMC, .value = regs.EMEMC_AINCW });
    const parsed = try fw.parseFmc(f.fmc);
    const cot = fsp.buildCot(.{
        .fmc_image = mem.fmc.iova,
        .frts_offset_from_end = 0x1c0_0000,
        .hash = parsed.hash,
        .pkey = parsed.pkey,
        .sig = parsed.sig,
        .boot_params = d.bootParams(),
    });
    var i: usize = 0;
    while (i < cot.len) : (i += 4) try want.append(gpa, .{ .off = regs.FSP_EMEMD, .value = std.mem.readInt(u32, cot[i..][0..4], .little) });
    try want.append(gpa, .{ .off = regs.FSP_QUEUE_TAIL, .value = fsp.MESSAGE_SIZE - 4 });
    try want.append(gpa, .{ .off = regs.FSP_QUEUE_HEAD, .value = 0 });
    try want.append(gpa, .{ .off = regs.FSP_EMEMC, .value = regs.EMEMC_AINCR });
    try want.append(gpa, .{ .off = regs.FSP_MSGQ_TAIL, .value = 0 });
    try want.append(gpa, .{ .off = regs.FSP_MSGQ_HEAD, .value = 0 });
    try want.append(gpa, .{ .off = regs.GSP_OS, .value = APP_VERSION });
    try want.append(gpa, .{ .off = regs.GSP_QUEUE_HEAD, .value = 0 }); // static information
    try want.append(gpa, .{ .off = regs.GSP_QUEUE_HEAD, .value = 0 }); // unload
    // The flush page taken back, as nova-core ends.
    try want.append(gpa, .{ .off = regs.FBHUB0_FLUSH_SYSMEM_ADDR_HI, .value = 0 });
    try want.append(gpa, .{ .off = regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO, .value = 0 });
    try expectEqual(want.items.len, r.m.writes.items.len);
    for (want.items, r.m.writes.items) |a, b| {
        try expectEqual(a.off, b.off);
        try expectEqual(a.value, b.value);
    }
    // And the commands GSP-RM read, in order.
    try std.testing.expectEqualSlices(u32, &.{ gsp.FN_GSP_SET_SYSTEM_INFO, gsp.FN_SET_REGISTRY, gsp.FN_GET_GSP_STATIC_INFO, gsp.FN_UNLOADING_GUEST_DRIVER }, r.m.commands.items);
}

test "nvidia: the framebuffer's sizes and the FRTS's place" {
    const s = gsp.fbSizes(16 * 1024 * gsp.MiB).?;
    // 22 + 14 + 2 (96 KiB a GiB, in MiB) + 96 = 134 MiB, as nova-core and
    // NVIDIA's own driver work it out for the RTX 5070 Ti's 16 GiB,
    // inside their bounds of 88 and 280 MiB.
    try expectEqual(@as(u64, 134 * gsp.MiB), s.heap_size);
    try expectEqual(@as(u64, 0x1c0_0000), s.frts_offset_from_end);
    try expectEqual(@as(u64, (22 + 14 + 1 + 96) * gsp.MiB), gsp.fbSizes(1024 * gsp.MiB).?.heap_size);
    const big = gsp.fbSizes(96 * 1024 * gsp.MiB).?;
    try expectEqual(@as(u64, (22 + 14 + 9 + 96) * gsp.MiB), big.heap_size);
    const huge = gsp.fbSizes(1024 * 1024 * gsp.MiB).?;
    try expectEqual(@as(u64, (22 + 14 + 96 + 96) * gsp.MiB), huge.heap_size);
    // Past the most GSP-RM takes: bounded.
    try expectEqual(@as(u64, 280 * gsp.MiB), gsp.fbSizes(4 * 1024 * 1024 * gsp.MiB).?.heap_size);
    try expectEqual(@as(u64, 88 * gsp.MiB), gsp.HEAP_MIN);
    try expect(gsp.fbSizes(512 * gsp.MiB) == null);
    try expect(gsp.fbSizes(0) == null);
    try expectEqual(@as(u32, 0x182_0000), gsp.PMU_RESERVED_SIZE);
}

// The files.

test "nvidia: firmware files of the real files' shape parsed, the FMC checked" {
    var f = try made();
    defer f.deinit();
    const fmc = try fw.parseFmc(f.fmc);
    try fw.verifyFmc(fmc);
    const bl = try fw.parseBootloader(f.bootloader);
    try expectEqual(APP_VERSION, bl.app_version);
    try expectEqual(@as(u32, 0x200), bl.code_offset);
    try expectEqual(@as(usize, 0x3000), bl.data.len);
    const g = try fw.parseGsp(f.gsp);
    try expectEqual(@as(usize, 0x2_3456), g.image.len);
    try expectEqual(@as(usize, 0x1000), g.signature.len);

    // A byte of the image changed: its CRC catches it; with the CRC made
    // again, the hash does; a signature of another key, the signature.
    const img_at = f.fmc.len - 5000;
    f.fmc[img_at + 10] ^= 1;
    try expectError(error.BadFirmware, fw.parseFmc(f.fmc));
    put32(f.fmc, 52 + 5 * 40 + 28, std.hash.Crc32.hash(f.fmc[img_at..]));
    try expectError(error.FmcHash, fw.verifyFmc(try fw.parseFmc(f.fmc)));
    f.fmc[img_at + 10] ^= 1;
    put32(f.fmc, 52 + 5 * 40 + 28, std.hash.Crc32.hash(f.fmc[img_at..]));
    try fw.verifyFmc(try fw.parseFmc(f.fmc));
    const other = try makeFmc(5000, 7 + 1);
    defer gpa.free(other);
    const o = try fw.parseFmc(other);
    var swapped = try fw.parseFmc(f.fmc);
    swapped.sig = o.sig;
    try expectError(error.FmcSignature, fw.verifyFmc(swapped));

    // Every shorter file, and a header of another shape, refused.
    var n: usize = 0;
    while (n < f.fmc.len) : (n += 97) try expect(std.meta.isError(fw.parseFmc(f.fmc[0..n])));
    n = 0;
    while (n < f.gsp.len) : (n += 4099) try expect(std.meta.isError(fw.parseGsp(f.gsp[0..n])));
    n = 0;
    while (n < 0x6c + 0x3000) : (n += 37) try expect(std.meta.isError(fw.parseBootloader(f.bootloader[0..n])));
    f.fmc[4] = 2;
    try expectError(error.BadFirmware, fw.parseFmc(f.fmc));
}

fn readReal(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(96 << 20)) catch return error.SkipZigTest;
}

test "nvidia: the real 570.144 files (when firmware/ has them): parsed, the FMC verified, the memory they need" {
    const fmc_file = try readReal("firmware/" ++ fw.FMC_FILE);
    defer gpa.free(fmc_file);
    const bl_file = try readReal("firmware/" ++ fw.BOOTLOADER_FILE);
    defer gpa.free(bl_file);
    const gsp_file = try readReal("firmware/" ++ fw.GSP_FILE);
    defer gpa.free(gsp_file);
    const fmc = try fw.parseFmc(fmc_file);
    try fw.verifyFmc(fmc);
    try expectEqual(@as(u8, 0x04), fmc.pkey[0]); // an uncompressed P-384 point
    const bl = try fw.parseBootloader(bl_file);
    try expectEqual(@as(u32, 0xb200), bl.code_offset);
    try expectEqual(@as(u32, 0xa00), bl.data_offset);
    try expectEqual(@as(u32, 0), bl.manifest_offset);
    const g = try fw.parseGsp(gsp_file);
    // The sizes the driver's limit is worked out from are the files'.
    try expectEqual(@as(usize, nv.FILES_570_144.image), g.image.len);
    try expectEqual(@as(usize, nv.FILES_570_144.bootloader), bl.data.len);
    try expectEqual(@as(usize, nv.FILES_570_144.signature), g.signature.len);
    try expectEqual(@as(usize, nv.FILES_570_144.fmc), fmc.image.len);
    try expectEqual(@as(u64, 62 * gsp.MiB), nv.MEMLOCK_570_144);
    // Below what nouveau pins for the same boot: the whole ELF (with its
    // radix3) and the FMC's whole file besides the rest.
    try expect(nv.MEMLOCK_570_144 < 72 * gsp.MiB);

    // The whole boot with them, the model checking the FMC's hash and
    // signature over what it reads from the card's memory.
    const r = try Rig.init();
    defer r.deinit();
    r.m.fmc_image = fmc.image;
    var d = r.driver();
    try d.start(.{ .fmc = fmc_file, .bootloader = bl_file, .gsp = gsp_file });
    try expect(r.m.cot_ok and r.m.radix3_ok and r.m.libos_ok);
    try expectEqual(nv.pinnedBytes(g.image.len, bl.data.len, g.signature.len, fmc.image.len), r.m.dma_taken);
    try expect(r.m.dma_taken <= nv.MEMLOCK_570_144);
    try d.unload();
    try clean(&r.m);
}

// The rings.

/// GSP-RM's side of the rings, for the ring tests: what it read, and a
/// message put in.
const FakeGsp = struct {
    q: *gsp.Queues,
    r: u32 = 0,
    w: u32 = 0,

    fn take(g: *FakeGsp, out: []u8) ?gsp.RpcHeader {
        const w = g.q.cmdWrite().*;
        if (g.r == w) return null;
        const m = g.q.shm.mem;
        var el: gsp.Element = undefined;
        @memcpy(std.mem.asBytes(&el), m[gsp.CMDQ_OFFSET + gsp.PAGE + g.r * gsp.PAGE ..][0..48]);
        for (0..el.elem_count) |i| {
            @memcpy(out[i * gsp.PAGE ..][0..gsp.PAGE], m[gsp.CMDQ_OFFSET + gsp.PAGE + g.r * gsp.PAGE ..][0..gsp.PAGE]);
            g.r = (g.r + 1) % gsp.QUEUE_ENTRIES;
        }
        g.q.cmdRead().* = g.r;
        var rpc: gsp.RpcHeader = undefined;
        @memcpy(std.mem.asBytes(&rpc), out[48..80]);
        if (gsp.checksum(out[0 .. 48 + rpc.length]) != 0) return null;
        return rpc;
    }

    fn put(g: *FakeGsp, function: u32, payload: []const u8, count_override: ?u32, corrupt: bool) void {
        g.putLen(function, payload, count_override, corrupt, null);
    }

    /// `put`, the header's length as `length` says whatever the payload is.
    fn putLen(g: *FakeGsp, function: u32, payload: []const u8, count_override: ?u32, corrupt: bool, length: ?u32) void {
        const len = gsp.alignUp(80 + payload.len, gsp.PAGE);
        var buf: [gsp.MAX_ELEMENT]u8 = @splat(0);
        const rpc: gsp.RpcHeader = .{ .length = length orelse @intCast(32 + payload.len), .function = function, .rpc_result = 0 };
        var el: gsp.Element = .{ .elem_count = count_override orelse @intCast(len / gsp.PAGE) };
        @memcpy(buf[48..80], std.mem.asBytes(&rpc));
        @memcpy(buf[80..][0..payload.len], payload);
        @memcpy(buf[0..48], std.mem.asBytes(&el));
        el.checksum = gsp.checksum(buf[0 .. 80 + payload.len]) ^ @as(u32, if (corrupt) 1 else 0);
        @memcpy(buf[0..48], std.mem.asBytes(&el));
        for (0..len / gsp.PAGE) |i| {
            @memcpy(g.q.shm.mem[gsp.MSGQ_OFFSET + gsp.PAGE + g.w * gsp.PAGE ..][0..gsp.PAGE], buf[i * gsp.PAGE ..][0..gsp.PAGE]);
            g.w = (g.w + 1) % gsp.QUEUE_ENTRIES;
        }
        g.q.msgWrite().* = g.w;
    }
};

test "nvidia: the rings: commands framed and checksummed, messages taken, both around their end" {
    const shm_mem = try gpa.alloc(u8, gsp.SHM_SIZE);
    defer gpa.free(shm_mem);
    const scratch = try gpa.alloc(u8, gsp.MAX_ELEMENT);
    defer gpa.free(scratch);
    const out = try gpa.alloc(u8, gsp.MAX_ELEMENT);
    defer gpa.free(out);
    var q = gsp.Queues.init(.{ .iova = 0x1000_0000, .mem = shm_mem }, scratch);
    // The page table and the command ring's header.
    try expectEqual(@as(u32, 129), gsp.PTE_COUNT);
    try expectEqual(@as(u64, 0x1000_0000 + 128 * 4096), std.mem.readInt(u64, shm_mem[128 * 8 ..][0..8], .little));
    var tx: gsp.TxHeader = undefined;
    @memcpy(std.mem.asBytes(&tx), shm_mem[gsp.CMDQ_OFFSET..][0..32]);
    try expectEqual(@as(u32, 63), tx.msg_count);
    try expectEqual(@as(u32, 0x1000), tx.entry_off);
    try expectEqual(@as(u32, 32), tx.rx_hdr_off);

    var g: FakeGsp = .{ .q = &q };
    // Commands of one to sixteen pages, around the ring's end many times;
    // each read back whole, its sequence the next.
    var rng = std.Random.DefaultPrng.init(18);
    var payload: [gsp.MAX_PAYLOAD]u8 = undefined;
    for (0..400) |n| {
        const len = rng.random().uintLessThan(usize, gsp.MAX_PAYLOAD + 1);
        for (payload[0..len], 0..) |*b, i| b.* = @truncate(i +% n);
        try q.push(1000 + @as(u32, @intCast(n)), payload[0..len], false);
        const rpc = g.take(out) orelse return error.BadCommand;
        try expectEqual(@as(u32, 1000 + @as(u32, @intCast(n))), rpc.function);
        try expectEqual(@as(u32, @intCast(n)), rpc.sequence);
        try expect(std.mem.eql(u8, out[80..][0..len], payload[0..len]));
    }
    // A payload past one element; a ring that stays full.
    var big: [gsp.MAX_PAYLOAD + 1]u8 = undefined;
    try expectError(error.TooLarge, q.push(1, &big, false));
    var pushed: usize = 0;
    while (q.push(2, payload[0..4000], false)) |_| pushed += 1 else |e| try expectEqual(error.QueueFull, e);
    try expectEqual(@as(usize, gsp.QUEUE_ENTRIES - 1), pushed); // one-page commands: all entries but one
    while (g.take(out)) |_| {}

    // Messages, around the end; one whose checksum is wrong refused and
    // taken out.
    for (0..300) |n| {
        const len = rng.random().uintLessThan(usize, gsp.MAX_PAYLOAD + 1);
        for (payload[0..len], 0..) |*b, i| b.* = @truncate(i *% 3 +% n);
        g.put(@intCast(n), payload[0..len], null, false);
        const msg = (try q.pop()).?;
        try expectEqual(@as(u32, @intCast(n)), msg.function);
        try expect(std.mem.eql(u8, msg.payload, payload[0..len]));
        try expect((try q.pop()) == null);
    }
    g.put(7, "abc", null, true);
    try expectError(error.BadMessage, q.pop());
    try expect((try q.pop()) == null); // taken out all the same
    // The element's own count is not what says how long a message is:
    // its length is, as nouveau and nova-core read it.
    g.put(8, "abc", 9, false);
    try expectEqual(@as(u32, 8), (try q.pop()).?.function);
    g.put(9, "abc", 0, false);
    try expectEqual(@as(u32, 9), (try q.pop()).?.function);
    try expect((try q.pop()) == null);
}

test "nvidia: the rings: a message not all there yet is waited for; a length that cannot be ends the ring's reading" {
    const shm_mem = try gpa.alloc(u8, gsp.SHM_SIZE);
    defer gpa.free(shm_mem);
    const scratch = try gpa.alloc(u8, gsp.MAX_ELEMENT);
    defer gpa.free(scratch);
    var payload: [3 * gsp.PAGE]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 5);
    {
        // Three pages said, one written so far: none yet, then all of it.
        var q = gsp.Queues.init(.{ .iova = 0x1000_0000, .mem = shm_mem }, scratch);
        var g: FakeGsp = .{ .q = &q };
        g.put(5, payload[0 .. 2 * gsp.PAGE + 100], null, false);
        q.msgWrite().* = 1;
        try expect((try q.pop()) == null);
        try expect((try q.pop()) == null);
        q.msgWrite().* = g.w;
        const msg = (try q.pop()).?;
        try expectEqual(@as(u32, 5), msg.function);
        try expect(std.mem.eql(u8, msg.payload, payload[0 .. 2 * gsp.PAGE + 100]));
    }
    // A length shorter than the header, and one longer than the largest
    // element (65536 bytes, `GSP_MSG_QUEUE_ELEMENT_SIZE_MAX`): where the
    // next message begins is not known. Said once and from then on, also
    // when a good message follows: the driver ends (`Card.look`).
    for ([_]u32{ 0, 31, 65536 - 48 + 1, 0xffff_ffff }) |length| {
        var q = gsp.Queues.init(.{ .iova = 0x1000_0000, .mem = shm_mem }, scratch);
        var g: FakeGsp = .{ .q = &q };
        g.putLen(6, "abc", null, false, length);
        try expectError(error.QueueBroken, q.pop());
        try expect(q.broken);
        g.put(7, "abc", null, false);
        try expectError(error.QueueBroken, q.pop());
    }
    // The longest and the shortest that can be are taken.
    var q = gsp.Queues.init(.{ .iova = 0x1000_0000, .mem = shm_mem }, scratch);
    var g: FakeGsp = .{ .q = &q };
    g.put(8, "", null, false);
    try expectEqual(@as(usize, 0), (try q.pop()).?.payload.len);
    var most: [gsp.MAX_PAYLOAD]u8 = @splat(7);
    g.put(9, &most, null, false);
    try expectEqual(@as(usize, 65536 - 48 - 32), (try q.pop()).?.payload.len);
}

test "nvidia: the checksum: zero over an element that carries its own" {
    var buf: [200]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i * 13);
    @memset(buf[32..36], 0);
    const c = gsp.checksum(&buf);
    std.mem.writeInt(u32, buf[32..36], c, .little);
    try expectEqual(@as(u32, 0), gsp.checksum(&buf));
    buf[100] ^= 0x10;
    try expect(gsp.checksum(&buf) != 0);
}

test "nvidia: the registry and the LibOS names" {
    var reg: [gsp.REGISTRY_SIZE]u8 = undefined;
    gsp.buildRegistry(&reg);
    try expectEqual(@as(u32, gsp.REGISTRY_SIZE), std.mem.readInt(u32, reg[0..4], .little));
    try expectEqual(@as(u32, 3), std.mem.readInt(u32, reg[4..8], .little));
    const name_at = std.mem.readInt(u32, reg[8..12], .little);
    try std.testing.expectEqualStrings("RMSecBusResetEnable", std.mem.sliceTo(reg[name_at..], 0));
    try expectEqual(@as(u8, 1), reg[12]);
    try expectEqual(@as(u32, 1), std.mem.readInt(u32, reg[16..20], .little));
    try expectEqual(@as(u64, 0x4c4f47494e4954), gsp.id8("LOGINIT"));
}

// Time limits: where the card never answers, each wait ends in its time.

/// A boot that fails with `knob` set, in at most `limit_us`, and its
/// unload: what the unload answers (`unload`: null for a clean one), how
/// long it may take, and that the card saw nothing it must not see.
fn bootFails(comptime knob: []const u8, value: anytype, want: anyerror, limit_us: u64, unload: ?anyerror, unload_limit_us: u64) !void {
    var f = try made();
    defer f.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m.fmc_image = f.fmc_image;
    @field(r.m, knob) = value;
    var d = r.driver();
    try expectError(want, d.start(f.files()));
    try expect(r.m.now <= limit_us);
    const before = r.m.now;
    if (unload) |e| try expectError(e, d.unload()) else try d.unload();
    try expect(r.m.now - before <= unload_limit_us);
    try expectEqual(@as(u32, 0), d.x.refused);
    try clean(&r.m);
    // The flush page is the card's no more, whatever the unload said.
    try expectEqual(@as(u32, 0), r.m.read32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO));
    try expectEqual(@as(u32, 0), r.m.read32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_HI));
}

test "nvidia: a card that never answers: every wait bounded" {
    const U = nv.UNLOAD_TIMEOUT_US + 100_000;
    // Before the Chain of Trust nothing is the card's: nothing to wait for.
    try bootFails("fsp_never_boots", true, error.Timeout, nv.FSP_BOOT_TIMEOUT_US + 100_000, null, 1000);
    // Sent and never answered: the GSP's core is found halted.
    try bootFails("fsp_mute", true, error.Timeout, 60_000 + fsp.REPLY_TIMEOUT_US + 100_000, null, 1000);
    // The FMC never lets go: the wait for the halted core runs out.
    try bootFails("lockdown_never", true, error.Timeout, 60_000 + nv.LOCKDOWN_TIMEOUT_US + 100_000, error.Timeout, U);
    // From the FMC's release on GSP-RM is told to stop, as nova-core's
    // unload is armed from there: not answered here (the core never ran),
    // not suspended, and found halted.
    try bootFails("riscv_never", true, error.Timeout, 400_000 + nv.RISCV_TIMEOUT_US + 100_000, error.Timeout, nv.MESSAGE_TIMEOUT_US + U + 100_000);
    // GSP-RM silent: not answered, not suspended, not halted, each in its time.
    try bootFails("gsp_mute", true, error.Timeout, 400_000 + nv.MESSAGE_TIMEOUT_US + 200_000, error.Timeout, nv.MESSAGE_TIMEOUT_US + 2 * U + 100_000);
}

test "nvidia: an unload whose core never halts ends in its time" {
    var f = try made();
    defer f.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m.halt_never = true;
    var d = r.driver();
    try d.start(f.files());
    const before = r.m.now;
    try expectError(error.Timeout, d.unload());
    try expect(r.m.now - before <= 2 * nv.UNLOAD_TIMEOUT_US + 100_000);
}

// Refused.

test "nvidia: other chips, vGPU setups, a GSP that runs, and the boot's failures refused" {
    try bootFails("boot42", @as(u32, 0x172 << 20), error.UnknownChip, 0, null, 1000);
    try bootFails("boot0", @as(u32, 0xffff_ffff), error.UnknownChip, 0, null, 1000);
    try bootFails("boot0", @as(u32, 0x0b00_0000), error.UnknownChip, 0, null, 1000); // older than Fermi
    try bootFails("sriov_vfs", @as(?u16, 4), error.VgpuMode, 0, null, 1000);
    try bootFails("gsp_running", true, error.AlreadyRunning, 0, null, 1000);
    try bootFails("fb_mb", @as(u32, 256), error.BadFbSize, 200_000, null, 1000);
    try bootFails("fsp_error", @as(u32, 0x33), error.FspRejected, 200_000, null, 1000);
    try bootFails("fmc_error", @as(u32, 0xdead), error.FmcFailed, 600_000, null, 600_000);
    // GSP-RM ran: it is told to stop and stops.
    try bootFails("gsp_sequencer", true, error.SequencerAsked, 600_000, null, 100_000);
    try bootFails("gsp_refuse_static", true, error.GspRefused, 600_000, null, 100_000);
    // Its answer to the unload is as unreadable as the rest; it stopped.
    try bootFails("gsp_bad_checksum", true, error.BadMessage, 600_000, error.BadMessage, 100_000);
    try bootFails("dma_limit", @as(u64, 64 << 10), error.NoMemory, 200_000, null, 1000);
    // SR-IOV with a single function, or none, is no vGPU setup.
    var f = try made();
    defer f.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m.sriov_vfs = 1;
    var d = r.driver();
    try d.start(f.files());
    try clean(&r.m);
}

test "nvidia: boots with random timing, all clean" {
    var f = try made();
    defer f.deinit();
    var rng = std.Random.DefaultPrng.init(0x5070);
    for (0..25) |_| {
        const r = try Rig.init();
        defer r.deinit();
        const rand = rng.random();
        r.m.fmc_image = f.fmc_image;
        r.m.fmc_check_crypto = false;
        r.m.fsp_boot_us = rand.uintLessThan(u64, 4_000_000);
        r.m.lockdown_us = rand.uintLessThan(u64, 20_000_000);
        r.m.riscv_us = rand.uintLessThan(u64, 4_000_000);
        r.m.gsp_noise = rand.uintLessThan(u32, 40);
        var d = r.driver();
        try d.start(f.files());
        try d.unload();
        try clean(&r.m);
    }
}

// The write path's list.

test "nvidia: no write reaches a range that outlives a reset, whatever the burst" {
    // `allowed` refuses every offset of those ranges for any value, in any
    // state of the FSP's burst: there is no path to them.
    const states = [_]io.Burst{
        .{},
        .{ .writing = true },
        .{ .writing = true, .off = 8, .cot = true },
        .{ .writing = true, .off = 868, .cot = true },
        .{ .poisoned = true, .writing = true, .off = 8 },
    };
    const values = [_]u32{ 0, 1, 0xffff_ffff, regs.EMEMC_AINCW, regs.EMEMC_AINCR, 0x1000, 864 };
    for (regs.PERSISTENT) |range| {
        var off = range.start;
        while (off < range.end) : (off += 4) {
            for (&states) |*b| for (values) |v| try expect(!io.allowed(b, off, v));
        }
    }
}

test "nvidia: 20,000 random writes over those ranges and all of BAR 0: none reaches the card off the list" {
    const r = try Rig.init();
    defer r.deinit();
    var x = IoM.init(&r.m);
    var rng = std.Random.DefaultPrng.init(0xb105);
    const rand = rng.random();
    var through: usize = 0;
    for (0..20_000) |n| {
        const off: u32 = if (n % 2 == 0) blk: {
            const range = regs.PERSISTENT[rand.uintLessThan(usize, regs.PERSISTENT.len)];
            break :blk range.start + rand.uintLessThan(u32, range.end - range.start);
        } else rand.uintLessThan(u32, regs.BAR_SIZE);
        const value = rand.int(u32);
        const before = r.m.writes.items.len;
        const b = x.burst;
        const ok = off & 3 == 0 and io.allowed(&b, off, value);
        x.w32(off, value);
        try expectEqual(ok, r.m.writes.items.len == before + 1);
        if (ok) through += 1;
    }
    try expectEqual(@as(u32, 0), r.m.persistent_writes);
    try expectEqual(@as(u32, 0), r.m.other_messages);
    try expectEqual(@as(u32, 0), r.m.cot_messages);
    try expectEqual(20_000 - through, x.refused);
}

test "nvidia: an FSP message but the Chain of Trust never reaches the FSP" {
    const r = try Rig.init();
    defer r.deinit();
    r.m.fsp_boot_us = 0;
    var x = IoM.init(&r.m);
    // Product Reconfiguration Control (NVDM type 0x13), whose settings
    // the InfoROM keeps: refused at its second word, and nothing of the
    // rest, nor its sending, reaches the card.
    for ([_]u32{ 0x13, 0x15, 0x00, 0x7f }) |kind| {
        x.w32(regs.FSP_EMEMC, regs.EMEMC_AINCW);
        x.w32(regs.FSP_EMEMD, fsp.MCTP_SINGLE);
        const refused = x.refused;
        x.w32(regs.FSP_EMEMD, fsp.nvdmHeader(kind));
        try expectEqual(refused + 1, x.refused);
        for (0..10) |_| x.w32(regs.FSP_EMEMD, 0x1234);
        x.w32(regs.FSP_QUEUE_TAIL, 44);
        x.w32(regs.FSP_QUEUE_HEAD, 0);
    }
    try expectEqual(@as(u32, 0), r.m.other_messages);
    try expectEqual(@as(u32, 0), r.m.cot_messages);
    // A burst started anywhere but at offset 0, or with other bits, too.
    x.w32(regs.FSP_EMEMC, regs.EMEMC_AINCW | 4);
    x.w32(regs.FSP_EMEMC, 0);
    const n = x.refused;
    x.w32(regs.FSP_EMEMD, fsp.nvdmHeader(io.NVDM_TYPE_COT));
    try expectEqual(n + 1, x.refused); // no burst open
}

// What the driver tells of its way.

fn expectStages(want: []const []const u8, got: []const []const u8) !void {
    try expectEqual(want.len, got.len);
    for (want, got) |a, b| try std.testing.expectEqualStrings(a, b);
}

test "nvidia: each stage of the boot told in order, each command and its answer, and the last of them kept" {
    var f = try made();
    defer f.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m.fmc_image = f.fmc_image;
    var d = r.driver();
    try d.start(f.files());
    try expectStages(&.{ "identified", "files", "fsp_ready", "memory", "fmc_booted", "gsp_active", "running" }, r.m.stagesTold());
    // The system's description and the registry are not answered; the
    // static information is, and GSP-RM's prints came on the way.
    try expectEqual(@as(u32, 3), r.m.told.calls);
    try expectEqual(@as(u32, 1), r.m.told.answers);
    try expectEqual(@as(u32, 0), r.m.told.refusals);
    try expectEqual(@as(u32, 3 + 1), r.m.told.messages); // the prints and `INIT_DONE`
    try expectEqual(gsp.FN_GET_GSP_STATIC_INFO, d.x.last.rpc);
    try expect(d.x.last.rpc_answered);
    try expectEqual(@as(u32, 0), d.x.last.rpc_status);
    try expectEqual(@as(u32, 3), d.x.last.sent);
    try d.unload();
    try expectStages(&.{ "identified", "files", "fsp_ready", "memory", "fmc_booted", "gsp_active", "running", "unloaded" }, r.m.stagesTold());
    try expectEqual(gsp.FN_UNLOADING_GUEST_DRIVER, d.x.last.rpc);
    try expect(d.x.last.rpc_answered);
    // Every command and message has a name for the log.
    for ([_]u32{ gsp.FN_GSP_SET_SYSTEM_INFO, gsp.FN_SET_REGISTRY, gsp.FN_GET_GSP_STATIC_INFO, gsp.FN_UNLOADING_GUEST_DRIVER, nv.rm.FN_GSP_RM_ALLOC, nv.rm.FN_GSP_RM_CONTROL, nv.rm.FN_FREE, gsp.EVENT_GSP_INIT_DONE, gsp.EVENT_OS_ERROR_LOG, nv.rm.EVENT_RC_TRIGGERED, nv.rm.EVENT_MMU_FAULT_QUEUED }) |function| {
        try expect(!std.mem.eql(u8, "?", gsp.functionName(function)));
    }
    try std.testing.expectEqualStrings("?", gsp.functionName(0xffff));
    try expectEqual(@as(usize, 12 + 0x100), @sizeOf(gsp.OsErrorLog));
}

/// A boot that fails with `knob` set: the stages it told, and the driver
/// for what it kept.
fn failedBoot(comptime knob: []const u8, value: anytype, want: anyerror, stages: []const []const u8, r: *Rig, f: *Made) !Drv {
    r.m.fmc_image = f.fmc_image;
    @field(r.m, knob) = value;
    var d = r.driver();
    try expectError(want, d.start(f.files()));
    try expectStages(stages, r.m.stagesTold());
    return d;
}

test "nvidia: a boot that stops says where: the stage before, the register waited for, the command not answered" {
    {
        // The FSP never done: the register it is read from, what was
        // waited for and what it held.
        var f = try made();
        defer f.deinit();
        const r = try Rig.init();
        defer r.deinit();
        const d = try failedBoot("fsp_never_boots", true, error.Timeout, &.{ "identified", "files" }, r, &f);
        try expectEqual(@as(?u32, regs.THERM_I2CS_SCRATCH_GB202), r.m.told.timeout_reg);
        try expect(d.x.last.poll_timed_out);
        try expectEqual(regs.THERM_I2CS_SCRATCH_GB202, d.x.last.poll_reg);
        try expectEqual(@as(u32, 0xffff_ffff), d.x.last.poll_mask);
        try expectEqual(regs.FSP_BOOT_COMPLETE, d.x.last.poll_want);
        try expect(d.x.last.poll_got != regs.FSP_BOOT_COMPLETE);
        try expectEqual(@as(u32, 0), d.x.last.sent);
    }
    {
        // The FMC never lets go of the GSP: the last register read is the
        // one that says so.
        var f = try made();
        defer f.deinit();
        const r = try Rig.init();
        defer r.deinit();
        const d = try failedBoot("lockdown_never", true, error.Timeout, &.{ "identified", "files", "fsp_ready", "memory" }, r, &f);
        try expect(!d.x.last.write);
        try expect(d.x.last.reg == regs.GSP_HWCFG2 or d.x.last.reg == regs.GSP_MAILBOX0 or d.x.last.reg == regs.GSP_MAILBOX1);
    }
    {
        // The GSP's core never runs.
        var f = try made();
        defer f.deinit();
        const r = try Rig.init();
        defer r.deinit();
        const d = try failedBoot("riscv_never", true, error.Timeout, &.{ "identified", "files", "fsp_ready", "memory", "fmc_booted" }, r, &f);
        try expectEqual(regs.GSP_RISCV_CPUCTL, d.x.last.poll_reg);
    }
    {
        // GSP-RM silent: the two first commands sent, none answered.
        var f = try made();
        defer f.deinit();
        const r = try Rig.init();
        defer r.deinit();
        const d = try failedBoot("gsp_mute", true, error.Timeout, &.{ "identified", "files", "fsp_ready", "memory", "fmc_booted", "gsp_active" }, r, &f);
        try expectEqual(gsp.FN_SET_REGISTRY, d.x.last.rpc);
        try expect(!d.x.last.rpc_answered);
        try expectEqual(@as(u32, 2), d.x.last.sent);
        try expectEqual(@as(u32, 0), d.x.last.taken);
    }
    {
        // GSP-RM refuses the static information: answered, with its status.
        var f = try made();
        defer f.deinit();
        const r = try Rig.init();
        defer r.deinit();
        const d = try failedBoot("gsp_refuse_static", true, error.GspRefused, &.{ "identified", "files", "fsp_ready", "memory", "fmc_booted", "gsp_active" }, r, &f);
        try expectEqual(gsp.FN_GET_GSP_STATIC_INFO, d.x.last.rpc);
        try expect(d.x.last.rpc_answered and d.x.last.rpc_status != 0);
        try expectEqual(@as(u32, 1), r.m.told.refusals);
    }
}

test "nvidia: the check reads the chip, the files and the framebuffer's size, and writes nothing" {
    var f = try made();
    defer f.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m.fmc_image = f.fmc_image;
    var d = r.driver();
    try d.check(f.files());
    try expectStages(&.{ "identified", "files", "fsp_ready" }, r.m.stagesTold());
    try std.testing.expectEqualStrings("gb203", d.report.chip);
    try expect(d.report.fb_size != 0 and d.report.heap_size != 0 and d.report.pinned != 0);
    // Not one write, no memory taken, no command sent, nothing to unload.
    try expectEqual(@as(usize, 0), r.m.writes.items.len);
    try expectEqual(@as(u64, 0), r.m.dma_taken);
    try expectEqual(@as(usize, 0), r.m.commands.items.len);
    try expect(d.mem == null and d.q == null);
    try d.unload();
    try expectEqual(@as(usize, 0), r.m.writes.items.len);
    try clean(&r.m);
    // The card can be booted after it, as if it had not been looked at.
    try d.start(f.files());
    try expectEqual(nv.Stage.running, d.report.stage);
    try d.unload();
    try clean(&r.m);
    // What the boot refuses, the check refuses.
    const r2 = try Rig.init();
    defer r2.deinit();
    r2.m.boot42 = 0x172 << 20;
    var d2 = r2.driver();
    try expectError(error.UnknownChip, d2.check(f.files()));
    try expectEqual(@as(usize, 0), r2.m.writes.items.len);
}

test "nvidia: a write off the driver's list is told with its register, and kept" {
    const r = try Rig.init();
    defer r.deinit();
    var x = IoM.init(&r.m);
    x.w32(regs.PMC_BOOT_0, 0x1234);
    try expectEqual(@as(u32, 1), x.refused);
    try expectEqual(@as(?u32, regs.PMC_BOOT_0), r.m.told.refused_reg);
    try expectEqual(regs.PMC_BOOT_0, x.last.refused_reg);
    try expectEqual(@as(u32, 0x1234), x.last.refused_value);
    try expectEqual(@as(usize, 0), r.m.writes.items.len);
    // A read and an allowed write are the last register, each in turn.
    _ = x.r32(regs.PMC_BOOT_42);
    try expect(x.last.reg == regs.PMC_BOOT_42 and !x.last.write);
    x.w32(regs.GSP_QUEUE_HEAD, 0);
    try expect(x.last.reg == regs.GSP_QUEUE_HEAD and x.last.write and x.last.value == 0);
}

// A boot that fails after the FMC let go, and a driver told to end.

test "nvidia: a GSP whose core runs only after the boot gave up on it is told to stop and stops" {
    var f = try made();
    defer f.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m.fmc_image = f.fmc_image;
    // Later than the boot waits for it, sooner than the unload gives up.
    r.m.riscv_us = nv.RISCV_TIMEOUT_US + 1_000_000;
    var d = r.driver();
    try expectError(error.Timeout, d.start(f.files()));
    try expectEqual(nv.Stage.fmc_booted, d.report.stage);
    try expect(!r.m.unloaded);
    // GSP-RM starts meanwhile, reads the unload after the two first
    // commands, answers it and halts: nothing of it runs on into memory
    // the process gives back.
    try d.unload();
    try expect(r.m.unloaded);
    try expectEqual(nv.Stage.unloaded, d.report.stage);
    try std.testing.expectEqualSlices(u32, &.{ gsp.FN_GSP_SET_SYSTEM_INFO, gsp.FN_SET_REGISTRY, gsp.FN_UNLOADING_GUEST_DRIVER }, r.m.commands.items);
    try clean(&r.m);
}

test "nvidia: a wait for the halted core that runs out is told with its register" {
    var f = try made();
    defer f.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m.lockdown_never = true;
    var d = r.driver();
    try expectError(error.Timeout, d.start(f.files()));
    r.m.told.timeout_reg = null;
    try expectError(error.Timeout, d.unload());
    try expectEqual(@as(?u32, regs.GSP_RISCV_CPUCTL), r.m.told.timeout_reg);
    try expectEqual(regs.RISCV_CPUCTL_HALTED, d.x.last.poll_want);
}

test "nvidia: told to end at any moment of the bring-up, the driver stops at its next step and unloads what it loaded" {
    var f = try made();
    defer f.deinit();
    var interrupted: u32 = 0;
    var completed: u32 = 0;
    var seen: [@typeInfo(nv.Stage).@"enum".field_names.len]bool = @splat(false);
    // The whole boot takes about 300 ms of the model's time: a signal
    // every 7 ms of it, and one before anything.
    var at: u64 = 0;
    while (at < 400_000) : (at += 7_000) {
        const r = try Rig.init();
        defer r.deinit();
        r.m.fmc_image = f.fmc_image;
        r.m.fmc_check_crypto = false;
        r.m.stop_at = at;
        var d = r.driver();
        if (d.start(f.files())) |_| {
            completed += 1;
            try expectEqual(nv.Stage.running, d.report.stage);
        } else |e| {
            try expectEqual(error.Interrupted, e);
            interrupted += 1;
            // Stopped soon after it was told: within one wait's step.
            try expect(r.m.now <= at + 20_000);
        }
        seen[@backingInt(d.report.stage)] = true;
        const stage = d.report.stage;
        // The unload's own waits are not cut short by the signal that
        // is still there.
        try d.unload();
        if (@backingInt(stage) >= @backingInt(nv.Stage.fmc_booted)) {
            try expect(r.m.unloaded);
            try expectEqual(regs.RISCV_CPUCTL_HALTED, r.m.read32(regs.GSP_RISCV_CPUCTL) & regs.RISCV_CPUCTL_HALTED);
        }
        try expect(!d.x.abortable);
        try expectEqual(@as(u32, 0), r.m.read32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO));
        try expectEqual(@as(u32, 0), d.x.refused);
        try clean(&r.m);
    }
    try expect(interrupted > 20 and completed > 5);
    // Stopped before anything, before the Chain of Trust, while the FMC
    // ran, and with GSP-RM up.
    for ([_]nv.Stage{ .none, .files, .memory, .gsp_active, .running }) |s| try expect(seen[@backingInt(s)]);
}

test "nvidia: a bus that is never told to end is never interrupted, and the unload is not interruptible" {
    const NoStop = struct {
        m: *Model,
        pub fn read32(b: *@This(), off: u32) u32 {
            return b.m.read32(off);
        }
        pub fn write32(b: *@This(), off: u32, v: u32) void {
            b.m.write32(off, v);
        }
        pub fn delayUs(b: *@This(), us: u64) void {
            b.m.delayUs(us);
        }
        pub fn nowUs(b: *@This()) u64 {
            return b.m.nowUs();
        }
        pub fn dmaAlloc(b: *@This(), size: usize) ?io.Region {
            return b.m.dmaAlloc(size);
        }
    };
    const r = try Rig.init();
    defer r.deinit();
    var bus: NoStop = .{ .m = &r.m };
    var x = io.Io(NoStop).init(&bus);
    x.abortable = true;
    try expect(!x.interrupted());
    try x.checkAbort();
    // With the word, only while `abortable`.
    r.m.stop_at = 0;
    var y = IoM.init(&r.m);
    try expect(y.interrupted());
    try y.checkAbort();
    y.abortable = true;
    try expectError(error.Interrupted, y.checkAbort());
    try expectError(error.Interrupted, y.poll32(regs.GSP_MAILBOX0, 1, 1, 10, 1000));
    y.abortable = false;
    try expectError(error.Timeout, y.poll32(regs.GSP_MAILBOX0, 1, 1, 10, 1000));
}

test "nvidia: the FSP's queue tail: no value wraps past the burst's end" {
    // A tail of 0xfffffffc is refused, not added to.
    var b: io.Burst = .{ .writing = true, .off = 868, .cot = true };
    try expect(io.allowed(&b, regs.FSP_QUEUE_TAIL, 864));
    try expect(!io.allowed(&b, regs.FSP_QUEUE_TAIL, 868));
    for ([_]u32{ 0xffff_fffc, 0xffff_fff8, 0x8000_0000, 0xffff_ffff }) |v| try expect(!io.allowed(&b, regs.FSP_QUEUE_TAIL, v));
    b.off = 0;
    try expect(!io.allowed(&b, regs.FSP_QUEUE_TAIL, 0));
    b.off = 4;
    try expect(io.allowed(&b, regs.FSP_QUEUE_TAIL, 0));
}

// The program's command line and its end.

test "nvidia: the command line: the device and the words it knows, anything else refused" {
    const cli = nv.cli;
    const o = cli.parse(&.{ "nvidia", "/dev/bus/pci/0000:01:00.0" }).?;
    try expectEqual(@as(usize, 1), o.path);
    try expect(!o.trace_calls and !o.trace_regs and !o.check and !o.pattern);
    const p = cli.parse(&.{ "nvidia", "--pattern", "--trace", "/dev/bus/pci/0000:01:00.0" }).?;
    try expect(p.pattern and p.trace_calls and !p.trace_regs and !p.check);
    try expectEqual(@as(usize, 3), p.path);
    const c = cli.parse(&.{ "nvidia", "/dev/x", "--check", "--trace-regs" }).?;
    try expect(c.check and c.trace_regs and c.trace_calls and !c.pattern);
    try expectEqual(@as(usize, 1), c.path);
    // No device, two devices, a word it does not know, an empty word,
    // both `--check` and `--pattern`.
    try expect(cli.parse(&.{"nvidia"}) == null);
    try expect(cli.parse(&.{}) == null);
    try expect(cli.parse(&.{ "nvidia", "--trace" }) == null);
    try expect(cli.parse(&.{ "nvidia", "/dev/a", "/dev/b" }) == null);
    try expect(cli.parse(&.{ "nvidia", "--bogus", "/dev/a" }) == null);
    try expect(cli.parse(&.{ "nvidia", "", "/dev/a" }) == null);
    try expect(cli.parse(&.{ "nvidia", "--check", "--pattern", "/dev/a" }) == null);
    try expect(std.mem.indexOf(u8, cli.USAGE, "--check | --pattern") != null);
}

test "nvidia: the signals that end the driver set its stop, once and for good" {
    const cli = nv.cli;
    var s: cli.Stop = .{};
    try expect(!s.asked());
    try expectEqual(@as(u32, 0), s.by());
    s.ask(2);
    try expect(s.asked());
    try expectEqual(@as(u32, 2), s.by());
    try std.testing.expectEqualStrings("SIGINT", cli.signalName(s.by()));
    s.ask(15);
    try expect(s.asked());
    try std.testing.expectEqualStrings("SIGTERM", cli.signalName(s.by()));
    // Linux's numbers for the hang-up, the interrupt and the termination.
    try std.testing.expectEqualSlices(u6, &.{ 1, 2, 15 }, &cli.END_SIGNALS);
}
