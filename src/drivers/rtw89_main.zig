//! The RTL8922AE's driver as a process:
//! `/usr/lib/myos/drivers/rtw89 /dev/bus/pci/<address>`, run by hand as
//! root. The kernel does not start it on its own (it is not in
//! `kernel/driver_programs.zig`'s list): it has not yet run on the card.
//!
//! It claims the card through its node, maps its registers (BAR 2),
//! takes its DMA memory, reads the firmware from
//! `/usr/lib/firmware/rtw89/rtw8922a_fw-4.bin`, and brings the card up to
//! a running firmware (`rtw89_driver.zig`). It logs what it found, powers
//! the card off again, and ends: the steps after the firmware's start
//! (the MAC's init, the radio for the station layer) are still to come.

const std = @import("std");
const proc = @import("driver_proc.zig");
const driver = proc.driver;
const regs = @import("rtw89_regs.zig");
const rtw = @import("rtw89_driver.zig");
const pci = @import("rtw89_pci.zig");
const fw = @import("rtw89_fw.zig");
const efuse = @import("rtw89_efuse.zig");

const IDS = [_]u16{ regs.DEVICE_8922AE, regs.DEVICE_8922AE_VS };
const MATCH: driver.Match = .{ .ids = .{ .vendor = regs.VENDOR_REALTEK, .ids = &IDS } };

export var myos_driver linksection(".myos_driver") = driver.descriptor(MATCH);

pub const panic = std.debug.FullPanic(proc.onPanic);

pub export fn _start() callconv(.naked) noreturn {
    asm volatile (
        \\ mov %%rsp, %%rdi
        \\ and $-16, %%rsp
        \\ call rtw89Main
        \\ ud2
    );
}

/// The card's registers, mapped.
const Mmio = struct {
    base: usize,

    fn ptr(m: *Mmio, comptime T: type, off: u32) *volatile T {
        return @ptrFromInt(m.base + off);
    }
    pub fn read8(m: *Mmio, off: u32) u8 {
        return m.ptr(u8, off).*;
    }
    pub fn read16(m: *Mmio, off: u32) u16 {
        return m.ptr(u16, off).*;
    }
    pub fn read32(m: *Mmio, off: u32) u32 {
        return m.ptr(u32, off).*;
    }
    pub fn write8(m: *Mmio, off: u32, v: u8) void {
        m.ptr(u8, off).* = v;
    }
    pub fn write16(m: *Mmio, off: u32, v: u16) void {
        m.ptr(u16, off).* = v;
    }
    pub fn write32(m: *Mmio, off: u32, v: u32) void {
        m.ptr(u32, off).* = v;
    }
    pub fn delayUs(_: *Mmio, us: u64) void {
        if (us >= 50) return proc.sleepUs(us);
        const end = nowUsFree() + us;
        while (nowUsFree() < end) std.atomic.spinLoopHint();
    }
    pub fn nowUs(_: *Mmio) u64 {
        return nowUsFree();
    }
};

fn nowUsFree() u64 {
    return proc.api.clock_ns() / 1000;
}

/// The registers' window the driver uses: up to the second CMAC's last.
const BAR_SIZE = 0x40000;
/// Room for the firmware file (1.8 MiB now).
var fw_buf: [4 << 20]u8 = undefined;
var efuse_buf: [regs.EFUSE_PHYSICAL_SIZE + efuse.BLOCK_RF.size]u8 = undefined;

var up = false;
var unusable = false;

fn region(size: usize) ?pci.Region {
    const r = proc.dmaAlloc(size) orelse return null;
    return .{ .iova = r.iova, .mem = @as([*]u8, @ptrFromInt(r.addr))[0..size] };
}

fn log(level: driver.Level, comptime f: []const u8, args: anytype) void {
    var buf: [200]u8 = undefined;
    const s = std.fmt.bufPrintSentinel(&buf, f, args, 0) catch return;
    proc.api.log(level, s);
}

fn probe(api: *const driver.Api, dev: driver.Device, _: driver.Boot) void {
    const bar = api.pci_bar(dev, regs.BAR);
    if (bar == 0) {
        log(.err, "no register BAR", .{});
        unusable = true;
        return;
    }
    const base = api.map_registers(bar, BAR_SIZE);
    if (base == 0) return log(.err, "cannot map the registers", .{});
    api.pci_bus_master(dev);

    const n = proc.readFile("/usr/lib/firmware/" ++ fw.FILE_NAME, &fw_buf) orelse {
        log(.err, "cannot read /usr/lib/firmware/{s}", .{fw.FILE_NAME});
        unusable = true;
        return;
    };
    const mem: rtw.Memory = .{
        .rings = region(pci.RINGS_SIZE) orelse return log(.err, "no DMA memory", .{}),
        .rx_bufs = region(pci.RX_BUFS_SIZE) orelse return log(.err, "no DMA memory", .{}),
        .h2c = region(pci.H2C_SIZE) orelse return log(.err, "no DMA memory", .{}),
        .efuse_map = &efuse_buf,
    };
    var bus: Mmio = .{ .base = base };
    var d = rtw.Driver(Mmio).init(&bus, mem);
    const res = d.bringUp(fw_buf[0..n]);
    const r = &d.report;
    log(.info, "chip cv {d} acv {d} cid 0x{x} aid 0x{x}; efuse cv {?d}, thermal {?d}, secure boot {}", .{
        r.chip.cv, r.chip.acv, r.chip.cid, r.chip.aid, r.ecv, r.thermal_k, r.secure.secure_boot,
    });
    if (res) |_| {
        log(.info, "firmware {d}.{d}.{d}.{d} runs (tries {d}); rfe {d}, mac {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{
            r.fw_version.major, r.fw_version.minor, r.fw_version.sub, r.fw_version.idx,
            r.download_tries,   r.rf.rfe_type,      r.mac_addr[0],    r.mac_addr[1],
            r.mac_addr[2],      r.mac_addr[3],      r.mac_addr[4],    r.mac_addr[5],
        });
        d.powerOff();
        up = true;
    } else |e| {
        log(.err, "bring-up failed: {s}", .{@errorName(e)});
        if (e == error.EfuseGuard) unusable = true;
    }
}

fn isUp() bool {
    return up;
}

export fn rtw89Main(sp: [*]const usize) callconv(.c) noreturn {
    std.mem.doNotOptimizeAway(&myos_driver);
    proc.serve(sp, "rtw89", probe, isUp, &unusable);
}
