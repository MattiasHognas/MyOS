//! Work run on a GB20x through GSP-RM: the engines found, the graphics
//! engine's context made once (the golden context), and channels, each
//! a GPFIFO ring the driver writes and the host reads, bound to the
//! graphics engine or a copy engine, with the engines' objects on it.
//! Work is submitted by writing GPFIFO entries, the ring's `GP_PUT` in
//! its USERD and the doorbell; its completion is a semaphore the channel
//! releases after the work, followed by a non-stall interrupt. GSP-RM's
//! robust-channel error (`EVENT_RC_TRIGGERED`) kills a channel: its
//! pending work ends in an error and its objects are freed on GSP-RM.
//!
//! Written from nouveau's `rm/r535/fifo.c`, `rm/r570/fifo.c`,
//! `rm/r535/gr.c`, `rm/r570/gr.c`, `rm/r535/ce.c`, `rm/engine.c`,
//! `rm/gb20x.c`, `engine/fifo/gb202.c`, `engine/ce/gb202.c`,
//! `nvif/chanc36f.c`, `nvif/chan506f.c` and `gv100_fence.c`, with the
//! structures as NVIDIA's open-gpu-kernel-modules has them at 570.144
//! (`alloc_channel.h`, `ctrl2080fifo.h`, `ctrl2080gpu.h`,
//! `ctrl2080internal.h`, `ctrla06f.h`, `clc36f.h`, `cl906f.h`); their
//! sizes and offsets are checked at compile time.
//!
//! As nouveau does it with GSP-RM, the driver plays the CPU's half of
//! NVIDIA's resource manager: it chooses each channel's id and gives
//! GSP-RM the channel's instance block, RAMFC and USERD (in VRAM) and its
//! method buffer (in system memory). A channel is allocated under the
//! device of its address space's client, and GSP-RM makes its channel
//! group (a TSG of one) as it does for nouveau; it is bound to its
//! engine (`NVA06F_CTRL_CMD_BIND`) and scheduled
//! (`NVA06F_CTRL_CMD_GPFIFO_SCHEDULE`). A graphics channel's context
//! buffers are the driver's: the channel's own allocated for it, the
//! global ones made with the golden context shared, all mapped in its
//! address space and promoted to GSP-RM (`NV2080_CTRL_CMD_GPU_PROMOTE_CTX`).
//!
//! The memory comes through the memory part's interface
//! (`nvidia_memif.zig`); registers through `Io`, whose list has the
//! doorbell and the interrupt tree's leaves for this.

const std = @import("std");
const io = @import("nvidia_io.zig");
const regs = @import("nvidia_regs.zig");
const rm = @import("nvidia_rm.zig");
const memory = @import("nvidia_memif.zig");

const Handle = rm.Handle;
const Mem = memory.Mem;

// Classes, Blackwell GB20x's (nouveau's `gb20x_gpu`).

pub const BLACKWELL_CHANNEL_GPFIFO_B: u32 = 0xca6f;
pub const BLACKWELL_DMA_COPY_B: u32 = 0xcab5;
pub const BLACKWELL_INLINE_TO_MEMORY_A: u32 = 0xcd40;
pub const FERMI_TWOD_A: u32 = 0x902d;
pub const BLACKWELL_B: u32 = 0xce97;
pub const BLACKWELL_COMPUTE_B: u32 = 0xcec0;
/// The class family every channel class answers `NVA06F` controls for.
pub const KEPLER_CHANNEL_GPFIFO_A: u32 = 0xa06f;

/// The classes a graphics channel offers, the copy engine's first; a copy
/// channel offers the copy engine's alone.
pub const GR_CLASSES = [_]u32{ BLACKWELL_DMA_COPY_B, BLACKWELL_INLINE_TO_MEMORY_A, FERMI_TWOD_A, BLACKWELL_B, BLACKWELL_COMPUTE_B };
pub const CE_CLASSES = [_]u32{BLACKWELL_DMA_COPY_B};

// Engine types: `NV2080_ENGINE_TYPE_*` (what a channel is bound to) and
// `RM_ENGINE_TYPE_*` (what the device table names), and the interrupt
// table's `MC_ENGINE_IDX_*`, at 570.144.

pub const NV2080_ENGINE_TYPE_GR0: u32 = 0x01;
pub const RM_ENGINE_TYPE_GR0: u32 = 0x01;
pub const RM_ENGINE_TYPE_COPY0: u32 = 0x09;
pub const RM_ENGINE_TYPE_COPY19: u32 = 0x1c;
pub const MC_ENGINE_IDX_CE0: u32 = 15;
pub const MC_ENGINE_IDX_CE19: u32 = 34;
pub const MC_ENGINE_IDX_GR0: u32 = 84;

/// A copy engine's `NV2080_ENGINE_TYPE`: 0x09 on for the first ten, 0x34
/// on for the ten after.
pub fn nv2080Copy(inst: u32) u32 {
    return if (inst < 10) 0x09 + inst else 0x34 + (inst - 10);
}

// Controls.

pub const NV2080_CTRL_CMD_FIFO_GET_DEVICE_INFO_TABLE: u32 = 0x2080_1112;
pub const NV2080_CTRL_CMD_CE_GET_FAULT_METHOD_BUFFER_SIZE: u32 = 0x2080_2a08;
pub const NV2080_CTRL_CMD_INTERNAL_STATIC_KGR_GET_CONTEXT_BUFFERS_INFO: u32 = 0x2080_0a32;
pub const NV2080_CTRL_CMD_INTERNAL_INTR_GET_KERNEL_TABLE: u32 = 0x2080_0a5c;
pub const NV2080_CTRL_CMD_GPU_GET_FERMI_GPC_INFO: u32 = 0x2080_0137;
pub const NV2080_CTRL_CMD_GPU_GET_FERMI_TPC_INFO: u32 = 0x2080_0138;
pub const NV2080_CTRL_CMD_GR_GET_ZCULL_INFO: u32 = 0x2080_1206;
pub const NV2080_CTRL_CMD_GPU_PROMOTE_CTX: u32 = 0x2080_012b;
pub const NVA06F_CTRL_CMD_GPFIFO_SCHEDULE: u32 = 0xa06f_0103;
pub const NVA06F_CTRL_CMD_BIND: u32 = 0xa06f_0104;

/// The CE's register naming which copy engines are the graphics
/// engine's (bits 9:0), read only (`dev_ce.h`).
pub const CE_GRCE_MASK: u32 = 0x0010_40d8;

// The structures.

/// `NV_MEMORY_DESC_PARAMS`.
pub const MemoryDesc = extern struct {
    base: u64 = 0,
    size: u64 = 0,
    address_space: u32 = 0,
    cache_attrib: u32 = 0,
};
pub const ADDR_SYSMEM: u32 = 1;
pub const ADDR_FBMEM: u32 = 2;

/// `NV_CHANNEL_ALLOC_PARAMS` at 570.144 (`tpcConfigID` new since 535).
pub const ChannelAllocParams = extern struct {
    h_object_error: Handle = 0,
    h_object_buffer: Handle = 0,
    gp_fifo_offset: u64 = 0,
    gp_fifo_entries: u32 = 0,
    flags: u32 = 0,
    h_context_share: Handle = 0,
    h_va_space: Handle = 0,
    h_userd_memory: [8]Handle = @splat(0),
    userd_offset: [8]u64 = @splat(0),
    engine_type: u32 = 0,
    cid: u32 = 0,
    sub_device_id: u32 = 0,
    h_object_ecc_error: Handle = 0,
    instance_mem: MemoryDesc = .{},
    userd_mem: MemoryDesc = .{},
    ramfc_mem: MemoryDesc = .{},
    mthdbuf_mem: MemoryDesc = .{},
    h_phys_channel_group: Handle = 0,
    internal_flags: u32 = 0,
    error_notifier_mem: MemoryDesc = .{},
    ecc_error_notifier_mem: MemoryDesc = .{},
    process_id: u32 = 0,
    sub_process_id: u32 = 0,
    encrypt_iv: [3]u32 = @splat(0),
    decrypt_iv: [3]u32 = @splat(0),
    hmac_nonce: [8]u32 = @splat(0),
    tpc_config_id: u32 = 0,
};

