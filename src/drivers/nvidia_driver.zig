//! An NVIDIA GB20x (the RTX 5070 Ti's GB203 and its family) brought up
//! to GSP-RM running, written against a bus (`nvidia_io.zig`): BAR 0 in
//! the driver program (`nvidia_main.zig`), a model of the card in the
//! host tests (`tests/host/nvidia_model.zig`). Written from nova-core's
//! GB20x path (`gsp/boot.rs`, `gsp/hal/gh100.rs`, `fsp.rs`) and
//! nouveau's (`gsp/gh100.c`, `rm/r535/`, `fsp/gb202.c`).
//!
//! The steps, each bounded in time:
//!
//! 1. The chip: `BOOT_0` and `BOOT_42` read, anything but a GB20x
//!    refused. A card whose SR-IOV offers virtual functions (a vGPU
//!    setup) is refused too, and so is one whose GSP runs already (from
//!    a driver before, without a reset since).
//! 2. The firmware files parsed, the FMC's hash and signature checked as
//!    the FSP will check them (`nvidia_fw.zig`).
//! 3. The FSP's secure boot waited for, the framebuffer's size read and
//!    what the boot reserves of it worked out (`nvidia_gsp.fbSizes`).
//! 4. The memory the card reads by DMA taken (`pinnedBytes`: about 62 MiB,
//!    nearly all of it GSP-RM's image) and filled: the image and its
//!    radix3 table, the bootloader, the signature, the FMC's image, the
//!    WPR metadata, LibOS's arguments and logs, and the two rings.
//! 5. The sysmem flush page registered; the system's description and the
//!    registry queued as the first two commands.
//! 6. The Chain of Trust sent to the FSP (`nvidia_fsp.zig`); the GSP's
//!    lockdown released by the FMC waited for; the bootloader's version
//!    written to the GSP; its RISC-V core running.
//! 7. GSP-RM's `INIT_DONE` waited for, and its static information asked
//!    for: the GPU's name. GSP-RM runs.
//! 8. `unload`: GSP-RM told to stop, its core halted, the card as it was
//!    after its reset. From the FMC's release of the GSP on, a boot that
//!    fails is unloaded the same way (nova-core arms its unload there).
//!
//! A bus that says the driver was told to end (`interrupted`) ends the
//! bring-up at its next step or wait with `Interrupted`; `unload` then
//! takes back what was loaded.
//!
//! Nothing here writes a register but through `Io.w32`, whose list keeps
//! the driver off everything that outlives a reset.

const std = @import("std");
pub const regs = @import("nvidia_regs.zig");
pub const io = @import("nvidia_io.zig");
pub const fw = @import("nvidia_fw.zig");
pub const fsp = @import("nvidia_fsp.zig");
pub const gsp = @import("nvidia_gsp.zig");
pub const rm = @import("nvidia_rm.zig");
pub const mmu = @import("nvidia_mmu.zig");
pub const mem = @import("nvidia_mem.zig");
pub const memif = @import("nvidia_memif.zig");
pub const chan = @import("nvidia_chan.zig");
pub const drm = @import("nvidia_drm.zig");
pub const copy = @import("nvidia_copy.zig");
pub const node = @import("nvidia_node.zig");
pub const card = @import("nvidia_card.zig");
pub const vram = @import("nvidia_vram.zig");
pub const evo = @import("nvidia_evo.zig");
pub const disp = @import("nvidia_disp.zig");
pub const dp = @import("nvidia_dp.zig");
pub const present = @import("nvidia_present.zig");
pub const cli = @import("nvidia_cli.zig");

const PAGE = gsp.PAGE;
const MiB = gsp.MiB;

