//! An NVIDIA GB20x's registers as its driver reaches them: every read and
//! write goes through `Io`, over a bus that is BAR 0 mapped in the driver
//! program (`nvidia_main.zig`) and a model of the card in the host tests
//! (`tests/host/nvidia_model.zig`). Imports only the register file.
//!
//! The one rule kept here and nowhere else: the driver never writes the
//! card's VBIOS, its flash, its fuses or anything else that outlives a
//! reset. `Io` lets through only the writes on its list (`allowed`),
//! each with the values it may carry, and refuses every other before it
//! reaches the bus:
//!
//! - the FSP's external memory, channel 0: a burst's start (offset and
//!   one auto-increment bit, nothing more), and its data words, where the
//!   message's second word must name the Chain of Trust (NVDM type 0x14).
//!   Every other message, Product Reconfiguration Control's among them
//!   (the one whose writes land in the InfoROM and survive a reset), is
//!   refused at that word, and nothing more of its burst reaches the card;
//! - the FSP's queue: its tail (a word offset inside the channel) only
//!   after a whole burst that was a Chain of Trust, its head only 0; the
//!   queue back, both only 0;
//! - the sysmem flush page's two halves;
//! - the GSP's OS register, and its doorbell (only 0).
//!
//! A refused write is counted (`refused`) and the driver stops at its next
//! step (`nvidia_driver.zig`). The ranges it matters most for are named
//! in `nvidia_regs.zig` (`PERSISTENT`); the tests send random writes at
//! them and at all of BAR 0.
//!
//! A bus is any type with `read32` (offset to value), `write32` (offset,
//! value), `delayUs` (waits at least that long), `nowUs` (a monotonic
//! clock) and `dmaAlloc` (bytes of memory the card can reach: a `Region`,
//! or null).

const regs = @import("nvidia_regs.zig");

pub const Error = error{
    /// A register did not reach its value in time.
    Timeout,
    /// A write off the list was asked for and refused.
    WriteGuard,
};

/// Memory the card reaches by DMA: its bus address and where the driver
/// sees it.
pub const Region = struct {
    iova: u64,
    mem: []u8,

    pub fn sub(r: Region, off: usize, len: usize) Region {
        return .{ .iova = r.iova + off, .mem = r.mem[off..][0..len] };
    }
};

/// The Chain of Trust's NVDM type: the one FSP message the driver sends.
pub const NVDM_TYPE_COT: u32 = 0x14;

/// What the FSP's external memory burst under way is, for `allowed`.
pub const Burst = struct {
    /// A write burst started at offset 0 and not yet refused.
    writing: bool = false,
    /// The next data word's offset.
    off: u32 = 0,
    /// The message's second word was a Chain of Trust's NVDM header.
    cot: bool = false,
    /// A word of this burst was refused: the rest of it is.
    poisoned: bool = false,
};

/// Whether a write of `value` at `off` is one the driver may make, given
/// the burst under way (`b`). Pure, so the tests hold it against every
/// write; `step` keeps `b` up to date for a write that is let through.
pub fn allowed(b: *const Burst, off: u32, value: u32) bool {
    return switch (off) {
        regs.FSP_EMEMC => value == regs.EMEMC_AINCW or value == regs.EMEMC_AINCR,
        regs.FSP_EMEMD => b.writing and !b.poisoned and b.off < regs.FSP_EMEM_SIZE and
            (b.off != 4 or nvdmType(value) == NVDM_TYPE_COT),
        regs.FSP_QUEUE_TAIL => b.cot and !b.poisoned and value & 3 == 0 and value + 4 <= b.off,
        regs.FSP_QUEUE_HEAD, regs.FSP_MSGQ_HEAD, regs.FSP_MSGQ_TAIL, regs.GSP_QUEUE_HEAD => value == 0,
        regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO => true,
        regs.FBHUB0_FLUSH_SYSMEM_ADDR_HI => value >> 20 == 0,
        regs.GSP_OS => true,
        else => false,
    };
}

/// The burst after a write `allowed` let through (or, `refused`, one it
/// did not).
pub fn step(b: *Burst, off: u32, value: u32, refused: bool) void {
    switch (off) {
        regs.FSP_EMEMC => if (!refused) {
            b.* = .{ .writing = value == regs.EMEMC_AINCW };
        },
        regs.FSP_EMEMD => if (refused) {
            b.poisoned = true;
        } else {
            if (b.off == 4) b.cot = true;
            b.off += 4;
        },
        // A message sent: the next needs a burst of its own.
        regs.FSP_QUEUE_HEAD => if (!refused) {
            b.* = .{};
        },
        else => {},
    }
}

/// An NVDM header's type (bits 31:24), when the rest is NVIDIA's: the
/// vendor-defined message type 0x7e and vendor id 0x10de.
pub fn nvdmType(word: u32) u32 {
    if (word & 0x7f != 0x7e or (word >> 8) & 0xffff != regs.VENDOR_NVIDIA) return 0;
    return word >> 24;
}

pub fn Io(comptime Bus: type) type {
    return struct {
        const Self = @This();

        bus: *Bus,
        burst: Burst = .{},
        /// Writes refused (`allowed`): never more than 0 in a driver that
        /// works as written.
        refused: u32 = 0,

        pub fn init(bus: *Bus) Self {
            return .{ .bus = bus };
        }

        pub fn r32(self: *Self, off: u32) u32 {
            return self.bus.read32(off);
        }

        /// The one write path.
        pub fn w32(self: *Self, off: u32, value: u32) void {
            const ok = off & 3 == 0 and allowed(&self.burst, off, value);
            step(&self.burst, off, value, !ok);
            if (!ok) {
                self.refused += 1;
                return;
            }
            self.bus.write32(off, value);
        }

        pub fn delayUs(self: *Self, us: u64) void {
            self.bus.delayUs(us);
        }

        pub fn nowUs(self: *Self) u64 {
            return self.bus.nowUs();
        }

        pub fn dmaAlloc(self: *Self, size: usize) ?Region {
            return self.bus.dmaAlloc(size);
        }

        /// Read `off` every `interval_us` until `(value & mask) == want`,
        /// for at most `timeout_us`: the value it found.
        pub fn poll32(self: *Self, off: u32, mask: u32, want: u32, interval_us: u64, timeout_us: u64) Error!u32 {
            const end = self.bus.nowUs() + timeout_us;
            while (true) {
                const v = self.r32(off);
                if (v & mask == want) return v;
                if (self.bus.nowUs() >= end) return error.Timeout;
                self.bus.delayUs(interval_us);
            }
        }
    };
}