// `NVOS04_FLAGS_*`, the ones nouveau sets to other than 0.
pub const NVOS04_FLAGS_GROUP_CHANNEL_RUNQUEUE_SHIFT = 4;
pub const NVOS04_FLAGS_PRIVILEGED_CHANNEL: u32 = 1 << 5;
pub const NVOS04_FLAGS_USERD_INDEX_SHIFT = 8;
pub const NVOS04_FLAGS_USERD_INDEX_PAGE_SHIFT = 12;
pub const NVOS04_FLAGS_USERD_INDEX_PAGE_FIXED: u32 = 1 << 21;
// `NV_KERNELCHANNEL_ALLOC_INTERNALFLAGS_*`.
pub const INTERNALFLAGS_PRIVILEGE_USER: u32 = 0;
pub const INTERNALFLAGS_PRIVILEGE_ADMIN: u32 = 1;
pub const INTERNALFLAGS_ERROR_NOTIFIER_NONE: u32 = 1 << 2;
pub const INTERNALFLAGS_ECC_ERROR_NOTIFIER_NONE: u32 = 1 << 4;
/// Channels whose USERD share one page (`CHID_PER_USERD`).
pub const CHID_PER_USERD = 8;

/// The flags nouveau's `r535_chan_alloc` gives a channel `chid`.
pub fn channelFlags(chid: u32, runq: u32, priv: bool) u32 {
    var f: u32 = (runq & 1) << NVOS04_FLAGS_GROUP_CHANNEL_RUNQUEUE_SHIFT;
    if (priv) f |= NVOS04_FLAGS_PRIVILEGED_CHANNEL;
    f |= (chid % CHID_PER_USERD) << NVOS04_FLAGS_USERD_INDEX_SHIFT;
    f |= (chid / CHID_PER_USERD) << NVOS04_FLAGS_USERD_INDEX_PAGE_SHIFT;
    f |= NVOS04_FLAGS_USERD_INDEX_PAGE_FIXED;
    return f;
}

/// The channel id a channel's flags name.
pub fn flagsChid(flags: u32) u32 {
    return ((flags >> NVOS04_FLAGS_USERD_INDEX_PAGE_SHIFT) & 0x1ff) * CHID_PER_USERD + ((flags >> NVOS04_FLAGS_USERD_INDEX_SHIFT) & 7);
}

pub const BindParams = extern struct { engine_type: u32 };
pub const ScheduleParams = extern struct { enable: u8, skip_submit: u8 = 0 };

/// `NVC0B5_ALLOCATION_PARAMETERS`: a copy engine's object.
pub const CeAllocParams = extern struct { version: u32 = 1, engine_type: u32 };

/// `NV2080_CTRL_FIFO_DEVICE_ENTRY`.
pub const DeviceEntry = extern struct {
    engine_data: [16]u32,
    pbdma_ids: [2]u32,
    pbdma_fault_ids: [2]u32,
    num_pbdmas: u32,
    engine_name: [16]u8,
};
/// `ENGINE_INFO_TYPE_*`: the indices into `engine_data` used here.
pub const INFO_ENG_DESC = 0;
pub const INFO_RM_ENGINE_TYPE = 2;
pub const INFO_RUNLIST = 3;
pub const INFO_RUNLIST_PRI_BASE = 11;
pub const DEVICE_INFO_MAX = 32;

/// `NV2080_CTRL_FIFO_GET_DEVICE_INFO_TABLE_PARAMS`.
pub const DeviceInfoParams = extern struct {
    base_index: u32 = 0,
    num_entries: u32 = 0,
    more: u8 = 0,
    entries: [DEVICE_INFO_MAX]DeviceEntry = std.mem.zeroes([DEVICE_INFO_MAX]DeviceEntry),
};

pub const FaultMethodBufferParams = extern struct { size: u32 = 0 };

/// `NV2080_CTRL_INTERNAL_ENGINE_CONTEXT_BUFFER_INFO` and the table of
/// them, eight engines of 0x1a each.
pub const CtxBufInfo = extern struct { size: u32, alignment: u32 };
pub const CTX_ENGINE_IDS = 0x1a;
pub const CtxBuffersParams = extern struct {
    engines: [8][CTX_ENGINE_IDS]CtxBufInfo = std.mem.zeroes([8][CTX_ENGINE_IDS]CtxBufInfo),
};

/// `NV0080_CTRL_FIFO_GET_ENGINE_CONTEXT_PROPERTIES_ENGINE_ID_*`.
pub const CTX_ID_GRAPHICS = 0x00;
pub const CTX_ID_ZCULL = 0x08;
pub const CTX_ID_PAGEPOOL = 0x0d;
pub const CTX_ID_RTV = 0x0f;
pub const CTX_ID_PATCH = 0x10;
pub const CTX_ID_BUNDLE_CB = 0x11;
pub const CTX_ID_ATTRIBUTE_CB = 0x13;
pub const CTX_ID_RTV_CB_GLOBAL = 0x14;
pub const CTX_ID_FECS_EVENT = 0x17;
pub const CTX_ID_PRIV_ACCESS_MAP = 0x18;

/// `NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ID_*`.
pub const PROMOTE_MAIN: u16 = 0;
pub const PROMOTE_PATCH: u16 = 2;
pub const PROMOTE_BUNDLE_CB: u16 = 3;
pub const PROMOTE_PAGEPOOL: u16 = 4;
pub const PROMOTE_ATTRIBUTE_CB: u16 = 5;
pub const PROMOTE_RTV_CB_GLOBAL: u16 = 6;
pub const PROMOTE_FECS_EVENT: u16 = 9;
pub const PROMOTE_PRIV_ACCESS_MAP: u16 = 10;
pub const PROMOTE_UNRESTRICTED_PRIV_ACCESS_MAP: u16 = 11;

/// `NV2080_CTRL_GPU_PROMOTE_CTX_BUFFER_ENTRY` and the parameters.
pub const PromoteEntry = extern struct {
    gpu_phys_addr: u64 = 0,
    gpu_virt_addr: u64 = 0,
    size: u64 = 0,
    phys_attr: u32 = 0,
    buffer_id: u16 = 0,
    initialize: u8 = 0,
    nonmapped: u8 = 0,
};
pub const PROMOTE_MAX = 16;
pub const PromoteParams = extern struct {
    engine_type: u32 = 0,
    h_client: Handle = 0,
    chid: u32 = 0,
    h_chan_client: Handle = 0,
    h_object: Handle = 0,
    h_virt_memory: Handle = 0,
    virt_address: u64 = 0,
    size: u64 = 0,
    entry_count: u32 = 0,
    entries: [PROMOTE_MAX]PromoteEntry align(8) = @splat(.{}),
};

/// `NV2080_CTRL_INTERNAL_INTR_GET_KERNEL_TABLE_ENTRY` and the parameters.
pub const IntrEntry = extern struct {
    engine_idx: u16,
    pmc_intr_mask: u32,
    vector_stall: u32,
    vector_nonstall: u32,
};
pub const INTR_TABLE_MAX = 128;
pub const IntrTableParams = extern struct {
    table_len: u32 = 0,
    table: [INTR_TABLE_MAX]IntrEntry = std.mem.zeroes([INTR_TABLE_MAX]IntrEntry),
    subtree_map: [7][2]u8 = std.mem.zeroes([7][2]u8),
};

pub const GpcInfoParams = extern struct { gpc_mask: u32 = 0 };
pub const TpcInfoParams = extern struct { gpc_id: u32, tpc_mask: u32 = 0 };

