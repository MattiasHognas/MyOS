//! A model of an NVIDIA GB20x for the driver's host tests: BAR 0's
//! registers as a map, with the behaviour the driver waits on, and the
//! DMA memory it was given read by bus address as the card reads it.
//!
//! - The FSP: its secure boot done after a while; its external memory
//!   and queue; a Chain of Trust taken, checked (the FMC's image read at
//!   the address the message names, its SHA-384 and ECDSA signature
//!   verified as the FSP verifies them, the boot parameters and what
//!   they point to read and checked) and answered.
//! - The FMC: the GSP's registers locked to the FSP while it runs, the
//!   boot parameters' address in the mailboxes, then let go.
//! - The GSP: its core running once the bootloader's version is written;
//!   GSP-RM, which reads the command ring (each element's checksum and
//!   framing checked, the first two the system's description and the
//!   registry), says `INIT_DONE`, answers the static information and the
//!   unload, and halts.
//!
//! Knobs make each part slow, silent or failing. Every write is logged;
//! a write into a range `PERSISTENT` names, or an FSP message that is not
//! a Chain of Trust, is counted on its own, and any rule broken is a
//! violation.

const std = @import("std");
const nv = @import("nvidia");
const regs = nv.regs;
const io = nv.io;
const gsp = nv.gsp;
const RmModel = @import("nvidia_rm_model.zig").RmModel;
const VramModel = @import("nvidia_vram_model.zig").VramModel;
const DispModel = @import("nvidia_disp_model.zig").DispModel;

pub const Write = struct { off: u32, value: u32 };

/// GB203 rev A1.
pub const BOOT42_GB203: u32 = (regs.CHIP_GB203 << 20) | (0xa << 16) | (0x1 << 12);
/// A GB20x's `BOOT_0`: architecture 0x1b in bits 28:24 (and bit 8 set).
pub const BOOT0_GB20X: u32 = (0x1b << 20) | 0x100;

const Dma = struct { iova: u64, mem: []u8 };
const Pending = struct { function: u32, result: u32, sequence: u32, payload: []u8 };
pub const Hook = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, m: *Model, off: u32, value: u32) bool };

