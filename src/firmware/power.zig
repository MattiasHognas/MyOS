//! Ending the machine: the firmware paths a reboot or a power-off takes.
//!
//! The FADT says how (found with `acpi.findTable`, read in the packed
//! layout ACPI gives it): a reset register to restart through, and the
//! PM1a and PM1b control blocks to power off through, with the SLP_TYP
//! values the DSDT's `_S5` package gives -- read by scanning the DSDT
//! for the name and the package of constants that follows, no AML
//! interpreter. The tables the FADT points at are trusted as
//! `acpi.findTable` trusts the ones it lists.
//!
//! Where the firmware has none of these: the keyboard controller's reset
//! line and a triple fault end a restart, and a halt a power-off (as
//! Linux's POWER_OFF falls back to HALT where there is no S5).

const std = @import("std");
const acpi = @import("acpi.zig");
const pmm = @import("../kernel/pmm.zig");
const cpu = @import("../arch/x86_64/cpu.zig");
const serial = @import("../drivers/serial.zig");
const build_options = @import("build_options");

const log = std.log.scoped(.power);

/// SLP_EN, the bit of a PM control block that puts the machine to sleep
/// with the SLP_TYP value written beside it: bit 13, as the ACPI spec's
/// PM1 control register gives it (and ACPICA and QEMU agree on).
const SLP_EN: u32 = 1 << 13;

/// The SLP_TYP of S5 where the DSDT says nothing: what the ACPI spec
/// numbers the sleep states give it (S1 1, S2 2, S3 3, S4 4, S5 5).
const S5_TYP: u8 = 5;

/// The system's I/O address space, as the FADT's generic addresses name
/// it (System Memory is 0).
const SYS_IO: u8 = 1;

const ResetReg = struct { port: u16, width: u8, value: u8 };
const CntBlk = struct { port: u16, width: u8 };

fn fadtU32(f: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, f[off..][0..4], .little);
}

/// Restart the machine through the firmware: the FADT's reset register
/// if it has one, then the keyboard controller's reset line, then a
/// triple fault. Never returns.
pub fn reset() noreturn {
    if (acpiResetReg()) |r| {
        writeResetReg(r);
        // Being here means the write did not end the machine.
        log.info("the FADT's reset register did not end the machine", .{});
    }
    keyboardReset();
    log.info("the keyboard controller did not end the machine; a triple fault follows", .{});
    tripleFault();
}

/// Power off through ACPI's S5: the SLP_TYP values of the DSDT's `_S5`
/// package (or the spec's 5 where there is none) with SLP_EN, written to
/// the PM1a and the PM1b control blocks the FADT gives. The machine is
/// then on its way off and waited for, as Linux does (its power-off has
/// no way back); where the firmware has no S5 to write, a halt ends the
/// machine instead.
pub fn powerOff() noreturn {
    if (acpiPowerOff()) {
        while (true) asm volatile ("cli; hlt");
    }
    log.info("no ACPI power-off; halting", .{});
    halt();
}

/// The test kernel: whether `halt` waits for the host before it ends
/// QEMU, so that the host can take a picture of the screen as the end
/// left it (the scenario `modetest`, a panic drawn over a program's
/// picture). Set by the test that asks for that end.
pub var hold_before_exit = false;

/// Say so on the serial line and wait for a character from the host on
/// it, polled with interrupts off, or for some 50 million polls (each a
/// trip out of the virtual machine: a minute or so).
fn holdForHost() void {
    serial.puts("MYOS_HALT_HELD\n");
    var polls: u64 = 0;
    while (polls < 50_000_000) : (polls += 1) {
        if (serial.pollByte() != null) return;
        std.atomic.spinLoopHint();
    }
}

/// Stop the CPU for good: disable interrupts and halt forever. In the
/// test kernel, exit QEMU with a failure status instead, so a halted test
/// run ends immediately rather than timing out. (`main.halt` is this, for
/// the paths that end in a panic.)
pub fn halt() noreturn {
    if (comptime build_options.is_test) {
        serial.puts("MYOS_HALT\n");
        if (hold_before_exit) holdForHost();
        @import("qemu_exit").exit(1);
    }
    while (true) asm volatile ("cli; hlt");
}