/// `NV2080_CTRL_GR_GET_ZCULL_INFO_PARAMS`: what NVK's
/// `DRM_NOUVEAU_GET_ZCULL_INFO` gives, but the context switch's two.
pub const ZcullParams = extern struct {
    width_align_pixels: u32 = 0,
    height_align_pixels: u32 = 0,
    pixel_squares_by_aliquots: u32 = 0,
    aliquot_total: u32 = 0,
    region_byte_multiplier: u32 = 0,
    region_header_size: u32 = 0,
    subregion_header_size: u32 = 0,
    subregion_count: u32 = 0,
    subregion_width_align_pixels: u32 = 0,
    subregion_height_align_pixels: u32 = 0,
};

/// `rpc_rc_triggered_v17_02` at 570.144: what `EVENT_RC_TRIGGERED` says.
pub const RcTriggered = extern struct {
    nv2080_engine_type: u32,
    chid: u32,
    gfid: u32,
    except_level: u32,
    except_type: u32,
    scope: u32,
    partition_attribution_id: u16,
    mmu_fault_addr_lo: u32,
    mmu_fault_addr_hi: u32,
    mmu_fault_type: u32,
    callback_needed: u8,
    rc_journal_buffer_size: u32,
};

comptime {
    std.debug.assert(@sizeOf(MemoryDesc) == 24);
    std.debug.assert(@offsetOf(ChannelAllocParams, "engine_type") == 128);
    std.debug.assert(@offsetOf(ChannelAllocParams, "instance_mem") == 144);
    std.debug.assert(@offsetOf(ChannelAllocParams, "userd_mem") == 168);
    std.debug.assert(@offsetOf(ChannelAllocParams, "mthdbuf_mem") == 216);
    std.debug.assert(@offsetOf(ChannelAllocParams, "internal_flags") == 244);
    std.debug.assert(@offsetOf(ChannelAllocParams, "process_id") == 296);
    std.debug.assert(@offsetOf(ChannelAllocParams, "tpc_config_id") == 360);
    std.debug.assert(@sizeOf(ChannelAllocParams) == 368);
    std.debug.assert(@sizeOf(ScheduleParams) == 2);
    std.debug.assert(@sizeOf(CeAllocParams) == 8);
    std.debug.assert(@sizeOf(DeviceEntry) == 100);
    std.debug.assert(@offsetOf(DeviceInfoParams, "entries") == 12);
    std.debug.assert(@sizeOf(DeviceInfoParams) == 3212);
    std.debug.assert(@sizeOf(CtxBuffersParams) == 8 * 26 * 8);
    std.debug.assert(@sizeOf(PromoteEntry) == 32);
    std.debug.assert(@offsetOf(PromoteParams, "entries") == 48);
    std.debug.assert(@sizeOf(PromoteParams) == 48 + 16 * 32);
    std.debug.assert(@sizeOf(IntrEntry) == 16);
    std.debug.assert(@offsetOf(IntrTableParams, "subtree_map") == 2052);
    std.debug.assert(@sizeOf(IntrTableParams) == 2068);
    std.debug.assert(@sizeOf(ZcullParams) == 40);
    std.debug.assert(@offsetOf(RcTriggered, "partition_attribution_id") == 24);
    std.debug.assert(@offsetOf(RcTriggered, "mmu_fault_addr_lo") == 28);
    std.debug.assert(@offsetOf(RcTriggered, "callback_needed") == 40);
    std.debug.assert(@sizeOf(RcTriggered) == 48);
}

// The push buffer's methods (`cl906f.h`'s method header, `clc36f.h`'s
// host methods on subchannel 0).

pub const SEC_OP_INC: u32 = 1;
pub const SEC_OP_NON_INC: u32 = 3;
pub const SEC_OP_IMMD: u32 = 4;
pub const SEC_OP_ONE_INC: u32 = 5;

/// A method header: `count` data words for `method` (a byte offset) on
/// `subc`, incrementing.
pub fn methodHeader(subc: u32, method: u32, count: u32) u32 {
    return (SEC_OP_INC << 29) | (count << 16) | (subc << 13) | (method >> 2);
}

pub const NVC36F_NON_STALL_INTERRUPT: u32 = 0x20;
pub const NVC36F_MEM_OP_A: u32 = 0x28;
pub const NVC36F_SEM_ADDR_LO: u32 = 0x5c;
pub const NVC36F_SEM_EXECUTE: u32 = 0x6c;
pub const SEM_EXECUTE_RELEASE: u32 = 1;
pub const SEM_EXECUTE_RELEASE_WFI: u32 = 1 << 20;
pub const MEM_OP_D_MEMBAR: u32 = 5 << 27;

/// USERD's `GP_GET` and `GP_PUT` (`gv100_chan_userd`, 0x200 bytes a
/// channel).
pub const USERD_GP_GET: usize = 0x88;
pub const USERD_GP_PUT: usize = 0x8c;
pub const USERD_SIZE: u64 = 0x200;
/// A channel's USERD is a page of its own, as nouveau's is (one object
/// of a page for each channel, at offset 0): GSP-RM is given a page's
/// address, the index in its flags beside it.
pub const USERD_STRIDE: u64 = 0x1000;

/// A GPFIFO entry for `len` bytes at `va`: the driver's own push buffer
/// (`main`) or one of the program's, which may ask not to be prefetched.
pub fn gpEntry(va: u64, len: u32, main: bool, no_prefetch: bool) u64 {
    const lo: u32 = @truncate(va);
    var hi: u32 = @as(u32, @truncate(va >> 32)) & 0xff;
    if (!main) hi |= 1 << 9;
    hi |= (len >> 2) << 10;
    if (no_prefetch) hi |= 1 << 31;
    return @as(u64, hi) << 32 | lo;
}

// The layout of a channel's ring: the GPFIFO, then a slot of push buffer
// for each of its entries (the driver's own entry after a submit takes
// its slot), then the semaphore its work releases.

pub const GPFIFO_ENTRIES: u32 = 1024;
pub const GPFIFO_BYTES: u64 = GPFIFO_ENTRIES * 8;
pub const PUSH_SLOT: u64 = 64;
pub const PUSH_AT: u64 = GPFIFO_BYTES;
pub const SEMA_AT: u64 = PUSH_AT + GPFIFO_ENTRIES * PUSH_SLOT;
pub const RING_SIZE: u64 = SEMA_AT + memory.PAGE;
/// The most pushes one submit takes, as nouveau counts it from the
/// GPFIFO's size (`nouveau_exec_push_max_from_ib_max` of 1023).
pub const EXEC_PUSH_MAX: u32 = (GPFIFO_ENTRIES - 1) / 2 - 1;
/// A GPFIFO entry carries 40 bits of address (`GET_HI` is 8 bits): a
/// push lies below.
pub const PUSH_VA_END: u64 = 1 << 40;
/// The fence's methods: 13 words.
pub const FENCE_WORDS = 13;

// Limits.

/// Channel ids: 0 is GSP-RM's (`rsvd_chids`), 1 the golden context's,
/// 2 to 63 the programs'; far below the 2048 the host has.
pub const MAX_CHANNELS: u32 = 64;
pub const FIRST_CHID: u32 = 1;
pub const MAX_ENGINES = 32;
pub const MAX_OBJECTS = 8;
pub const MAX_CTXBUFS = 10;
/// How long a submit of the driver's own work waits for room in its
/// ring (`submitWait`); a program's never waits here.
pub const RING_WAIT_US: u64 = 2_000_000;

/// The handles of a channel and its engine objects.
pub fn chanHandle(chid: u32) Handle {
    return 0xf1f0_0000 | chid;
}
pub const HANDLE_ENGOBJ: Handle = 0xe0b0_0000;
pub const HANDLE_GOLDEN_3D: Handle = 0x9700_0000;