pub const Model = struct {
    gpa: std.mem.Allocator,
    regs: std.AutoHashMap(u32, u32),
    writes: std.ArrayList(Write) = .empty,
    violations: std.ArrayList([]const u8) = .empty,
    dma: std.ArrayList(Dma) = .empty,
    next_iova: u64 = 0x40_0000_0000,
    /// Bytes of DMA memory the driver may take (its `RLIMIT_MEMLOCK`).
    dma_limit: u64 = 1 << 30,
    dma_taken: u64 = 0,
    now: u64 = 0,

    // What the card is.
    boot0: u32 = BOOT0_GB20X,
    boot42: u32 = BOOT42_GB203,
    fb_mb: u32 = 16 * 1024,
    sriov_vfs: ?u16 = null,
    /// The GSP runs already (a driver before, no reset since).
    gsp_running: bool = false,

    // Knobs.
    fsp_boot_us: u64 = 50_000,
    fsp_never_boots: bool = false,
    fsp_mute: bool = false,
    fsp_error: u32 = 0,
    /// The FMC's image as it must be; null skips its check.
    fmc_image: ?[]const u8 = null,
    fmc_check_crypto: bool = true,
    fmc_error: u32 = 0,
    lockdown_us: u64 = 200_000,
    lockdown_never: bool = false,
    riscv_us: u64 = 30_000,
    riscv_never: bool = false,
    gsp_mute: bool = false,
    gsp_sequencer: bool = false,
    gsp_noise: u32 = 3,
    gsp_refuse_static: bool = false,
    gsp_bad_checksum: bool = false,
    /// The next message's header says this length, whatever it carries.
    gsp_bad_length: ?u32 = null,
    /// GSP-RM's own client, device and subdevice, as its static
    /// information names them.
    internal: [3]u32 = .{ 0, 0, 0 },
    /// A part of the card behind registers of its own (the channels'
    /// doorbell, the interrupt tree): it takes a write first, true when
    /// it was one of its.
    on_write: ?Hook = null,
    halt_never: bool = false,
    /// The driver is told to end (a signal) once the clock reaches this.
    stop_at: ?u64 = null,
    /// GSP-RM posts a print every time the driver reads its ring empty:
    /// messages that never stop coming.
    gsp_flood: bool = false,

    // What happened.
    stages: [64][]const u8 = undefined,
    n_stages: usize = 0,
    told: struct { calls: u32 = 0, answers: u32 = 0, refusals: u32 = 0, messages: u32 = 0, last_message: u32 = 0, timeout_reg: ?u32 = null, refused_reg: ?u32 = null } = .{},
    persistent_writes: u32 = 0,
    other_messages: u32 = 0,
    cot_messages: u32 = 0,
    cot_ok: bool = false,
    emem: [256]u32 = @splat(0),
    emem_off: u32 = 0,
    boot_params: u64 = 0,
    fmc_at: ?u64 = null,
    os_version: ?u32 = null,
    riscv_at: ?u64 = null,
    commands: std.ArrayList(u32) = .empty,
    shm: u64 = 0,
    msg_w: u32 = 0,
    cmd_r: u32 = 0,
    init_done_sent: bool = false,
    unloaded: bool = false,
    radix3_ok: bool = false,
    libos_ok: bool = false,
    /// What the driver handed over, byte for byte as the card read it,
    /// for the tests that hold each against its layout in NVIDIA's
    /// headers: the FMC's boot parameters, the WPR metadata, LibOS's
    /// four regions, GSP-RM's arguments, the system's description, and
    /// the first command's ring element.
    wire: struct {
        fmc_params: [80]u8 = @splat(0),
        wpr_meta: [256]u8 = @splat(0),
        libos: [128]u8 = @splat(0),
        rm_args: [72]u8 = @splat(0),
        system_info: [928]u8 = @splat(0),
        first_element: [80]u8 = @splat(0),
        elements: u32 = 0,
    } = .{},
    /// Messages GSP-RM has not yet found room for.
    backlog: std.ArrayList(Pending) = .empty,
    /// GSP-RM's objects (`nvidia_rm_model.zig`).
    rm: RmModel,
    /// VRAM behind BAR 0's window (`nvidia_vram_model.zig`).
    vram: VramModel,
    /// The display, when a test joins one (`nvidia_disp_model.zig`).
    disp: ?*DispModel = null,

    pub fn init(gpa: std.mem.Allocator) Model {
        return .{ .gpa = gpa, .regs = .init(gpa), .rm = .{ .gpa = gpa }, .vram = .{ .gpa = gpa } };
    }

    pub fn deinit(m: *Model) void {
        m.regs.deinit();
        m.writes.deinit(m.gpa);
        m.violations.deinit(m.gpa);
        for (m.dma.items) |d| m.gpa.free(d.mem);
        m.dma.deinit(m.gpa);
        m.commands.deinit(m.gpa);
        m.rm.deinit();
        m.vram.deinit();
        for (m.backlog.items) |b| m.gpa.free(b.payload);
        m.backlog.deinit(m.gpa);
    }

    pub fn violate(m: *Model, what: []const u8) void {
        m.violations.append(m.gpa, what) catch {};
    }

    fn get(m: *Model, off: u32) u32 {
        return m.regs.get(off) orelse 0;
    }
    fn set(m: *Model, off: u32, v: u32) void {
        m.regs.put(off, v) catch unreachable;
    }

    fn gspLocked(m: *const Model) bool {
        if (m.fmc_at) |at| return m.lockdown_never or m.now < at + m.lockdown_us;
        return false;
    }

    // The bus.

    pub fn read32(m: *Model, off: u32) u32 {
        m.tick();
        if (m.disp) |dm| if (DispModel.owns(off)) return dm.read32(off);
        switch (off) {
            regs.PMC_BOOT_0 => return m.boot0,
            regs.PMC_BOOT_42 => return m.boot42,
            regs.USABLE_FB_SIZE_IN_MB => return m.fb_mb,
            regs.THERM_I2CS_SCRATCH_GB202 => return if (!m.fsp_never_boots and m.now >= m.fsp_boot_us) regs.FSP_BOOT_COMPLETE else 0,
            regs.FSP_EMEMD => {
                const v = m.emem[(m.emem_off / 4) % m.emem.len];
                m.emem_off += 4;
                return v;
            },
            regs.GSP_HWCFG2 => {
                if (m.gspLocked()) return regs.PRIV_LOCKED_PATTERN | 0x12;
                // Released: the lockdown bit clear once the FMC is done.
                return if (m.fmcReading()) 0x1 | regs.HWCFG2_RISCV_BR_PRIV_LOCKDOWN else 0x1;
            },
            regs.GSP_MAILBOX0, regs.GSP_MAILBOX1, regs.GSP_RISCV_CPUCTL => {
                if (m.gspLocked()) return regs.PRIV_LOCKED_PATTERN | 0x12;
                return m.gspReg(off);
            },
            else => {},
        }
        if (off >= regs.PCI_CONFIG_MIRROR and off < regs.PCI_CONFIG_MIRROR + regs.PCI_CONFIG_MIRROR_SIZE) return m.config(off - regs.PCI_CONFIG_MIRROR);
        if (m.vram.read(off)) |v| return v;
        return m.get(off);
    }

    /// Whether the FMC still holds the boot parameters, after it let go
    /// of the registers: their address in the mailboxes, the lockdown bit
    /// still set.
    fn fmcReading(m: *const Model) bool {
        if (m.fmc_at) |t| return m.fmc_error == 0 and m.now < t + m.lockdown_us + 20_000;
        return false;
    }

    fn gspReg(m: *Model, off: u32) u32 {
        return switch (off) {
            regs.GSP_RISCV_CPUCTL => blk: {
                if (m.gsp_running) break :blk regs.RISCV_CPUCTL_ACTIVE;
                if (m.unloaded) break :blk if (m.halt_never) regs.RISCV_CPUCTL_ACTIVE else regs.RISCV_CPUCTL_HALTED;
                if (m.riscv_at) |t| break :blk if (m.now >= t) regs.RISCV_CPUCTL_ACTIVE else 0;
                break :blk regs.RISCV_CPUCTL_HALTED;
            },
            regs.GSP_MAILBOX0 => if (m.fmc_error != 0 and m.fmc_at != null) m.fmc_error else if (m.fmcReading()) @truncate(m.boot_params) else if (m.unloaded and !m.halt_never) regs.MAILBOX0_SUSPENDED else 0,
            regs.GSP_MAILBOX1 => if (m.fmcReading()) @truncate(m.boot_params >> 32) else 0,
            else => 0,
        };
    }

    /// Configuration space as BAR 0's mirror has it: an SR-IOV
    /// capability at 0x100 after one other, when the card has one.
    fn config(m: *Model, at: u32) u32 {
        const sriov_at: u32 = 0x140;
        return switch (at) {
            // An AER capability first, then SR-IOV or the end.
            0x100 => 0x0001 | (1 << 16) | ((if (m.sriov_vfs != null) sriov_at else 0) << 20),
            sriov_at => if (m.sriov_vfs != null) 0x0010 | (1 << 16) else 0,
            sriov_at + 0x0c => if (m.sriov_vfs) |n| @as(u32, n) << 16 | n else 0,
            else => 0,
        };
    }

    pub fn write32(m: *Model, off: u32, value: u32) void {
        m.tick();
        var bad: ?[]const u8 = null;
        if (off >= regs.PRAMIN and off < regs.PRAMIN + regs.PRAMIN_SIZE) {
            // The window's words: too many to log.
            _ = m.vram.write(off, value, &bad);
            if (bad) |b| m.violate(b);
            return;
        }
        m.writes.append(m.gpa, .{ .off = off, .value = value }) catch {};
        for (regs.PERSISTENT) |r| {
            if (off >= r.start and off < r.end) {
                m.persistent_writes += 1;
                m.violate("a write into a range that outlives a reset");
            }
        }
        if (m.on_write) |h| if (h.f(h.ctx, m, off, value)) return;
        if (m.disp) |dm| if (DispModel.owns(off)) return dm.write32(off, value);
        switch (off) {
            regs.FSP_EMEMC => m.emem_off = 0,
            regs.FSP_EMEMD => {
                if (m.emem_off >= regs.FSP_EMEM_SIZE) return m.violate("a write past the FSP's channel");
                m.emem[m.emem_off / 4] = value;
                m.emem_off += 4;
            },
            regs.FSP_QUEUE_HEAD => m.fspMessage(),
            regs.GSP_OS => {
                if (m.gspLocked() or m.fmc_at == null) return m.violate("the OS version written before the FMC let go");
                m.os_version = value;
                if (!m.riscv_never) m.riscv_at = m.now + m.riscv_us;
            },
            regs.GSP_QUEUE_HEAD => m.gspCommands(),
            else => if (m.vram.write(off, value, &bad)) {
                if (bad) |b| m.violate(b);
            } else m.set(off, value),
        }
    }

    /// What the driver told as it went (`io.Event`), kept for the tests:
    /// the stages in order, the calls and answers counted, the last wait
    /// that ran out and the last write refused.
    pub fn trace(m: *Model, ev: io.Event) void {
        switch (ev) {
            .stage => |s| if (m.n_stages < m.stages.len) {
                m.stages[m.n_stages] = s;
                m.n_stages += 1;
            },
            .rpc => m.told.calls += 1,
            .answer => |a| {
                m.told.answers += 1;
                if (a.status != 0) m.told.refusals += 1;
            },
            .message => |msg| {
                m.told.messages += 1;
                m.told.last_message = msg.function;
            },
            .poll_timeout => |p| m.told.timeout_reg = p.reg,
            .refused => |r| m.told.refused_reg = r.reg,
        }
    }

    pub fn stagesTold(m: *const Model) []const []const u8 {
        return m.stages[0..m.n_stages];
    }

    pub fn delayUs(m: *Model, us: u64) void {
        m.now += @max(us, 1);
        m.tick();
    }

    pub fn nowUs(m: *Model) u64 {
        m.now += 1;
        if (m.gsp_flood and m.shm != 0 and m.running() and m.backlog.items.len == 0) m.post(gsp.EVENT_UCODE_LIBOS_PRINT, 0, 0, "flood");
        return m.now;
    }

    /// Whether the driver was told to end (`io.Io.interrupted`).
    pub fn interrupted(m: *Model) bool {
        return if (m.stop_at) |t| m.now >= t else false;
    }

    pub fn dmaAlloc(m: *Model, size: usize) ?io.Region {
        if (m.dma_taken + size > m.dma_limit) return null;
        const mem = m.gpa.alloc(u8, size) catch return null;
        @memset(mem, 0xa5);
        const iova = m.next_iova;
        m.next_iova += gsp.alignUp(size, 4096) + 4096;
        m.dma_taken += size;
        m.dma.append(m.gpa, .{ .iova = iova, .mem = mem }) catch return null;
        return .{ .iova = iova, .mem = mem };
    }

    /// `len` bytes the card reads at bus address `iova`: null where it
    /// has no memory (an IOMMU fault).
    pub fn dmaAt(m: *Model, iova: u64, len: usize) ?[]u8 {
        for (m.dma.items) |d| {
            if (iova >= d.iova and iova + len <= d.iova + d.mem.len) return d.mem[@intCast(iova - d.iova)..][0..len];
        }
        return null;
    }

    fn read64(m: *Model, iova: u64) ?u64 {
        const b = m.dmaAt(iova, 8) orelse return null;
        return std.mem.readInt(u64, b[0..8], .little);
    }

    // The FSP.

    fn fspMessage(m: *Model) void {
        const tail = m.get(regs.FSP_QUEUE_TAIL);
        if (m.now < m.fsp_boot_us or m.fsp_never_boots) return m.violate("a message before the FSP booted");
        const len = tail + 4;
        if (len < 8 or len > regs.FSP_EMEM_SIZE) return m.violate("an FSP message of a bad size");
        if (io.nvdmType(m.emem[1]) != io.NVDM_TYPE_COT) {
            m.other_messages += 1;
            return m.violate("an FSP message that is not a Chain of Trust");
        }
        m.cot_messages += 1;
        m.set(regs.FSP_QUEUE_TAIL, 0);
        if (m.fsp_mute) return;
        const ok = m.checkCot(len);
        m.cot_ok = ok;
        m.emem[0] = (1 << 31) | (1 << 30) | 1;
        m.emem[1] = nv.fsp.nvdmHeader(nv.fsp.NVDM_TYPE_FSP_RESPONSE);
        // `NVDM_PAYLOAD_COMMAND_RESPONSE`: the task, the command, its error.
        m.emem[2] = 0x17;
        m.emem[3] = io.NVDM_TYPE_COT;
        m.emem[4] = if (!ok) 1 else m.fsp_error;
        m.set(regs.FSP_MSGQ_HEAD, 0);
        m.set(regs.FSP_MSGQ_TAIL, 16);
        if (ok and m.fsp_error == 0) m.fmc_at = m.now;
    }

    fn checkCot(m: *Model, len: u32) bool {
        if (len != nv.fsp.MESSAGE_SIZE) {
            m.violate("a Chain of Trust of the wrong size");
            return false;
        }
        var b: [nv.fsp.MESSAGE_SIZE]u8 = undefined;
        for (0..len / 4) |i| std.mem.writeInt(u32, b[i * 4 ..][0..4], m.emem[i], .little);
        const p = b[8..];
        if (std.mem.readInt(u16, p[0..2], .little) != 2 or std.mem.readInt(u16, p[2..4], .little) != nv.fsp.COT_SIZE) {
            m.violate("a Chain of Trust of the wrong version");
            return false;
        }
        const fmc = std.mem.readInt(u64, p[4..12], .little);
        const frts = std.mem.readInt(u64, p[24..32], .little);
        if (frts != 0x1c0_0000 or std.mem.readInt(u32, p[32..36], .little) != 0x10_0000) m.violate("the FRTS not where it goes");
        if (m.fmc_image) |want| {
            const got = m.dmaAt(fmc, want.len) orelse {
                m.violate("the FMC's image not in the card's memory");
                return false;
            };
            if (!std.mem.eql(u8, got, want)) {
                m.violate("the FMC's image not as the file has it");
                return false;
            }
            if (m.fmc_check_crypto) {
                var h: [48]u8 = undefined;
                std.crypto.hash.sha2.Sha384.hash(got, &h, .{});
                if (!std.mem.eql(u8, &h, p[36..84])) {
                    m.violate("the hash not the FMC's");
                    return false;
                }
                const E = std.crypto.sign.ecdsa.EcdsaP384Sha384;
                const pk = E.PublicKey.fromSec1(p[84..][0..97]) catch return false;
                const sig = E.Signature.fromBytes(p[468..][0..96].*);
                sig.verify(got, pk) catch {
                    m.violate("the FMC's signature does not verify");
                    return false;
                };
            }
        }
        m.boot_params = std.mem.readInt(u64, p[852..860], .little);
        return m.checkBootParams();
    }

    fn checkBootParams(m: *Model) bool {
        const pb = m.dmaAt(m.boot_params, @sizeOf(gsp.FmcBootParams)) orelse {
            m.violate("the boot parameters not in the card's memory");
            return false;
        };
        var params: gsp.FmcBootParams = undefined;
        @memcpy(std.mem.asBytes(&params), pb);
        m.wire.fmc_params = pb[0..80].*;
        // Where the FMC reads them (`GSP_FMC_BOOT_PARAMS` of 570.144, as
        // nova-core's bindings lay it out), not by the driver's own names:
        // the descriptor's aperture at 8, its size at 12, its address at
        // 16, the boot flag at 36, GSP-RM's aperture at 40, its arguments at 48.
        const raw_ok = std.mem.readInt(u32, pb[8..12], .little) == 1 and std.mem.readInt(u32, pb[12..16], .little) == 256 and
            std.mem.readInt(u64, pb[16..24], .little) == params.rm_desc_offset and pb[36] == 1 and
            std.mem.readInt(u32, pb[40..44], .little) == 2 and std.mem.readInt(u64, pb[48..56], .little) == params.boot_args_offset and
            std.mem.readInt(u32, pb[0..4], .little) == 0 and std.mem.readInt(u32, pb[4..8], .little) == 0;
        if (!raw_ok or params.rm_desc_target != 1 or params.rm_target != 2 or params.is_gsp_rm_boot != 1 or params.rm_desc_size != 256) {
            m.violate("boot parameters of the wrong kind");
            return false;
        }
        const mb = m.dmaAt(params.rm_desc_offset, 256) orelse return false;
        m.wire.wpr_meta = mb[0..256].*;
        var meta: gsp.WprMeta = undefined;
        @memcpy(std.mem.asBytes(&meta), mb);
        if (meta.magic != gsp.WPR_META_MAGIC or meta.revision != 1) m.violate("WPR metadata without its magic");
        if (meta.non_wpr_heap_size != 0x22_0000 or meta.frts_size != 0x10_0000 or meta.pmu_reserved_size != 0x182_0000) m.violate("WPR sizes wrong");
        m.radix3_ok = m.checkRadix3(meta.sysmem_addr_of_radix3_elf, meta.size_of_radix3_elf);
        m.libos_ok = m.checkLibos(params.boot_args_offset);
        if (m.dmaAt(meta.sysmem_addr_of_bootloader, meta.size_of_bootloader) == null) m.violate("the bootloader not in the card's memory");
        if (m.dmaAt(meta.sysmem_addr_of_signature, meta.size_of_signature) == null) m.violate("the signature not in the card's memory");
        return true;
    }

    /// Every page of the image found through the table, in order and
    /// contiguous in the driver's memory.
    fn checkRadix3(m: *Model, lvl0: u64, size: u64) bool {
        const l1 = m.read64(lvl0) orelse return false;
        const npages = (size + 4095) / 4096;
        var first: u64 = 0;
        var i: u64 = 0;
        while (i < npages) : (i += 1) {
            const l2 = m.read64(l1 + (i / 512) * 8) orelse return false;
            const page = m.read64(l2 + (i % 512) * 8) orelse return false;
            if (i == 0) first = page;
            if (page != first + i * 4096) return false;
        }
        return m.dmaAt(first, @intCast(size)) != null;
    }

    fn checkLibos(m: *Model, args: u64) bool {
        const b = m.dmaAt(args, 4 * 32) orelse return false;
        m.wire.libos = b[0..128].*;
        var r: [4]gsp.LibosRegion = undefined;
        @memcpy(std.mem.asBytes(&r), b);
        const names = [_]u64{ gsp.id8("LOGINIT"), gsp.id8("LOGINTR"), gsp.id8("LOGRM"), gsp.id8("RMARGS") };
        for (r, names) |e, n| {
            if (e.id8 != n or e.kind != 1 or e.loc != 1 or m.dmaAt(e.pa, @intCast(e.size)) == null) return false;
        }
        // GSP-RM's arguments are a whole page to LibOS (`r535_gsp_rmargs_init`).
        if (r[3].size != gsp.PAGE) return false;
        const ab = m.dmaAt(r[3].pa, @sizeOf(gsp.RmArgs)) orelse return false;
        m.wire.rm_args = ab[0..72].*;
        var ra: gsp.RmArgs = undefined;
        @memcpy(std.mem.asBytes(&ra), ab);
        if (ra.page_table_entry_count != gsp.PTE_COUNT or ra.cmd_queue_offset != gsp.CMDQ_OFFSET or ra.stat_queue_offset != gsp.MSGQ_OFFSET) return false;
        // The rings' page table: page by page from the memory's start.
        for (0..gsp.PTE_COUNT) |i| {
            if (m.read64(ra.shared_mem_phys_addr + i * 8) != ra.shared_mem_phys_addr + i * 4096) return false;
        }
        m.shm = ra.shared_mem_phys_addr;
        return true;
    }

    // GSP-RM.

    fn running(m: *const Model) bool {
        if (m.riscv_at) |t| return m.now >= t and !m.unloaded;
        return false;
    }

    /// What happens without the driver: GSP-RM's start once its core runs.
    fn tick(m: *Model) void {
        if (m.running() and !m.init_done_sent and !m.gsp_mute) m.gspCommands();
        if (m.shm != 0 and m.backlog.items.len > 0) m.flush();
        if (m.disp) |dm| dm.tick();
    }

    fn shmBytes(m: *Model, off: usize, len: usize) []u8 {
        return m.dmaAt(m.shm + off, len).?;
    }

    fn gspCommands(m: *Model) void {
        if (!m.running() or m.gsp_mute or m.shm == 0) return;
        const w = std.mem.readInt(u32, m.shmBytes(gsp.CMDQ_OFFSET + 16, 4)[0..4], .little);
        while (m.cmd_r != w) {
            const first = m.shmBytes(gsp.CMDQ_OFFSET + gsp.PAGE + m.cmd_r * gsp.PAGE, gsp.PAGE);
            var el: gsp.Element = undefined;
            @memcpy(std.mem.asBytes(&el), first[0..48]);
            var rpc: gsp.RpcHeader = undefined;
            @memcpy(std.mem.asBytes(&rpc), first[48..80]);
            if (m.wire.elements == 0) m.wire.first_element = first[0..80].*;
            m.wire.elements += 1;
            var buf: [gsp.MAX_ELEMENT]u8 = undefined;
            var r = m.cmd_r;
            for (0..el.elem_count) |i| {
                @memcpy(buf[i * gsp.PAGE ..][0..gsp.PAGE], m.shmBytes(gsp.CMDQ_OFFSET + gsp.PAGE + r * gsp.PAGE, gsp.PAGE));
                r = (r + 1) % gsp.QUEUE_ENTRIES;
            }
            if (gsp.checksum(buf[0 .. 48 + rpc.length]) != 0) m.violate("a command whose checksum is wrong");
            if (rpc.signature != gsp.RPC_SIGNATURE or rpc.header_version != gsp.RPC_HEADER_VERSION) m.violate("a command without its signature");
            m.cmd_r = r;
            std.mem.writeInt(u32, m.shmBytes(gsp.MSGQ_OFFSET + gsp.RX_HDR_OFF, 4)[0..4], r, .little);
            m.commands.append(m.gpa, rpc.function) catch {};
            m.command(rpc, buf[80 .. 48 + rpc.length]);
        }
        if (!m.init_done_sent and m.commands.items.len >= 2) {
            if (m.commands.items[0] != gsp.FN_GSP_SET_SYSTEM_INFO or m.commands.items[1] != gsp.FN_SET_REGISTRY) m.violate("the first commands not the system's and the registry");
            for (0..m.gsp_noise) |_| m.post(gsp.EVENT_UCODE_LIBOS_PRINT, 0, 0, "print");
            if (m.gsp_sequencer) m.post(gsp.EVENT_GSP_RUN_CPU_SEQUENCER, 0, 0, "seq") else m.post(gsp.EVENT_GSP_INIT_DONE, 0, 0, "");
            m.init_done_sent = true;
        }
    }

    fn command(m: *Model, rpc: gsp.RpcHeader, payload: []const u8) void {
        switch (rpc.function) {
            gsp.FN_GSP_SET_SYSTEM_INFO => {
                if (payload.len != @sizeOf(gsp.SystemInfo) or rpc.sequence != 0) m.violate("system info of the wrong size");
                if (payload.len == 928) m.wire.system_info = payload[0..928].*;
            },
            gsp.FN_SET_REGISTRY => if (std.mem.readInt(u32, payload[0..4], .little) != payload.len) m.violate("a registry of the wrong size"),
            gsp.FN_GET_GSP_STATIC_INFO => {
                var info = std.mem.zeroes(gsp.StaticInfo);
                const name = "NVIDIA GeForce RTX 5070 Ti";
                @memcpy(info.gpu_name[0..name.len], name);
                m.vram.fill(&info, @as(u64, m.fb_mb) << 20);
                info.h_internal_client = m.internal[0];
                info.h_internal_device = m.internal[1];
                info.h_internal_subdevice = m.internal[2];
                m.post(gsp.FN_GET_GSP_STATIC_INFO, if (m.gsp_refuse_static) 1 else 0, rpc.sequence, std.mem.asBytes(&info));
            },
            gsp.FN_UNLOADING_GUEST_DRIVER => {
                m.post(gsp.FN_UNLOADING_GUEST_DRIVER, 0, rpc.sequence, payload);
                m.unloaded = true;
                m.riscv_at = null;
            },
            else => if (!m.rm.command(m, rpc, payload)) m.violate("a command GSP-RM was not to get"),
        }
    }

    /// A message into GSP-RM's ring.
    /// A message into GSP-RM's ring, in continuation records past one
    /// element as GSP-RM sends a large answer.
    pub fn post(m: *Model, function: u32, result: u32, sequence: u32, payload: []const u8) void {
        var at: usize = 0;
        var first = true;
        while (first or at < payload.len) {
            const n = @min(payload.len - at, gsp.MAX_PAYLOAD);
            m.backlog.append(m.gpa, .{
                .function = if (first) function else gsp.FN_CONTINUATION_RECORD,
                .result = result,
                .sequence = sequence,
                .payload = m.gpa.dupe(u8, payload[at..][0..n]) catch unreachable,
            }) catch unreachable;
            at += n;
            first = false;
        }
        m.flush();
    }

    /// The messages waiting for room in the ring, posted as far as it has
    /// room (GSP-RM waits for the driver to read).
    fn flush(m: *Model) void {
        while (m.backlog.items.len > 0) {
            const b = m.backlog.items[0];
            if (!m.postOne(b.function, b.result, b.sequence, b.payload)) return;
            m.gpa.free(b.payload);
            _ = m.backlog.orderedRemove(0);
        }
    }

    fn postOne(m: *Model, function: u32, result: u32, sequence: u32, payload: []const u8) bool {
        const rpc_len = 32 + payload.len;
        const len = gsp.alignUp(48 + rpc_len, gsp.PAGE);
        var buf: [gsp.MAX_ELEMENT]u8 = @splat(0);
        var rpc: gsp.RpcHeader = .{ .length = @intCast(rpc_len), .function = function, .rpc_result = result, .sequence = sequence };
        if (m.gsp_bad_length) |n| {
            rpc.length = n;
            m.gsp_bad_length = null;
        }
        // No room: it waits.
        const rd = std.mem.readInt(u32, m.shmBytes(gsp.CMDQ_OFFSET + gsp.RX_HDR_OFF, 4)[0..4], .little) % gsp.QUEUE_ENTRIES;
        if ((rd + gsp.QUEUE_ENTRIES - m.msg_w - 1) % gsp.QUEUE_ENTRIES < len / gsp.PAGE) return false;
        var el: gsp.Element = .{ .elem_count = @intCast(len / gsp.PAGE) };
        @memcpy(buf[48..80], std.mem.asBytes(&rpc));
        @memcpy(buf[80..][0..payload.len], payload);
        @memcpy(buf[0..48], std.mem.asBytes(&el));
        el.checksum = gsp.checksum(buf[0 .. 48 + rpc_len]);
        if (m.gsp_bad_checksum) el.checksum ^= 1;
        @memcpy(buf[0..48], std.mem.asBytes(&el));
        for (0..len / gsp.PAGE) |i| {
            @memcpy(m.shmBytes(gsp.MSGQ_OFFSET + gsp.PAGE + m.msg_w * gsp.PAGE, gsp.PAGE), buf[i * gsp.PAGE ..][0..gsp.PAGE]);
            m.msg_w = (m.msg_w + 1) % gsp.QUEUE_ENTRIES;
        }
        std.mem.writeInt(u32, m.shmBytes(gsp.MSGQ_OFFSET + 16, 4)[0..4], m.msg_w, .little);
        return true;
    }
};
