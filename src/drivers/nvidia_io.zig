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
//! - the GSP's OS register, and its doorbell (only 0);
//! - once GSP-RM runs, BAR 0's window onto VRAM (`PRAMIN`): its base
//!   only where the window overlaps a range of VRAM the driver was given
//!   (`allowVram`: its heap, and the BAR 1 page tables GSP-RM made), and
//!   its words only where they land inside such a range. GSP-RM's own
//!   memory (its WPR, its heap, the FRTS) is in none. VRAM itself does
//!   not outlive a reset;
//! - the MMU's TLB invalidation: the page directory named, and the
//!   control register with nothing but the trigger, the scope bits and
//!   the acknowledgement set;
//! - at run time, once GSP-RM runs (`nvidia_chan.zig`): the channels'
//!   doorbell, with a work-submit token (bit 31 clear), and the
//!   interrupt tree's leaves (pending bits cleared, enabled, disabled)
//!   and its top's enables, for the engines' non-stall interrupts. State
//!   of the running card, all of it, gone at a reset;
//! - once GSP-RM runs, for the display (nouveau's `nv50_dmac_kick`): the
//!   flush of the CPU's writes through BAR 1 (only its start, 1), and
//!   each display channel's `PUT` (the core's, the 32 windows' and the
//!   32 immediate channels', in their user areas; a 4-byte aligned
//!   offset inside the channel's 4 KiB push buffer). Both name where the
//!   card reads its own VRAM next, nothing that outlives a reset.
//!
//! A refused write is counted (`refused`) and the driver stops at its next
//! step (`nvidia_driver.zig`). The ranges it matters most for are named
//! in `nvidia_regs.zig` (`PERSISTENT`); the tests send random writes at
//! them and at all of BAR 0.
//!
//! A bus is any type with `read32` (offset to value), `write32` (offset,
//! value), `delayUs` (waits at least that long), `nowUs` (a monotonic
//! clock) and `dmaAlloc` (bytes of memory the card can reach: a `Region`,
//! or null). A bus may have `trace` (what the driver tells as it goes)
//! and `interrupted` (whether the driver was told to end: a signal in the
//! driver program), which ends the waits of the bring-up (`abortable`).

const regs = @import("nvidia_regs.zig");

pub const Error = error{
    /// A register did not reach its value in time.
    Timeout,
    /// A write off the list was asked for and refused.
    WriteGuard,
    /// The driver was told to end while it brought the card up.
    Interrupted,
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
        regs.FSP_QUEUE_TAIL => b.cot and !b.poisoned and value & 3 == 0 and b.off >= 4 and value <= b.off - 4,
        regs.FSP_QUEUE_HEAD, regs.FSP_MSGQ_HEAD, regs.FSP_MSGQ_TAIL, regs.GSP_QUEUE_HEAD => value == 0,
        regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO => true,
        regs.FBHUB0_FLUSH_SYSMEM_ADDR_HI => value >> 20 == 0,
        regs.GSP_OS => true,
        regs.VF_DOORBELL => value >> 31 == 0,
        regs.VF_INTR_TOP_EN_SET, regs.VF_INTR_TOP_EN_CLEAR => true,
        regs.UFLUSH_FB_FLUSH => value == regs.UFLUSH_FB_FLUSH_START,
        else => intrLeaf(off) or (regs.dispPut(off) and value & 3 == 0 and value < regs.DISP_PUSH_SIZE),
    };
}

