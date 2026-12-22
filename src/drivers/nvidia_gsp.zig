//! GSP-RM 570.144 as its host sees it: the structures handed to the FMC
//! and to GSP-RM in system memory, the framebuffer's sizes the boot
//! needs, the radix3 table GSP-RM's image is read through, and the two
//! rings in shared memory (commands to the GSP, messages back) with the
//! RPCs they carry. Written from nouveau's `rm/r535/gsp.c`, `rpc.c` and
//! `rm/r570/` (the structures as its `nvrm/gsp.h` excerpts them from
//! NVIDIA's open-gpu-kernel-modules at 570.144), nova-core's `gsp/`
//! beside them; the structures' sizes and offsets are checked at compile
//! time against those headers. Imports std and the I/O layer's `Region`.

const std = @import("std");
const Region = @import("nvidia_io.zig").Region;

pub const PAGE: usize = 4096;

// The structures, as `extern struct`s with C's layout.

pub const WPR_META_MAGIC: u64 = 0xdc3aae21371a60b3;
pub const WPR_META_REVISION: u64 = 1;

/// `GspFwWprMeta`: GSP-RM's image, its bootloader and the sizes of what
/// the WPR holds. On the FSP's path the host gives sizes only; where in
/// the framebuffer each part goes the FMC decides.
pub const WprMeta = extern struct {
    magic: u64 = WPR_META_MAGIC,
    revision: u64 = WPR_META_REVISION,
    sysmem_addr_of_radix3_elf: u64 = 0,
    size_of_radix3_elf: u64 = 0,
    sysmem_addr_of_bootloader: u64 = 0,
    size_of_bootloader: u64 = 0,
    bootloader_code_offset: u64 = 0,
    bootloader_data_offset: u64 = 0,
    bootloader_manifest_offset: u64 = 0,
    sysmem_addr_of_signature: u64 = 0,
    size_of_signature: u64 = 0,
    gsp_fw_rsvd_start: u64 = 0,
    non_wpr_heap_offset: u64 = 0,
    non_wpr_heap_size: u64 = 0,
    gsp_fw_wpr_start: u64 = 0,
    gsp_fw_heap_offset: u64 = 0,
    gsp_fw_heap_size: u64 = 0,
    gsp_fw_offset: u64 = 0,
    boot_bin_offset: u64 = 0,
    frts_offset: u64 = 0,
    frts_size: u64 = 0,
    gsp_fw_wpr_end: u64 = 0,
    fb_size: u64 = 0,
    vga_workspace_offset: u64 = 0,
    vga_workspace_size: u64 = 0,
    boot_count: u64 = 0,
    partition: [4]u64 = @splat(0),
    gsp_fw_heap_vf_partition_count: u8 = 0,
    flags: u8 = 0,
    padding: [2]u8 = @splat(0),
    pmu_reserved_size: u32 = 0,
    verified: u64 = 0,
};

pub const DMA_TARGET_COHERENT_SYSTEM: u32 = 1;
pub const DMA_TARGET_NONCOHERENT_SYSTEM: u32 = 2;

/// `GSP_FMC_BOOT_PARAMS`: what the FMC is told, by its address in the
/// Chain of Trust message.
pub const FmcBootParams = extern struct {
    regkeys: u32 = 0,
    // `bootGspRmParams` holds 64-bit words: it begins on one.
    _pad0: u32 = 0,
    // `bootGspRmParams`
    rm_desc_target: u32 = 0,
    rm_desc_size: u32 = 0,
    rm_desc_offset: u64 = 0,
    wpr_carveout_offset: u64 = 0,
    wpr_carveout_size: u32 = 0,
    is_gsp_rm_boot: u8 = 0,
    // `gspRmParams`
    rm_target: u32 = 0,
    boot_args_offset: u64 = 0,
    // `gspSpdmParams`
    spdm_target: u32 = 0,
    spdm_payload_offset: u64 = 0,
    spdm_payload_size: u32 = 0,
};

pub const LIBOS_REGION_CONTIGUOUS: u8 = 1;
pub const LIBOS_LOC_SYSMEM: u8 = 1;

/// `LibosMemoryRegionInitArgument`: one buffer GSP-RM's LibOS is given.
pub const LibosRegion = extern struct {
    id8: u64,
    pa: u64,
    size: u64,
    kind: u8,
    loc: u8,
    _pad: [6]u8 = @splat(0),
};

