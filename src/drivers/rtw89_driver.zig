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

pub const Error = mac_init.Error || efuse.Error || fw.Error || pci.Error || cam.Error || tx.Error || error{
    /// The firmware did not answer a command in time, or refused it.
    NoAnswer,
    /// This firmware's scan commands have a layout the driver lacks.
    ScanUnsupported,
    /// A scan asked for while one runs, or with nothing to scan.
    ScanBusy,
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

        pub fn init(bus: *Bus, mem: Memory) Self {
            return .{ .io = Io.init(bus), .mem = mem, .txq = tx.Tx.init(mem.tx_bufs) };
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

        // After the firmware's start.

        /// The bring-up and then the MAC's own init and the PCIe side's
        /// after it (`rtw89_mac_init` past its partial init,
        /// `rtw89_pci_ops_mac_post_init_be`). On an error the card is left
        /// powered off.
        pub fn start(self: *Self, file: []const u8) Error!void {
            try self.bringUp(file);
            self.afterFirmware() catch |e| {
                self.powerOff();
                return e;
            };
            var none: NoSink = .{};
            radio.init(self, file, &none) catch |e| {
                self.powerOff();
                return e;
            };
            try self.guardClean();
        }

        fn afterFirmware(self: *Self) Error!void {
            const io = &self.io;
            self.role_features = role.features(self.report.fw_version);
            self.report.init = try mac_init.macInit(io, self.report.chip.cv, self);
            self.radio.phy.cfg = .{ .dbcc_en = true, .mlo_dbcc_mode = .m1_plus_1_1rf };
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
            try self.rings.sendH2c(&self.io, &h, body, false, H2C_TIMEOUT_US);
            self.stats.h2c += 1;
        }

        // The station on the firmware and its keys (`rtw89_role.zig`,
        // `rtw89_cam.zig`).

        /// The station made with address `addr`.
        pub fn addStation(self: *Self, addr: [6]u8) Error!void {
            try role.add(self, &self.link, addr);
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
        }

        /// The station's network as the kernel says it is; `sink` is
        /// `poll`'s, for what is heard while the channel is set.
        pub fn setLink(self: *Self, want: join.LinkInfo, sink: anytype) Error!void {
            try join.apply(self, want, sink);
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
            if (ser.onInterrupt(io, halted, wdt)) |h| {
                if (h.fatal()) self.halt = self.halt orelse h else self.stats.fw_l0 += 1;
            }
            intr.clearRpq(io);
            intr.clearRxq(io);
            const n = self.poll(sink);
            if (self.irq_on) intr.enable(io, &self.irq_mask);
            return n;
        }

        // The radio (`rtw89_radio.zig`).

        /// One command to the firmware's radio side (category OUTSRC), which
        /// asks for no acknowledgement (`rtw89_h2c_pkt_set_hdr` with neither).
        pub fn sendOutsrc(self: *Self, class: u32, func: u32, body: []const u8) Error!void {
            const h = fw.h2cHeader(radio.phy.H2C_CAT_OUTSRC, class, func, self.h2c_seq, @intCast(body.len), false, false);
            self.h2c_seq +%= 1;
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
                        sink.frame(d.payload, self.freq, d.rssi_dbm orelse UNKNOWN_SIGNAL);
                    },
                    rx.TYPE_C2H => if (rx.parseC2h(d.payload)) |c| self.c2h(c) else {
                        self.stats.bad_desc += 1;
                    },
                    rx.TYPE_PPDU_STAT => {
                        self.stats.reports += 1;
                        if (radio.onPpdu(&self.radio, d.payload, .{ .to_self = d.addr1_match, .data_rate = d.data_rate, .mac_id = d.mac_id, .phy_idx = @intFromBool(d.bb_sel) })) |p| {
                            if (p.to_self and @hasDecl(SinkOf(@TypeOf(sink)), "signal")) sink.signal(p.mac_id, p.avgDbm());
                        }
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
            if (c.cat == radio.rfk.C2H_CAT_OUTSRC) {
                // A calibration's report (`rtw89_phy_c2h_rfk_report_state`).
                if (c.class == radio.rfk.C2H_CLASS_RFK_REPORT and c.func == radio.rfk.C2H_FUNC_RFK_REPORT_STATE)
                    radio.rfk.onReport(&self.radio.rfk, c.msg[rx.C2H_HDR_LEN..]);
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
        /// (`rtw89_h2c_tx_and_wait`, at most 100 ms as Linux waits).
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
                if (self.poll(sink) == 0) {
                    if (self.io.bus.nowUs() >= end) return error.NoAnswer;
                    self.io.delayUs(50);
                }
            }
        }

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
            try self.scanNext(f, sink);
            self.stats.scans += 1;
        }

        /// One packet given to the firmware; its id.
        fn addPkt(self: *Self, pkt: []const u8, body: []u8, sink: anytype) Error!u8 {
            const st = &self.scan_state;
            if (st.n_pkts >= MAX_PKTS) return error.TooLarge;
            const id = st.n_pkts;
            const b = scan.pktOfld(body, id, scan.PKT_OFLD_ADD, pkt) orelse return error.TooLarge;
            st.n_pkts += 1;
            try self.sendCmd(scan.H2C_CL_MAC_FW_OFLD, scan.H2C_FUNC_PACKET_OFLD, b);
            try self.waitAnswer(scan.H2C_FUNC_PACKET_OFLD, id, sink);
            return id;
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
            var cmd: [48]u8 = undefined;
            const c = scan.scanCmd(&cmd, true, st.wildcard, f) orelse return error.TooLarge;
            try self.sendCmd(scan.H2C_CL_MAC_FW_OFLD, scan.H2C_FUNC_SCANOFLD_BE, c);
            try self.waitAnswer(scan.H2C_FUNC_SCANOFLD_BE, 0, sink);
        }

        /// A scan stopped before its end (`rtw89_hw_scan_abort`): the stop
        /// sent, its end waited for (told as aborted).
        pub fn scanAbort(self: *Self, sink: anytype) void {
            if (!self.scanning) return;
            const f = self.features orelse return;
            self.scan_aborting = true;
            var cmd: [48]u8 = undefined;
            if (scan.scanCmd(&cmd, false, self.scan_state.wildcard, f)) |c| {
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

        /// The scan's packets taken back from the firmware
        /// (`rtw89_hw_scan_release_pkt_list`) and its end told.
        fn scanCleanup(self: *Self, sink: anytype) void {
            const st = &self.scan_state;
            const n = st.n_pkts;
            st.n_pkts = 0;
            self.scanning = false;
            var body: [4]u8 = undefined;
            for (0..n) |i| {
                const b = scan.pktOfld(&body, @intCast(i), scan.PKT_OFLD_DEL, &.{}).?;
                self.sendCmd(scan.H2C_CL_MAC_FW_OFLD, scan.H2C_FUNC_PACKET_OFLD, b) catch break;
                self.waitAnswer(scan.H2C_FUNC_PACKET_OFLD, @intCast(i), sink) catch {};
            }
            self.freq = self.home_freq;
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
    n_pkts: u8 = 0,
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
};

/// The type a sink's methods are of, the sink given by pointer or not.
fn SinkOf(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
}
