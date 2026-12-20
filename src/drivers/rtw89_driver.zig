//! The RTL8922AE brought up to a running firmware, in Linux's `rtw89`
//! order (`rtw89_chip_info_setup` at probe, then `rtw89_core_start`'s
//! `rtw89_mac_preinit` and `rtw89_mac_partial_init`): the chip's version,
//! a power on with the efuse's reads, the firmware file read, the efuse's
//! map, a power off; then the power on again, the DMAC and the PCIe side
//! made ready, and the WLAN CPU's and the BB MCU's firmware downloaded
//! over the H2C channel until the firmware says it runs.
//!
//! Generic over the bus (`rtw89_io.zig`): the driver program's MMIO, or
//! the host tests' model of the card. What comes after the firmware's
//! start (the MAC's own init, the station layer, scanning) is not here
//! yet.

const std = @import("std");
pub const regs = @import("rtw89_regs.zig");
pub const io_mod = @import("rtw89_io.zig");
pub const efuse = @import("rtw89_efuse.zig");
pub const fw = @import("rtw89_fw.zig");
pub const mac = @import("rtw89_mac.zig");
pub const pci = @import("rtw89_pci.zig");

pub const Error = mac.Error || efuse.Error || fw.Error || pci.Error;

/// The memory the driver needs, given by its caller: the DMA regions of
/// `rtw89_pci.zig` and room for the efuse's physical map.
pub const Memory = struct {
    rings: pci.Region,
    rx_bufs: pci.Region,
    h2c: pci.Region,
    efuse_map: []u8,
};

/// What the bring-up found, for the log and for what comes after.
pub const Report = struct {
    chip: mac.ChipVersion = undefined,
    /// The chip version the efuse gives (null: none written).
    ecv: ?u8 = null,
    thermal_k: ?i16 = null,
    secure: efuse.Secure = .{},
    /// The card loaded its efuse at power-up.
    autoload: bool = false,
    rf: efuse.Rf = undefined,
    mac_addr: [6]u8 = @splat(0),
    fw_version: fw.Version = undefined,
    /// Download attempts made (at most `DOWNLOAD_TRIES`).
    download_tries: u8 = 0,
    leftovers: mac.BootLeftovers = .{ .halt_c2h = 0, .udm1 = 0, .udm2 = 0 },
};

pub const DOWNLOAD_TRIES = 5;
/// The H2C header packet's room: the base header of `fw.MAX_SECTIONS`.
const HDR_BUF_SIZE = fw.HDR_V1_SIZE + fw.MAX_SECTIONS * 16;
const H2C_TIMEOUT_US = 1_000_000;

