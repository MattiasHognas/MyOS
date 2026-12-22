//! The registers of an NVIDIA GB20x (Blackwell) GPU that its driver
//! reads and writes up to GSP-RM running, as BAR 0 offsets. Written from
//! the documented behaviour in Linux's nova-core (`regs.rs`,
//! `gpu/regs.rs`, `fb/regs.rs`, `falcon/fsp.rs`, `falcon/gsp.rs`) and
//! nouveau (`nvkm/subdev/fsp`, `nvkm/subdev/gsp`), with NVIDIA's
//! open-gpu-doc manuals behind both. Imports nothing.

pub const VENDOR_NVIDIA: u16 = 0x10de;
/// The GeForce RTX 5070 Ti (GB203).
pub const DEVICE_RTX_5070_TI: u16 = 0x2c05;

/// BAR 0 holds the registers; the driver maps its first 16 MiB.
pub const BAR = 0;
pub const BAR_SIZE: usize = 16 << 20;

// The chip's identity.

pub const PMC_BOOT_0: u32 = 0x0000_0000;
pub const PMC_BOOT_42: u32 = 0x0000_0a00;

/// BOOT_0's architecture (bits 28:24, and bit 8 above them on chips
/// from Fermi on): below Fermi's 0xc with bit 8 clear is a chip too old.
pub fn boot0OlderThanFermi(boot0: u32) bool {
    return (boot0 >> 8) & 1 == 0 and (boot0 >> 24) & 0x1f < 0xc;
}

/// BOOT_42: architecture in 29:24, implementation in 23:20, the
/// revision's major in 19:16 and minor in 15:12. The chip id is the
/// architecture and implementation together (GB203: 0x1b3).
pub fn chipId(boot42: u32) u32 {
    return (boot42 >> 20) & 0x3ff;
}
pub fn revision(boot42: u32) struct { major: u4, minor: u4 } {
    return .{ .major = @truncate(boot42 >> 16), .minor = @truncate(boot42 >> 12) };
}

pub const ARCH_BLACKWELL_GB20X: u32 = 0x1b;
pub const CHIP_GB202: u32 = 0x1b2;
pub const CHIP_GB203: u32 = 0x1b3;
pub const CHIP_GB205: u32 = 0x1b5;
pub const CHIP_GB206: u32 = 0x1b6;
pub const CHIP_GB207: u32 = 0x1b7;

/// The GB20x chips the driver knows: all take the same firmware files
/// (linux-firmware's `nvidia/gb203` and the rest are links to `gb202`).
pub fn knownChip(id: u32) ?[]const u8 {
    return switch (id) {
        CHIP_GB202 => "gb202",
        CHIP_GB203 => "gb203",
        CHIP_GB205 => "gb205",
        CHIP_GB206 => "gb206",
        CHIP_GB207 => "gb207",
        else => null,
    };
}

// The framebuffer.

/// The usable framebuffer, in MiB, as the firmware's boot left it (an
/// always-on scratch register: read only).
pub const USABLE_FB_SIZE_IN_MB: u32 = 0x0011_83a4;

/// GB20x's sysmem flush page, the raw bus address split in two (bits 7:0
/// of the low half ignored; the high half's 19:0 are bits 51:32). The
/// high half first: the low write takes it.
pub const FBHUB0_FLUSH_SYSMEM_ADDR_LO: u32 = 0x008a_1d58;
pub const FBHUB0_FLUSH_SYSMEM_ADDR_HI: u32 = 0x008a_1d5c;

/// The PCI configuration space's mirror in BAR 0 (Hopper and later):
/// read only here, since configuration space is the kernel's.
pub const PCI_CONFIG_MIRROR: u32 = 0x0009_2000;
pub const PCI_CONFIG_MIRROR_SIZE: u32 = 0x1000;

// The FSP, the card's root of trust (a falcon at 0x8f2000).

pub const FSP_BASE: u32 = 0x008f_2000;
/// GB20x's FSP secure boot status: 0xff once its boot completed.
pub const THERM_I2CS_SCRATCH_GB202: u32 = 0x00ad_00bc;
pub const FSP_BOOT_COMPLETE: u32 = 0xff;

/// The FSP's external memory, channel 0: a control word (offset in 7:2,
/// block in 15:8, auto-increment on write in bit 24, on read in 25) and
/// a data word.
pub const FSP_EMEMC: u32 = FSP_BASE + 0xac0;
pub const FSP_EMEMD: u32 = FSP_BASE + 0xac4;
pub const EMEMC_AINCW: u32 = 1 << 24;
pub const EMEMC_AINCR: u32 = 1 << 25;
/// The channel's size: no message is longer.
pub const FSP_EMEM_SIZE: u32 = 1024;