/// `GSP_ARGUMENTS_CACHED`: the rings' place, and how this boot is.
pub const RmArgs = extern struct {
    shared_mem_phys_addr: u64 = 0,
    page_table_entry_count: u32 = 0,
    cmd_queue_offset: u64 = 0,
    stat_queue_offset: u64 = 0,
    sr_old_level: u32 = 0,
    sr_flags: u32 = 0,
    sr_in_pm_transition: u8 = 0,
    gpu_instance: u32 = 0,
    dmem_stack: u8 = 0,
    profiler_pa: u64 = 0,
    profiler_size: u64 = 0,
};

/// `msgqTxHeader`: a ring's first page, as its writer keeps it; the
/// reader's pointer (`msgqRxHeader`) follows at `rx_hdr_off`.
pub const TxHeader = extern struct {
    version: u32,
    size: u32,
    msg_size: u32,
    msg_count: u32,
    write_ptr: u32,
    flags: u32,
    rx_hdr_off: u32,
    entry_off: u32,
};

/// `GSP_MSG_QUEUE_ELEMENT`'s header: what each ring entry begins with.
pub const Element = extern struct {
    auth_tag: [16]u8 = @splat(0),
    aad: [16]u8 = @splat(0),
    checksum: u32 = 0,
    seq: u32 = 0,
    elem_count: u32 = 0,
    _pad: u32 = 0,
};

pub const RPC_HEADER_VERSION: u32 = 0x0300_0000;
/// `CPRV` as the host writes it.
pub const RPC_SIGNATURE: u32 = ('C' << 24) | ('P' << 16) | ('R' << 8) | 'V';

/// `rpc_message_header_v03_00`: each RPC's header.
pub const RpcHeader = extern struct {
    header_version: u32 = RPC_HEADER_VERSION,
    signature: u32 = RPC_SIGNATURE,
    length: u32 = 0,
    function: u32 = 0,
    rpc_result: u32 = 0xffff_ffff,
    rpc_result_private: u32 = 0xffff_ffff,
    sequence: u32 = 0,
    spare: u32 = 0,
};

/// `BUSINFO`.
pub const BusInfo = extern struct {
    device_id: u16 = 0,
    vendor_id: u16 = 0,
    subdevice_id: u16 = 0,
    subvendor_id: u16 = 0,
    revision_id: u8 = 0,
};

const MuxElement = extern struct { acpi_id: u32 = 0, mode: u32 = 0, status: u32 = 0 };

/// `ACPI_METHOD_DATA`: left empty (`bValid` 0); MyOS evaluates no ACPI
/// methods for the card.
pub const AcpiMethodData = extern struct {
    valid: u8 = 0,
    dod_status: u32 = 0,
    dod_len: u32 = 0,
    dod_list: [16]u32 = @splat(0),
    jt_status: u32 = 0,
    jt_caps: u32 = 0,
    jt_rev_id: u16 = 0,
    jt_sbios_caps: u8 = 0,
    mux_len: u32 = 0,
    mux_mode: [16]MuxElement = @splat(.{}),
    mux_part: [16]MuxElement = @splat(.{}),
    mux_state: [16]MuxElement = @splat(.{}),
    caps_status: u32 = 0,
    optimus_caps: u32 = 0,
};

/// `GSP_VF_INFO`.
pub const VfInfo = extern struct {
    total_vfs: u32 = 0,
    first_vf_offset: u32 = 0,
    first_vf_bar0: u64 = 0,
    first_vf_bar1: u64 = 0,
    first_vf_bar2: u64 = 0,
    bar0_64: u8 = 0,
    bar1_64: u8 = 0,
    bar2_64: u8 = 0,
};

/// `GspSystemInfo`: the machine the GPU is in, sent before the boot.
pub const SystemInfo = extern struct {
    gpu_phys_addr: u64 = 0,
    gpu_phys_fb_addr: u64 = 0,
    gpu_phys_inst_addr: u64 = 0,
    gpu_phys_io_addr: u64 = 0,
    nv_domain_bus_device_func: u64 = 0,
    sim_access_buf_phys_addr: u64 = 0,
    notify_op_shared_surface_phys_addr: u64 = 0,
    pcie_atomics_op_mask: u64 = 0,
    console_mem_size: u64 = 0,
    max_user_va: u64 = 0,
    pci_config_mirror_base: u32 = 0,
    pci_config_mirror_size: u32 = 0,
    pci_device_id: u32 = 0,
    pci_sub_device_id: u32 = 0,
    pci_revision_id: u32 = 0,
    pcie_atomics_cpl_device_cap_mask: u32 = 0,
    oor_arch: u8 = 0,
    cl_pdb_properties: u64 = 0,
    chipset: u32 = 0,
    gpu_behind_bridge: u8 = 0,
    flr_supported: u8 = 0,
    bar0_64_supported: u8 = 0,
    mnoc_available: u8 = 0,
    chipset_l1ss_enable: u32 = 0,
    upstream_l0s_unsupported: u8 = 0,
    upstream_l1_unsupported: u8 = 0,
    upstream_l1_por_supported: u8 = 0,
    upstream_l1_por_mobile_only: u8 = 0,
    system_has_mux: u8 = 0,
    upstream_address_valid: u8 = 0,
    fhb_bus_info: BusInfo = .{},
    chipset_id_info: BusInfo = .{},
    acpi: AcpiMethodData = .{},
    hypervisor_type: u32 = 0,
    is_passthru: u8 = 0,
    sys_timer_offset_ns: u64 = 0,
    vf_info: VfInfo = .{},
    is_primary: u8 = 0,
    is_grid_build: u8 = 0,
    pcie_link_cap: u32 = 0,
    grid_build_csp: u32 = 0,
    preserve_video_memory_allocations: u8 = 0,
    tdr_event_supported: u8 = 0,
    feature_stretch_vblank_capable: u8 = 0,
    enable_dynamic_granularity_page_arrays: u8 = 0,
    clock_boost_supported: u8 = 0,
    route_disp_intrs_to_cpu: u8 = 0,
    host_page_size: u64 = 0,
};

