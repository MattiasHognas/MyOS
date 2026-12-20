//! The RTL8922AE's registers as the driver reaches them: every read and
//! write of the driver goes through `Io`, over a bus that is the card's
//! mapped BAR in the driver program (`rtw89_main.zig`) and a model of the
//! card in the host tests (`tests/host/rtw89_model.zig`). Imports only
//! the register file.
//!
//! The one rule kept here and nowhere else: nothing the driver does
//! writes the card's efuse, its one-time memory, or anything else that
//! outlives a reset. `Io` refuses, before it reaches the bus, every write
//! that would program the efuse: the controller's register with its
//! ready bit or a mode set (a program command; a read is the address
//! with both clear), its data register (the word a program would write),
//! a change to its timing register other than the two bits the reads
//! use, and any command of the crystal's serial port (XTAL SI) to the
//! analog die's efuse port. A refused write is counted (`refused`), and
//! the driver stops at its next step (`rtw89_driver.zig`).
//!
//! A bus is any type with `read8`, `read16`, `read32` (offset to value),
//! `write8`, `write16`, `write32` (offset, value), `delayUs` (waits at
//! least that long) and `nowUs` (a monotonic clock).

const regs = @import("rtw89_regs.zig");

pub const Error = error{
    /// A register did not reach its value in time.
    Timeout,
    /// A write that could program the efuse was asked for and refused.
    EfuseGuard,
};

/// Whether a 32-bit write of `value` at `off`, over a register that holds
/// `old`, is one the driver may make: false for every write that would
/// program the efuse. Pure, so the tests hold it against every write.
pub fn allowed(off: u32, old: u32, value: u32) bool {
    return switch (off) {
        // A read command: the address alone.
        regs.EFUSE_CTRL => value & ~regs.EF_ADDR_MASK == 0,
        regs.EFUSE_CTRL_1 => false,
        regs.EFUSE_CTRL_2 => (old ^ value) & ~(regs.EF_BURST | regs.R_SYM_AUTOLOAD_WITH_PMC_SEL) == 0,
        regs.WLAN_XTAL_SI_CTRL => xtalAllowed(value),
        else => true,
    };
}

fn xtalAllowed(value: u32) bool {
    if (value & regs.XTAL_SI_CMD_POLL == 0) return true;
    const addr: u8 = @intCast(regs.get(regs.XTAL_SI_ADDR_MASK, value));
    return switch (addr) {
        regs.XtalSi.EFUSE_LOW_ADDR, regs.XtalSi.EFUSE_CTRL, regs.XtalSi.EFUSE_READ_VAL => false,
        else => true,
    };
}

/// Whether a write of `width` bytes at `off` touches one of the guarded
/// registers: those are written whole or not at all.
fn guarded(off: u32, width: u32) bool {
    for ([_]u32{ regs.EFUSE_CTRL, regs.EFUSE_CTRL_1, regs.EFUSE_CTRL_2, regs.WLAN_XTAL_SI_CTRL }) |g| {
        if (off < g + 4 and g < off + width) return true;
    }
    return false;
}