/// The queue to the FSP and the one back, channel 0: head and tail. Not
/// circular: both are 0 again after each exchange; a tail points at the
/// last word written.
pub const FSP_QUEUE_HEAD: u32 = 0x008f_2c00;
pub const FSP_QUEUE_TAIL: u32 = 0x008f_2c04;
pub const FSP_MSGQ_HEAD: u32 = 0x008f_2c80;
pub const FSP_MSGQ_TAIL: u32 = 0x008f_2c84;

// The GSP, the RISC-V core GSP-RM runs on (a falcon at 0x110000, its
// RISC-V registers at 0x111000).

pub const GSP_BASE: u32 = 0x0011_0000;
pub const GSP_RISCV_BASE: u32 = 0x0011_1000;
pub const GSP_MAILBOX0: u32 = GSP_BASE + 0x040;
pub const GSP_MAILBOX1: u32 = GSP_BASE + 0x044;
/// The OS register: the bootloader's application version goes here.
pub const GSP_OS: u32 = GSP_BASE + 0x080;
pub const GSP_HWCFG2: u32 = GSP_BASE + 0x0f4;
/// HWCFG2's RISC-V branch privilege lockdown: set until the FMC lets go.
pub const HWCFG2_RISCV_BR_PRIV_LOCKDOWN: u32 = 1 << 13;
/// While the FSP holds the GSP's registers, they read as this pattern.
pub const PRIV_LOCKED_PATTERN: u32 = 0xbadf_4100;
pub const PRIV_LOCKED_MASK: u32 = 0xffff_ff00;
/// The doorbell: written (0) after the command queue's write pointer.
pub const GSP_QUEUE_HEAD: u32 = GSP_BASE + 0xc00;
pub const GSP_RISCV_CPUCTL: u32 = GSP_RISCV_BASE + 0x388;
pub const RISCV_CPUCTL_ACTIVE: u32 = 1 << 7;
pub const RISCV_CPUCTL_HALTED: u32 = 1 << 4;
/// MAILBOX0's bit the GSP sets once it has suspended after an unload.
pub const MAILBOX0_SUSPENDED: u32 = 1 << 31;

/// Whether HWCFG2 says the FSP has let the CPU read the GSP's registers.
pub fn privReleased(hwcfg2: u32) bool {
    return hwcfg2 != 0 and hwcfg2 & PRIV_LOCKED_MASK != PRIV_LOCKED_PATTERN;
}

// Ranges of BAR 0 whose writes could change what outlives a reset, or
// that are not the driver's: named so that a test can show no write
// reaches them. The write path refuses far more (everything not on its
// list, `nvidia_io.zig`); these are the ones that matter most.

pub const Range = struct { start: u32, end: u32, what: []const u8 };

pub const PERSISTENT = [_]Range{
    // The VBIOS's window onto the card's flash (PROM).
    .{ .start = 0x0030_0000, .end = 0x0040_0000, .what = "the VBIOS's flash window (PROM)" },
    // The fuses and the field-programmable fuses (FPF).
    .{ .start = 0x0082_0000, .end = 0x0083_0000, .what = "the fuses" },
    // The always-on secure scratch registers (they outlive GC6).
    .{ .start = 0x0011_8000, .end = 0x0011_9000, .what = "the always-on scratch registers" },
    // Configuration space, which is the kernel's.
    .{ .start = PCI_CONFIG_MIRROR, .end = PCI_CONFIG_MIRROR + PCI_CONFIG_MIRROR_SIZE, .what = "PCI configuration space" },
    // The FSP's own registers but its queue and external memory.
    .{ .start = FSP_BASE, .end = FSP_EMEMC, .what = "the FSP's falcon" },
    // The thermal block, the FSP's boot status among it.
    .{ .start = 0x00ad_0000, .end = 0x00ad_1000, .what = "the thermal block" },
};

// The card's memory as the driver reaches it once GSP-RM runs: the
// window BAR 0 opens onto VRAM, and the MMU's TLB invalidation.
// Written from nova-core's `mm/regs.rs`, `mm/pramin.rs` and `regs.rs`,
// and nouveau's `tu102_vmm_flush`.

/// BAR 0's window onto VRAM (PRAMIN): 1 MiB at this offset, showing VRAM
/// from the base `PRAMIN_WINDOW` sets.
pub const PRAMIN: u32 = 0x0070_0000;
pub const PRAMIN_SIZE: u32 = 1 << 20;
/// GB10x and GB20x's register for the window's base (`NV_XAL_EP_BAR0_WINDOW`):
/// bits 38:16 of the VRAM address in its bits 22:0, so 64 KiB aligned.
pub const PRAMIN_WINDOW: u32 = 0x0010_fd40;
pub const PRAMIN_WINDOW_SHIFT: u6 = 16;
pub const PRAMIN_WINDOW_MASK: u32 = (1 << 23) - 1;

