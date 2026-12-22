//! The RTL8922AE brought up to a running firmware, in Linux's `rtw89`
//! order (`rtw89_chip_info_setup` at probe, then `rtw89_core_start`'s
//! `rtw89_mac_preinit` and `rtw89_mac_partial_init`): the chip's version,
//! a power on with the efuse's reads, the firmware file read, the efuse's
//! map, a power off; then the power on again, the DMAC and the PCIe side
//! made ready, and the WLAN CPU's and the BB MCU's firmware downloaded
//! over the H2C channel until the firmware says it runs.
//!
//! Generic over the bus (`rtw89_io.zig`): the driver program's MMIO, or
//! the host tests' model of the card. After the firmware's start
//! (`start`): the MAC's own init and the PCIe side's after it, then the
//! RX queue read as the card fills it (frames, the firmware's C2H
//! messages) and scans run by the firmware; the second band as Linux
//! enables it on this chip; the baseband and RF made ready, a channel set
//! and its calibrations (`rtw89_radio.zig`); the station on the firmware
//! with its CAM entries, its port and tables, and the card's interrupts;
//! frames sent and their release reports, the station's joining as the
//! kernel's station layer says, and the firmware's halt. The security
//! CAM's keys are there but not used: the kernel's station layer
//! encrypts.

const std = @import("std");
pub const regs = @import("rtw89_regs.zig");
pub const io_mod = @import("rtw89_io.zig");
pub const efuse = @import("rtw89_efuse.zig");
pub const fw = @import("rtw89_fw.zig");
pub const mac = @import("rtw89_mac.zig");
pub const pci = @import("rtw89_pci.zig");
pub const mac_init = @import("rtw89_init.zig");
pub const rx = @import("rtw89_rx.zig");
pub const scan = @import("rtw89_scan.zig");
pub const regs_mac = @import("rtw89_regs_mac.zig");
pub const dbcc = @import("rtw89_dbcc.zig");
pub const role = @import("rtw89_role.zig");
pub const cam = @import("rtw89_cam.zig");
pub const intr = @import("rtw89_intr.zig");
pub const port = @import("rtw89_port.zig");
pub const tx = @import("rtw89_tx.zig");
pub const join = @import("rtw89_join.zig");
pub const ser = @import("rtw89_ser.zig");
pub const rxdata = @import("rtw89_rxdata.zig");
pub const radio = @import("rtw89_radio.zig");
pub const assoc = @import("rtw89_assoc.zig");
pub const hold = @import("rtw89_hold.zig");

/// The steps of the bring-up, in order: what the driver was at when it
/// stopped is the first thing a failure on the card needs known.
pub const Stage = enum {
    /// The chip's version registers.
    chip,
    /// The first power on, with the efuse's version, key choice and
    /// thermal value.
    power_on,
    /// The firmware file's headers.
    fw_file,
    /// The efuse's physical map.
    efuse_map,
    /// Off and on again.
    power_cycle,
    /// The MAC's functions, the host DMA, the DMAC's first part.
    dmac_pre,
    /// The PCIe side before the download, the rings given to the card.
    pci_pre,
    /// The WLAN CPU's firmware, the BB MCU's, the firmware's start.
    fwdl_wcpu,
    fwdl_bbmcu,
    fw_ready,
    /// The MAC's own init, with the firmware.
    mac_init,
    /// The PCIe side after it.
    pci_post,
    /// The baseband, the RF and the first calibrations.
    radio_init,
    /// The station on the firmware.
    station,
    /// Serving.
    running,
};

/// What the driver tells whoever watches it (`Driver.tracer`): a stage
/// entered, a command sent, a message of the firmware's taken, an error
/// of the firmware's and how its recovery ended.
pub const Trace = union(enum) {
    stage: Stage,
    h2c: struct { cat: u8, class: u8, func: u8, len: u16 },
    c2h: struct { cat: u8, class: u8, func: u8, len: u16 },
    ser: struct { err: u32, outcome: ?ser.Outcome },
};

pub const Error = mac_init.Error || efuse.Error || fw.Error || pci.Error || cam.Error || tx.Error || error{
    /// The firmware did not answer a command in time, or refused it.
    NoAnswer,
    /// This firmware's scan commands have a layout the driver lacks.
    ScanUnsupported,
    /// A scan asked for while one runs, or with nothing to scan.
    ScanBusy,
    /// The bring-up was asked to end before it was done.
    Stopped,
};