pub const Error = fsp.Error || fw.Error || gsp.QueueError || error{
    /// Not a GB20x.
    UnknownChip,
    /// SR-IOV with virtual functions: a vGPU setup this driver does not do.
    VgpuMode,
    /// The GSP runs already: the card needs a reset first.
    AlreadyRunning,
    /// The framebuffer's size the card reports cannot be right.
    BadFbSize,
    /// No memory for DMA (the process's `RLIMIT_MEMLOCK`).
    NoMemory,
    /// The FMC said it could not boot GSP-RM (its code in `Report.fmc_error`).
    FmcFailed,
    /// GSP-RM answered a command with an error.
    GspRefused,
    /// GSP-RM asked the host to run a CPU sequence, which the GB20x's
    /// boot never does.
    SequencerAsked,
};

/// The card as configuration space has it, read by the driver program.
pub const PciInfo = struct {
    /// The physical addresses of BAR 0 (registers), BAR 1 (the
    /// framebuffer's window) and BAR 3 (instance memory).
    bar0: u64 = 0,
    bar1: u64 = 0,
    bar3: u64 = 0,
    bus: u8 = 0,
    devfn: u8 = 0,
    vendor: u16 = regs.VENDOR_NVIDIA,
    device: u16 = regs.DEVICE_RTX_5070_TI,
    subvendor: u16 = 0,
    subdevice: u16 = 0,
    revision: u8 = 0,
};

pub const Files = struct {
    fmc: []const u8,
    bootloader: []const u8,
    gsp: []const u8,
};

pub const Stage = enum { none, identified, files, fsp_ready, memory, fmc_booted, gsp_active, running, unloaded };

pub const Report = struct {
    stage: Stage = .none,
    boot0: u32 = 0,
    boot42: u32 = 0,
    chip_id: u32 = 0,
    chip: []const u8 = "",
    rev_major: u4 = 0,
    rev_minor: u4 = 0,
    fb_size: u64 = 0,
    heap_size: u64 = 0,
    /// The memory the card reads by DMA, needed and taken.
    pinned: u64 = 0,
    fmc_error: u32 = 0,
    /// Messages from GSP-RM taken while waiting for another (its
    /// prints, logs and notices).
    events: u32 = 0,
    gpu_name: [64]u8 = @splat(0),

    pub fn name(r: *const Report) []const u8 {
        return std.mem.sliceTo(&r.gpu_name, 0);
    }
};

// What the card reads by DMA, all of it from system memory.

/// The control pages: the flush page, the FMC's boot parameters, the
/// WPR metadata, LibOS's arguments, GSP-RM's arguments and the radix3
/// table's first two levels.
pub const CTRL_PAGES = 7;
const P_FLUSH = 0;
const P_FMC_PARAMS = 1;
const P_WPR_META = 2;
const P_LIBOS = 3;
const P_RMARGS = 4;
const P_LVL0 = 5;
const P_LVL1 = 6;
/// LibOS's three logs, 64 KiB each.
pub const LOG_SIZE: usize = 0x1_0000;
pub const LOGS_SIZE: usize = 3 * LOG_SIZE;

fn pages(len: usize) usize {
    return gsp.alignUp(len, PAGE);
}

/// The bytes of memory pinned for DMA for these files' sizes: what the
/// process's `RLIMIT_MEMLOCK` must allow (`memlockFor`).
pub fn pinnedBytes(image_len: usize, bootloader_len: usize, signature_len: usize, fmc_len: usize) u64 {
    return CTRL_PAGES * PAGE + pages(image_len) + gsp.lvl2Size(image_len) + pages(bootloader_len) +
        pages(signature_len) + pages(fmc_len) + LOGS_SIZE + gsp.SHM_SIZE;
}

/// `RLIMIT_MEMLOCK` for the files: the pinned bytes, in whole MiB.
pub fn memlockFor(image_len: usize, bootloader_len: usize, signature_len: usize, fmc_len: usize) u64 {
    return gsp.alignUp(pinnedBytes(image_len, bootloader_len, signature_len, fmc_len), MiB);
}