/// The MMU's TLB invalidation: the page directory's address (bits 39:8 in
/// the low register, 47:40 in the high one), then the control register
/// with its trigger set, which the MMU clears once done.
pub const TLB_FLUSH_PDB_LO: u32 = 0x00b8_30a0;
pub const TLB_FLUSH_PDB_HI: u32 = 0x00b8_30a4;
pub const TLB_FLUSH_CTRL: u32 = 0x00b8_30b0;
/// Every address of the page directory named.
pub const TLB_FLUSH_ALL_VA: u32 = 1 << 0;
/// Every page directory (the one named ignored).
pub const TLB_FLUSH_ALL_PDB: u32 = 1 << 1;
/// Only the hub's TLBs (BAR 1 and BAR 2, the copy engines, display).
pub const TLB_FLUSH_HUB_ONLY: u32 = 1 << 2;
/// The acknowledgement asked for, bits 8:7.
pub const TLB_FLUSH_ACK_MASK: u32 = 3 << 7;
pub const TLB_FLUSH_TRIGGER: u32 = 1 << 31;

// The CPU's side of the card at run time, past the boot: the doorbell
// a channel's work is submitted with and the interrupt tree's leaves
// for the engines' non-stall interrupts (nouveau's `tu102_vfn`,
// `ga100_vfn` and `gb202_chan_doorbell_handle`, nova-core's
// `irq/regs.rs`). All of it is state of the running card, gone at a
// reset.

/// The virtual function's registers seen from the physical function:
/// the interrupt tree at its start, the user mode block (whose doorbell
/// `NOTIFY_CHANNEL_PENDING` is) above it.
pub const VF_BASE: u32 = 0x00b8_0000;
pub const VF_USERMODE: u32 = VF_BASE + 0x3_0000;
/// The doorbell: a channel's work-submit token written here makes the
/// host read its USERD's `GP_PUT`.
pub const VF_DOORBELL: u32 = VF_USERMODE + 0x90;
/// GB20x's work-submit token: bit 30, the channel's runlist in 29:16,
/// its channel id in 15:0.
pub fn doorbellToken(runlist: u32, chid: u32) u32 {
    return (1 << 30) | ((runlist & 0x3fff) << 16) | (chid & 0xffff);
}
/// The interrupt tree's leaves: 16 of 32 vectors each; a leaf's pending
/// bits cleared by writing them (write one to clear), enabled and
/// disabled by the two registers beside it; the top's subtrees (one bit
/// for each two leaves) enabled and disabled the same way.
pub const VF_INTR_LEAF: u32 = VF_BASE + 0x1000;
pub const VF_INTR_LEAF_EN_SET: u32 = VF_BASE + 0x1200;
pub const VF_INTR_LEAF_EN_CLEAR: u32 = VF_BASE + 0x1400;
pub const VF_INTR_TOP_EN_SET: u32 = VF_BASE + 0x1608;
pub const VF_INTR_TOP_EN_CLEAR: u32 = VF_BASE + 0x1610;
pub const VF_INTR_LEAVES: u32 = 16;

/// The GPU's timer (`PTIMER`), nanoseconds, read high, low, high: read
/// only here.
pub const PTIMER_TIME_0: u32 = 0x0000_9400;
pub const PTIMER_TIME_1: u32 = 0x0000_9410;

// The display, once GSP-RM runs (nouveau's `rm/r535/disp.c` and
// `dispnv50/disp.c`).

/// The flush of the CPU's writes through BAR 1 into VRAM: 1 written
/// starts it, bit 1 reads set while it runs.
pub const UFLUSH_FB_FLUSH: u32 = 0x0007_0000;
pub const UFLUSH_FB_FLUSH_START: u32 = 1;
pub const UFLUSH_FB_FLUSH_PENDING: u32 = 1 << 1;

/// The display channels' user areas: the core channel's, then each
/// window channel's and each window's immediate channel's by instance,
/// 4 KiB apart; `PUT` at offset 0 of each (a byte offset in the channel's
/// 4 KiB push buffer), `GET` at 4.
pub const DISP_USER_CORE: u32 = 0x0068_0000;
pub const DISP_USER_WINDOW: u32 = 0x0069_0000;
pub const DISP_USER_WIMM: u32 = 0x006b_0000;
pub const DISP_USER_STRIDE: u32 = 0x1000;
pub const DISP_CHANNELS: u32 = 32;
pub const DISP_PUSH_SIZE: u32 = 4096;

/// Whether `off` is a display channel's `PUT`.
pub fn dispPut(off: u32) bool {
    if (off == DISP_USER_CORE) return true;
    inline for (.{ DISP_USER_WINDOW, DISP_USER_WIMM }) |base| {
        if (off >= base and off < base + DISP_CHANNELS * DISP_USER_STRIDE and (off - base) % DISP_USER_STRIDE == 0) return true;
    }
    return false;
}