pub const Error = rm.Error || memory.Error || error{
    /// No engine of the kind asked for.
    NoEngine,
    /// No channel id free, or no room for another object.
    NoChannel,
    /// No address of the channel's range free.
    NoVa,
    /// The channel was killed (a robust-channel error, or the driver's
    /// end); nothing more runs on it.
    Killed,
    /// Its ring stayed full.
    RingFull,
    /// A push the host cannot take.
    BadPush,
    /// A class the channel does not offer.
    BadClass,
};

pub const Kind = enum { gr, ce };

pub const Engine = struct {
    kind: Kind,
    inst: u32,
    nv2080: u32,
    runlist: u32,
    /// Whether this copy engine is the graphics engine's (on its runlist).
    grce: bool = false,
    nonstall: ?u32 = null,
};

/// A range of addresses given out in pieces: the driver's part of an
/// address space (the range VM_INIT leaves the kernel), where channels'
/// rings and context buffers are mapped. First fit, at most `N` pieces.
pub const VaRange = struct {
    start: u64,
    end: u64,
    used: [N]Piece = @splat(.{}),

    pub const N = 128;
    const Piece = struct { va: u64 = 0, size: u64 = 0 };

    pub fn init(start: u64, end: u64) VaRange {
        return .{ .start = start, .end = end };
    }

    pub fn alloc(r: *VaRange, size: u64, alignment: u64) ?u64 {
        const a = @max(alignment, memory.PAGE);
        const sz = std.mem.alignForward(u64, size, memory.PAGE);
        var at = std.mem.alignForward(u64, @max(r.start, a), a); // never address 0
        while (at + sz <= r.end) {
            var clash: ?Piece = null;
            for (r.used) |p| {
                if (p.size != 0 and at < p.va + p.size and p.va < at + sz) {
                    clash = p;
                    break;
                }
            }
            if (clash) |p| {
                at = std.mem.alignForward(u64, p.va + p.size, a);
                continue;
            }
            for (&r.used) |*p| if (p.size == 0) {
                p.* = .{ .va = at, .size = sz };
                return at;
            };
            return null;
        }
        return null;
    }

    pub fn free(r: *VaRange, va: u64) void {
        for (&r.used) |*p| if (p.size != 0 and p.va == va) {
            p.* = .{};
            return;
        };
    }

    pub fn inUse(r: *const VaRange) u32 {
        var n: u32 = 0;
        for (r.used) |p| n += @intFromBool(p.size != 0);
        return n;
    }
};

/// A context buffer of the graphics engine, as GSP-RM describes it and
/// nouveau's `r535_gr_get_ctxbuf_info` sizes it.
pub const CtxBuf = struct {
    id: u16,
    size: u64,
    page: u6,
    alignment: u64,
    global: bool,
    init: bool,
    ro: bool,
};

/// A piece of memory a channel holds, mapped in its address space.
const Mapped = struct { vram: ?memory.Vram = null, va: u64 = 0, size: u64 = 0 };

/// Work submitted, waiting for its semaphore: its sequence number and
/// where in the ring its last entry ends.
const Pending = struct { seq: u32, end: u32 };