/// `NV2080_CTRL_CMD_FB_GET_FB_REGION_FB_REGION_INFO`.
pub const FbRegion = extern struct {
    base: u64,
    limit: u64,
    reserved: u64,
    performance: u32,
    support_compressed: u8,
    support_iso: u8,
    protected: u8,
    black_list: [17]u8,
};

/// `GspStaticConfigInfo`: what GSP-RM says of the GPU once it runs.
pub const StaticInfo = extern struct {
    gr_caps_bits: [23]u8,
    gid_index: u32,
    gid_flags: u32,
    gid_length: u32,
    gid_data: [256]u8,
    sku_board_id: u32,
    sku_chip: [9]u8,
    sku_chip_mod: [5]u8,
    sku_config_version: u32,
    sku_project: [5]u8,
    sku_project_sku: [5]u8,
    sku_cdp: [6]u8,
    sku_project_sku_mod: [2]u8,
    sku_business_cycle: u32,
    num_fb_regions: u32 align(8),
    fb_regions: [16]FbRegion,
    sriov_caps: [80]u8 align(8),
    sriov_max_gfid: u32,
    engine_caps: [3]u32,
    poison_fuse_enabled: u8,
    fb_length: u64,
    fbio_mask: u64,
    fb_bus_width: u32,
    fb_ram_type: u32,
    fbp_mask: u64,
    l2_cache_size: u32,
    gpu_name: [64]u8,
    gpu_short_name: [64]u8,
    gpu_name_unicode: [64]u16,
    flags_bytes: [14]u8,
    rtd3_gc6_total_board_power: u16,
    rtd3_gc6_perst_delay: u16,
    bar1_pde_base: u64,
    bar2_pde_base: u64,
    vbios_valid: u8,
    vbios_sub_vendor: u32,
    vbios_sub_device: u32,
    more_flags: [3]u8,
    displayless_max_heads: [2]u32,
    displayless_max_resolution: [3]u32,
    displayless_max_pixels: u64,
    h_internal_client: u32,
    h_internal_device: u32,
    h_internal_subdevice: u32,
    host_flags: [4]u8,
    ecid: [6]u32,
    non_wpr_heap_offset: u64,
    frts_offset: u64,
};

/// `rpc_unloading_guest_driver_v1F_07`.
pub const UnloadingGuestDriver = extern struct {
    in_pm_transition: u8 = 0,
    gc6_entering: u8 = 0,
    new_level: u32 = 0,
};