/// The memory the driver needs, given by its caller: the DMA regions of
/// `rtw89_pci.zig` and room for the efuse's physical map.
pub const Memory = struct {
    rings: pci.Region,
    rx_bufs: pci.Region,
    h2c: pci.Region,
    efuse_map: []u8,
    /// The frames sent and their WD pages (`tx.SIZE`); none: nothing sent.
    tx_bufs: ?pci.Region = null,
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
    /// What the MAC's init found.
    init: mac_init.Report = .{},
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
        /// The firmware's scan layouts (null: none known for it).
        features: ?scan.Features = null,
        /// The last answer heard to a command.
        answer: ?Answer = null,
        stats: Stats = .{},
        /// The frequency frames are heard on: a scan's channel, else the
        /// one set (none yet: 0).
        freq: u32 = 0,
        home_freq: u32 = 0,
        scanning: bool = false,
        scan_aborting: bool = false,
        scan_end: bool = false,
        waiting: bool = false,
        scan_state: ScanState = .{},
        /// The station's layouts for this firmware, the station itself,
        /// and the security CAM's entries.
        role_features: role.Features = .{ .addr_cam_v0 = true, .macid_pause_sleep = true },
        link: role.Link = .{},
        cams: cam.State = .{},
        /// The interrupts let through; whether they are on.
        irq_mask: intr.Mask = intr.DEFAULT,
        irq_on: bool = false,
        /// Frames in flight, what joining did, and the firmware's halt that
        /// stops the card (null while it runs).
        txq: tx.Tx = .{},
        stats_join: join.Stats = .{},
        halt: ?ser.Halt = null,
        /// The baseband and RF (`rtw89_radio.zig`); its `phy.cfg` holds
        /// Linux's `dbcc_en` and `mlo_dbcc_mode`, the second band on as
        /// the MAC's init leaves it on this chip.
        radio: radio.Radio = .{},
        /// The stage of the bring-up entered last, and who is told of
        /// stages, commands and messages (null: no one).
        stage: Stage = .chip,
        tracer: ?*const fn (Trace) void = null,
        /// The packets given to the firmware (`H2C_FUNC_PACKET_OFLD`), a
        /// bit per id in use (`rtwdev->pkt_offload`): a scan's probes and
        /// the association's three.
        pkt_ids: u64 = 0,
        general_pkts: [3]u8 = @splat(assoc.PKT_UND),
        /// What of the association is kept, and what was told of it.
        bss: join.Bss = .{},
        stats_assoc: assoc.Stats = .{},
        /// The receive filter outside a scan (`hal.rx_fltr`).
        rx_fltr: u32 = regs_mac.DEFAULT_BE_RX_FLTR,
        /// The frames' outcomes told to the kernel so far.
        /// Bytes handed to the card since the last track.
        tx_bytes: u64 = 0,
        told_done: u32 = 0,
        told_failed: u32 = 0,
        /// A received frame waiting for its PPDU's status (`rtw89_hold.zig`).
        hold: hold.Hold = .{},
        /// Linux's `ser->prehandle_l1` (`ser.recoverL1`): once set, set
        /// for as long as the driver runs.
        prehandle_l1: bool = false,
        /// A recovery with the firmware is under way (it is not begun
        /// again from inside itself).
        recovering: bool = false,
        /// How far the firmware was told of the station's network
        /// (`rtw89_join.zig`).
        link_state: join.State = .{},
        /// The bring-up is to end where it is (`start`'s caller sets it,
        /// from a signal's handler too): looked at between its stages.
        stop_asked: ?*const bool = null,

        pub fn init(bus: *Bus, mem: Memory) Self {
            return .{ .io = Io.init(bus), .mem = mem, .txq = tx.Tx.init(mem.tx_bufs) };
        }

        /// The whole bring-up, to the firmware's start. On an error the
        /// card is left powered off.
        pub fn bringUp(self: *Self, file: []const u8) Error!void {
            self.bringUpInner(file) catch |e| {
                if (self.powered) self.powerDown(e);
                return e;
            };
            try self.guardClean();
        }

        /// A stage entered.
        pub fn enter(self: *Self, s: Stage) void {
            self.stage = s;
            if (self.tracer) |t| t(.{ .stage = s });
        }

        /// A stage of the bring-up entered, unless its end was asked for
        /// meanwhile: then it stops here (the caller powers the card
        /// off, as for any error of a stage).
        fn enterStage(self: *Self, s: Stage) Error!void {
            if (self.stopAsked()) return error.Stopped;
            self.enter(s);
        }

        fn bringUpInner(self: *Self, file: []const u8) Error!void {
            const io = &self.io;
            try self.enterStage(.chip);
            self.report.chip = try mac.readChipVersion(io);
            const cv = self.report.chip.cv;
            try self.enterStage(.power_on);
            try self.powerOn(true);

            // The firmware file, for this chip and its efuse's key choice.
            try self.enterStage(.fw_file);
            const normal = try fw.find(file, fw.TYPE_NORMAL, cv);
            self.report.fw_version = try fw.version(normal);
            const elements = try fw.summarize(file, cv);
            if (elements.missing() != 0) return error.MissingElement;
            const bbmcu = elements.bbmcu0 orelse return error.MissingElement;
            const normal_info = try fw.parse(normal, self.report.secure);
            const bbmcu_info = try fw.parse(bbmcu, self.report.secure);

            try self.enterStage(.efuse_map);
            try self.readEfuseMap();
            try radio.readPhycap(self);
            try self.enterStage(.power_cycle);
            self.powerOff();
            try self.guardClean();

            // `rtw89_core_start`: on again, and to the firmware.
            try self.powerOn(false);
            try self.enterStage(.dmac_pre);
            mac.macFuncEnable(io);
            mac.hciDmaEnable(io);
            mac.bbPreinit(io);
            try mac.dmacPreInit(io);
            try self.enterStage(.pci_pre);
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
                    if (e == error.EfuseGuard or e == error.Stopped) return e;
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
            try self.enterStage(.fwdl_wcpu);
            try self.downloadSuit(normal, normal_info, true);
            try self.enterStage(.fwdl_bbmcu);
            try self.downloadSuit(bbmcu, bbmcu_info, false);
            self.h2c_seq = 0;
            io.delayUs(5000);
            try self.enterStage(.fw_ready);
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

        // After the firmware's start.

        /// The bring-up and then the MAC's own init and the PCIe side's
        /// after it (`rtw89_mac_init` past its partial init,
        /// `rtw89_pci_ops_mac_post_init_be`). On an error the card is left
        /// powered off.
        pub fn start(self: *Self, file: []const u8) Error!void {
            try self.bringUp(file);
            self.afterFirmware() catch |e| {
                self.powerDown(e);
                return e;
            };
            var none: NoSink = .{};
            self.enterStage(.radio_init) catch |e| {
                self.powerDown(e);
                return e;
            };
            radio.init(self, file, &none) catch |e| {
                self.powerDown(e);
                return e;
            };
            // (Asked to stop during the radio's calibrations.)
            if (self.stopAsked()) {
                self.powerDown(error.Stopped);
                return error.Stopped;
            }
            try self.guardClean();
        }

        fn stopAsked(self: *const Self) bool {
            const p = self.stop_asked orelse return false;
            return @atomicLoad(bool, p, .acquire);
        }

        /// The card left off after a bring-up that did not end. One that
        /// was asked to stop lets the host interface go first, as `stop`
        /// does (its DMA off), if the rings were given to the card.
        fn powerDown(self: *Self, e: Error) void {
            if (e == error.Stopped and self.powered and @backingInt(self.stage) >= @backingInt(Stage.pci_pre)) pci.deinit(&self.io);
            self.powerOff();
        }

        fn afterFirmware(self: *Self) Error!void {
            const io = &self.io;
            self.role_features = role.features(self.report.fw_version);
            try self.enterStage(.mac_init);
            self.report.init = try mac_init.macInit(io, self.report.chip.cv, self);
            self.radio.phy.cfg = .{ .dbcc_en = true, .mlo_dbcc_mode = .m1_plus_1_1rf };
            try self.enterStage(.pci_post);
            try pci.postInit(io);
            self.features = scan.features(self.report.fw_version);
        }

        /// The firmware told the second band is on or off
        /// (`rtw89_fw_h2c_notify_dbcc`).
        pub fn notifyDbcc(self: *Self, en: bool) Error!void {
            const b = dbcc.notifyBody(en);
            try self.sendH2c(dbcc.H2C_CL_MAC_MEDIA_RPT, dbcc.H2C_FUNC_NOTIFY_DBCC, &b, false, true);
        }

        /// One H2C command to the firmware (`rtw89_h2c_pkt_set_hdr`,
        /// `rtw89_h2c_tx`), asking for its done acknowledgement.
        pub fn sendCmd(self: *Self, class: u32, func: u32, body: []const u8) Error!void {
            try self.sendH2c(class, func, body, true, true);
        }

        /// One H2C command with the acknowledgements Linux asks for it:
        /// its receipt (`rack`), its end (`dack`).
        pub fn sendH2c(self: *Self, class: u32, func: u32, body: []const u8, rack: bool, dack: bool) Error!void {
            const h = fw.h2cHeader(fw.H2C_CAT_MAC, class, func, self.h2c_seq, @intCast(body.len), rack, dack);
            self.h2c_seq +%= 1;
            if (self.tracer) |t| t(.{ .h2c = .{ .cat = fw.H2C_CAT_MAC, .class = @truncate(class), .func = @truncate(func), .len = @intCast(body.len) } });
            try self.rings.sendH2c(&self.io, &h, body, false, H2C_TIMEOUT_US);
            self.stats.h2c += 1;
        }

        // The station on the firmware and its keys (`rtw89_role.zig`,
        // `rtw89_cam.zig`).

        /// The station made with address `addr` (`rtw89_mac_vif_init`),
        /// with the channel access parameters mac80211 sets when it
        /// opens a station's interface (those of 802.11b at 2.4 GHz: no
        /// BSS is known yet), and its PHYs' paths let go
        /// (`__rtw89_ops_set_vif_links`).
        pub fn addStation(self: *Self, addr: [6]u8) Error!void {
            self.enter(.station);
            try role.add(self, &self.link, addr);
            try join.sendEdca(self, &self.link, assoc.legacyParams(true, 0), false, true);
            var none: NoSink = .{};
            self.trxProtectPhy(self.link.phy, true, &none);
        }

        /// A PHY's transmit and receive paths let go or held
        /// (`rtw89_fw_h2c_trx_protect`); the firmware's answer is waited
        /// for, and its absence only counted, as Linux only notes it.
        fn trxProtectPhy(self: *Self, phy_idx: u8, enable: bool, sink: anytype) void {
            var b: [assoc.TRX_PROTECT_LEN]u8 = undefined;
            self.sendH2c(assoc.H2C_CL_MAC_FW_OFLD, assoc.H2C_FUNC_TRX_PROTECT, assoc.trxProtectBody(&b, phy_idx, enable), false, true) catch return;
            self.stats_assoc.trx_protect += 1;
            self.waitAnswer(assoc.H2C_FUNC_TRX_PROTECT, 0, sink) catch {
                self.stats_assoc.trx_protect_unanswered += 1;
            };
        }

        /// `rtw89_fw_h2c_init_trx_protect`: each PHY's paths let go if it
        /// is in use (`rtw89_get_active_phy_bitmap`), else held.
        pub fn trxProtect(self: *Self, sink: anytype) void {
            const active: u8 = if (!self.radio.phy.cfg.dbcc_en) 1 else switch (self.radio.phy.cfg.mlo_dbcc_mode) {
                .m0_plus_2_1rf, .m0_plus_2_2rf => 2,
                .m1_plus_1_1rf, .m1_plus_1_2rf, .m2_plus_2_2rf, .dbcc_legacy => 3,
                else => 1,
            };
            for (0..2) |i| self.trxProtectPhy(@intCast(i), active >> @intCast(i) & 1 != 0, sink);
        }

        /// The signal of the access point's frames as the rate adaptation
        /// takes it: the running mean, in half dB above -110 dBm (0:
        /// nothing heard).
        pub fn rssiRaw(self: *const Self) u8 {
            return @intCast(@min(self.radio.signal.avg_internal >> 10, 255));
        }

        /// The association began or ended, for what follows it on the
        /// radio's side.
        pub fn linkChanged(self: *Self, associated: bool) void {
            if (!associated) self.radio.signal.avg_internal = 0;
            radio.linkChanged(self, associated);
        }

        /// The station's link takes a channel for a BSS, or lets it go
        /// (mac80211's channel context given to the link and taken
        /// back, `rtw89_entity_recalc_mlo_dbcc_mode`): with it both RF
        /// paths are the first baseband's, without it each baseband has
        /// one. Taken, the BSS's channel set next writes it; let go, the
        /// channel there is is set again with it, unless a scan has the
        /// radio (its end sets the channel).
        pub fn linkChannel(self: *Self, taken: bool, sink: anytype) void {
            const mode = radio.linkMode(taken);
            if (mode == self.radio.phy.cfg.mlo_dbcc_mode) return;
            if (taken or self.scanning or self.halt != null) {
                self.radio.phy.cfg.mlo_dbcc_mode = mode;
            } else radio.setMloMode(self, mode, sink);
        }

        /// A BSS's channel is set and calibrated, its frames come next
        /// (`rtw89_core_sta_link_add`'s `rtw89_phy_dig_suspend`).
        pub fn stationAdded(self: *Self) void {
            radio.stationAdded(self);
        }

        /// What Linux does every two seconds while it runs
        /// (`rtw89_track_work`), not while a scan has the radio: the
        /// rates of the firmware's rate adaptation told again with the
        /// signal as it is now (`rtw89_phy_ra_update`).
        pub fn track(self: *Self, sink: anytype) void {
            if (self.scanning or self.halt != null) return;
            self.stats.tracks += 1;
            const associated = self.link.net_type == role.NET_TYPE_INFRA;
            // (`stats.tx_throughput`: what was sent since the last time,
            // in Mbit/s over the two seconds between.)
            const mbps: u32 = @intCast(@min(self.tx_bytes * 8 / 2_000_000, std.math.maxInt(u32)));
            self.tx_bytes = 0;
            radio.track(self, sink, .{
                .assoc = associated,
                .rssi_avg_raw = if (associated and self.radio.signal.avg_internal != 0) self.radio.signal.avgRaw() else null,
                .tx_throughput_mbps = mbps,
            });
            if (!associated) return;
            join.sendRa(self, assoc.raUpdate(self.link.mac_id, self.bss.rates, self.bss.band_2g, self.rssiRaw())) catch {};
        }

        /// How long until the frequency offset's own step is due
        /// (`rtw89_phy_cfo_track_work`'s timer, while much is sent), in
        /// ms; null: it is not running. `trackFast` is that step.
        pub fn fastTrackMs(self: *const Self) ?u16 {
            if (self.scanning or self.halt != null) return null;
            return radio.cfoTimerMs(&self.radio);
        }
        pub fn trackFast(self: *Self) void {
            if (self.scanning or self.halt != null) return;
            radio.cfoTrackWork(self);
        }

        /// How the frames sent went since this was last asked: those the
        /// peer acknowledged, those given up. Null: nothing new.
        pub fn txStatus(self: *Self) ?struct { acked: u32, failed: u32 } {
            const t = &self.txq.stats;
            const failed_now = t.retry_limit +% t.life_time +% t.dropped;
            const acked = t.done -% self.told_done;
            const failed = failed_now -% self.told_failed;
            if (acked == 0 and failed == 0) return null;
            self.told_done = t.done;
            self.told_failed = failed_now;
            return .{ .acked = acked, .failed = failed };
        }

        /// The card stopped in order (`rtw89_core_stop` after mac80211
        /// took the station and its interface away): an association
        /// ended, the station taken off the firmware, the frames in
        /// flight given a moment, the interrupts off, the host interface
        /// let go, the power off.
        pub fn stop(self: *Self, sink: anytype) void {
            if (!self.powered) return;
            if (self.scanning) self.scanAbort(sink);
            if (self.halt == null and self.powered) {
                join.apply(self, .{}, sink) catch {};
                if (self.link.cam_valid) role.remove(self, &self.link) catch {};
                // (`__pci_flush_txch`: what was handed over is sent.)
                const end = self.io.bus.nowUs() + 10_000;
                while (self.io.bus.nowUs() < end) {
                    _ = self.poll(sink);
                    var busy: u32 = 0;
                    for (tx.CHANNELS) |ch| busy += self.txq.inFlight(ch);
                    if (busy == 0) break;
                    self.io.delayUs(100);
                }
            }
            self.disableInterrupts();
            self.txq.dropAll();
            pci.deinit(&self.io);
            self.powerOff();
        }

        /// A key set on the card; the entry it took.
        pub fn setKey(self: *Self, k: cam.Key) Error!u8 {
            return cam.install(self, &self.cams, &self.link, k);
        }

        /// The key in entry `idx` taken off.
        pub fn delKey(self: *Self, idx: u8) Error!void {
            return cam.remove(self, &self.cams, &self.link, idx, true);
        }

        // Sending, joining and the firmware's halt (`rtw89_tx.zig`,
        // `rtw89_join.zig`, `rtw89_ser.zig`).

        /// A frame sent as it is, on the channel the radio is on.
        pub fn send(self: *Self, frame: []const u8) Error!void {
            const d = tx.descOf(frame, self.link.mac_id, self.link.band, self.home_freq) orelse return error.BadFrame;
            try self.txq.send(&self.rings, &self.io, frame, d);
            self.tx_bytes += frame.len;
        }

        /// The station's network as the kernel says it is; `sink` is
        /// `poll`'s, for what is heard while the channel is set.
        /// The card off before it served anything (asked to stop right
        /// after the bring-up): the host interface let go, the power off.
        pub fn powerOffEarly(self: *Self) void {
            if (!self.powered) return;
            pci.deinit(&self.io);
            self.powerOff();
        }

        pub fn setLink(self: *Self, want: join.LinkInfo, sink: anytype) Error!void {
            join.apply(self, want, sink) catch |e| {
                self.stats_join.failed += 1;
                return e;
            };
        }

        /// The frames kept for their PPDU's status that have waited
        /// `limit_us` go on (`rtw89_hold.zig`); when the next is due.
        pub fn flushHeld(self: *Self, limit_us: u64, sink: anytype) ?u64 {
            self.hold.flushDue(self.io.bus.nowUs(), limit_us, sink);
            return self.hold.dueAt(limit_us);
        }

        /// The card stopped after a halt: frames in flight dropped, its
        /// interrupts off, it powered off.
        pub fn stopAfterHalt(self: *Self) void {
            self.disableInterrupts();
            self.txq.dropAll();
            self.powerOff();
        }

        // The card's interrupts (`rtw89_intr.zig`).

        /// The interrupts on, as Linux's start turns them on
        /// (`rtw89_pci_ops_start`).
        pub fn enableInterrupts(self: *Self) void {
            self.irq_mask = intr.DEFAULT;
            intr.enable(&self.io, &self.irq_mask);
            self.irq_on = true;
        }

        pub fn disableInterrupts(self: *Self) void {
            intr.disable(&self.io);
            self.irq_on = false;
        }

        /// An interrupt taken: masked, its cause read and acknowledged
        /// (the firmware's halt and watchdog and a full RX ring counted),
        /// the queues' status cleared and the queues read (`poll`), and
        /// the masks set again (`rtw89_pci_interrupt_handler`,
        /// `rtw89_pci_interrupt_threadfn`, `rtw89_pci_napi_poll`). What
        /// `poll` took.
        pub fn serviceInterrupt(self: *Self, sink: anytype) u32 {
            const io = &self.io;
            intr.disable(io);
            const s = intr.recognize(io, &self.irq_mask);
            if (s.isrs0 & (intr.RDU_CH0 | intr.RDU_CH1) != 0) self.stats.rx_unavail += 1;
            const halted = s.halt_c2h & intr.HALT_C2H_INT != 0;
            const wdt = s.halt_c2h & intr.WDT_TIMEOUT_INT != 0;
            if (halted) self.stats.fw_halts += 1;
            if (wdt) self.stats.watchdogs += 1;
            _ = self.onHalt(halted, wdt);
            if (self.halt != null) return 0;
            intr.clearRpq(io);
            intr.clearRxq(io);
            const n = self.poll(sink);
            if (self.irq_on) intr.enable(io, &self.irq_mask);
            return n;
        }

        /// The firmware's halt or its watchdog acted on (their status
        /// read and acknowledged by the caller). Whether the commands
        /// in flight are lost with it: the card halted, or a recovery
        /// reset the rings.
        fn onHalt(self: *Self, halted: bool, wdt: bool) bool {
            const h = ser.onInterrupt(&self.io, halted, wdt) orelse return false;
            if (h.fatal()) {
                self.halt = self.halt orelse h;
                return true;
            }
            if (ser.startsL1(h.err)) {
                self.recoverL1(h.err);
                return true;
            }
            self.stats.fw_l0 += 1;
            return false;
        }

        /// The firmware's halt and watchdog looked at from inside a wait
        /// for it (a command's answer, a calibration's report), where
        /// the interrupt is not served: Linux's interrupt thread and its
        /// recovery run beside such a wait, here the wait itself looks.
        /// An error to recover from with the driver is recovered from
        /// then and there, not after the wait and each one behind it
        /// timed out. True: what is waited for will not come (the rings
        /// were reset, or the card halted); the caller gives up, and
        /// whoever sent the command sends it again. Not while the
        /// interrupts are off (the bring-up: Linux takes none there
        /// either), and not from inside a recovery.
        pub fn checkHalt(self: *Self) bool {
            if (self.halt != null) return true;
            if (!self.irq_on or self.recovering) return false;
            const io = &self.io;
            const st = io.r32(intr.HISR0) & (intr.HALT_C2H_INT | intr.WDT_TIMEOUT_INT);
            if (st == 0) return false;
            io.w32(intr.HISR0, st);
            const halted = st & intr.HALT_C2H_INT != 0;
            const wdt = st & intr.WDT_TIMEOUT_INT != 0;
            if (halted) self.stats.fw_halts += 1;
            if (wdt) self.stats.watchdogs += 1;
            const lost = self.onHalt(halted, wdt);
            // (A recovery leaves the interrupts masked, as the service
            // of an interrupt does until its end.)
            if (self.halt == null) intr.enable(io, &self.irq_mask);
            return lost;
        }

        /// An error the firmware recovers from with the driver
        /// (`ser.recoverL1`), under the interrupt mask of a recovery
        /// (`rtw89_pci_ops_recovery_start`); one that does not end well is
        /// the card's halt, as Linux then restarts it.
        fn recoverL1(self: *Self, err: u32) void {
            const io = &self.io;
            self.stats.fw_l1 += 1;
            if (self.tracer) |t| t(.{ .ser = .{ .err = err, .outcome = null } });
            self.irq_mask = intr.RECOVERY;
            intr.enable(io, &self.irq_mask);
            intr.disable(io);
            var hooks: L1Hooks = .{ .d = self };
            self.recovering = true;
            const out = ser.recoverL1(io, err, &self.prehandle_l1, &hooks);
            self.recovering = false;
            self.irq_mask = intr.DEFAULT;
            if (self.tracer) |t| t(.{ .ser = .{ .err = err, .outcome = out } });
            if (out == .recovered) {
                self.stats.fw_l1_recovered += 1;
                return;
            }
            self.halt = .{ .err = err, .level = .l2 };
        }

        const L1Hooks = struct {
            d: *Self,

            pub fn stopDma(h: *L1Hooks) Error!void {
                try pci.lv1StopDma(&h.d.io);
            }
            pub fn startDma(h: *L1Hooks) Error!void {
                try pci.lv1StartDma(&h.d.io);
            }
            /// `rtw89_pci_ops_reset`: the rings as at the start, what was
            /// in flight dropped.
            pub fn resetTrx(h: *L1Hooks) void {
                h.d.rings.reset(&h.d.io);
                h.d.txq.dropAll();
                h.d.hold.drop();
            }
            /// The firmware's next error code, by its halt interrupt's
            /// status; null when none came in time or its watchdog ran
            /// out.
            pub fn event(h: *L1Hooks, timeout_us: u64) ?u32 {
                const io = &h.d.io;
                const end = io.bus.nowUs() + timeout_us;
                while (true) {
                    const s = intr.recognize(io, &intr.RECOVERY);
                    if (s.halt_c2h & intr.WDT_TIMEOUT_INT != 0) return null;
                    if (s.halt_c2h & intr.HALT_C2H_INT != 0) {
                        if (ser.errStatus(io)) |e| return e;
                    }
                    if (io.bus.nowUs() >= end) return null;
                    io.delayUs(1000);
                }
            }
            pub fn enableErrImr(h: *L1Hooks) void {
                mac_init.errImrEnable(&h.d.io, h.d.radio.phy.cfg.dbcc_en);
            }
        };

        // The radio (`rtw89_radio.zig`).

        /// One command to the firmware's radio side (category OUTSRC), which
        /// asks for no acknowledgement (`rtw89_h2c_pkt_set_hdr` with neither).
        pub fn sendOutsrc(self: *Self, class: u32, func: u32, body: []const u8) Error!void {
            const h = fw.h2cHeader(radio.phy.H2C_CAT_OUTSRC, class, func, self.h2c_seq, @intCast(body.len), false, false);
            self.h2c_seq +%= 1;
            if (self.tracer) |t| t(.{ .h2c = .{ .cat = radio.phy.H2C_CAT_OUTSRC, .class = @truncate(class), .func = @truncate(func), .len = @intCast(body.len) } });
            try self.rings.sendH2c(&self.io, &h, body, false, H2C_TIMEOUT_US);
            self.stats.h2c += 1;
        }

        /// A sink for where nothing is to be heard: before the radio is
        /// attached.
        pub const NoSink = struct {
            pub fn frame(_: *NoSink, _: []const u8, _: u32, _: i8) void {}
            pub fn scanDone(_: *NoSink, _: bool) void {}
        };

        /// A channel set (`rtw89_set_channel`), frames heard on it from
        /// now.
        pub fn setChannel(self: *Self, chan: radio.Chan, sink: anytype) void {
            self.home_freq = chan.primary_freq;
            self.freq = chan.primary_freq;
            radio.setChannel(self, chan, sink);
        }

        /// A 20 MHz channel set by its frequency. False: not a channel of
        /// the card's bands, or a scan by the firmware runs (which sets
        /// the channels itself; the frequency is kept for after it).
        pub fn setChannelFreq(self: *Self, freq: u32, sink: anytype) bool {
            const chan = radio.ch.fromFreqs(freq, freq, 20) orelse return false;
            self.home_freq = freq;
            if (self.scanning) return false;
            self.setChannel(chan, sink);
            return true;
        }

        /// The set channel's calibrations, before joining a network on it
        /// (`rtw89_chip_rfk_channel`). False: no channel is set.
        pub fn calibrate(self: *Self, sink: anytype) bool {
            return radio.calibrate(self, sink);
        }

        /// The RX queues read (`rtw89_pci_poll_rxq_dma`, and the release
        /// reports' queue emptied): each frame without a checksum error to
        /// `sink.frame(bytes, freq, signal)`, each C2H message acted on, a
        /// scan's end to `sink.scanDone(aborted)`. The buffers given back.
        /// What it took.
        pub fn poll(self: *Self, sink: anytype) u32 {
            const io = &self.io;
            var n = self.rings.rxPending(io, pci.RXQ);
            const taken = n;
            while (n > 0) : (n -= 1) {
                const buf = self.rings.rxNext(io, pci.RXQ) orelse continue;
                const d = rx.parse(buf) orelse {
                    self.stats.bad_desc += 1;
                    continue;
                };
                switch (d.kind) {
                    rx.TYPE_WIFI => {
                        if (d.crc_err or d.icv_err or d.payload.len < 10) {
                            self.stats.rx_errors += 1;
                            continue;
                        }
                        if (rxdata.flags(buf)) |fl| if (fl.decrypted()) {
                            self.stats.rx_decrypted += 1;
                            continue;
                        };
                        self.stats.frames += 1;
                        // A management or data frame with the long
                        // descriptor waits for its PPDU's status
                        // (`rtw89_core_rx`).
                        const phy_idx: u1 = @intFromBool(d.bb_sel);
                        const sig = d.rssi_dbm orelse UNKNOWN_SIGNAL;
                        self.hold.begin(phy_idx, d.ppdu_cnt, sink);
                        const wait = d.long and (d.frame_type == rx.FRAME_MGMT or d.frame_type == rx.FRAME_DATA);
                        if (!wait or !self.hold.keep(phy_idx, d.payload, self.freq, sig, d.data_rate, self.io.bus.nowUs(), sink)) sink.frame(d.payload, self.freq, sig);
                    },
                    rx.TYPE_C2H => if (rx.parseC2h(d.payload)) |c| self.c2h(c) else {
                        self.stats.bad_desc += 1;
                    },
                    rx.TYPE_PPDU_STAT => {
                        self.stats.reports += 1;
                        var sig: ?i8 = null;
                        if (radio.onPpdu(&self.radio, d.payload, .{ .to_self = d.addr1_match, .data_rate = d.data_rate, .mac_id = d.mac_id, .phy_idx = @intFromBool(d.bb_sel) })) |p| {
                            if (p.valid) sig = p.signalDbm();
                            if (p.to_self and @hasDecl(SinkOf(@TypeOf(sink)), "signal")) sink.signal(p.mac_id, p.avgDbm());
                        }
                        self.hold.status(@intFromBool(d.bb_sel), d.ppdu_cnt, d.data_rate, sig, sink);
                    },
                    else => self.stats.reports += 1,
                }
            }
            if (taken > 0) self.rings.rxDone(io, pci.RXQ);
            // A list's end acted on only outside a command's wait: it may
            // send commands of its own.
            if (self.scan_end and !self.waiting) {
                self.scan_end = false;
                self.scanListEnded(sink);
            }
            // The release reports, after each buffer's descriptor.
            var r = self.rings.rxPending(io, pci.RPQ);
            if (r > 0) {
                while (r > 0) : (r -= 1) {
                    const buf = self.rings.rxNext(io, pci.RPQ) orelse continue;
                    const d = rx.parse(buf) orelse {
                        self.stats.bad_desc += 1;
                        continue;
                    };
                    self.txq.releaseBuffer(buf[@intFromPtr(d.payload.ptr) - @intFromPtr(buf.ptr) ..]);
                }
                self.rings.rxDone(io, pci.RPQ);
            }
            return taken;
        }

        /// A frame's signal when its descriptor carries no PHY report:
        /// weak.
        pub const UNKNOWN_SIGNAL: i8 = -90;

        /// A C2H message (`rtw89_fw_c2h_cmd_handle`): the answers commands
        /// wait for, and a scan's reports.
        fn c2h(self: *Self, c: rx.C2h) void {
            self.stats.c2h += 1;
            if (self.tracer) |t| t(.{ .c2h = .{ .cat = c.cat, .class = c.class, .func = c.func, .len = @intCast(@min(c.msg.len, 0xFFFF)) } });
            if (c.cat == radio.rfk.C2H_CAT_OUTSRC) {
                // A calibration's report or log
                // (`rtw89_phy_c2h_rfk_report_state`, `rtw89_phy_c2h_rfk_log`).
                _ = radio.rfk.onC2h(&self.radio.rfk, c.class, c.func, c.msg[rx.C2H_HDR_LEN..]);
                return;
            }
            if (c.cat != rx.C2H_CAT_MAC) return;
            if (c.class == rx.C2H_CLASS_INFO and c.func == rx.C2H_FUNC_DONE_ACK) {
                const a = rx.doneAck(c) orelse return;
                if (a.cat != fw.H2C_CAT_MAC) return;
                if (a.class != scan.H2C_CL_MAC_FW_OFLD) {
                    // Commands no one waits for: a refusal counted.
                    if (a.ret != 0) self.stats.h2c_refused += 1;
                    return;
                }
                // (A scan's return is in its low 6 bits.)
                const ret = if (a.func == scan.H2C_FUNC_ADD_SCANOFLD_CH or a.func == scan.H2C_FUNC_SCANOFLD_BE) a.ret & 0x3F else a.ret;
                self.answer = .{ .func = a.func, .id = 0, .ok = ret == 0 };
            } else if (c.class == rx.C2H_CLASS_OFLD and c.func == rx.C2H_FUNC_PKT_OFLD_RSP) {
                const p = rx.pktOfldRsp(c) orelse return;
                self.answer = .{ .func = scan.H2C_FUNC_PACKET_OFLD, .id = p.id, .ok = p.len != 0 or p.op == scan.PKT_OFLD_DEL };
            } else if (c.class == rx.C2H_CLASS_OFLD and c.func == rx.C2H_FUNC_SCANOFLD_RSP) {
                const s = rx.scanRsp(c) orelse return;
                self.scanReport(s);
            }
        }

        /// What the last answer was: to the command of `func` (and the
        /// packet `id`), and whether it was taken.
        pub const Answer = struct { func: u8, id: u8, ok: bool };

        /// A command's answer waited for, the RX queue read meanwhile
        /// (`rtw89_h2c_tx_and_wait`, at most 100 ms as Linux waits:
        /// the clock looked at each round, also while other packets
        /// keep coming). An error of the firmware's that resets the
        /// rings meanwhile ends the wait: the command is lost.
        fn waitAnswer(self: *Self, func: u32, id: u8, sink: anytype) Error!void {
            self.waiting = true;
            defer self.waiting = false;
            const end = self.io.bus.nowUs() + ANSWER_US;
            while (true) {
                if (self.answer) |a| if (a.func == func and a.id == id) {
                    self.answer = null;
                    if (!a.ok) return error.NoAnswer;
                    return;
                };
                if (self.io.bus.nowUs() >= end) return error.NoAnswer;
                if (self.checkHalt()) {
                    self.answer = null;
                    return error.NoAnswer;
                }
                if (self.poll(sink) == 0) self.io.delayUs(50);
            }
        }

        /// `rtw89_ops_flush` before a station is taken off the card:
        /// the frames handed to the card are waited for until it said
        /// what became of each (its release reports), for at most
        /// `rtw89_mac_flush_txq`'s 200 ms. The frame that tells the
        /// access point of the leave goes out before the firmware is
        /// told the link is no more.
        pub fn flushTx(self: *Self, sink: anytype) void {
            if (self.halt != null or !self.powered) return;
            const end = self.io.bus.nowUs() + FLUSH_US;
            while (true) {
                _ = self.poll(sink);
                var busy: u32 = 0;
                for (tx.CHANNELS) |ch| busy += self.txq.inFlight(ch);
                if (busy == 0) return;
                if (self.io.bus.nowUs() >= end or self.checkHalt()) break;
                self.io.delayUs(100);
            }
            self.stats.flush_timeouts += 1;
        }

        const FLUSH_US = 200_000;

        const ANSWER_US = 100_000;

        // Scanning by the firmware.

        /// A scan asked for: the frequencies (2.4 and 5 GHz), which are to
        /// be listened on only, the SSIDs to probe for (an empty one: any),
        /// the elements to add to the probes, the address to send from.
        pub const ScanRequest = struct {
            freqs: []const u32,
            passive: u64,
            ssids: []const []const u8,
            ie: []const u8,
            sa: [6]u8,
        };

        pub const MAX_SCAN_CHANNELS = 64;
        const MAX_PKTS = 2 * (MAX_SSIDS + 1);
        pub const MAX_SSIDS = 4;

        /// A scan started (`rtw89_hw_scan_start`): its probes given to the
        /// firmware (a wildcard one per band, one per SSID per band), its
        /// first channels, its start.
        pub fn scanStart(self: *Self, req: *const ScanRequest, sink: anytype) Error!void {
            const f = self.features orelse return error.ScanUnsupported;
            if (self.scanning or req.freqs.len == 0 or req.ssids.len > MAX_SSIDS) return error.ScanBusy;
            var s: ScanState = .{};
            for (req.freqs, 0..) |freq, i| {
                var c = scan.channelOf(freq) orelse continue;
                if (s.n >= MAX_SCAN_CHANNELS) break;
                c.passive = req.ssids.len == 0 or (i < 64 and req.passive >> @intCast(i) & 1 != 0);
                s.chans[s.n] = c;
                s.n += 1;
            }
            if (s.n == 0) return error.ScanBusy;
            self.scan_state = s;
            self.scan_state.connected = !std.mem.eql(u8, &self.link.bssid, &@as([6]u8, @splat(0)));
            self.scan_state.sa = req.sa;
            self.scanning = true;
            self.scan_aborting = false;
            errdefer self.scanCleanup(sink);
            const st = &self.scan_state;
            var frame: [600]u8 = undefined;
            var body: [604]u8 = undefined;
            for ([_]u8{ scan.BAND_2G, scan.BAND_5G }) |band| {
                const w = scan.probeRequest(&frame, req.sa, "", band, req.ie) orelse return error.TooLarge;
                st.wildcard[band] = try self.addPkt(w, &body, sink);
                for (req.ssids) |ssid| {
                    const p = scan.probeRequest(&frame, req.sa, ssid, band, req.ie) orelse return error.TooLarge;
                    const id = try self.addPkt(p, &body, sink);
                    st.probes[band][st.n_probes[band]] = id;
                    st.n_probes[band] += 1;
                }
            }
            for (req.ssids) |ssid| {
                if (ssid.len != 0) st.n_ssids += 1;
            }
            // `rtw89_hw_scan_start` after its packets and channels: the
            // port's TSF no longer taken from beacons, the address CAM
            // entry with the address the probes are sent from
            // (`rtw89_core_scan_start`), and the receive filter opened to
            // every network's beacons and probe responses.
            port.rxSync(&self.io, &self.link, false);
            radio.scanStarted(self);
            try role.sendCam(self, &self.link, req.sa, role.ROLE_INFO_CHANGE);
            self.setRxFilter(self.rx_fltr & ~(regs_mac.RX_FLTR_BCN_CHK_EN | regs_mac.RX_FLTR_A_BC | regs_mac.RX_FLTR_A_A1_MATCH));
            if (st.connected) self.stats.scans_connected += 1;
            try self.scanNext(f, sink);
            self.stats.scans += 1;
        }

        /// `rtw89_mac_set_rx_fltr` on the station's band: the filter's
        /// bits, the longest MPDU's field kept.
        fn setRxFilter(self: *Self, fltr: u32) void {
            const reg = mac_init.bandReg(regs_mac.RX_FLTR_OPT, @intCast(self.link.band));
            const keep = regs_mac.RX_MPDU_MAX_LEN_MASK;
            self.io.w32(reg, (self.io.r32(reg) & keep) | (fltr & ~keep));
        }

        /// One packet of a scan given to the firmware; its id.
        fn addPkt(self: *Self, pkt: []const u8, body: []u8, sink: anytype) Error!u8 {
            _ = body;
            const st = &self.scan_state;
            if (st.n_pkts >= MAX_PKTS) return error.TooLarge;
            const id = try self.addPacket(pkt, sink);
            st.pkts[st.n_pkts] = id;
            st.n_pkts += 1;
            return id;
        }

        /// A packet given to the firmware to send by itself
        /// (`rtw89_fw_h2c_add_pkt_offload`): the lowest free id taken,
        /// the firmware's answer waited for.
        pub fn addPacket(self: *Self, pkt: []const u8, sink: anytype) Error!u8 {
            const free = ~self.pkt_ids;
            if (free == 0) return error.TooLarge;
            const id: u8 = @ctz(free);
            var body: [604]u8 = undefined;
            const b = scan.pktOfld(&body, id, scan.PKT_OFLD_ADD, pkt) orelse return error.TooLarge;
            try self.sendCmd(scan.H2C_CL_MAC_FW_OFLD, scan.H2C_FUNC_PACKET_OFLD, b);
            try self.waitAnswer(scan.H2C_FUNC_PACKET_OFLD, id, sink);
            self.pkt_ids |= @as(u64, 1) << @intCast(id);
            return id;
        }

        /// A packet taken back from the firmware
        /// (`rtw89_fw_h2c_del_pkt_offload`); its id is free again once the
        /// firmware said so.
        pub fn delPacket(self: *Self, id: u8, sink: anytype) void {
            if (id >= 64) return;
            var body: [4]u8 = undefined;
            const b = scan.pktOfld(&body, id, scan.PKT_OFLD_DEL, &.{}).?;
            self.sendCmd(scan.H2C_CL_MAC_FW_OFLD, scan.H2C_FUNC_PACKET_OFLD, b) catch return;
            self.waitAnswer(scan.H2C_FUNC_PACKET_OFLD, id, sink) catch return;
            self.pkt_ids &= ~(@as(u64, 1) << @intCast(id));
        }

        /// The next channels (at most a list's) and the scan's start.
        fn scanNext(self: *Self, f: scan.Features, sink: anytype) Error!void {
            const st = &self.scan_state;
            const n = @min(st.n - st.sent, scan.LIST_LIMIT);
            var body: [4 + scan.LIST_LIMIT * 32]u8 = undefined;
            const probes = [2][]const u8{ st.probes[0][0..st.n_probes[0]], st.probes[1][0..st.n_probes[1]] };
            const list = scan.chanList(&body, st.chans[st.sent..][0..n], &probes, st.n_ssids, f) orelse return error.TooLarge;
            try self.sendCmd(scan.H2C_CL_MAC_FW_OFLD, scan.H2C_FUNC_ADD_SCANOFLD_CH, list);
            try self.waitAnswer(scan.H2C_FUNC_ADD_SCANOFLD_CH, 0, sink);
            st.sent += n;
            var cmd: [scan.CMD_MAX]u8 = undefined;
            const c = scan.scanCmd(&cmd, true, st.wildcard, f, @backingInt(self.radio.phy.cfg.mlo_dbcc_mode), .{ .mac_id = self.link.mac_id, .port = self.link.port, .band = self.link.band }, self.opChannel()) orelse return error.TooLarge;
            try self.sendCmd(scan.H2C_CL_MAC_FW_OFLD, scan.H2C_FUNC_SCANOFLD_BE, c);
            try self.waitAnswer(scan.H2C_FUNC_SCANOFLD_BE, 0, sink);
        }

        /// The channel a scan goes back to between the others while the
        /// station has a network (`scan_info.connected` and `op_chan`):
        /// the BSS's, where the firmware also tells the access point of
        /// the absence by a null frame. Null: no network, or no channel.
        fn opChannel(self: *Self) ?scan.OpChannel {
            const st = &self.scan_state;
            if (!st.connected) return null;
            const c = scan.channelOf(self.home_freq) orelse return null;
            return .{
                .mac_id = self.link.mac_id,
                .port = self.link.port,
                .band = self.link.band,
                .ch_band = c.band,
                .ch = c.ch,
                .one_plus_one = self.radio.phy.cfg.mlo_dbcc_mode == .m1_plus_1_1rf or self.radio.phy.cfg.mlo_dbcc_mode == .m1_plus_1_2rf,
            };
        }

        /// A scan stopped before its end (`rtw89_hw_scan_abort`): the stop
        /// sent, its end waited for (told as aborted).
        pub fn scanAbort(self: *Self, sink: anytype) void {
            if (!self.scanning) return;
            const f = self.features orelse return;
            self.scan_aborting = true;
            var cmd: [scan.CMD_MAX]u8 = undefined;
            if (scan.scanCmd(&cmd, false, self.scan_state.wildcard, f, @backingInt(self.radio.phy.cfg.mlo_dbcc_mode), .{ .mac_id = self.link.mac_id, .port = self.link.port, .band = self.link.band }, self.opChannel())) |c| {
                if (self.sendCmd(scan.H2C_CL_MAC_FW_OFLD, scan.H2C_FUNC_SCANOFLD_BE, c)) |_| {
                    const end = self.io.bus.nowUs() + ANSWER_US;
                    while (self.scanning and self.io.bus.nowUs() < end) {
                        if (self.poll(sink) == 0) self.io.delayUs(50);
                    }
                } else |_| {}
            }
            // No end heard in time: the scan is over for the station all
            // the same.
            if (self.scanning) self.scanCleanup(sink);
        }

        /// A scan's report (`rtw89_mac_c2h_scanofld_rsp`): a channel
        /// entered (frames heard now are of it), the list's end (the next
        /// channels, or the scan's end).
        fn scanReport(self: *Self, s: rx.ScanRsp) void {
            if (!self.scanning) return;
            switch (s.reason) {
                rx.SCAN_ENTER_CH => {
                    const band: u8 = if (s.pri_ch > 14) scan.BAND_5G else scan.BAND_2G;
                    self.freq = scan.freqOf(s.pri_ch, band);
                    self.stats.scan_channels += 1;
                },
                rx.SCAN_END => self.scan_end = true,
                else => {},
            }
        }

        /// The firmware done with its list: the next channels, or the
        /// scan's end.
        fn scanListEnded(self: *Self, sink: anytype) void {
            if (!self.scanning) return;
            const st = &self.scan_state;
            if (!self.scan_aborting and st.sent < st.n) {
                if (self.features) |f| {
                    self.scanNext(f, sink) catch {
                        self.scan_aborting = true;
                        self.scanCleanup(sink);
                    };
                    return;
                }
            }
            self.scanCleanup(sink);
        }

        /// A scan's end (`rtw89_hw_scan_complete`): the radio back on the
        /// channel it had (`rtw89_chanctx_proceed`'s `rtw89_set_channel`),
        /// the receive filter as before, the address CAM entry with the
        /// station's own address again and a null frame to the access
        /// point if there is one (`rtw89_core_scan_complete`), the
        /// port's TSF taken from beacons again, the scan's packets taken
        /// back from the firmware (`rtw89_hw_scan_release_pkt_list`), and
        /// the end told.
        fn scanCleanup(self: *Self, sink: anytype) void {
            const st = &self.scan_state;
            const n = st.n_pkts;
            st.n_pkts = 0;
            self.scanning = false;
            self.freq = self.home_freq;
            if (self.halt == null) {
                if (self.home_freq != 0) _ = self.setChannelFreq(self.home_freq, sink);
                self.setRxFilter(self.rx_fltr);
                role.sendCam(self, &self.link, null, role.ROLE_INFO_CHANGE) catch {};
                if (self.link.net_type == role.NET_TYPE_INFRA) {
                    var nul: [26]u8 = undefined;
                    self.send(assoc.nullFrame(&nul, self.link.mac_addr, self.link.bssid, false)) catch {};
                }
                port.rxSync(&self.io, &self.link, true);
                radio.scanEnded(self);
                for (st.pkts[0..n]) |id| self.delPacket(id, sink);
            }
            sink.scanDone(self.scan_aborting);
        }
    };
}