pub fn Fifo(comptime Bus: type) type {
    return struct {
        const Self = @This();
        pub const RmT = rm.Rm(Bus);
        pub const IoT = io.Io(Bus);

        rm: *RmT,
        mem: Mem,
        /// GSP-RM's own client, device and subdevice (from its static
        /// information), which the internal controls go to.
        internal: rm.Device,
        engines: [MAX_ENGINES]Engine = undefined,
        n_engines: u32 = 0,
        mthdbuf_size: u32 = 0,
        ctxbufs: [MAX_CTXBUFS]CtxBuf = undefined,
        n_ctxbufs: u32 = 0,
        /// The global context buffers, made with the golden context.
        ctx_global: [MAX_CTXBUFS]?memory.Vram = @splat(null),
        zcull: ZcullParams = .{},
        zcull_ctxsw: CtxBufInfo = .{ .size = 0, .alignment = 0 },
        gpcs: u32 = 0,
        tpcs: u32 = 0,
        /// Every channel's USERD, 0x200 bytes each at its id.
        userd: ?memory.Vram = null,
        channels: [MAX_CHANNELS]Channel = @splat(.{}),
        rc_seen: u32 = 0,
        /// Channels GSP-RM did not free when asked, kept for good.
        lost: u32 = 0,
        /// Interrupts taken (tests).
        interrupts: u32 = 0,
        /// The largest controls' parameters, one at a time.
        scratch: Scratch = undefined,

        const Scratch = extern union { dev: DeviceInfoParams, intr: IntrTableParams, ctx: CtxBuffersParams };

        /// A channel: its id, engine, address space, memory and ring.
        pub const Channel = struct {
            used: bool = false,
            chid: u32 = 0,
            kind: Kind = .gr,
            engine: Engine = undefined,
            vas: memory.VaSpace = undefined,
            va: *VaRange = undefined,
            /// GSP-RM still has its objects.
            alive: bool = false,
            killed: bool = false,
            /// GSP-RM did not free it when asked: the card may still run
            /// it, so its ring, instance block, buffers, mappings and id
            /// are kept for as long as the driver runs.
            lost: bool = false,
            /// The error its work ended with (negative, Linux's).
            err: i32 = 0,
            inst: ?memory.Vram = null,
            mthdbuf: ?memory.Sys = null,
            ring: ?memory.Sys = null,
            ring_va: u64 = 0,
            ctx: [MAX_CTXBUFS]Mapped = @splat(.{}),
            objects: [MAX_OBJECTS]?struct { class: u32, handle: Handle } = @splat(null),
            put: u32 = 0,
            /// Where the ring is free from: the end of the last work done.
            done_at: u32 = 0,
            seq: u32 = 0,
            done: u32 = 0,
            pending: [GPFIFO_ENTRIES]Pending = undefined,
            p_head: u32 = 0,
            p_tail: u32 = 0,

            pub fn token(ch: *const Channel) u32 {
                return regs.doorbellToken(ch.engine.runlist, ch.chid);
            }

            pub fn handle(ch: *const Channel) Handle {
                return chanHandle(ch.chid);
            }

            /// The semaphore's value: the sequence number of the last work
            /// done.
            pub fn semaphore(ch: *const Channel) u32 {
                const r = ch.ring orelse return ch.done;
                return std.mem.readInt(u32, r.mem[SEMA_AT..][0..4], .little);
            }

            /// Whether work `seq` is done.
            pub fn isDone(ch: *const Channel, seq: u32) bool {
                return @as(i32, @bitCast(ch.done -% seq)) >= 0;
            }

            /// Entries of the ring free.
            pub fn free(ch: *const Channel) u32 {
                return (ch.done_at -% ch.put -% 1) % GPFIFO_ENTRIES;
            }

            /// Whether the ring has room now for work of `pushes` pushes
            /// (and the driver's own entry after them).
            pub fn hasRoom(ch: *const Channel, pushes: usize) bool {
                return pushes <= EXEC_PUSH_MAX and ch.free() >= pushes + 1;
            }

            pub fn classes(ch: *const Channel) []const u32 {
                return switch (ch.kind) {
                    .gr => &GR_CLASSES,
                    .ce => &CE_CLASSES,
                };
            }
        };

        pub fn init(r: *RmT, mem: Mem, internal: rm.Device) Self {
            return .{ .rm = r, .mem = mem, .internal = internal };
        }

        fn x(f: *Self) *IoT {
            return f.rm.x;
        }

        fn ictl(f: *Self, cmd: u32, params: anytype) Error!void {
            return f.rm.controlT(f.internal.client, f.internal.subdevice, cmd, params);
        }

        // Bring-up.

        /// The engines and their runlists, the interrupt vectors, the
        /// method buffer's size, the graphics engine's context buffers and
        /// its golden context, the USERD block; the handler of GSP-RM's
        /// robust-channel errors.
        pub fn start(f: *Self) Error!void {
            try f.readEngines();
            try f.readInterrupts();
            var mb: FaultMethodBufferParams = .{};
            try f.ictl(NV2080_CTRL_CMD_CE_GET_FAULT_METHOD_BUFFER_SIZE, &mb);
            f.mthdbuf_size = mb.size;
            try f.readGr();
            f.userd = try f.mem.allocVram(MAX_CHANNELS * USERD_STRIDE, memory.PAGE, true);
            errdefer f.stop();
            try f.golden();
            try f.rm.onMessage(rm.EVENT_RC_TRIGGERED, f, onRc);
            f.enableInterrupts(true);
        }

        /// The device table, as nouveau's `r535_fifo_runl_ctor` reads it:
        /// the graphics engine and the copy engines, a copy engine that is
        /// the graphics engine's but alone on its runlist left out.
        fn readEngines(f: *Self) Error!void {
            const p = &f.scratch.dev;
            const grce_mask = f.x().r32(CE_GRCE_MASK) & 0x3ff;
            var base: u32 = 0;
            var entries: [64]DeviceEntry = undefined;
            var n: usize = 0;
            while (true) {
                p.* = .{ .base_index = base };
                try f.ictl(NV2080_CTRL_CMD_FIFO_GET_DEVICE_INFO_TABLE, p);
                const got = @min(p.num_entries, DEVICE_INFO_MAX);
                for (p.entries[0..got]) |e| {
                    if (n < entries.len) {
                        entries[n] = e;
                        n += 1;
                    }
                }
                if (p.more == 0 or got == 0 or n >= entries.len) break;
                base += got;
            }
            // Which runlists have the graphics engine.
            var gr_runlists: [8]u32 = undefined;
            var n_gr: usize = 0;
            for (entries[0..n]) |e| {
                if (e.engine_data[INFO_RM_ENGINE_TYPE] == RM_ENGINE_TYPE_GR0 and n_gr < gr_runlists.len) {
                    gr_runlists[n_gr] = e.engine_data[INFO_RUNLIST];
                    n_gr += 1;
                }
            }
            for (entries[0..n]) |e| {
                const t = e.engine_data[INFO_RM_ENGINE_TYPE];
                const runlist = e.engine_data[INFO_RUNLIST];
                var eng: Engine = undefined;
                if (t == RM_ENGINE_TYPE_GR0) {
                    eng = .{ .kind = .gr, .inst = 0, .nv2080 = NV2080_ENGINE_TYPE_GR0, .runlist = runlist };
                } else if (t >= RM_ENGINE_TYPE_COPY0 and t <= RM_ENGINE_TYPE_COPY19) {
                    const inst = t - RM_ENGINE_TYPE_COPY0;
                    const on_gr = std.mem.indexOfScalar(u32, gr_runlists[0..n_gr], runlist) != null;
                    const is_grce = inst < 10 and grce_mask & (@as(u32, 1) << @intCast(inst)) != 0;
                    if (is_grce and !on_gr) continue;
                    eng = .{ .kind = .ce, .inst = inst, .nv2080 = nv2080Copy(inst), .runlist = runlist, .grce = is_grce and on_gr };
                } else continue;
                if (f.n_engines < MAX_ENGINES) {
                    f.engines[f.n_engines] = eng;
                    f.n_engines += 1;
                }
            }
            if (f.find(.gr, false) == null) return error.NoEngine;
        }

        /// The non-stall interrupt vector of each engine, from GSP-RM's
        /// table (nouveau's `r535_gsp_intr_get_table`).
        fn readInterrupts(f: *Self) Error!void {
            const p = &f.scratch.intr;
            p.* = .{};
            try f.ictl(NV2080_CTRL_CMD_INTERNAL_INTR_GET_KERNEL_TABLE, p);
            for (p.table[0..@min(p.table_len, INTR_TABLE_MAX)]) |e| {
                const idx: u32 = e.engine_idx;
                for (f.engines[0..f.n_engines]) |*eng| {
                    const match = switch (eng.kind) {
                        .gr => idx == MC_ENGINE_IDX_GR0,
                        .ce => idx >= MC_ENGINE_IDX_CE0 and idx <= MC_ENGINE_IDX_CE19 and idx - MC_ENGINE_IDX_CE0 == eng.inst,
                    };
                    if (match and e.vector_nonstall < regs.VF_INTR_LEAVES * 32) eng.nonstall = e.vector_nonstall;
                }
            }
        }

        /// The graphics engine's context buffers (nouveau's
        /// `r535_gr_get_ctxbuf_info`), its zcull and its units.
        fn readGr(f: *Self) Error!void {
            const p = &f.scratch.ctx;
            p.* = .{};
            try f.ictl(NV2080_CTRL_CMD_INTERNAL_STATIC_KGR_GET_CONTEXT_BUFFERS_INFO, p);
            const Map = struct { id0: u32, id1: u16, global: bool, init: bool, ro: bool };
            const map = [_]Map{
                .{ .id0 = CTX_ID_GRAPHICS, .id1 = PROMOTE_MAIN, .global = false, .init = true, .ro = false },
                .{ .id0 = CTX_ID_PATCH, .id1 = PROMOTE_PATCH, .global = false, .init = true, .ro = false },
                .{ .id0 = CTX_ID_BUNDLE_CB, .id1 = PROMOTE_BUNDLE_CB, .global = true, .init = false, .ro = false },
                .{ .id0 = CTX_ID_PAGEPOOL, .id1 = PROMOTE_PAGEPOOL, .global = true, .init = false, .ro = false },
                .{ .id0 = CTX_ID_ATTRIBUTE_CB, .id1 = PROMOTE_ATTRIBUTE_CB, .global = true, .init = false, .ro = false },
                .{ .id0 = CTX_ID_RTV_CB_GLOBAL, .id1 = PROMOTE_RTV_CB_GLOBAL, .global = true, .init = false, .ro = false },
                .{ .id0 = CTX_ID_FECS_EVENT, .id1 = PROMOTE_FECS_EVENT, .global = true, .init = true, .ro = false },
                .{ .id0 = CTX_ID_PRIV_ACCESS_MAP, .id1 = PROMOTE_PRIV_ACCESS_MAP, .global = true, .init = true, .ro = true },
            };
            f.n_ctxbufs = 0;
            for (0..CTX_ENGINE_IDS) |i| {
                const m = for (map) |e| {
                    if (e.id0 == i) break e;
                } else continue;
                var size: u64 = p.engines[0][i].size;
                if (size == 0) continue;
                // Per-subcontext headers after the main buffer.
                if (m.id1 == PROMOTE_MAIN) size = std.mem.alignForward(u64, size, 0x1000) + 64 * 0x1000;
                const page: u6 = if (size >= 1 << 21) 21 else if (size >= 1 << 16) 16 else 12;
                const alignment: u64 = if (m.id1 == PROMOTE_ATTRIBUTE_CB) std.math.ceilPowerOfTwo(u64, size) catch size else @as(u64, 1) << page;
                const b: CtxBuf = .{ .id = m.id1, .size = size, .page = page, .alignment = alignment, .global = m.global, .init = m.init, .ro = m.ro };
                f.ctxbufs[f.n_ctxbufs] = b;
                f.n_ctxbufs += 1;
                if (m.id1 == PROMOTE_PRIV_ACCESS_MAP) {
                    var u = b;
                    u.id = PROMOTE_UNRESTRICTED_PRIV_ACCESS_MAP;
                    f.ctxbufs[f.n_ctxbufs] = u;
                    f.n_ctxbufs += 1;
                }
            }
            f.zcull_ctxsw = p.engines[0][CTX_ID_ZCULL];
            var z: ZcullParams = .{};
            if (f.ictl(NV2080_CTRL_CMD_GR_GET_ZCULL_INFO, &z)) |_| f.zcull = z else |_| {}
            var gp: GpcInfoParams = .{};
            try f.ictl(NV2080_CTRL_CMD_GPU_GET_FERMI_GPC_INFO, &gp);
            f.gpcs = @popCount(gp.gpc_mask);
            f.tpcs = 0;
            var gpc: u32 = 0;
            while (gpc < 32) : (gpc += 1) {
                if (gp.gpc_mask & (@as(u32, 1) << @intCast(gpc)) == 0) continue;
                var tp: TpcInfoParams = .{ .gpc_id = gpc };
                try f.ictl(NV2080_CTRL_CMD_GPU_GET_FERMI_TPC_INFO, &tp);
                f.tpcs += @popCount(tp.tpc_mask);
            }
        }

        /// `NOUVEAU_GETPARAM_GRAPH_UNITS`: TPCs in 23:8, GPCs in 7:0.
        pub fn graphUnits(f: *const Self) u64 {
            return (@as(u64, f.tpcs) << 8) | f.gpcs;
        }

        /// The golden context (nouveau's `r535_gr_oneinit`): a channel of
        /// its own in an address space of its own, every context buffer
        /// made and promoted, the 3D class allocated on it so that GSP-RM
        /// makes the context it keeps; then all of it freed but the
        /// global buffers.
        fn golden(f: *Self) Error!void {
            const vas = try f.mem.newVaSpace();
            defer f.mem.freeVaSpace(vas);
            const inst = try f.mem.allocVram(0x12000, memory.PAGE, false);
            defer f.mem.freeVram(inst);
            // nouveau gives the method buffer at the block's 0x2000 as
            // system memory; here it is system memory of its own.
            const mthdbuf = try f.mem.allocSys(std.mem.alignForward(u64, @max(f.mthdbuf_size, 1), memory.PAGE));
            defer f.mem.freeSys(mthdbuf);
            // Below 4 GiB: GSP-RM keeps 512 MiB from there for itself in
            // an address space it manages (nouveau's golden one is such).
            var range = VaRange.init(1 << 20, 1 << 32);
            const gr = f.find(.gr, false).?;
            const chid = FIRST_CHID;
            var p: ChannelAllocParams = .{};
            fillChannel(&p, f, vas, gr, chid, true, inst.offset, inst.offset + 0x1000, mthdbuf.iova, 0, 0x1000);
            try f.rm.allocT(vas.client, vas.device, chanHandle(chid), BLACKWELL_CHANNEL_GPFIFO_B, &p);
            var mapped: [MAX_CTXBUFS]Mapped = @splat(.{});
            var result: Error!void = {};
            if (f.promote(true, vas, chanHandle(chid), &range, &mapped)) |_| {
                var none: [0]u8 = .{};
                if (f.rm.alloc(vas.client, chanHandle(chid), HANDLE_GOLDEN_3D, BLACKWELL_B, &none)) |_| {
                    f.rm.free(vas.client, HANDLE_GOLDEN_3D) catch {};
                } else |e| result = e;
            } else |e| result = e;
            // A channel GSP-RM did not free may still run: nothing it was
            // given is handed out again.
            f.rm.free(vas.client, chanHandle(chid)) catch f.mem.quarantine();
            for (mapped) |m| if (m.size != 0) f.mem.unmap(vas, m.va, m.size);
            // The global buffers stay (unless it failed); the rest goes.
            const ok = if (result) |_| true else |_| false;
            for (f.ctxbufs[0..f.n_ctxbufs], 0..) |b, i| {
                const v = mapped[i].vram orelse continue;
                if (b.global and ok) f.ctx_global[i] = v else f.mem.freeVram(v);
            }
            return result;
        }

        /// The context buffers of a channel made, mapped and promoted
        /// (nouveau's `r535_gr_promote_ctx`): for the golden context all
        /// of them, for any other the channel's own, the global ones
        /// shared.
        fn promote(f: *Self, gold: bool, vas: memory.VaSpace, chan: Handle, range: *VaRange, mapped: []Mapped) Error!void {
            var ctrl: PromoteParams = .{ .engine_type = 1, .h_chan_client = vas.client, .h_object = chan };
            for (f.ctxbufs[0..f.n_ctxbufs], 0..) |b, i| {
                const alloc = gold or !b.global;
                var e: PromoteEntry = .{ .buffer_id = b.id, .initialize = @intFromBool(b.init and alloc) };
                var vram: memory.Vram = undefined;
                if (alloc) {
                    vram = try f.mem.allocVram(b.size, @as(u64, 1) << b.page, false);
                    mapped[i].vram = vram;
                    if (b.id == PROMOTE_PRIV_ACCESS_MAP) e.nonmapped = 1;
                } else {
                    if (b.id == PROMOTE_UNRESTRICTED_PRIV_ACCESS_MAP) continue;
                    vram = f.ctx_global[i] orelse return error.NoEngine;
                }
                if (e.nonmapped == 0) {
                    const va = range.alloc(vram.size, b.alignment) orelse return error.NoVa;
                    f.mem.map(vas, va, .{ .vram = vram.offset }, vram.size, .{ .priv = true, .read_only = b.ro }) catch |err| {
                        range.free(va);
                        return err;
                    };
                    mapped[i].va = va;
                    mapped[i].size = vram.size;
                    e.gpu_virt_addr = va;
                }
                if (e.initialize != 0) {
                    e.gpu_phys_addr = vram.offset;
                    e.size = b.size;
                    e.phys_attr = 4;
                }
                ctrl.entries[ctrl.entry_count] = e;
                ctrl.entry_count += 1;
            }
            try f.rm.controlT(vas.client, vas.subdevice, NV2080_CTRL_CMD_GPU_PROMOTE_CTX, &ctrl);
        }

        fn fillChannel(p: *ChannelAllocParams, f: *const Self, vas: memory.VaSpace, eng: Engine, chid: u32, priv: bool, inst: u64, userd: u64, mthdbuf: u64, gpfifo_va: u64, gpfifo_len: u64) void {
            p.gp_fifo_offset = gpfifo_va;
            p.gp_fifo_entries = @intCast(gpfifo_len / 8);
            p.flags = channelFlags(chid, 0, priv);
            p.h_va_space = vas.handle;
            p.engine_type = eng.nv2080;
            p.instance_mem = .{ .base = inst, .size = 0x1000, .address_space = ADDR_FBMEM, .cache_attrib = 1 };
            p.userd_mem = .{ .base = userd, .size = USERD_SIZE, .address_space = ADDR_FBMEM, .cache_attrib = 1 };
            p.ramfc_mem = .{ .base = inst, .size = 0x200, .address_space = ADDR_FBMEM, .cache_attrib = 1 };
            p.mthdbuf_mem = .{ .base = mthdbuf, .size = f.mthdbuf_size, .address_space = ADDR_SYSMEM, .cache_attrib = 0 };
            p.internal_flags = (if (priv) INTERNALFLAGS_PRIVILEGE_ADMIN else INTERNALFLAGS_PRIVILEGE_USER) |
                INTERNALFLAGS_ERROR_NOTIFIER_NONE | INTERNALFLAGS_ECC_ERROR_NOTIFIER_NONE;
        }

        /// An engine of `kind` (for a copy channel, one not the graphics
        /// engine's), or null.
        pub fn find(f: *const Self, kind: Kind, async_ce: bool) ?Engine {
            for (f.engines[0..f.n_engines]) |e| {
                if (e.kind != kind) continue;
                if (kind == .ce and async_ce and e.grce) continue;
                return e;
            }
            return null;
        }

        /// The interrupt tree's leaves of the engines' non-stall vectors
        /// enabled (or disabled), with their subtrees.
        fn enableInterrupts(f: *Self, on: bool) void {
            var leaves: u32 = 0;
            for (f.engines[0..f.n_engines]) |e| {
                const v = e.nonstall orelse continue;
                const leaf = v / 32;
                const bit = @as(u32, 1) << @intCast(v % 32);
                f.x().w32((if (on) regs.VF_INTR_LEAF_EN_SET else regs.VF_INTR_LEAF_EN_CLEAR) + 4 * leaf, bit);
                leaves |= @as(u32, 1) << @intCast(leaf / 2);
            }
            if (on and leaves != 0) f.x().w32(regs.VF_INTR_TOP_EN_SET, leaves);
        }

        // Channels.

        /// A channel of `kind` in `vas`, its ring and buffers mapped in
        /// `va` (the driver's part of the address space): ready for work.
        /// A program's: without privilege (nouveau's `nouveau_abi16`
        /// channels).
        pub fn newChannel(f: *Self, kind: Kind, vas: memory.VaSpace, va: *VaRange) Error!*Channel {
            return f.newChannelAs(kind, vas, va, false);
        }

        /// `priv`: the driver's own channel (nouveau's copy channel of
        /// the kernel's is the one privileged channel it makes).
        pub fn newChannelAs(f: *Self, kind: Kind, vas: memory.VaSpace, va: *VaRange, priv: bool) Error!*Channel {
            const eng = f.find(kind, true) orelse return error.NoEngine;
            const userd = f.userd orelse return error.NoEngine;
            const chid = for (FIRST_CHID + 1..MAX_CHANNELS) |c| {
                if (!f.channels[c].used) break @as(u32, @intCast(c));
            } else return error.NoChannel;
            const ch = &f.channels[chid];
            ch.* = .{ .used = true, .chid = chid, .kind = kind, .engine = eng, .vas = vas, .va = va };
            errdefer f.release(ch);
            ch.inst = try f.mem.allocVram(0x1000, 0x1000, false);
            ch.mthdbuf = try f.mem.allocSys(std.mem.alignForward(u64, @max(f.mthdbuf_size, 1), memory.PAGE));
            ch.ring = try f.mem.allocSys(RING_SIZE);
            @memset(ch.ring.?.mem, 0);
            ch.ring_va = va.alloc(RING_SIZE, 0x10000) orelse return error.NoVa;
            f.mem.map(vas, ch.ring_va, .{ .sys = ch.ring.?.iova }, RING_SIZE, .{}) catch |e| {
                va.free(ch.ring_va);
                ch.ring_va = 0;
                return e;
            };
            const ud = userd.cpu.?[chid * USERD_STRIDE ..][0..USERD_STRIDE];
            @memset(ud, 0);
            var p: ChannelAllocParams = .{};
            fillChannel(&p, f, vas, eng, chid, priv, ch.inst.?.offset, userd.offset + chid * USERD_STRIDE, ch.mthdbuf.?.iova, ch.ring_va, GPFIFO_BYTES);
            f.rm.allocT(vas.client, vas.device, chanHandle(chid), BLACKWELL_CHANNEL_GPFIFO_B, &p) catch |e| {
                // Unless GSP-RM itself said no, it may have made the
                // channel: what it was given is kept.
                switch (e) {
                    error.RmBusy, error.RmNoMemory, error.RmRefused => {},
                    else => f.lose(ch),
                }
                return e;
            };
            ch.alive = true;
            // nouveau's order: bound and scheduled when the channel is
            // made (`r535_chan_ramfc_write`), its context promoted before
            // its first graphics object (`r535_gr_chan_new`).
            var bind: BindParams = .{ .engine_type = eng.nv2080 };
            try f.rm.controlT(vas.client, chanHandle(chid), NVA06F_CTRL_CMD_BIND, &bind);
            var sched: ScheduleParams = .{ .enable = 1 };
            try f.rm.controlT(vas.client, chanHandle(chid), NVA06F_CTRL_CMD_GPFIFO_SCHEDULE, &sched);
            if (kind == .gr) try f.promote(false, vas, chanHandle(chid), va, &ch.ctx);
            return ch;
        }

        /// An object of `class` on the channel (nouveau's
        /// `nvkm_rm_engine_obj_new`): its handle.
        pub fn newObject(f: *Self, ch: *Channel, class: u32) Error!Handle {
            if (ch.killed or !ch.alive) return error.Killed;
            if (std.mem.indexOfScalar(u32, ch.classes(), class) == null) return error.BadClass;
            const slot = for (&ch.objects) |*o| {
                if (o.* == null) break o;
            } else return error.NoChannel;
            const h = try f.rm.newHandle(ch.vas.client, HANDLE_ENGOBJ);
            if (class == BLACKWELL_DMA_COPY_B) {
                var cp: CeAllocParams = .{ .engine_type = nv2080Copy(f.copyFor(ch).inst) };
                try f.rm.allocT(ch.vas.client, ch.handle(), h, class, &cp);
            } else {
                var none: [0]u8 = .{};
                try f.rm.alloc(ch.vas.client, ch.handle(), h, class, &none);
            }
            slot.* = .{ .class = class, .handle = h };
            return h;
        }

        /// The copy engine a channel's copy objects run on: its own for a
        /// copy channel, the graphics engine's for a graphics channel.
        fn copyFor(f: *const Self, ch: *const Channel) Engine {
            if (ch.kind == .ce) return ch.engine;
            for (f.engines[0..f.n_engines]) |e| if (e.kind == .ce and e.grce and e.runlist == ch.engine.runlist) return e;
            return f.find(.ce, false) orelse ch.engine;
        }

        pub fn freeObject(f: *Self, ch: *Channel, h: Handle) void {
            for (&ch.objects) |*o| if (o.*) |obj| if (obj.handle == h) {
                if (ch.alive) f.rm.free(ch.vas.client, h) catch {};
                o.* = null;
            };
        }

        /// Work on the channel: a GPFIFO entry for each push (an address
        /// in its address space and a length, both multiples of 4), then
        /// the driver's own entry that releases the semaphore with the
        /// work's sequence number and raises the non-stall interrupt; the
        /// ring's `GP_PUT` written and the doorbell rung. The work's
        /// sequence number. `RingFull` when the ring has no room for it
        /// now: the caller keeps the work until `hasRoom`.
        pub fn submit(f: *Self, ch: *Channel, pushes: []const Push) Error!u32 {
            if (ch.killed or !ch.alive) return error.Killed;
            if (pushes.len > EXEC_PUSH_MAX) return error.BadPush;
            for (pushes) |p| if (!pushOk(p)) return error.BadPush;
            const need: u32 = @intCast(pushes.len + 1);
            if (ch.free() < need) return error.RingFull;
            const ring = ch.ring.?.mem;
            for (pushes) |p| {
                std.mem.writeInt(u64, ring[ch.put * 8 ..][0..8], gpEntry(p.va, p.len, false, p.no_prefetch), .little);
                ch.put = (ch.put + 1) % GPFIFO_ENTRIES;
            }
            ch.seq +%= 1;
            const slot = PUSH_AT + ch.put * PUSH_SLOT;
            const words = fenceWords(ch.ring_va + SEMA_AT, ch.seq);
            for (words, 0..) |w, i| std.mem.writeInt(u32, ring[slot + 4 * i ..][0..4], w, .little);
            std.mem.writeInt(u64, ring[ch.put * 8 ..][0..8], gpEntry(ch.ring_va + slot, FENCE_WORDS * 4, true, false), .little);
            ch.put = (ch.put + 1) % GPFIFO_ENTRIES;
            ch.pending[ch.p_head % GPFIFO_ENTRIES] = .{ .seq = ch.seq, .end = ch.put };
            ch.p_head +%= 1;
            f.kick(ch);
            return ch.seq;
        }

        /// `submit` for the driver's own work on a channel of its own,
        /// which has nowhere to keep it: the card serviced for up to
        /// `RING_WAIT_US` until the ring has room.
        pub fn submitWait(f: *Self, ch: *Channel, pushes: []const Push) Error!u32 {
            const end = f.x().nowUs() +| RING_WAIT_US;
            while (true) {
                if (f.submit(ch, pushes)) |seq| return seq else |e| if (e != error.RingFull) return e;
                _ = try f.service();
                if (ch.killed) return error.Killed;
                if (ch.hasRoom(pushes.len)) continue;
                if (f.x().nowUs() >= end) return error.RingFull;
                f.x().delayUs(100);
            }
        }

        /// `GP_PUT` in the channel's USERD, then the doorbell.
        fn kick(f: *Self, ch: *Channel) void {
            const ud = f.userd.?.cpu.?[ch.chid * USERD_STRIDE ..][0..USERD_SIZE];
            @atomicStore(u32, @as(*u32, @ptrCast(@alignCast(&ud[USERD_GP_PUT]))), ch.put, .release);
            // Read back, so that the write is in VRAM before the
            // doorbell (nouveau's `nvif_chanc36f_gpfifo_kick`).
            std.mem.doNotOptimizeAway(@as(*volatile u32, @ptrCast(@alignCast(&ud[0]))).*);
            f.x().w32(regs.VF_DOORBELL, ch.token());
        }

        /// The interrupt tree's non-stall leaves cleared, GSP-RM's
        /// messages taken (its robust-channel errors among them), every
        /// channel's semaphore read, and killed channels freed on GSP-RM.
        /// Whether any work finished or any channel was killed.
        pub fn service(f: *Self) Error!bool {
            for (f.engines[0..f.n_engines]) |e| {
                const v = e.nonstall orelse continue;
                const leaf = regs.VF_INTR_LEAF + 4 * (v / 32);
                const bit = @as(u32, 1) << @intCast(v % 32);
                if (f.x().r32(leaf) & bit != 0) {
                    f.x().w32(leaf, bit);
                    f.interrupts += 1;
                }
            }
            const before = f.rc_seen;
            _ = try f.rm.poll();
            var any = f.rc_seen != before;
            for (&f.channels) |*ch| {
                if (!ch.used) continue;
                if (ch.killed and ch.alive) f.reset(ch);
                if (f.update(ch)) any = true;
            }
            return any;
        }

        /// Work done on the channel as its semaphore says: true for any.
        fn update(f: *Self, ch: *Channel) bool {
            _ = f;
            // Work done before a channel was killed still counts as done.
            const sem = ch.semaphore();
            var any = false;
            while (ch.p_tail != ch.p_head) {
                const p = ch.pending[ch.p_tail % GPFIFO_ENTRIES];
                if (@as(i32, @bitCast(sem -% p.seq)) < 0) break;
                ch.done = p.seq;
                ch.done_at = p.end;
                ch.p_tail +%= 1;
                any = true;
            }
            return any;
        }

        /// A robust-channel error: the channel named killed, its pending
        /// work ending in `ENODEV` (as nouveau ends a killed channel's
        /// fences); it is freed on GSP-RM at the next `service`.
        fn onRc(ctx: *anyopaque, function: u32, payload: []const u8) void {
            _ = function;
            const f: *Self = @ptrCast(@alignCast(ctx));
            if (payload.len < @sizeOf(RcTriggered)) return;
            var msg: RcTriggered = undefined;
            @memcpy(std.mem.asBytes(&msg), payload[0..@sizeOf(RcTriggered)]);
            f.rc_seen += 1;
            if (msg.chid >= MAX_CHANNELS) return;
            const ch = &f.channels[msg.chid];
            if (ch.used) f.kill(ch, -19);
        }

        /// The channel killed: nothing more runs on it, its pending work
        /// ends in `err`.
        pub fn kill(f: *Self, ch: *Channel, err: i32) void {
            _ = f;
            if (ch.killed) return;
            ch.killed = true;
            ch.err = err;
        }

        /// The killed channel's objects freed on GSP-RM (the channel, its
        /// engine objects with it), so that the host holds nothing of it:
        /// the program frees the rest when it frees the channel.
        fn reset(f: *Self, ch: *Channel) void {
            f.rm.free(ch.vas.client, ch.handle()) catch f.lose(ch);
            ch.alive = false;
            ch.objects = @splat(null);
        }

        /// GSP-RM did not free the channel: the card may still run it
        /// and read its ring, its instance block and what its address
        /// space maps. It keeps all of it and its id, and the memory part
        /// hands out nothing given back from now on (`Mem.quarantine`).
        fn lose(f: *Self, ch: *Channel) void {
            ch.lost = true;
            ch.killed = true;
            if (ch.err == 0) ch.err = -19;
            f.lost += 1;
            f.mem.quarantine();
        }

        /// The channel freed: its objects on GSP-RM, its mappings, its
        /// memory and its id.
        pub fn freeChannel(f: *Self, ch: *Channel) void {
            f.release(ch);
        }

        fn release(f: *Self, ch: *Channel) void {
            if (ch.alive) f.rm.free(ch.vas.client, ch.handle()) catch f.lose(ch);
            ch.alive = false;
            if (ch.lost) {
                // Kept whole, its id never given again; its program's
                // side of it is gone.
                ch.objects = @splat(null);
                ch.p_tail = ch.p_head;
                return;
            }
            for (&ch.ctx, 0..) |*m, i| {
                if (m.size != 0) {
                    f.mem.unmap(ch.vas, m.va, m.size);
                    ch.va.free(m.va);
                }
                if (m.vram) |v| if (!f.ctxbufs[i].global) f.mem.freeVram(v);
                m.* = .{};
            }
            if (ch.ring_va != 0) {
                f.mem.unmap(ch.vas, ch.ring_va, RING_SIZE);
                ch.va.free(ch.ring_va);
            }
            if (ch.ring) |r| f.mem.freeSys(r);
            if (ch.mthdbuf) |m| f.mem.freeSys(m);
            if (ch.inst) |v| f.mem.freeVram(v);
            ch.* = .{};
        }

        /// The channels in use (those GSP-RM did not free not counted:
        /// `lost`).
        pub fn inUse(f: *const Self) u32 {
            var n: u32 = 0;
            for (f.channels) |c| n += @intFromBool(c.used and !c.lost);
            return n;
        }

        /// Everything freed: every channel, the global context buffers,
        /// the USERD block; the interrupts disabled. For the driver's end.
        pub fn stop(f: *Self) void {
            for (&f.channels) |*ch| if (ch.used) {
                f.kill(ch, -19);
                f.release(ch);
            };
            for (&f.ctx_global) |*g| if (g.*) |v| {
                f.mem.freeVram(v);
                g.* = null;
            };
            if (f.userd) |u| f.mem.freeVram(u);
            f.userd = null;
            f.enableInterrupts(false);
        }
    };
}