/// The sizes of the 570.144 files' parts the card reads (GSP-RM's
/// `.fwimage`, the bootloader's data, `.fwsignature_gb20x`, the FMC's
/// image), checked against the files in the host tests, and the
/// `RLIMIT_MEMLOCK` they need: 62 MiB, below what nouveau pins for the
/// same boot (it keeps the whole ELF and the FMC's file besides).
pub const FILES_570_144 = .{ .image = 0x3c9_9000, .bootloader = 0x3_1000, .signature = 0x1000, .fmc = 0x3_0a48 };
pub const MEMLOCK_570_144: u64 = memlockFor(FILES_570_144.image, FILES_570_144.bootloader, FILES_570_144.signature, FILES_570_144.fmc);

pub const Memory = struct {
    ctrl: io.Region,
    image: io.Region,
    lvl2: io.Region,
    bootloader: io.Region,
    signature: io.Region,
    fmc: io.Region,
    logs: io.Region,
    shm: io.Region,

    fn page(m: *const Memory, i: usize) io.Region {
        return m.ctrl.sub(i * PAGE, PAGE);
    }
};

// Time limits, as nova-core's and nouveau's.
pub const FSP_BOOT_TIMEOUT_US: u64 = 5_000_000;
pub const LOCKDOWN_TIMEOUT_US: u64 = 30_000_000;
pub const RISCV_TIMEOUT_US: u64 = 5_000_000;
pub const MESSAGE_TIMEOUT_US: u64 = 5_000_000;
pub const UNLOAD_TIMEOUT_US: u64 = 5_000_000;
const POLL_US: u64 = 10_000;

/// The SR-IOV extended capability, in the BAR 0 mirror of configuration
/// space (the device's own reads reach only its first 256 bytes).
const EXT_CAP_SRIOV: u32 = 0x10;