// The sizes and offsets of NVIDIA's headers (nova-core's bindings for
// 570.144 give the same): a field misplaced here would be read wrong by
// GSP-RM, so it does not build.
comptime {
    std.debug.assert(@sizeOf(WprMeta) == 256);
    std.debug.assert(@offsetOf(WprMeta, "gsp_fw_rsvd_start") == 88);
    std.debug.assert(@offsetOf(WprMeta, "partition") == 208);
    std.debug.assert(@offsetOf(WprMeta, "pmu_reserved_size") == 244);
    std.debug.assert(@sizeOf(FmcBootParams) == 80);
    std.debug.assert(@offsetOf(FmcBootParams, "rm_desc_target") == 8);
    std.debug.assert(@offsetOf(FmcBootParams, "rm_desc_size") == 12);
    std.debug.assert(@offsetOf(FmcBootParams, "rm_desc_offset") == 16);
    std.debug.assert(@offsetOf(FmcBootParams, "is_gsp_rm_boot") == 36);
    std.debug.assert(@offsetOf(FmcBootParams, "rm_target") == 40);
    std.debug.assert(@offsetOf(FmcBootParams, "boot_args_offset") == 48);
    std.debug.assert(@sizeOf(LibosRegion) == 32);
    std.debug.assert(@sizeOf(RmArgs) == 72);
    std.debug.assert(@offsetOf(RmArgs, "sr_old_level") == 32);
    std.debug.assert(@offsetOf(RmArgs, "dmem_stack") == 48);
    std.debug.assert(@sizeOf(TxHeader) == 32);
    std.debug.assert(@sizeOf(Element) == 48);
    std.debug.assert(@sizeOf(RpcHeader) == 32);
    std.debug.assert(@sizeOf(AcpiMethodData) == 676);
    std.debug.assert(@sizeOf(VfInfo) == 40);
    std.debug.assert(@sizeOf(SystemInfo) == 928);
    std.debug.assert(@offsetOf(SystemInfo, "acpi") == 160);
    std.debug.assert(@offsetOf(SystemInfo, "vf_info") == 856);
    std.debug.assert(@offsetOf(SystemInfo, "host_page_size") == 920);
    std.debug.assert(@sizeOf(FbRegion) == 48);
    std.debug.assert(@offsetOf(StaticInfo, "num_fb_regions") == 344);
    std.debug.assert(@offsetOf(StaticInfo, "sriov_caps") == 1120);
    std.debug.assert(@offsetOf(StaticInfo, "gpu_name") == 1260);
    std.debug.assert(@offsetOf(StaticInfo, "bar1_pde_base") == 1536);
    std.debug.assert(@offsetOf(StaticInfo, "h_internal_client") == 1600);
    std.debug.assert(@sizeOf(StaticInfo) == 1656);
    std.debug.assert(@sizeOf(UnloadingGuestDriver) == 8);
}

/// The bytes of `v` (one of the structures above, or an array of them)
/// as the card is to read them: each field at its offset, and every byte
/// between fields 0. A structure's padding is not written by the
/// language, so what is handed to the card is made here.
pub fn wire(v: anytype) [@sizeOf(@TypeOf(v))]u8 {
    var out: [@sizeOf(@TypeOf(v))]u8 = @splat(0);
    putWire(&out, v);
    return out;
}

fn putWire(out: []u8, v: anytype) void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .@"struct" => |s| inline for (s.field_names, s.field_types) |name, F| {
            putWire(out[@offsetOf(T, name)..][0..@sizeOf(F)], @field(v, name));
        },
        .array => |a| {
            for (v, 0..) |e, i| putWire(out[i * @sizeOf(a.child) ..][0..@sizeOf(a.child)], e);
        },
        else => @memcpy(out, std.mem.asBytes(&v)),
    }
}

/// `v`'s padding made 0 in place (`wire`), for a structure sent and
/// answered where it lies.
pub fn scrub(v: anytype) void {
    const bytes = wire(v.*);
    @memcpy(std.mem.asBytes(v), &bytes);
}

// RPC functions and events (`NV_VGPU_MSG_FUNCTION_*`, `_EVENT_*`).

pub const FN_UNLOADING_GUEST_DRIVER: u32 = 47;
pub const FN_GET_GSP_STATIC_INFO: u32 = 65;
pub const FN_CONTINUATION_RECORD: u32 = 71;
pub const FN_GSP_SET_SYSTEM_INFO: u32 = 72;
pub const FN_SET_REGISTRY: u32 = 73;
pub const EVENT_GSP_INIT_DONE: u32 = 0x1001;
pub const EVENT_GSP_RUN_CPU_SEQUENCER: u32 = 0x1002;
pub const EVENT_POST_EVENT: u32 = 0x1003;
pub const EVENT_OS_ERROR_LOG: u32 = 0x1006;
pub const EVENT_UCODE_LIBOS_PRINT: u32 = 0x100c;
pub const EVENT_GSP_LOCKDOWN_NOTICE: u32 = 0x101c;
pub const EVENT_GSP_POST_NOCAT_RECORD: u32 = 0x1020;