/// A push: `len` bytes at `va` of the channel's address space.
pub const Push = struct { va: u64, len: u32, no_prefetch: bool = false };

/// Whether a GPFIFO entry can say the push: address and length multiples
/// of 4, the length within the entry's 21 bits of words, all of it below
/// `PUSH_VA_END`. The values are a program's: nothing here may overflow.
pub fn pushOk(p: Push) bool {
    if (p.va % 4 != 0 or p.len % 4 != 0 or p.len >= 1 << 23) return false;
    return p.va < PUSH_VA_END and p.len <= PUSH_VA_END - p.va;
}

/// The driver's own methods after a submit's work (nouveau's
/// `gv100_fence_emit32`): the semaphore at `sema` released with `seq`
/// once the work before it is done, a system memory barrier, and the
/// non-stall interrupt.
pub fn fenceWords(sema: u64, seq: u32) [FENCE_WORDS]u32 {
    return .{
        methodHeader(0, NVC36F_SEM_ADDR_LO, 3),
        @truncate(sema),
        @as(u32, @truncate(sema >> 32)) & 0xff,
        seq,
        methodHeader(0, NVC36F_SEM_EXECUTE, 1),
        SEM_EXECUTE_RELEASE | SEM_EXECUTE_RELEASE_WFI,
        methodHeader(0, NVC36F_MEM_OP_A, 4),
        0,
        0,
        0,
        MEM_OP_D_MEMBAR,
        methodHeader(0, NVC36F_NON_STALL_INTERRUPT, 1),
        0,
    };
}