pub fn Io(comptime Bus: type) type {
    return struct {
        const Self = @This();

        bus: *Bus,
        /// Writes refused (`allowed`): never more than 0 in a driver that
        /// works as written.
        refused: u32 = 0,

        pub fn init(bus: *Bus) Self {
            return .{ .bus = bus };
        }

        pub fn r8(self: *Self, off: u32) u8 {
            return self.bus.read8(off);
        }
        pub fn r16(self: *Self, off: u32) u16 {
            return self.bus.read16(off);
        }
        pub fn r32(self: *Self, off: u32) u32 {
            return self.bus.read32(off);
        }

        pub fn w32(self: *Self, off: u32, value: u32) void {
            if (guarded(off, 4)) {
                const old = if (off == regs.EFUSE_CTRL_2) self.bus.read32(off) else 0;
                if (off & 3 != 0 or !allowed(off, old, value)) {
                    self.refused += 1;
                    return;
                }
            }
            self.bus.write32(off, value);
        }
        pub fn w16(self: *Self, off: u32, value: u16) void {
            if (guarded(off, 2)) {
                self.refused += 1;
                return;
            }
            self.bus.write16(off, value);
        }
        pub fn w8(self: *Self, off: u32, value: u8) void {
            if (guarded(off, 1)) {
                self.refused += 1;
                return;
            }
            self.bus.write8(off, value);
        }

        pub fn set32(self: *Self, off: u32, bits: u32) void {
            self.w32(off, self.r32(off) | bits);
        }
        pub fn clr32(self: *Self, off: u32, bits: u32) void {
            self.w32(off, self.r32(off) & ~bits);
        }
        /// The field `mask` of the register set to `v` (`write32_mask`).
        pub fn mask32(self: *Self, off: u32, mask: u32, v: u32) void {
            self.w32(off, (self.r32(off) & ~mask) | regs.field(mask, v));
        }
        pub fn get32(self: *Self, off: u32, mask: u32) u32 {
            return regs.get(mask, self.r32(off));
        }
        pub fn set16(self: *Self, off: u32, bits: u32) void {
            self.w16(off, self.r16(off) | @as(u16, @truncate(bits)));
        }
        pub fn clr16(self: *Self, off: u32, bits: u32) void {
            self.w16(off, self.r16(off) & ~@as(u16, @truncate(bits)));
        }
        pub fn mask16(self: *Self, off: u32, mask: u32, v: u32) void {
            const m: u16 = @truncate(mask);
            self.w16(off, (self.r16(off) & ~m) | @as(u16, @truncate(regs.field(mask, v))));
        }
        pub fn get16(self: *Self, off: u32, mask: u32) u32 {
            return regs.get(mask, self.r16(off));
        }
        pub fn set8(self: *Self, off: u32, bits: u32) void {
            self.w8(off, self.r8(off) | @as(u8, @truncate(bits)));
        }
        pub fn clr8(self: *Self, off: u32, bits: u32) void {
            self.w8(off, self.r8(off) & ~@as(u8, @truncate(bits)));
        }

        pub fn delayUs(self: *Self, us: u64) void {
            self.bus.delayUs(us);
        }

        /// Read `off` every `interval_us` until `(value & mask) == want`, for
        /// at most `timeout_us`: the value it found (`read_poll_timeout`).
        pub fn poll32(self: *Self, off: u32, mask: u32, want: u32, interval_us: u64, timeout_us: u64) Error!u32 {
            const end = self.bus.nowUs() + timeout_us;
            while (true) {
                const v = self.r32(off);
                if (v & mask == want) return v;
                if (self.bus.nowUs() >= end) return error.Timeout;
                self.bus.delayUs(interval_us);
            }
        }

        /// Write `val` under `mask` into the XTAL SI register `offset`.
        pub fn xtalWrite(self: *Self, offset: u8, val: u8, mask: u8) Error!void {
            const cmd = regs.field(regs.XTAL_SI_ADDR_MASK, offset) |
                regs.field(regs.XTAL_SI_DATA_MASK, val) |
                regs.field(regs.XTAL_SI_BITMASK_MASK, mask) |
                regs.field(regs.XTAL_SI_MODE_MASK, regs.XTAL_SI_NORMAL_WRITE) |
                regs.XTAL_SI_CMD_POLL;
            const before = self.refused;
            self.w32(regs.WLAN_XTAL_SI_CTRL, cmd);
            if (self.refused != before) return error.EfuseGuard;
            _ = try self.poll32(regs.WLAN_XTAL_SI_CTRL, regs.XTAL_SI_CMD_POLL, 0, 50, 50_000);
        }

        /// The XTAL SI register `offset`.
        pub fn xtalRead(self: *Self, offset: u8) Error!u8 {
            const cmd = regs.field(regs.XTAL_SI_ADDR_MASK, offset) |
                regs.field(regs.XTAL_SI_MODE_MASK, regs.XTAL_SI_NORMAL_READ) |
                regs.XTAL_SI_CMD_POLL;
            const before = self.refused;
            self.w32(regs.WLAN_XTAL_SI_CTRL, cmd);
            if (self.refused != before) return error.EfuseGuard;
            const v = try self.poll32(regs.WLAN_XTAL_SI_CTRL, regs.XTAL_SI_CMD_POLL, 0, 50, 50_000);
            return @intCast(regs.get(regs.XTAL_SI_DATA_MASK, v));
        }
    };
}