/// A command's or a message's name, for the driver's log; "?" for one
/// the driver has no name for.
pub fn functionName(function: u32) []const u8 {
    return switch (function) {
        10 => "FREE",
        FN_UNLOADING_GUEST_DRIVER => "UNLOADING_GUEST_DRIVER",
        FN_GET_GSP_STATIC_INFO => "GET_GSP_STATIC_INFO",
        FN_CONTINUATION_RECORD => "CONTINUATION_RECORD",
        FN_GSP_SET_SYSTEM_INFO => "GSP_SET_SYSTEM_INFO",
        FN_SET_REGISTRY => "SET_REGISTRY",
        76 => "GSP_RM_CONTROL",
        103 => "GSP_RM_ALLOC",
        EVENT_GSP_INIT_DONE => "GSP_INIT_DONE",
        EVENT_GSP_RUN_CPU_SEQUENCER => "GSP_RUN_CPU_SEQUENCER",
        EVENT_POST_EVENT => "POST_EVENT",
        0x1004 => "RC_TRIGGERED",
        0x1005 => "MMU_FAULT_QUEUED",
        EVENT_OS_ERROR_LOG => "OS_ERROR_LOG",
        EVENT_UCODE_LIBOS_PRINT => "UCODE_LIBOS_PRINT",
        EVENT_GSP_LOCKDOWN_NOTICE => "GSP_LOCKDOWN_NOTICE",
        EVENT_GSP_POST_NOCAT_RECORD => "GSP_POST_NOCAT_RECORD",
        else => "?",
    };
}

/// `rpc_os_error_log_v17_00`: an error GSP-RM reports as NVIDIA's driver
/// would log it, by its Xid number.
pub const OsErrorLog = extern struct {
    xid: u32,
    runlist: u32,
    chid: u32,
    text: [0x100]u8,
};

// The framebuffer's sizes for the FSP's boot.

pub const MiB: u64 = 1 << 20;

/// What the WPR holds besides GSP-RM's image, for 570.144 on GB20x
/// (nouveau's `r570_wpr_libos3_gb20x`, nova-core's GB202 framebuffer HAL).
pub const NON_WPR_HEAP_SIZE: u64 = 0x22_0000;
pub const PMU_RESERVED_SIZE: u32 = alignUp32(0x080_0000 + 0x100_0000 + 0x1000, 0x2_0000);
pub const FRTS_SIZE: u64 = 1 * MiB;
pub const VGA_WORKSPACE_SIZE: u64 = 128 << 10;
/// What the FSP reserves at the framebuffer's end (nova-core's
/// `fb_end_reserved_size`, the same size nouveau gives the non-WPR heap).
pub const FB_END_RESERVED: u64 = 2 * MiB + (128 << 10);

const OS_CARVEOUT: u64 = 22 * MiB;
const BASE_RM_GH100: u64 = 14 * MiB;
const PER_GB_FB: u64 = 96 << 10;
const CLIENT_ALLOC: u64 = (48 << 10) * 2048;
/// The heap's least and most sizes for LibOS 3 on bare metal, as NVIDIA's
/// own driver and nova-core bound it at 570.144
/// (`GSP_FW_HEAP_SIZE_OVERRIDE_LIBOS3_BAREMETAL_MIN_MB`, `_MAX_MB`).
/// nouveau's excerpt of the header adds the 82 MiB of the "Bullseye"
/// coverage builds to the least and has no most; the release firmware
/// is not such a build.
pub const HEAP_MIN: u64 = 88 * MiB;
pub const HEAP_MAX: u64 = 280 * MiB;

fn alignUp32(v: u32, a: u32) u32 {
    return (v + a - 1) & ~(a - 1);
}
pub fn alignUp(v: u64, a: u64) u64 {
    return (v + a - 1) & ~(a - 1);
}

pub const FbSizes = struct {
    fb_size: u64,
    heap_size: u64,
    /// The FRTS's place, counted back from the framebuffer's end.
    frts_offset_from_end: u64,
};

/// The sizes for a framebuffer of `fb_size` bytes: the heap as nova-core's
/// `wpr_heap_size` and NVIDIA's `_kgspCalculateFwHeapSize` (LibOS's
/// carveout, GSP-RM's boot, 96 KiB for each GiB, one client; bounded),
/// 134 MiB for 16 GiB; `gh100_gsp_init`'s reserved size,
/// `kfspPrepareBootCommands_GH100`.
/// Null when what the boot reserves does not fit in it.
pub fn fbSizes(fb_size: u64) ?FbSizes {
    const gb = (fb_size + (1 << 30) - 1) >> 30;
    const heap = std.math.clamp(OS_CARVEOUT + BASE_RM_GH100 + alignUp(PER_GB_FB * gb, MiB) + alignUp(CLIENT_ALLOC, MiB), HEAP_MIN, HEAP_MAX);
    const frts = alignUp(FB_END_RESERVED + PMU_RESERVED_SIZE, 2 * MiB);
    // The FRTS, the heap and the reserved parts must leave most of the
    // framebuffer: a card that reports less is misread.
    if (fb_size < 1 << 30 or frts + FRTS_SIZE + heap + NON_WPR_HEAP_SIZE > fb_size / 2) return null;
    return .{ .fb_size = fb_size, .heap_size = heap, .frts_offset_from_end = frts };
}