/// The FADT's reset register and value, if the FADT has one: the
/// RESET_REG_SUP flag, and the register in the system's I/O space with a
/// width of 8, 16 or 32 bits at offset 0.
fn acpiResetReg() ?ResetReg {
    const f = acpi.findTable("FACP") orelse return null;
    if (f.len < 0x81) return null; // the flags, the register and its value
    if (fadtU32(f, 0x70) & (1 << 10) == 0) return null; // RESET_REG_SUP
    const gas = f[0x74..][0..12];
    if (gas[0] != SYS_IO) return null; // not the system's I/O space
    if (gas[2] != 0) return null; // a bit offset: not handled
    const width = gas[1];
    if (width != 8 and width != 16 and width != 32) return null;
    return .{
        .port = @truncate(std.mem.readInt(u64, gas[4..12], .little)),
        .width = width,
        .value = f[0x80],
    };
}

fn writeResetReg(r: ResetReg) void {
    switch (r.width) {
        8 => cpu.outb(r.port, r.value),
        16 => cpu.outw(r.port, r.value),
        else => cpu.outl(r.port, r.value),
    }
}

/// The keyboard controller's reset line: the 8042 pulses it when 0xFE is
/// written to its command port. Its input buffer is waited for, bounded,
/// so a machine without one goes on to the triple fault. (QEMU does not
/// implement this; being here afterwards means it did not end the
/// machine.)
fn keyboardReset() void {
    var waits: u32 = 0;
    while ((cpu.inb(0x64) & 0x02) != 0) { // the input buffer full
        if (waits >= 65_536) return;
        waits += 1;
    }
    cpu.outb(0x64, 0xFE);
}

/// The last resort: an interrupt that cannot be delivered -- the IDT is
/// empty, so the CPU faults while it faults, and resets. (QEMU with
/// -no-reboot ends the machine instead of resetting it; either way it
/// ends.) Never returns.
fn tripleFault() noreturn {
    const null_idt: [10]u8 = @splat(0); // limit 0, base 0
    asm volatile (
        \\cli
        \\lidt %[idt]
        \\int3
        :
        : [idt] "m" (null_idt),
    );
    unreachable;
}

/// The S5 written to the PM control blocks, if the FADT has any: true
/// when one was written to (being here afterwards means it did not end
/// the machine).
fn acpiPowerOff() bool {
    const f = acpi.findTable("FACP") orelse return false;
    if (f.len < 0x5A) return false; // the PM blocks and the control length
    const slp = s5SleepTypes() orelse [2]u8{ S5_TYP, S5_TYP };
    const len = f[0x59]; // the PM1 control blocks' width in bytes
    const a = pmCntBlk(f, 0x40, 0xAC, len);
    const b = pmCntBlk(f, 0x44, 0xB8, len);
    if (a == null and b == null) return false;
    // As Linux does: the SLP_TYP first, then the SLP_EN with it, the two
    // writes split for hardware that watches the register closely.
    if (a) |blk| writeCntBlk(blk, slp[0], false);
    if (b) |blk| writeCntBlk(blk, slp[1], false);
    if (a) |blk| writeCntBlk(blk, slp[0], true);
    if (b) |blk| writeCntBlk(blk, slp[1], true);
    return true;
}

/// One PM control block: from the FADT's extended register if it has one
/// (the system's I/O space, a width of 16 or 32 bits at offset 0), else
/// from the legacy 32-bit port (the system's I/O space, `legacy_len`
/// bytes wide).
fn pmCntBlk(f: []const u8, legacy_off: usize, gas_off: usize, legacy_len: u8) ?CntBlk {
    if (gas_off + 12 <= f.len) {
        const gas = f[gas_off..][0..12];
        if (gas[0] == SYS_IO and gas[2] == 0 and (gas[1] == 16 or gas[1] == 32)) {
            return .{ .port = @truncate(std.mem.readInt(u64, gas[4..12], .little)), .width = gas[1] };
        }
    }
    if (legacy_off + 4 <= f.len) {
        const port = fadtU32(f, legacy_off);
        const width = legacy_len * 8;
        if (port != 0 and (width == 16 or width == 32)) {
            return .{ .port = @truncate(port), .width = width };
        }
    }
    return null;
}