pub fn Driver(comptime Bus: type) type {
    return struct {
        const Self = @This();
        pub const IoT = io.Io(Bus);

        x: IoT,
        pci: PciInfo,
        report: Report = .{},
        mem: ?Memory = null,
        q: ?gsp.Queues = null,
        /// One element's room, for the rings (`gsp.MAX_ELEMENT` bytes).
        scratch: []u8,
        fmc: ?fw.Fmc = null,
        bootloader: ?fw.Bootloader = null,
        image: ?fw.Gsp = null,
        /// GSP-RM's static information, once it runs: the framebuffer's
        /// regions, the BAR page directories, its internal handles.
        info: ?gsp.StaticInfo = null,
        /// The framebuffer's sizes the boot worked out.
        sizes: ?gsp.FbSizes = null,
        /// The Chain of Trust was sent: the FMC may read the boot's memory.
        cot_sent: bool = false,
        /// The flush page was told to the card.
        flush_set: bool = false,

        pub fn init(bus: *Bus, pci: PciInfo, scratch: []u8) Self {
            std.debug.assert(scratch.len >= gsp.MAX_ELEMENT);
            return .{ .x = IoT.init(bus), .pci = pci, .scratch = scratch };
        }

        /// A stage reached, and told (`io.Event.stage`).
        fn reached(d: *Self, s: Stage) void {
            d.report.stage = s;
            d.x.stage(@tagName(s));
        }

        fn guard(d: *Self) Error!void {
            if (d.x.refused != 0) return error.WriteGuard;
        }

        /// Step 1: what the chip is; anything but a GB20x is refused.
        pub fn identify(d: *Self) Error!void {
            const r = &d.report;
            r.boot0 = d.x.r32(regs.PMC_BOOT_0);
            if (r.boot0 == 0xffff_ffff or regs.boot0OlderThanFermi(r.boot0)) return error.UnknownChip;
            r.boot42 = d.x.r32(regs.PMC_BOOT_42);
            r.chip_id = regs.chipId(r.boot42);
            r.chip = regs.knownChip(r.chip_id) orelse return error.UnknownChip;
            const rev = regs.revision(r.boot42);
            r.rev_major = rev.major;
            r.rev_minor = rev.minor;
            if (d.sriovVfs() >= 2) return error.VgpuMode;
            // A GSP that runs and whose registers the FSP has let go of: a
            // driver ran before and the card was not reset since.
            const hwcfg2 = d.x.r32(regs.GSP_HWCFG2);
            if (regs.privReleased(hwcfg2) and d.x.r32(regs.GSP_RISCV_CPUCTL) & regs.RISCV_CPUCTL_ACTIVE != 0) return error.AlreadyRunning;
            d.reached(.identified);
        }

        /// SR-IOV's total virtual functions, 0 without the capability.
        fn sriovVfs(d: *Self) u32 {
            var off: u32 = 0x100;
            var hops: u32 = 0;
            while (off >= 0x100 and off + 0x10 <= regs.PCI_CONFIG_MIRROR_SIZE and hops < 64) : (hops += 1) {
                const hdr = d.x.r32(regs.PCI_CONFIG_MIRROR + off);
                if (hdr == 0 or hdr == 0xffff_ffff) return 0;
                if (hdr & 0xffff == EXT_CAP_SRIOV) return d.x.r32(regs.PCI_CONFIG_MIRROR + off + 0x0c) >> 16;
                off = (hdr >> 20) & 0xffc;
            }
            return 0;
        }

        /// Step 2: the files parsed and the FMC checked.
        pub fn loadFiles(d: *Self, files: Files) Error!void {
            const f = try fw.parseFmc(files.fmc);
            try fw.verifyFmc(f);
            d.fmc = f;
            d.bootloader = try fw.parseBootloader(files.bootloader);
            d.image = try fw.parseGsp(files.gsp);
            d.report.pinned = pinnedBytes(d.image.?.image.len, d.bootloader.?.data.len, d.image.?.signature.len, f.image.len);
            d.reached(.files);
        }

        /// Step 3: the FSP's secure boot done, the framebuffer measured.
        pub fn waitFsp(d: *Self) Error!gsp.FbSizes {
            _ = try d.x.poll32(regs.THERM_I2CS_SCRATCH_GB202, 0xffff_ffff, regs.FSP_BOOT_COMPLETE, 1000, FSP_BOOT_TIMEOUT_US);
            const mb = d.x.r32(regs.USABLE_FB_SIZE_IN_MB);
            const sizes = gsp.fbSizes(@as(u64, mb) * MiB) orelse return error.BadFbSize;
            d.report.fb_size = sizes.fb_size;
            d.report.heap_size = sizes.heap_size;
            d.sizes = sizes;
            d.reached(.fsp_ready);
            return sizes;
        }

        fn alloc(d: *Self, len: usize) Error!io.Region {
            const r = d.x.dmaAlloc(pages(len)) orelse return error.NoMemory;
            if (r.mem.len < pages(len)) return error.NoMemory;
            @memset(r.mem, 0);
            return r;
        }

        /// Step 4: the memory taken and filled.
        pub fn prepare(d: *Self, sizes: gsp.FbSizes) Error!void {
            const img = d.image.?;
            const bl = d.bootloader.?;
            const f = d.fmc.?;
            const m: Memory = .{
                .ctrl = try d.alloc(CTRL_PAGES * PAGE),
                .image = try d.alloc(img.image.len),
                .lvl2 = try d.alloc(gsp.lvl2Size(img.image.len)),
                .bootloader = try d.alloc(bl.data.len),
                .signature = try d.alloc(img.signature.len),
                .fmc = try d.alloc(f.image.len),
                .logs = try d.alloc(LOGS_SIZE),
                .shm = try d.alloc(gsp.SHM_SIZE),
            };
            d.mem = m;
            @memcpy(m.image.mem[0..img.image.len], img.image);
            @memcpy(m.bootloader.mem[0..bl.data.len], bl.data);
            @memcpy(m.signature.mem[0..img.signature.len], img.signature);
            @memcpy(m.fmc.mem[0..f.image.len], f.image);
            gsp.buildRadix3(m.image.sub(0, img.image.len), m.page(P_LVL0), m.page(P_LVL1), m.lvl2) catch return error.BadFirmware;

            // LibOS's logs: each its own page table from its second word.
            for (0..3) |i| {
                const log = m.logs.sub(i * LOG_SIZE, LOG_SIZE);
                for (0..LOG_SIZE / PAGE) |p| std.mem.writeInt(u64, log.mem[(1 + p) * 8 ..][0..8], log.iova + p * PAGE, .little);
            }
            d.q = gsp.Queues.init(m.shm, d.scratch);

            const rmargs: gsp.RmArgs = .{
                .shared_mem_phys_addr = m.shm.iova,
                .page_table_entry_count = gsp.PTE_COUNT,
                .cmd_queue_offset = gsp.CMDQ_OFFSET,
                .stat_queue_offset = gsp.MSGQ_OFFSET,
                .dmem_stack = 1,
            };
            put(m.page(P_RMARGS), &rmargs);

            const libos = [4]gsp.LibosRegion{
                .{ .id8 = gsp.id8("LOGINIT"), .pa = m.logs.iova, .size = LOG_SIZE, .kind = gsp.LIBOS_REGION_CONTIGUOUS, .loc = gsp.LIBOS_LOC_SYSMEM },
                .{ .id8 = gsp.id8("LOGINTR"), .pa = m.logs.iova + LOG_SIZE, .size = LOG_SIZE, .kind = gsp.LIBOS_REGION_CONTIGUOUS, .loc = gsp.LIBOS_LOC_SYSMEM },
                .{ .id8 = gsp.id8("LOGRM"), .pa = m.logs.iova + 2 * LOG_SIZE, .size = LOG_SIZE, .kind = gsp.LIBOS_REGION_CONTIGUOUS, .loc = gsp.LIBOS_LOC_SYSMEM },
                .{ .id8 = gsp.id8("RMARGS"), .pa = m.page(P_RMARGS).iova, .size = PAGE, .kind = gsp.LIBOS_REGION_CONTIGUOUS, .loc = gsp.LIBOS_LOC_SYSMEM },
            };
            put(m.page(P_LIBOS), &libos);

            const meta: gsp.WprMeta = .{
                .sysmem_addr_of_radix3_elf = m.page(P_LVL0).iova,
                .size_of_radix3_elf = img.image.len,
                .sysmem_addr_of_bootloader = m.bootloader.iova,
                .size_of_bootloader = bl.data.len,
                .bootloader_code_offset = bl.code_offset,
                .bootloader_data_offset = bl.data_offset,
                .bootloader_manifest_offset = bl.manifest_offset,
                .sysmem_addr_of_signature = m.signature.iova,
                .size_of_signature = img.signature.len,
                .non_wpr_heap_size = gsp.NON_WPR_HEAP_SIZE,
                .gsp_fw_heap_size = sizes.heap_size,
                .frts_size = gsp.FRTS_SIZE,
                .vga_workspace_size = gsp.VGA_WORKSPACE_SIZE,
                .pmu_reserved_size = gsp.PMU_RESERVED_SIZE,
            };
            put(m.page(P_WPR_META), &meta);

            const params: gsp.FmcBootParams = .{
                .rm_desc_target = gsp.DMA_TARGET_COHERENT_SYSTEM,
                .rm_desc_size = @sizeOf(gsp.WprMeta),
                .rm_desc_offset = m.page(P_WPR_META).iova,
                .is_gsp_rm_boot = 1,
                .rm_target = gsp.DMA_TARGET_NONCOHERENT_SYSTEM,
                .boot_args_offset = m.page(P_LIBOS).iova,
            };
            put(m.page(P_FMC_PARAMS), &params);
            d.reached(.memory);
        }

        /// A structure into the card's memory, its padding 0 (`gsp.wire`).
        fn put(r: io.Region, v: anytype) void {
            const bytes = gsp.wire(v.*);
            @memcpy(r.mem[0..bytes.len], &bytes);
        }

        /// The FMC's boot parameters' bus address.
        pub fn bootParams(d: *const Self) u64 {
            return d.mem.?.page(P_FMC_PARAMS).iova;
        }

        /// A command into the ring, and the GSP told.
        fn send(d: *Self, function: u32, payload: []const u8, noseq: bool) Error!void {
            try d.q.?.push(function, payload, noseq);
            d.x.rpcSent(function, 0, 0, payload.len);
            d.x.w32(regs.GSP_QUEUE_HEAD, 0);
            try d.guard();
        }

        /// Step 5: the flush page, and the first two commands queued.
        pub fn queueFirst(d: *Self) Error!void {
            const flush = d.mem.?.page(P_FLUSH).iova;
            d.x.w32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_HI, @intCast((flush >> 32) & 0xf_ffff));
            d.x.w32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO, @truncate(flush));
            d.flush_set = true;
            try d.guard();
            const p = d.pci;
            const info: gsp.SystemInfo = .{
                .gpu_phys_addr = p.bar0,
                .gpu_phys_fb_addr = p.bar1,
                .gpu_phys_inst_addr = p.bar3,
                .nv_domain_bus_device_func = (@as(u64, p.bus) << 8) | p.devfn,
                .max_user_va = 0x7fff_ffff_f000,
                .pci_config_mirror_base = regs.PCI_CONFIG_MIRROR,
                .pci_config_mirror_size = regs.PCI_CONFIG_MIRROR_SIZE,
                .pci_device_id = (@as(u32, p.device) << 16) | p.vendor,
                .pci_sub_device_id = (@as(u32, p.subdevice) << 16) | p.subvendor,
                .pci_revision_id = p.revision,
            };
            try d.send(gsp.FN_GSP_SET_SYSTEM_INFO, &gsp.wire(info), true);
            var reg: [gsp.REGISTRY_SIZE]u8 = undefined;
            gsp.buildRegistry(&reg);
            try d.send(gsp.FN_SET_REGISTRY, &reg, true);
        }

        /// Step 6: the FMC booted through the FSP, the GSP's core running.
        pub fn bootGsp(d: *Self, sizes: gsp.FbSizes) Error!void {
            const f = d.fmc.?;
            d.cot_sent = true;
            try fsp.bootFmc(Bus, &d.x, .{
                .fmc_image = d.mem.?.fmc.iova,
                .frts_offset_from_end = sizes.frts_offset_from_end,
                .hash = f.hash,
                .pkey = f.pkey,
                .sig = f.sig,
                .boot_params = d.bootParams(),
            });
            try d.waitLockdown();
            d.reached(.fmc_booted);
            d.x.w32(regs.GSP_OS, d.bootloader.?.app_version);
            try d.guard();
            _ = try d.x.poll32(regs.GSP_RISCV_CPUCTL, regs.RISCV_CPUCTL_ACTIVE, regs.RISCV_CPUCTL_ACTIVE, POLL_US, RISCV_TIMEOUT_US);
            d.reached(.gsp_active);
        }

        /// The FMC lets go of the GSP once it no longer reads the boot
        /// parameters; a mailbox that holds anything but their address
        /// meanwhile is its error.
        fn waitLockdown(d: *Self) Error!void {
            const end = d.x.nowUs() + LOCKDOWN_TIMEOUT_US;
            while (true) {
                if (regs.privReleased(d.x.r32(regs.GSP_HWCFG2))) {
                    const mb0 = d.x.r32(regs.GSP_MAILBOX0);
                    const mb1 = d.x.r32(regs.GSP_MAILBOX1);
                    if (mb0 != 0) {
                        if ((@as(u64, mb1) << 32 | mb0) != d.bootParams()) {
                            d.report.fmc_error = mb0;
                            return error.FmcFailed;
                        }
                    } else if (d.x.r32(regs.GSP_HWCFG2) & regs.HWCFG2_RISCV_BR_PRIV_LOCKDOWN == 0) return;
                }
                try d.x.checkAbort();
                if (d.x.nowUs() >= end) {
                    d.x.timedOut(regs.GSP_HWCFG2, regs.HWCFG2_RISCV_BR_PRIV_LOCKDOWN, 0, d.x.r32(regs.GSP_HWCFG2));
                    return error.Timeout;
                }
                d.x.delayUs(POLL_US);
            }
        }

        /// The next message of `function` from GSP-RM, the others taken
        /// on the way (counted), for up to `timeout_us`: the time is
        /// looked at after every message, so that GSP-RM's own do not
        /// stretch it.
        fn waitFor(d: *Self, function: u32, timeout_us: u64) Error!gsp.Message {
            const end = d.x.nowUs() + timeout_us;
            while (true) {
                const popped = try d.q.?.pop();
                if (popped) |msg| {
                    if (msg.function == function) {
                        if (function == d.x.last.rpc and !d.x.last.rpc_answered) d.x.rpcAnswered(msg.result, msg.payload.len) else d.x.messageTaken(msg.function, msg.payload);
                        return msg;
                    }
                    d.x.messageTaken(msg.function, msg.payload);
                    if (msg.function == gsp.EVENT_GSP_RUN_CPU_SEQUENCER) return error.SequencerAsked;
                    d.report.events += 1;
                }
                try d.x.checkAbort();
                if (d.x.nowUs() >= end) return error.Timeout;
                if (popped == null) d.x.delayUs(100);
            }
        }

        /// Step 7: GSP-RM's `INIT_DONE`, then its static information.
        pub fn waitRunning(d: *Self) Error!void {
            _ = try d.waitFor(gsp.EVENT_GSP_INIT_DONE, MESSAGE_TIMEOUT_US);
            const ask: gsp.StaticInfo = std.mem.zeroes(gsp.StaticInfo);
            try d.send(gsp.FN_GET_GSP_STATIC_INFO, std.mem.asBytes(&ask), false);
            const reply = try d.waitFor(gsp.FN_GET_GSP_STATIC_INFO, MESSAGE_TIMEOUT_US);
            if (reply.result != 0) return error.GspRefused;
            if (reply.payload.len < @sizeOf(gsp.StaticInfo)) return error.BadMessage;
            const at = @offsetOf(gsp.StaticInfo, "gpu_name");
            @memcpy(&d.report.gpu_name, reply.payload[at..][0..64]);
            d.report.gpu_name[63] = 0;
            var info: gsp.StaticInfo = undefined;
            @memcpy(std.mem.asBytes(&info), reply.payload[0..@sizeOf(gsp.StaticInfo)]);
            d.info = info;
            d.reached(.running);
        }

        /// GSP-RM's object layer over this driver's rings (`nvidia_rm.zig`),
        /// once GSP-RM runs; `buf` holds one call (`rm.RPC_BUF` bytes). The
        /// driver must stay where it is while the layer is used.
        pub fn rmLayer(d: *Self, buf: []u8) rm.Rm(Bus) {
            std.debug.assert(@backingInt(d.report.stage) >= @backingInt(Stage.running));
            return rm.Rm(Bus).init(&d.x, &d.q.?, buf);
        }

        /// Where the driver's VRAM may lie (`nvidia_mem.zig`): the
        /// framebuffer's size and the floor of what the boot reserved, once
        /// GSP-RM runs, with BAR 1's size from configuration space.
        pub fn memLayout(d: *const Self, bar1_size: u64) mem.Layout {
            const s = d.sizes.?;
            return .{ .fb_size = s.fb_size, .floor = gsp.wprFloor(s, d.image.?.image.len), .bar1_size = bar1_size };
        }

        /// Steps 1 to 3, which only read the card: the chip, the files,
        /// the FSP's boot and the framebuffer's size. Nothing is written
        /// and no memory is taken.
        pub fn check(d: *Self, files: Files) Error!void {
            try d.identify();
            try d.loadFiles(files);
            _ = try d.waitFsp();
            try d.guard();
        }

        /// Steps 1 to 7. Told to end on the way (`io.Io.interrupted`), it
        /// stops before its next step or in its wait with `Interrupted`,
        /// and `unload` takes back what was loaded.
        pub fn start(d: *Self, files: Files) Error!void {
            d.x.abortable = true;
            defer d.x.abortable = false;
            try d.x.checkAbort();
            try d.identify();
            try d.loadFiles(files);
            try d.x.checkAbort();
            const sizes = try d.waitFsp();
            try d.prepare(sizes);
            try d.x.checkAbort();
            try d.queueFirst();
            try d.bootGsp(sizes);
            try d.x.checkAbort();
            try d.waitRunning();
        }

        /// Step 8: GSP-RM stopped and its core halted (nova-core's
        /// `unload`): from a running GSP, or one whose boot got as far as
        /// the FMC's release of the GSP, where nova-core arms its unload
        /// (GSP-RM may run from then on whether or not the boot saw it).
        /// Every wait bounded; the first failure returned, after the rest
        /// was tried.
        pub fn unload(d: *Self) Error!void {
            d.x.abortable = false;
            if (@backingInt(d.report.stage) < @backingInt(Stage.fmc_booted)) {
                // A boot that failed after the Chain of Trust was sent: the
                // FMC may still read the memory it was given, so the GSP's
                // core is waited for before that memory goes (nova-core's
                // `FspUnloadBundle`).
                var res: Error!void = {};
                if (d.cot_sent) res = d.waitHalted();
                d.forgetFlushPage();
                return res;
            }
            var first: ?Error = null;
            const stop: gsp.UnloadingGuestDriver = .{};
            if (d.send(gsp.FN_UNLOADING_GUEST_DRIVER, &gsp.wire(stop), false)) {
                if (d.waitFor(gsp.FN_UNLOADING_GUEST_DRIVER, MESSAGE_TIMEOUT_US)) |_| {} else |e| first = e;
            } else |e| first = e;
            _ = d.x.poll32(regs.GSP_MAILBOX0, regs.MAILBOX0_SUSPENDED, regs.MAILBOX0_SUSPENDED, POLL_US, UNLOAD_TIMEOUT_US) catch |e| {
                if (first == null) first = e;
            };
            d.waitHalted() catch |e| {
                if (first == null) first = e;
            };
            d.forgetFlushPage();
            d.reached(.unloaded);
            if (first) |e| return e;
        }

        /// The GSP's registers let go of and its core halted, for up to
        /// `UNLOAD_TIMEOUT_US`; a wait that runs out is told
        /// (`io.Event.poll_timeout`).
        fn waitHalted(d: *Self) Error!void {
            const end = d.x.nowUs() + UNLOAD_TIMEOUT_US;
            while (true) {
                const released = regs.privReleased(d.x.r32(regs.GSP_HWCFG2));
                // Read while the FSP still holds the registers, this is
                // its pattern, which the line of a wait that ran out shows.
                const cpuctl = d.x.r32(regs.GSP_RISCV_CPUCTL);
                if (released and cpuctl & regs.RISCV_CPUCTL_HALTED != 0) return;
                if (d.x.nowUs() >= end) {
                    d.x.timedOut(regs.GSP_RISCV_CPUCTL, regs.RISCV_CPUCTL_HALTED, regs.RISCV_CPUCTL_HALTED, cpuctl);
                    return error.Timeout;
                }
                d.x.delayUs(POLL_US);
            }
        }

        /// The flush page taken back from the card, if it still names the
        /// driver's (nova-core's `SysmemFlush`'s end): the memory goes
        /// with the process.
        fn forgetFlushPage(d: *Self) void {
            const m = d.mem orelse return;
            if (!d.flush_set) return;
            const flush = m.page(P_FLUSH).iova;
            const now = @as(u64, d.x.r32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_HI) & 0xf_ffff) << 32 | d.x.r32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO);
            if (now != flush) return;
            d.x.w32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_HI, 0);
            d.x.w32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO, 0);
            d.flush_set = false;
        }
    };
}