/// The lowest framebuffer address the boot may have reserved for GSP-RM:
/// the WPR with GSP-RM's image (and 4 MiB for its boot binaries and
/// bootloader) and heap, the FRTS and what the FSP keeps above it, the
/// non-WPR heap and the VGA workspace, counted down from the end and
/// aligned down to 2 MiB. No VRAM the driver hands out lies above it,
/// whatever GSP-RM's regions say.
pub fn wprFloor(s: FbSizes, image_len: usize) u64 {
    const top = s.frts_offset_from_end + FRTS_SIZE + alignUp(image_len, MiB) + 4 * MiB + s.heap_size + NON_WPR_HEAP_SIZE + VGA_WORKSPACE_SIZE;
    if (top >= s.fb_size) return 0;
    return (s.fb_size - top) & ~(2 * MiB - 1);
}

/// LibOS's name for a buffer: up to eight characters, the first highest.
pub fn id8(comptime name: []const u8) u64 {
    var id: u64 = 0;
    for (name[0..@min(name.len, 8)]) |c| id = (id << 8) | c;
    return id;
}

/// A radix3 table over `image` (pages of the card's memory): level 0 one
/// page whose one entry is level 1's page; level 1 an entry per level 2
/// page; level 2 an entry per page of the image. `lvl2` holds at least
/// `lvl2Size(image.len)` bytes.
pub fn buildRadix3(image: Region, lvl0: Region, lvl1: Region, lvl2: Region) error{TooLarge}!void {
    const pages = (image.mem.len + PAGE - 1) / PAGE;
    const l2_pages = (pages * 8 + PAGE - 1) / PAGE;
    if (l2_pages > PAGE / 8 or lvl2.mem.len < l2_pages * PAGE) return error.TooLarge;
    @memset(lvl0.mem[0..PAGE], 0);
    @memset(lvl1.mem[0..PAGE], 0);
    @memset(lvl2.mem[0 .. l2_pages * PAGE], 0);
    std.mem.writeInt(u64, lvl0.mem[0..8], lvl1.iova, .little);
    for (0..l2_pages) |i| std.mem.writeInt(u64, lvl1.mem[i * 8 ..][0..8], lvl2.iova + i * PAGE, .little);
    for (0..pages) |i| std.mem.writeInt(u64, lvl2.mem[i * 8 ..][0..8], image.iova + i * PAGE, .little);
}

pub fn lvl2Size(image_len: usize) usize {
    const pages = (image_len + PAGE - 1) / PAGE;
    return alignUp(pages * 8, PAGE);
}

/// The registry GSP-RM is given (`PACKED_REGISTRY_TABLE`): the three
/// entries nouveau and nova-core send, all for this boot only.
pub const REGISTRY = [_]struct { key: []const u8, value: u32 }{
    // Secondary bus reset allowed.
    .{ .key = "RMSecBusResetEnable", .value = 1 },
    // PCI configuration kept over a reset of the GPU.
    .{ .key = "RMForcePcieConfigSave", .value = 1 },
    // Boot even with a device id GSP-RM's product table lacks.
    .{ .key = "RMDevidCheckIgnore", .value = 1 },
};

pub const REGISTRY_TYPE_DWORD: u8 = 1;

pub const REGISTRY_SIZE: usize = blk: {
    var t: usize = 8 + REGISTRY.len * 16;
    for (REGISTRY) |e| t += e.key.len + 1;
    break :blk t;
};

/// The registry table into `out`.
pub fn buildRegistry(out: *[REGISTRY_SIZE]u8) void {
    var strings: usize = 8 + REGISTRY.len * 16;
    @memset(out, 0);
    std.mem.writeInt(u32, out[0..4], REGISTRY_SIZE, .little);
    std.mem.writeInt(u32, out[4..8], REGISTRY.len, .little);
    for (REGISTRY, 0..) |e, i| {
        const ent = out[8 + i * 16 ..][0..16];
        std.mem.writeInt(u32, ent[0..4], @intCast(strings), .little);
        ent[4] = REGISTRY_TYPE_DWORD;
        std.mem.writeInt(u32, ent[8..12], e.value, .little);
        std.mem.writeInt(u32, ent[12..16], 4, .little);
        @memcpy(out[strings..][0..e.key.len], e.key);
        strings += e.key.len + 1;
    }
}

// The rings.