/// A scan's channels and the probes given to the firmware for it.
pub const ScanState = struct {
    chans: [64]scan.Channel = undefined,
    n: usize = 0,
    sent: usize = 0,
    wildcard: [2]u8 = .{ scan.PKT_NONE, scan.PKT_NONE },
    probes: [2][4]u8 = undefined,
    n_probes: [2]usize = .{ 0, 0 },
    n_ssids: u8 = 0,
    /// The ids of the packets given to the firmware for it.
    pkts: [10]u8 = undefined,
    n_pkts: u8 = 0,
    /// The station had a network when the scan began; the address its
    /// probes are sent from.
    connected: bool = false,
    sa: [6]u8 = @splat(0),
};

/// What the driver counted since its start.
pub const Stats = struct {
    h2c: u32 = 0,
    c2h: u32 = 0,
    frames: u32 = 0,
    rx_errors: u32 = 0,
    reports: u32 = 0,
    bad_desc: u32 = 0,
    scans: u32 = 0,
    scan_channels: u32 = 0,
    /// Commands the firmware refused that no one waited for.
    h2c_refused: u32 = 0,
    /// Interrupts: the RX ring out of buffers, the firmware halted, its
    /// watchdog.
    rx_unavail: u32 = 0,
    fw_halts: u32 = 0,
    watchdogs: u32 = 0,
    /// Errors the firmware recovered from alone (L0), and frames the
    /// card said it decrypted (it holds no keys: dropped).
    fw_l0: u32 = 0,
    rx_decrypted: u32 = 0,
    /// Errors the firmware recovered from with the driver (L1): begun,
    /// and ended well.
    fw_l1: u32 = 0,
    fw_l1_recovered: u32 = 0,
    /// The two-second watch's rounds.
    tracks: u32 = 0,
    /// Scans begun while associated (the firmware returns to the BSS's
    /// channel between the others).
    scans_connected: u32 = 0,
    /// Flushes before a leave that ended with frames still in flight.
    flush_timeouts: u32 = 0,
};

/// The type a sink's methods are of, the sink given by pointer or not.
fn SinkOf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
}