pub fn Driver(comptime Bus: type) type {
    return struct {
        const Self = @This();
        pub const Io = io_mod.Io(Bus);

        io: Io,
        mem: Memory,
        rings: pci.Rings = undefined,
        report: Report = .{},
        h2c_seq: u8 = 0,
        powered: bool = false,

        pub fn init(bus: *Bus, mem: Memory) Self {
            return .{ .io = Io.init(bus), .mem = mem };
        }

        /// The whole bring-up, to the firmware's start. On an error the
        /// card is left powered off.
        pub fn bringUp(self: *Self, file: []const u8) Error!void {
            self.bringUpInner(file) catch |e| {
                if (self.powered) self.powerOff();
                return e;
            };
            try self.guardClean();
        }

        fn bringUpInner(self: *Self, file: []const u8) Error!void {
            const io = &self.io;
            self.report.chip = try mac.readChipVersion(io);
            const cv = self.report.chip.cv;
            try self.powerOn(true);

            // The firmware file, for this chip and its efuse's key choice.
            const normal = try fw.find(file, fw.TYPE_NORMAL, cv);
            self.report.fw_version = try fw.version(normal);
            const elements = try fw.summarize(file, cv);
            if (elements.missing() != 0) return error.MissingElement;
            const bbmcu = elements.bbmcu0 orelse return error.MissingElement;
            const normal_info = try fw.parse(normal, self.report.secure);
            const bbmcu_info = try fw.parse(bbmcu, self.report.secure);

            try self.readEfuseMap();
            self.powerOff();
            try self.guardClean();

            // `rtw89_core_start`: on again, and to the firmware.
            try self.powerOn(false);
            mac.macFuncEnable(io);
            mac.hciDmaEnable(io);
            mac.bbPreinit(io);
            try mac.dmacPreInit(io);
            self.rings = try pci.Rings.init(self.mem.rings, self.mem.rx_bufs, self.mem.h2c);
            try pci.preInit(io, &self.rings, .{ .cv = cv });
            mac.fwdlPreconfig(io);
            try self.guardClean();

            var last: Error = error.Timeout;
            var tries: u8 = 0;
            while (tries < DOWNLOAD_TRIES) {
                tries += 1;
                self.report.download_tries = tries;
                self.download(normal, &normal_info, bbmcu, &bbmcu_info) catch |e| {
                    if (e == error.EfuseGuard) return e;
                    last = e;
                    continue;
                };
                return;
            }
            return last;
        }

        /// Stop at the first refused write: the driver has a bug there,
        /// and goes no further.
        fn guardClean(self: *Self) Error!void {
            if (self.io.refused != 0) return error.EfuseGuard;
        }

        /// A power on (`rtw89_mac_pwr_on`): if the first fails, off and on
        /// once more. `probe`: the efuse's chip version, key choice and
        /// thermal calibration read on the way.
        pub fn powerOn(self: *Self, probe: bool) Error!void {
            self.powerSwitchOn(probe) catch {
                self.powerOff();
                try self.powerSwitchOn(probe);
            };
        }

        fn powerSwitchOn(self: *Self, probe: bool) Error!void {
            const io = &self.io;
            const cv = self.report.chip.cv;
            try mac.resetPowerState(io);
            try mac.powerOnFunc(io, cv);
            self.powered = true;
            if (probe) {
                const aphy = cv != regs.CHIP_CAV;
                var w: [4]u8 = undefined;
                try efuse.dump(io, regs.EFUSE_FV_OFFSET & ~@as(u32, 3), &w, aphy);
                self.report.ecv = efuse.chipVersion(w);
                try efuse.dump(io, regs.EFUSE_SEC_START, &w, aphy);
                self.report.secure = efuse.secure(w);
                try efuse.dump(io, regs.EFUSE_THERMAL_K_OFFSET, &w, aphy);
                self.report.thermal_k = efuse.thermalK(w);
            }
            mac.afterPowerOn(io);
        }

        /// A power off (`rtw89_mac_pwr_off`): a failing step is only
        /// logged by Linux; the rest still runs.
        pub fn powerOff(self: *Self) void {
            mac.powerOffFunc(&self.io) catch {};
            mac.afterPowerOff(&self.io);
            self.powered = false;
        }

        /// The efuse's physical map, its RF block and what the card
        /// loaded from it (`rtw89_parse_efuse_map_be`, `rtw8922a_read_efuse`).
        fn readEfuseMap(self: *Self) Error!void {
            const io = &self.io;
            const phy = self.mem.efuse_map;
            if (phy.len < regs.EFUSE_PHYSICAL_SIZE + efuse.BLOCK_RF.size) return error.BadMap;
            const map = phy[0..regs.EFUSE_PHYSICAL_SIZE];
            try efuse.dump(io, 0, map, self.report.chip.cv != regs.CHIP_CAV);
            self.report.autoload = io.r8(regs.SYS_WL_EFUSE_CTRL) & regs.AUTOLOAD_SUS != 0;
            const rf_block = phy[regs.EFUSE_PHYSICAL_SIZE..][0..efuse.BLOCK_RF.size];
            try efuse.logical(map, efuse.BLOCK_RF, rf_block);
            self.report.rf = efuse.rf(rf_block);
            var i: u32 = 0;
            while (i < 3) : (i += 1) {
                const v = io.r16(regs.EFUSE_MAC_ADDR_PCIE + 2 * i);
                self.report.mac_addr[2 * i] = @truncate(v);
                self.report.mac_addr[2 * i + 1] = @truncate(v >> 8);
            }
        }

        /// One download (`__rtw89_fw_download`): the CPU held and started
        /// in download mode, the normal firmware, the BB MCU's, and the
        /// wait for the firmware's start.
        fn download(self: *Self, normal: []const u8, normal_info: *const fw.Info, bbmcu: []const u8, bbmcu_info: *const fw.Info) Error!void {
            const io = &self.io;
            mac.disableCpu(io);
            self.report.leftovers = mac.enableWcpu(io, self.report.chip.cv);
            try self.downloadSuit(normal, normal_info, true);
            try self.downloadSuit(bbmcu, bbmcu_info, false);
            self.h2c_seq = 0;
            io.delayUs(5000);
            try mac.checkReady(io, .freertos_done);
        }

        /// One firmware (`rtw89_fw_download_suit`): its header by an H2C
        /// command, then its sections as download packets.
        fn downloadSuit(self: *Self, image: []const u8, info: *const fw.Info, normal: bool) Error!void {
            const io = &self.io;
            if (normal) io.w32(regs.SECURE_BOOT_MALLOC_INFO, 0x2024_8000);
            try mac.waitPathReady(io, true);

            var hdr: [HDR_BUF_SIZE]u8 = undefined;
            if (info.hdr_len - info.dynamic_hdr_len > hdr.len) return error.TooLarge;
            const len = try fw.downloadHeader(image, info, &hdr);
            const h2c = fw.h2cHeader(fw.H2C_CAT_MAC, fw.H2C_CL_MAC_FWDL, fw.H2C_FUNC_MAC_FWHDR_DL, self.h2c_seq, @intCast(len), false, false);
            try self.rings.sendH2c(io, &h2c, hdr[0..len], false, H2C_TIMEOUT_US);
            try mac.waitPathReady(io, false);
            io.w32(regs.HALT_H2C_CTRL, 0);
            io.w32(regs.HALT_C2H_CTRL, 0);

            var buf: [pci.H2C_SLOT_SIZE - pci.H2C_DESC_SIZE]u8 = undefined;
            if (info.part_size > buf.len) return error.TooLarge;
            for (info.sections[0..info.n_sections]) |*s| {
                var parts: fw.Parts = .{ .section = s, .part_size = info.part_size };
                while (parts.next(&buf)) |p| try self.rings.sendH2c(io, &.{}, p, true, H2C_TIMEOUT_US);
            }
            try mac.checkReady(io, if (normal) .wcpu_fwdl_done else .bb0_fwdl_done);
        }
    };
}