/// Each ring: 256 KiB, its first page the header, 63 entries of a page.
pub const QUEUE_SIZE: usize = 0x4_0000;
pub const QUEUE_ENTRIES: u32 = @intCast((QUEUE_SIZE - PAGE) / PAGE);
/// The page table before the rings: an entry per page of the two rings
/// and of itself.
pub const PTE_COUNT: u32 = blk: {
    const n = 2 * QUEUE_SIZE / PAGE;
    break :blk n + (n * 8 + PAGE - 1) / PAGE;
};
pub const PTE_SIZE: usize = alignUp(PTE_COUNT * 8, PAGE);
pub const SHM_SIZE: usize = PTE_SIZE + 2 * QUEUE_SIZE;
pub const CMDQ_OFFSET: usize = PTE_SIZE;
pub const MSGQ_OFFSET: usize = PTE_SIZE + QUEUE_SIZE;
/// The largest element: 16 pages.
pub const MAX_ELEMENT: usize = 16 * PAGE;
pub const MAX_PAYLOAD: usize = MAX_ELEMENT - @sizeOf(Element) - @sizeOf(RpcHeader);
/// Where in a ring's first page the reader's pointer is.
pub const RX_HDR_OFF: u32 = @sizeOf(TxHeader);

pub const QueueError = error{
    /// The command ring stayed full.
    QueueFull,
    /// A payload larger than one element (continuation records are not
    /// sent yet).
    TooLarge,
    /// A message whose checksum is wrong (it was taken out all the same).
    BadMessage,
    /// A message whose length cannot be: where the next one begins is
    /// not known, and the ring is read no more.
    QueueBroken,
};

/// The XOR of the bytes as little-endian 64-bit words, folded to 32
/// bits: an element's checksum, 0 over an element that carries its own.
pub fn checksum(bytes: []const u8) u32 {
    var sum: u64 = 0;
    var i: usize = 0;
    while (i + 8 <= bytes.len) : (i += 8) sum ^= std.mem.readInt(u64, bytes[i..][0..8], .little);
    if (i < bytes.len) {
        var tail: [8]u8 = @splat(0);
        @memcpy(tail[0 .. bytes.len - i], bytes[i..]);
        sum ^= std.mem.readInt(u64, &tail, .little);
    }
    return @as(u32, @truncate(sum >> 32)) ^ @as(u32, @truncate(sum));
}

pub const Message = struct {
    function: u32,
    result: u32,
    sequence: u32,
    payload: []const u8,
};