/// Whether `off` is one of the interrupt tree's leaf registers: a leaf's
/// pending bits, or its enable and disable.
fn intrLeaf(off: u32) bool {
    inline for (.{ regs.VF_INTR_LEAF, regs.VF_INTR_LEAF_EN_SET, regs.VF_INTR_LEAF_EN_CLEAR }) |base| {
        if (off >= base and off < base + 4 * regs.VF_INTR_LEAVES) return true;
    }
    return false;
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

/// VRAM the driver may write through the window: up to `MAX_VRAM`
/// ranges, and where the window is.
pub const MAX_VRAM = 64;
pub const VramRange = struct { lo: u64, hi: u64 };

pub const Vram = struct {
    ranges: [MAX_VRAM]VramRange = undefined,
    n: u32 = 0,
    /// The window's base, once a write set it.
    window: ?u64 = null,

    pub fn inside(v: *const Vram, lo: u64, hi: u64) bool {
        for (v.ranges[0..v.n]) |r| if (lo >= r.lo and hi <= r.hi) return true;
        return false;
    }

    fn overlaps(v: *const Vram, lo: u64, hi: u64) bool {
        for (v.ranges[0..v.n]) |r| if (lo < r.hi and r.lo < hi) return true;
        return false;
    }
};

/// Whether a write of `value` at `off` to the VRAM window or the TLB
/// invalidation is one the driver may make, given what `v` allows; null
/// for any other register. Pure, as `allowed`.
pub fn allowedVram(v: *const Vram, off: u32, value: u32) ?bool {
    if (off >= regs.PRAMIN and off < regs.PRAMIN + regs.PRAMIN_SIZE) {
        const base = v.window orelse return false;
        const at = base + (off - regs.PRAMIN);
        return v.inside(at, at + 4);
    }
    return switch (off) {
        regs.PRAMIN_WINDOW => blk: {
            if (value & ~regs.PRAMIN_WINDOW_MASK != 0) break :blk false;
            const base = @as(u64, value) << regs.PRAMIN_WINDOW_SHIFT;
            break :blk v.overlaps(base, base + regs.PRAMIN_SIZE);
        },
        regs.TLB_FLUSH_PDB_LO => true,
        regs.TLB_FLUSH_PDB_HI => value <= 0xff,
        regs.TLB_FLUSH_CTRL => value & regs.TLB_FLUSH_TRIGGER != 0 and
            value & ~(regs.TLB_FLUSH_TRIGGER | regs.TLB_FLUSH_ALL_VA | regs.TLB_FLUSH_ALL_PDB | regs.TLB_FLUSH_HUB_ONLY | regs.TLB_FLUSH_ACK_MASK) == 0,
        else => null,
    };
}

/// An NVDM header's type (bits 31:24), when the rest is NVIDIA's: the
/// vendor-defined message type 0x7e and vendor id 0x10de.
pub fn nvdmType(word: u32) u32 {
    if (word & 0x7f != 0x7e or (word >> 8) & 0xffff != regs.VENDOR_NVIDIA) return 0;
    return word >> 24;
}

/// What the driver last did to the card, kept so that a failure can be
/// told with the register and the call it stopped at.
pub const Last = struct {
    /// The last register read or written, and its value.
    reg: u32 = 0,
    value: u32 = 0,
    write: bool = false,
    /// The last wait for a register that ran out: what was waited for
    /// and what the register held.
    poll_timed_out: bool = false,
    poll_reg: u32 = 0,
    poll_mask: u32 = 0,
    poll_want: u32 = 0,
    poll_got: u32 = 0,
    /// The error code of the FSP's last answer.
    fsp_error: u32 = 0,
    /// The last write refused (`allowed`).
    refused_reg: u32 = 0,
    refused_value: u32 = 0,
    /// The last command sent to GSP-RM: its function, what it named (an
    /// allocation's class, a control's command; else 0) and on which
    /// object, whether it was answered and with which status.
    rpc: u32 = 0,
    rpc_what: u32 = 0,
    rpc_object: u32 = 0,
    rpc_answered: bool = true,
    rpc_status: u32 = 0,
    /// Commands sent and messages taken, in all.
    sent: u32 = 0,
    taken: u32 = 0,
};

/// What the driver tells its bus as it goes, for a bus that has a
/// `trace` (the driver program's log; the tests' record): a stage of the
/// bring-up reached, a command sent, its answer, a message of GSP-RM's
/// own, a wait for a register that ran out, a write refused.
pub const Event = union(enum) {
    stage: []const u8,
    rpc: struct { function: u32, what: u32, object: u32, len: u32 },
    answer: struct { function: u32, what: u32, status: u32, len: u32 },
    message: struct { function: u32, payload: []const u8 },
    poll_timeout: struct { reg: u32, mask: u32, want: u32, got: u32 },
    refused: struct { reg: u32, value: u32 },
};

pub fn Io(comptime Bus: type) type {
    return struct {
        const Self = @This();

        bus: *Bus,
        burst: Burst = .{},
        vram: Vram = .{},
        last: Last = .{},
        /// Writes refused (`allowed`): never more than 0 in a driver that
        /// works as written.
        refused: u32 = 0,
        /// While set (the bring-up), a wait ends with `Interrupted` once
        /// the bus says the driver was told to end. Never set while the
        /// card is let go of: those waits run their whole time.
        abortable: bool = false,

        pub fn init(bus: *Bus) Self {
            return .{ .bus = bus };
        }

        pub fn r32(self: *Self, off: u32) u32 {
            const v = self.bus.read32(off);
            self.last.reg = off;
            self.last.value = v;
            self.last.write = false;
            return v;
        }

        fn tell(self: *Self, ev: Event) void {
            if (@hasDecl(Bus, "trace")) self.bus.trace(ev);
        }

        /// A stage of the bring-up reached.
        pub fn stage(self: *Self, name: []const u8) void {
            self.tell(.{ .stage = name });
        }

        /// A command of `function` sent to GSP-RM, naming `what` (a
        /// class, a control's command, or 0) on `object`.
        pub fn rpcSent(self: *Self, function: u32, what: u32, object: u32, len: usize) void {
            self.last.rpc = function;
            self.last.rpc_what = what;
            self.last.rpc_object = object;
            self.last.rpc_answered = false;
            self.last.rpc_status = 0;
            self.last.sent +%= 1;
            self.tell(.{ .rpc = .{ .function = function, .what = what, .object = object, .len = @intCast(len) } });
        }

        /// The last command sent answered with `status` (the message's
        /// result, or the call's own status inside it).
        pub fn rpcAnswered(self: *Self, status: u32, len: usize) void {
            self.last.rpc_answered = true;
            self.last.rpc_status = status;
            self.tell(.{ .answer = .{ .function = self.last.rpc, .what = self.last.rpc_what, .status = status, .len = @intCast(len) } });
        }

        /// The last command's answer carried a call's own status that
        /// refuses it.
        pub fn rpcRefused(self: *Self, status: u32) void {
            self.last.rpc_status = status;
            self.tell(.{ .answer = .{ .function = self.last.rpc, .what = self.last.rpc_what, .status = status, .len = 0 } });
        }

        /// A message of GSP-RM's own taken (not an answer).
        pub fn messageTaken(self: *Self, function: u32, payload: []const u8) void {
            self.last.taken +%= 1;
            self.tell(.{ .message = .{ .function = function, .payload = payload } });
        }

        /// The one write path.
        pub fn w32(self: *Self, off: u32, value: u32) void {
            const ok = off & 3 == 0 and (allowedVram(&self.vram, off, value) orelse allowed(&self.burst, off, value));
            step(&self.burst, off, value, !ok);
            if (ok and off == regs.PRAMIN_WINDOW) self.vram.window = @as(u64, value) << regs.PRAMIN_WINDOW_SHIFT;
            if (!ok) {
                self.refused += 1;
                self.last.refused_reg = off;
                self.last.refused_value = value;
                self.tell(.{ .refused = .{ .reg = off, .value = value } });
                return;
            }
            self.last.reg = off;
            self.last.value = value;
            self.last.write = true;
            self.bus.write32(off, value);
        }

        /// VRAM from `lo` to `hi` writable through the window from now on;
        /// false when the list is full.
        pub fn allowVram(self: *Self, lo: u64, hi: u64) bool {
            for (self.vram.ranges[0..self.vram.n]) |*r| {
                if (lo <= r.hi and r.lo <= hi) {
                    r.lo = @min(r.lo, lo);
                    r.hi = @max(r.hi, hi);
                    return true;
                }
            }
            if (self.vram.n == MAX_VRAM) return false;
            self.vram.ranges[self.vram.n] = .{ .lo = lo, .hi = hi };
            self.vram.n += 1;
            return true;
        }

        /// The window closed again: nothing of VRAM writable.
        pub fn forgetVram(self: *Self) void {
            self.vram = .{};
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

        /// Whether the driver was told to end (a bus without the word
        /// never is).
        pub fn interrupted(self: *Self) bool {
            return if (@hasDecl(Bus, "interrupted")) self.bus.interrupted() else false;
        }

        /// The bring-up's check between its steps and in its waits.
        pub fn checkAbort(self: *Self) Error!void {
            if (self.abortable and self.interrupted()) return error.Interrupted;
        }

        /// A wait for `off` that ran out, kept and told.
        pub fn timedOut(self: *Self, off: u32, mask: u32, want: u32, got: u32) void {
            self.last.poll_timed_out = true;
            self.last.poll_reg = off;
            self.last.poll_mask = mask;
            self.last.poll_want = want;
            self.last.poll_got = got;
            self.tell(.{ .poll_timeout = .{ .reg = off, .mask = mask, .want = want, .got = got } });
        }

        /// Read `off` every `interval_us` until `(value & mask) == want`,
        /// for at most `timeout_us`: the value it found.
        pub fn poll32(self: *Self, off: u32, mask: u32, want: u32, interval_us: u64, timeout_us: u64) Error!u32 {
            const end = self.bus.nowUs() + timeout_us;
            while (true) {
                const v = self.r32(off);
                if (v & mask == want) return v;
                try self.checkAbort();
                if (self.bus.nowUs() >= end) {
                    self.timedOut(off, mask, want, v);
                    return error.Timeout;
                }
                self.bus.delayUs(interval_us);
            }
        }
    };
}