fn writeCntBlk(blk: CntBlk, slp: u8, en: bool) void {
    var val: u32 = @as(u32, slp) << 10;
    if (en) val |= SLP_EN;
    switch (blk.width) {
        32 => cpu.outl(blk.port, val),
        else => cpu.outw(blk.port, @truncate(val)), // 16
    }
}

/// The SLP_TYP values of the DSDT's `_S5` package: the first two
/// integers, the PM1a's and the PM1b's, as the ACPI spec's sleep type
/// data gives them. Found by scanning the DSDT for the name segment (a
/// name of four characters or fewer is its characters padded with
/// underscores) and reading the package of constants that follows -- no
/// AML interpreter. Null where there is no readable `_S5`; the caller
/// then uses the spec's S5.
fn s5SleepTypes() ?[2]u8 {
    const dsdt = dsdtBytes() orelse return null;
    const seg = [_]u8{ 0x5F, 0x53, 0x35, 0x5F }; // "_S5", padded
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, dsdt, i, &seg)) |pos| : (i = pos + 1) {
        if (s5Package(dsdt, pos + seg.len)) |types| return types;
    }
    return null;
}

/// The DSDT, through the FADT: the extended pointer if there is one, else
/// the 32-bit one. (QEMU does not list the DSDT in the XSDT, and the FADT
/// is where it points at it.)
fn dsdtBytes() ?[]const u8 {
    const f = acpi.findTable("FACP") orelse return null;
    if (f.len < 0x94) return null; // the two DSDT pointers
    var phys: u64 = std.mem.readInt(u64, f[0x8C..][0..8], .little);
    if (phys == 0) phys = fadtU32(f, 0x28);
    if (phys == 0) return null;
    const t = pmm.physToVirt(phys);
    if (!std.mem.eql(u8, t[0..4], "DSDT")) return null;
    const len = std.mem.readInt(u32, t[4..8], .little);
    if (len < 36) return null;
    return t[0..len];
}

/// The package after a `_S5` name segment: the PackageOp, its one-byte
/// length (a `_S5` package is small), the element count, and constants --
/// the first two as SLP_TYP values. Null if what follows is not that.
fn s5Package(dsdt: []const u8, at: usize) ?[2]u8 {
    if (at + 3 > dsdt.len) return null;
    if (dsdt[at] != 0x12) return null; // PackageOp
    if (dsdt[at + 1] >> 6 != 0) return null; // a one-byte PkgLength only
    const count = dsdt[at + 2];
    if (count < 2) return null;
    var e = at + 3;
    var types: [2]u8 = undefined;
    var n: usize = 0;
    while (n < types.len) : (n += 1) {
        const val = amlConst(dsdt, &e) orelse return null;
        types[n] = @truncate(val);
    }
    return types;
}

/// One AML constant at `*at`, and what follows it: ZeroOp, OneOp, and the
/// byte, word, double and quad prefixes with their values. Null for
/// anything else.
fn amlConst(dsdt: []const u8, at: *usize) ?u64 {
    if (at.* >= dsdt.len) return null;
    const op = dsdt[at.*];
    at.* += 1;
    const n: usize = switch (op) {
        0x00 => 0, // ZeroOp
        0x01 => 1, // OneOp
        0x0A => 1, // BytePrefix
        0x0B => 2, // WordPrefix
        0x0C => 4, // DWordPrefix
        0x0E => 8, // QWordPrefix
        else => return null,
    };
    if (at.* + n > dsdt.len) return null;
    const bytes = dsdt[at.* .. at.* + n];
    at.* += n;
    return switch (op) {
        0x00 => 0,
        0x01 => 1,
        0x0A => bytes[0],
        0x0B => std.mem.readInt(u16, bytes[0..2], .little),
        0x0C => std.mem.readInt(u32, bytes[0..4], .little),
        else => std.mem.readInt(u64, bytes[0..8], .little), // 0x0E
    };
}