/// The two rings in shared memory, from the host's side: commands
/// written, messages read. `scratch` (one element's worth) holds an
/// element while it is put together or taken out.
pub const Queues = struct {
    shm: Region,
    scratch: []u8,
    seq: u32 = 0,
    rpc_seq: u32 = 0,
    /// A message's length could not be (`QueueBroken`): every later read
    /// says the same.
    broken: bool = false,

    /// The page table and the command ring's header; the message ring's
    /// header is GSP-RM's to write.
    pub fn init(shm: Region, scratch: []u8) Queues {
        std.debug.assert(shm.mem.len >= SHM_SIZE and scratch.len >= MAX_ELEMENT);
        @memset(shm.mem[0..SHM_SIZE], 0);
        for (0..PTE_COUNT) |i| std.mem.writeInt(u64, shm.mem[i * 8 ..][0..8], shm.iova + i * PAGE, .little);
        const tx: TxHeader = .{
            .version = 0,
            .size = QUEUE_SIZE,
            .msg_size = PAGE,
            .msg_count = QUEUE_ENTRIES,
            .write_ptr = 0,
            .flags = 1,
            .rx_hdr_off = RX_HDR_OFF,
            .entry_off = PAGE,
        };
        @memcpy(shm.mem[CMDQ_OFFSET..][0..@sizeOf(TxHeader)], std.mem.asBytes(&tx));
        return .{ .shm = shm, .scratch = scratch };
    }

    fn word(q: *Queues, off: usize) *volatile u32 {
        return @ptrCast(@alignCast(&q.shm.mem[off]));
    }
    /// The command ring's write pointer (ours), its read pointer (the
    /// GSP's, in the message ring's page), the message ring's write
    /// pointer (the GSP's) and its read pointer (ours, in the command
    /// ring's page).
    pub fn cmdWrite(q: *Queues) *volatile u32 {
        return q.word(CMDQ_OFFSET + @offsetOf(TxHeader, "write_ptr"));
    }
    pub fn cmdRead(q: *Queues) *volatile u32 {
        return q.word(MSGQ_OFFSET + RX_HDR_OFF);
    }
    pub fn msgWrite(q: *Queues) *volatile u32 {
        return q.word(MSGQ_OFFSET + @offsetOf(TxHeader, "write_ptr"));
    }
    pub fn msgRead(q: *Queues) *volatile u32 {
        return q.word(CMDQ_OFFSET + RX_HDR_OFF);
    }

    /// Room in the command ring, in entries.
    pub fn cmdFree(q: *Queues) u32 {
        const w = q.cmdWrite().* % QUEUE_ENTRIES;
        const r = q.cmdRead().* % QUEUE_ENTRIES;
        return (r + QUEUE_ENTRIES - w - 1) % QUEUE_ENTRIES;
    }

    /// Put the RPC `function` with `payload` into the command ring (the
    /// caller rings the doorbell). `noseq`: sent with sequence 0, as the
    /// boot's two first are.
    pub fn push(q: *Queues, function: u32, payload: []const u8, noseq: bool) QueueError!void {
        if (payload.len > MAX_PAYLOAD) return error.TooLarge;
        const rpc_len = @sizeOf(RpcHeader) + payload.len;
        const len = alignUp(@sizeOf(Element) + rpc_len, PAGE);
        const count: u32 = @intCast(len / PAGE);
        if (q.cmdFree() < count) return error.QueueFull;
        const buf = q.scratch[0..len];
        @memset(buf, 0);
        var rpc: RpcHeader = .{ .length = @intCast(rpc_len), .function = function };
        if (!noseq) {
            rpc.sequence = q.rpc_seq;
            q.rpc_seq += 1;
        }
        var el: Element = .{ .seq = q.seq, .elem_count = count };
        q.seq += 1;
        @memcpy(buf[@sizeOf(Element)..][0..@sizeOf(RpcHeader)], std.mem.asBytes(&rpc));
        @memcpy(buf[@sizeOf(Element) + @sizeOf(RpcHeader) ..][0..payload.len], payload);
        @memcpy(buf[0..@sizeOf(Element)], std.mem.asBytes(&el));
        el.checksum = checksum(buf);
        @memcpy(buf[0..@sizeOf(Element)], std.mem.asBytes(&el));
        var w = q.cmdWrite().* % QUEUE_ENTRIES;
        for (0..count) |i| {
            const at = CMDQ_OFFSET + PAGE + @as(usize, w) * PAGE;
            @memcpy(q.shm.mem[at..][0..PAGE], buf[i * PAGE ..][0..PAGE]);
            w = (w + 1) % QUEUE_ENTRIES;
        }
        // The entries before the pointer that says they are there.
        @atomicStore(u32, q.cmdWrite(), w, .release);
    }

    /// The next message GSP-RM put in its ring, taken out (copied into the
    /// scratch buffer, the read pointer moved past it), or null when there
    /// is none, or not all of it yet.
    pub fn pop(q: *Queues) QueueError!?Message {
        if (q.broken) return error.QueueBroken;
        const r = q.msgRead().* % QUEUE_ENTRIES;
        const w = @atomicLoad(u32, q.msgWrite(), .acquire) % QUEUE_ENTRIES;
        if (w == r) return null;
        const avail = (w + QUEUE_ENTRIES - r) % QUEUE_ENTRIES;
        const first = q.shm.mem[MSGQ_OFFSET + PAGE + @as(usize, r) * PAGE ..][0..PAGE];
        var el: Element = undefined;
        @memcpy(std.mem.asBytes(&el), first[0..@sizeOf(Element)]);
        var rpc: RpcHeader = undefined;
        @memcpy(std.mem.asBytes(&rpc), first[@sizeOf(Element)..][0..@sizeOf(RpcHeader)]);
        // How many entries it takes is told by its length alone, as
        // nouveau and nova-core read it (neither reads the element's own
        // count of a message); one not all there yet is waited for.
        if (rpc.length < @sizeOf(RpcHeader) or @sizeOf(Element) + @as(usize, rpc.length) > MAX_ELEMENT) {
            q.broken = true;
            return error.QueueBroken;
        }
        const count: u32 = @intCast(alignUp(@sizeOf(Element) + @as(usize, rpc.length), PAGE) / PAGE);
        if (count > avail) return null;
        var at = r;
        for (0..count) |i| {
            const src = MSGQ_OFFSET + PAGE + @as(usize, at) * PAGE;
            @memcpy(q.scratch[i * PAGE ..][0..PAGE], q.shm.mem[src..][0..PAGE]);
            at = (at + 1) % QUEUE_ENTRIES;
        }
        const total = @sizeOf(Element) + @as(usize, rpc.length);
        const ok = checksum(q.scratch[0..total]) == 0;
        @atomicStore(u32, q.msgRead(), at, .release);
        if (!ok) return error.BadMessage;
        return .{
            .function = rpc.function,
            .result = rpc.rpc_result,
            .sequence = rpc.sequence,
            .payload = q.scratch[@sizeOf(Element) + @sizeOf(RpcHeader) .. total],
        };
    }
};
