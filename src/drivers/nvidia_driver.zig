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
//!    after its reset.
//!
//! Nothing here writes a register but through `Io.w32`, whose list keeps
//! the driver off everything that outlives a reset.

const std = @import("std");
pub const regs = @import("nvidia_regs.zig");
pub const io = @import("nvidia_io.zig");
pub const fw = @import("nvidia_fw.zig");
pub const fsp = @import("nvidia_fsp.zig");
pub const gsp = @import("nvidia_gsp.zig");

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

        pub fn init(bus: *Bus, pci: PciInfo, scratch: []u8) Self {
            std.debug.assert(scratch.len >= gsp.MAX_ELEMENT);
            return .{ .x = IoT.init(bus), .pci = pci, .scratch = scratch };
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
            r.stage = .identified;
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
            d.report.stage = .files;
        }

        /// Step 3: the FSP's secure boot done, the framebuffer measured.
        pub fn waitFsp(d: *Self) Error!gsp.FbSizes {
            _ = try d.x.poll32(regs.THERM_I2CS_SCRATCH_GB202, 0xff, regs.FSP_BOOT_COMPLETE, 1000, FSP_BOOT_TIMEOUT_US);
            const mb = d.x.r32(regs.USABLE_FB_SIZE_IN_MB);
            const sizes = gsp.fbSizes(@as(u64, mb) * MiB) orelse return error.BadFbSize;
            d.report.fb_size = sizes.fb_size;
            d.report.heap_size = sizes.heap_size;
            d.report.stage = .fsp_ready;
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
                .{ .id8 = gsp.id8("RMARGS"), .pa = m.page(P_RMARGS).iova, .size = @sizeOf(gsp.RmArgs), .kind = gsp.LIBOS_REGION_CONTIGUOUS, .loc = gsp.LIBOS_LOC_SYSMEM },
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
            d.report.stage = .memory;
        }

        fn put(r: io.Region, v: anytype) void {
            const bytes = std.mem.asBytes(v);
            @memcpy(r.mem[0..bytes.len], bytes);
        }

        /// The FMC's boot parameters' bus address.
        pub fn bootParams(d: *const Self) u64 {
            return d.mem.?.page(P_FMC_PARAMS).iova;
        }

        /// A command into the ring, and the GSP told.
        fn send(d: *Self, function: u32, payload: []const u8, noseq: bool) Error!void {
            try d.q.?.push(function, payload, noseq);
            d.x.w32(regs.GSP_QUEUE_HEAD, 0);
            try d.guard();
        }

        /// Step 5: the flush page, and the first two commands queued.
        pub fn queueFirst(d: *Self) Error!void {
            const flush = d.mem.?.page(P_FLUSH).iova;
            d.x.w32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_HI, @intCast((flush >> 32) & 0xf_ffff));
            d.x.w32(regs.FBHUB0_FLUSH_SYSMEM_ADDR_LO, @truncate(flush));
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
            try d.send(gsp.FN_GSP_SET_SYSTEM_INFO, std.mem.asBytes(&info), true);
            var reg: [gsp.REGISTRY_SIZE]u8 = undefined;
            gsp.buildRegistry(&reg);
            try d.send(gsp.FN_SET_REGISTRY, &reg, true);
        }

        /// Step 6: the FMC booted through the FSP, the GSP's core running.
        pub fn bootGsp(d: *Self, sizes: gsp.FbSizes) Error!void {
            const f = d.fmc.?;
            try fsp.bootFmc(Bus, &d.x, .{
                .fmc_image = d.mem.?.fmc.iova,
                .frts_offset_from_end = sizes.frts_offset_from_end,
                .hash = f.hash,
                .pkey = f.pkey,
                .sig = f.sig,
                .boot_params = d.bootParams(),
            });
            try d.waitLockdown();
            d.report.stage = .fmc_booted;
            d.x.w32(regs.GSP_OS, d.bootloader.?.app_version);
            try d.guard();
            _ = try d.x.poll32(regs.GSP_RISCV_CPUCTL, regs.RISCV_CPUCTL_ACTIVE, regs.RISCV_CPUCTL_ACTIVE, POLL_US, RISCV_TIMEOUT_US);
            d.report.stage = .gsp_active;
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
                if (d.x.nowUs() >= end) return error.Timeout;
                d.x.delayUs(POLL_US);
            }
        }

        /// The next message of `function` from GSP-RM, the others taken
        /// on the way (counted), for up to `timeout_us`.
        fn waitFor(d: *Self, function: u32, timeout_us: u64) Error!gsp.Message {
            const end = d.x.nowUs() + timeout_us;
            while (true) {
                while (try d.q.?.pop()) |msg| {
                    if (msg.function == function) return msg;
                    if (msg.function == gsp.EVENT_GSP_RUN_CPU_SEQUENCER) return error.SequencerAsked;
                    d.report.events += 1;
                }
                if (d.x.nowUs() >= end) return error.Timeout;
                d.x.delayUs(100);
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
            d.report.stage = .running;
        }

        /// Steps 1 to 7.
        pub fn start(d: *Self, files: Files) Error!void {
            try d.identify();
            try d.loadFiles(files);
            const sizes = try d.waitFsp();
            try d.prepare(sizes);
            try d.queueFirst();
            try d.bootGsp(sizes);
            try d.waitRunning();
        }

        /// Step 8: GSP-RM stopped and its core halted (nova-core's
        /// `unload`): from a running GSP, or one whose boot got as far as
        /// its core. Every wait bounded; the first failure returned, after
        /// the rest was tried.
        pub fn unload(d: *Self) Error!void {
            if (@backingInt(d.report.stage) < @backingInt(Stage.gsp_active)) return;
            var first: ?Error = null;
            const stop: gsp.UnloadingGuestDriver = .{};
            if (d.send(gsp.FN_UNLOADING_GUEST_DRIVER, std.mem.asBytes(&stop), false)) {
                if (d.waitFor(gsp.FN_UNLOADING_GUEST_DRIVER, MESSAGE_TIMEOUT_US)) |_| {} else |e| first = e;
            } else |e| first = e;
            _ = d.x.poll32(regs.GSP_MAILBOX0, regs.MAILBOX0_SUSPENDED, regs.MAILBOX0_SUSPENDED, POLL_US, UNLOAD_TIMEOUT_US) catch |e| {
                if (first == null) first = e;
            };
            const end = d.x.nowUs() + UNLOAD_TIMEOUT_US;
            while (!(regs.privReleased(d.x.r32(regs.GSP_HWCFG2)) and d.x.r32(regs.GSP_RISCV_CPUCTL) & regs.RISCV_CPUCTL_HALTED != 0)) {
                if (d.x.nowUs() >= end) {
                    if (first == null) first = error.Timeout;
                    break;
                }
                d.x.delayUs(POLL_US);
            }
            d.report.stage = .unloaded;
            if (first) |e| return e;
        }
    };
}
