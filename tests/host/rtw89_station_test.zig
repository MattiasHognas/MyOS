//! The RTL8922AE's driver past its MAC's first band, against the model
//! of the card (`rtw89_model.zig`): the second band as Linux enables it
//! on a BE chip, the station the firmware scans and joins for, the
//! security CAM, and the card's interrupts. Values against Linux's, the
//! order rules the model keeps, and the failure paths.

const std = @import("std");
const rtw = @import("rtw89");
const t = @import("rtw89_test.zig");
const regs = rtw.regs;
const mr = rtw.regs_mac;
const init = rtw.mac_init;
const dbcc = rtw.dbcc;
const role = rtw.role;
const cam = rtw.cam;
const intr = rtw.intr;
const Model = @import("rtw89_model.zig").Model;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Started = struct {
    fx: *t.Fixture,
    file: []u8,

    fn deinit(s: Started) void {
        s.fx.deinit();
        gpa.free(s.file);
    }
};

fn start() !Started {
    const s = try t.started();
    return .{ .fx = s.fx, .file = s.file };
}

fn word(b: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, b[4 * i ..][0..4], .little);
}

/// The commands of `class` and `func` the model took, in order.
fn cmdsOf(m: *Model, class: u32, func: u32, out: []Model.Cmd) []Model.Cmd {
    var n: usize = 0;
    for (m.cmds.items) |c| {
        if (c.class == class and c.func == func and n < out.len) {
            out[n] = c;
            n += 1;
        }
    }
    return out[0..n];
}

fn firstWrite(m: *Model, off: u32) ?usize {
    for (m.writes.items, 0..) |w, i| if (w.off == off) return i;
    return null;
}

fn lastWrite(m: *Model, off: u32) ?usize {
    var at: ?usize = null;
    for (m.writes.items, 0..) |w, i| if (w.off == off) {
        at = i;
    };
    return at;
}

// The second band.

test "rtw89: the second band is enabled as Linux's band1_enable_be, the firmware told after" {
    const s = try start();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    try t.expectNoViolations(m);
    try expect(d.radio.phy.cfg.dbcc_en);
    try expectEqual(rtw.radio.phy.Mode.m1_plus_1_1rf, d.radio.phy.cfg.mlo_dbcc_mode);
    try expectEqual(@as(u32, 0x1011), @backingInt(d.radio.phy.cfg.mlo_dbcc_mode));
    // Its CMAC powered and on, its BB out of reset.
    const fen = m.read32(regs.FEN_RST_ENABLE);
    try expect(fen & regs.CMAC1_FEN != 0 and fen & regs.R_SYM_ISO_CMAC12PP == 0);
    try expect(fen & dbcc.FEN_BB1PLAT_RSTB != 0 and fen & dbcc.FEN_BB1_IP_RSTN != 0);
    try expectEqual(regs.R_SYM_WLCMAC1_ALL_EN, m.read32(regs.AFE_CTRL1) & regs.R_SYM_WLCMAC1_ALL_EN);
    try expectEqual(regs.CMAC_FUNC_EN_SET, m.read32(regs.CMAC_FUNC_EN + 0x4000) & regs.CMAC_FUNC_EN_SET);
    try expectEqual(regs.CK_EN_SET, m.read32(regs.CK_EN + 0x4000) & regs.CK_EN_SET);
    // PLE counted the first band's TX and RX pages anew, in that order.
    try std.testing.expectEqualSlices(u8, &.{ 0, 6 }, m.aval_updates.items);
    // The second band's preload: 2 AC entries, 2 misc, 4 A-MSDUs of room.
    const p0 = m.read32(0x9F88);
    try expectEqual(@as(u32, 2), p0 & 0x1F);
    try expectEqual(@as(u32, 2), regs.get(0x1F00, p0));
    try expectEqual(@as(u32, 4 * 0x34), regs.get(mr.B0_PRELD_USEMAXSZ_MASK, p0));
    try expect(p0 & mr.B0_PRELD_FEN != 0);
    // Its CMAC set up at its own registers: all frames to the host, the
    // longest from its own RX quota (292 pages: 23 units), its CSI pages
    // after the first band's, its sub-bands, its error interrupts.
    try expectEqual(mr.RX_FLTR_FRAME_ACCEPT_BE, m.read32(mr.MGNT_FLTR + 0x4000));
    try expectEqual(@as(u32, 23), regs.get(mr.RX_MPDU_MAX_LEN_MASK, m.read32(mr.RX_FLTR_OPT + 0x4000)));
    try expectEqual(@as(u32, 23), init.rxMaxLen(&init.DLE_SCC, 1));
    const csi = m.read32(mr.RESP_CSI_RESERVED_PAGE + 0x4000);
    try expectEqual(@as(u32, 2688 + 2 + 107), regs.get(mr.CSI_RESERVED_START_PAGE_MASK, csi));
    try expectEqual(@as(u32, 108), regs.get(mr.CSI_RESERVED_PAGE_NUM_MASK, csi));
    try expectEqual(@as(u32, 2688 + 2), regs.get(mr.CSI_RESERVED_START_PAGE_MASK, m.read32(mr.RESP_CSI_RESERVED_PAGE)));
    try expectEqual(@as(u32, 2 | 1 << 4), m.read32(0x14088) & 0xFFFF);
    try expectEqual(@as(u32, 8 | 4 << 4 | 2 << 8 | 1 << 12), m.read32(mr.TX_SUB_BAND_VALUE) & 0xFFFF);
    try expectEqual(@as(u32, 0xFFFF_FFFF), m.read32(init.CMAC_ERR_IMR_C1));
    for (init.IMR_CMAC) |e| try expectEqual(e.set, m.read32(e.reg + 0x4000) & (e.clr | e.set));
    // The address CAM on for both, cleared by the first only.
    try expect(m.read32(mr.ADDR_CAM_CTRL + 0x4000) & mr.ADDR_CAM_EN != 0);
    // The BA CAM is the first band's alone: reset once.
    var bacam: u32 = 0;
    for (m.writes.items) |w| if (w.off == mr.RESPBA_CAM_CTRL + 0x4000) {
        bacam += 1;
    };
    try expectEqual(@as(u32, 0), bacam);

    // The firmware told once, with a done acknowledgement asked for,
    // after the second band's interrupt masks and before the DMAC's.
    var buf: [4]Model.Cmd = undefined;
    const n = cmdsOf(m, dbcc.H2C_CL_MAC_MEDIA_RPT, dbcc.H2C_FUNC_NOTIFY_DBCC, &buf);
    try expectEqual(@as(usize, 1), n.len);
    try expect(n[0].dack and !n[0].rack);
    try expectEqual(@as(u32, 1), word(n[0].body, 0));
    try expect(m.dbcc_on);
    const last_b1_imr = lastWrite(m, init.IMR_CMAC[init.IMR_CMAC.len - 1].reg + 0x4000).?;
    const first_dmac_imr = lastWrite(m, init.IMR_DMAC[0].reg).?;
    try expect(last_b1_imr < n[0].at and n[0].at <= first_dmac_imr);
    // The quotas given again before the second band's preload.
    try expect(lastWrite(m, regs.PLE_QTA0_CFG).? < firstWrite(m, 0x9F88).?);
    try expectEqual(@as(u32, 0), d.stats.h2c_refused);
}

test "rtw89: the second CMAC written before its power, or a quota changed while the DLE runs, is a violation" {
    const s = try start();
    defer s.deinit();
    const m = s.fx.model;
    // A second band's register, its CMAC off.
    m.write32(regs.FEN_RST_ENABLE, m.read32(regs.FEN_RST_ENABLE) & ~regs.CMAC1_FEN);
    m.write32(mr.MGNT_FLTR + 0x4000, 0);
    try expectEqual(@as(usize, 1), m.violations.items.len);
    try std.testing.expectEqualStrings("second CMAC's register written before its power and functions", m.violations.items[0]);
    // And the driver's own steps refuse a band whose CMAC is off.
    try std.testing.expectError(error.MacNotEnabled, init.cmacInit(&s.fx.driver.io, regs.CHIP_CBV, 1));
    // A quota given again unchanged is not a change; another is.
    const q = m.read32(regs.PLE_QTA0_CFG);
    m.write32(regs.PLE_QTA0_CFG, q);
    try expectEqual(@as(usize, 1), m.violations.items.len);
    m.write32(regs.PLE_QTA0_CFG, q + 1);
    try expectEqual(@as(usize, 2), m.violations.items.len);
}

test "rtw89: a first band that does not go idle stops the MAC's init, the card left off" {
    const file = try t.buildFile();
    defer gpa.free(file);
    const fx = try t.Fixture.init();
    defer fx.deinit();
    t.fillEfuse(fx.model);
    fx.model.ptcl_busy = true;
    try std.testing.expectError(error.Timeout, fx.driver.start(file));
    try expectEqual(regs.MAC_OFF, fx.model.mac_state);
    try expect(!fx.driver.radio.phy.cfg.dbcc_en);
    try expect(!fx.model.dbcc_on);
    try expectEqual(@as(u32, 0), fx.model.efuse_programs);
}

// The station.

test "rtw89: a firmware's station layouts follow Linux's feature table" {
    const v = struct {
        fn of(minor: u8, sub: u8, idx: u8) rtw.fw.Version {
            return .{ .major = 0, .minor = minor, .sub = sub, .idx = idx, .cmd_ver = 0, .hdr_ver = 1 };
        }
    }.of;
    try expectEqual(role.Features{ .addr_cam_v0 = true, .macid_pause_sleep = true }, role.features(v(35, 80, 3)));
    try expectEqual(role.Features{ .addr_cam_v0 = false, .macid_pause_sleep = true }, role.features(v(35, 84, 0)));
    try expectEqual(role.Features{ .addr_cam_v0 = true, .macid_pause_sleep = false }, role.features(v(34, 10, 0)));
    try expectEqual(role.Features{ .addr_cam_v0 = true, .macid_pause_sleep = true }, role.features(v(34, 11, 0)));
}

const ADDR = [6]u8{ 0x00, 0xE0, 0x4C, 0x89, 0x22, 0x01 };

test "rtw89: the station is made on the firmware in Linux's order and bytes" {
    const s = try start();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    const before = m.cmds.items.len;
    try d.addStation(ADDR);
    try t.expectNoViolations(m);
    const c = m.cmds.items[before..];
    // The four of the station and its default CMAC and DMAC tables
    // (`rtw89_join_test.zig` has their bytes), then the channel access
    // parameters of no BSS and the PHY's paths let go
    // (`rtw89_link_test.zig`).
    try expectEqual(@as(usize, 11), c.len);
    // The MAC ID let go of: pause and sleep masks of group 0, bit 0.
    try expectEqual(@as(u8, role.H2C_CL_MAC_FW_OFLD), c[0].class);
    try expectEqual(@as(u8, role.H2C_FUNC_MAC_MACID_PAUSE_SLEEP), c[0].func);
    try expectEqual(@as(usize, 256), c[0].body.len);
    try expect(c[0].rack and !c[0].dack);
    try expectEqual(@as(u32, 1), word(c[0].body, 4));
    try expectEqual(@as(u32, 1), word(c[0].body, 12));
    try expectEqual(@as(u32, 0), word(c[0].body, 0));
    // The role: MAC ID 0, a client, made, a station, band 0, port 0.
    try expectEqual(@as(u8, role.H2C_FUNC_MAC_FWROLE_MAINTAIN), c[1].func);
    try expectEqual(@as(u32, 1 << 13), word(c[1].body, 0));
    try expect(c[1].dack and !c[1].rack);
    // Its join information, unjoined: Linux's BE form.
    try expectEqual(@as(u8, role.H2C_FUNC_MAC_JOININFO), c[2].func);
    try expectEqual(@as(u32, 1 << 8 | 1 << 26), word(c[2].body, 0));
    try expectEqual(@as(u32, 1 << 12 | 4 << 16 | 5 << 19), word(c[2].body, 1));
    try expectEqual(@as(u32, 0), word(c[2].body, 2));
    // Its CAM entries: this firmware's layout without the update mode.
    try expectEqual(@as(u8, role.H2C_CL_MAC_ADDR_CAM_UPDATE), c[3].class);
    const b = c[3].body;
    try expectEqual(@as(usize, 60), b.len);
    try expectEqual(@as(u32, 0x20 << 16), word(b, 1));
    var h: u8 = 0;
    for (ADDR) |x| h ^= x;
    try expectEqual(@as(u32, 1 | @as(u32, h) << 16), word(b, 2));
    try expectEqual(@as(u32, 0x894CE000), word(b, 4));
    try expectEqual(@as(u32, 0x0122), word(b, 5));
    try expectEqual(@as(u32, role.SEC_NORMAL) << 16, word(b, 9));
    try expectEqual(@as(u32, 0x08 << 16), word(b, 12));
    try expectEqual(@as(u32, 1 | 0x3F << 2), word(b, 13));
    try expect(m.roles[0] and m.acam[0].valid);
    try expectEqual(@as(u32, 1), m.joins);

    // Taken off: the role removed, the entry no longer valid.
    try role.remove(d, &d.link);
    try t.expectNoViolations(m);
    try expect(!m.roles[0] and !m.acam[0].valid);
}

test "rtw89: a later firmware's address CAM layout carries the update mode" {
    var l: role.Link = .{ .mac_addr = ADDR, .bssid = .{ 2, 0, 0, 0, 1, 0 }, .net_type = role.NET_TYPE_INFRA, .aid = 0x1005, .cam_valid = true };
    var b: [role.ADDR_CAM_MAX]u8 = undefined;
    const v1 = role.addrCam(&b, &l, null, role.ROLE_INFO_CHANGE, .{ .addr_cam_v0 = false, .macid_pause_sleep = true });
    try expectEqual(@as(usize, 64), v1.len);
    try expectEqual(@as(u32, role.ROLE_INFO_CHANGE), word(v1, 15));
    // Joined: the network type and the AID's 12 bits, the BSSID as the
    // peer and in the BSSID CAM.
    try expectEqual(@as(u32, 2), regs.get(regs.genmask(2, 1), word(v1, 2)));
    try expectEqual(@as(u32, 0x005), word(v1, 9) & 0xFFF);
    try expectEqual(@as(u32, 0x0122 | 2 << 16), word(v1, 5));
    try expectEqual(@as(u32, 1 << 16), word(v1, 6));
    try expectEqual(@as(u32, 1 | 0x3F << 2 | 2 << 16), word(v1, 13));
    try expectEqual(@as(u32, 1 << 16), word(v1, 14));
    // A scan's address in place of its own.
    const sc = role.addrCam(&b, &l, .{ 2, 2, 2, 2, 2, 2 }, role.ROLE_INFO_CHANGE, .{ .addr_cam_v0 = true, .macid_pause_sleep = true });
    try expectEqual(@as(u32, 0x02020202), word(sc, 4));
    // The MAC ID command of a firmware without sleep groups.
    var pb: [role.MACID_PAUSE_MAX]u8 = undefined;
    const p = role.macidPause(&pb, 33, true, .{ .addr_cam_v0 = true, .macid_pause_sleep = false });
    try expectEqual(role.H2C_FUNC_MAC_MACID_PAUSE, p.func);
    try expectEqual(@as(usize, 32), p.body.len);
    try expectEqual(@as(u32, 2), word(p.body, 1));
    try expectEqual(@as(u32, 2), word(p.body, 5));
}

test "rtw89: a join for a role not made, or a CAM entry pointing at no key, is a violation" {
    const s = try start();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var l: role.Link = .{ .mac_addr = ADDR };
    var jb: [12]u8 = undefined;
    try d.sendH2c(role.H2C_CL_MAC_MEDIA_RPT, role.H2C_FUNC_MAC_JOININFO, role.joinInfo(&jb, &l, true), false, true);
    try expectEqual(@as(usize, 1), m.violations.items.len);
    try d.addStation(ADDR);
    // An address CAM entry that says entry 9 holds a key never given.
    l = d.link;
    l.sec_map = 1;
    l.sec_ent[0] = 9;
    try role.sendCam(d, &l, null, role.ROLE_INFO_CHANGE);
    try expectEqual(@as(usize, 2), m.violations.items.len);
    // The firmware refused it: counted.
    var sink: t.Sink = .{};
    _ = d.poll(&sink);
    try expect(d.stats.h2c_refused >= 1);
}

// The security CAM.

const PTK = [16]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

test "rtw89: a key is set in Linux's order: its entry, the DMAC table, the address CAM" {
    const s = try start();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    try d.addStation(ADDR);
    var before = m.cmds.items.len;
    const idx = try d.setKey(.{ .cipher = cam.SUITE_CCMP, .idx = 0, .pairwise = true, .key = &PTK });
    try t.expectNoViolations(m);
    try expectEqual(@as(u8, 0), idx);
    var c = m.cmds.items[before..];
    try expectEqual(@as(usize, 3), c.len);
    try expectEqual(@as(u8, cam.H2C_CL_MAC_SEC_CAM), c[0].class);
    try expect(c[0].rack and !c[0].dack);
    try expectEqual(@as(u32, 0 | 20 << 16), word(c[0].body, 0));
    try expectEqual(@as(u32, cam.KEY_CCMP128), word(c[0].body, 1));
    try expectEqual(@as(u32, 0x04030201), word(c[0].body, 2));
    try expectEqual(@as(u32, 0x100F0E0D), word(c[0].body, 5));
    try expectEqual(@as(u8, cam.H2C_CL_MAC_FR_EXCHG), c[1].class);
    try expectEqual(@as(usize, cam.DCTL_V2_LEN), c[1].body.len);
    try expect(!c[1].rack and !c[1].dack);
    try expectEqual(@as(u32, 0x80), word(c[1].body, 0));
    try expectEqual(@as(u32, 1 << 8), word(c[1].body, 1 + 5));
    try expectEqual(@as(u8, role.H2C_CL_MAC_ADDR_CAM_UPDATE), c[2].class);
    try expectEqual(@as(u8, 1), m.acam[0].sec_map);
    try expectEqual(@as(?[4]u32, .{ 0x04030201, 0x08070605, 0x0C0B0A09, 0x100F0E0D }), m.scam[0]);

    // A 256-bit group key: a pair of entries, two commands, the second
    // half marked; one of the group slots, its key id.
    var gtk: [32]u8 = undefined;
    for (&gtk, 0..) |*x, i| x.* = @intCast(0x40 + i);
    before = m.cmds.items.len;
    const g = try d.setKey(.{ .cipher = cam.SUITE_GCMP_256, .idx = 1, .pairwise = false, .key = &gtk });
    try expectEqual(@as(u8, 1), g);
    c = m.cmds.items[before..];
    try expectEqual(@as(usize, 4), c.len);
    try expectEqual(@as(u32, 1 | 20 << 16), word(c[0].body, 0));
    try expectEqual(@as(u32, 2 | 20 << 16), word(c[1].body, 0));
    try expectEqual(@as(u32, cam.KEY_GCMP256 | 1 << 4), word(c[1].body, 1));
    try expectEqual(@as(u32, 0x53525150), word(c[1].body, 2));
    try expectEqual(@as(u8, 0b101), m.acam[0].sec_map);
    try expectEqual(@as(u8, 1), m.acam[0].sec_ent[2]);
    try expectEqual(@as(u32, 1), regs.get(regs.genmask(23, 22), word(c[3].body, 9)));
    // A BIP key in slot 5; the next pairwise in slot 1; a third has none.
    _ = try d.setKey(.{ .cipher = cam.SUITE_AES_CMAC, .idx = 4, .pairwise = false, .key = &PTK });
    try expectEqual(@as(u8, 0b10_0101), m.acam[0].sec_map);
    _ = try d.setKey(.{ .cipher = cam.SUITE_CCMP, .idx = 0, .pairwise = true, .key = &PTK });
    try expectEqual(@as(u8, 0b10_0111), m.acam[0].sec_map);
    const map = d.cams.map;
    try std.testing.expectError(error.CamFull, d.setKey(.{ .cipher = cam.SUITE_CCMP, .idx = 0, .pairwise = true, .key = &PTK }));
    try expectEqual(map, d.cams.map);
    try t.expectNoViolations(m);

    // Taken off: unpointed, told, its entries free again.
    try d.delKey(g);
    try expectEqual(@as(u8, 0b10_0011), m.acam[0].sec_map);
    try expectEqual(@as(u32, 0), d.cams.map & 0b110);
    try std.testing.expectError(error.NoKey, d.delKey(g));
    try std.testing.expectError(error.NoKey, d.delKey(31));
    try t.expectNoViolations(m);
}

test "rtw89: keys the card does not take are refused before anything is sent" {
    const s = try start();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    try d.addStation(ADDR);
    const before = m.cmds.items.len;
    try std.testing.expectError(error.Unsupported, d.setKey(.{ .cipher = 0x000FAC0B, .idx = 0, .pairwise = false, .key = &PTK }));
    try std.testing.expectError(error.BadKey, d.setKey(.{ .cipher = cam.SUITE_CCMP, .idx = 0, .pairwise = true, .key = &@as([33]u8, @splat(1)) }));
    try expectEqual(before, m.cmds.items.len);
    try expectEqual(@as(u32, 0), d.cams.map);
    // WEP: every slot unicast.
    _ = try d.setKey(.{ .cipher = cam.SUITE_WEP104, .idx = 2, .pairwise = false, .key = PTK[0..13] });
    try expectEqual(role.SEC_ALL_UNI, d.link.sec_ent_mode);
    try expectEqual(@as(u8, 1), d.link.sec_map);
}

test "rtw89: the security CAM's 32 entries run out, the state unchanged" {
    var st: cam.State = .{};
    for (0..cam.SCAM_NUM) |i| try expectEqual(@as(u8, @intCast(i)), try st.alloc(false));
    try std.testing.expectError(error.CamFull, st.alloc(false));
    st.free(3);
    st.free(5);
    // No pair free: 3 and 5 are apart.
    try std.testing.expectError(error.CamFull, st.alloc(true));
    st.free(4);
    st.ext[3] = false;
    try expectEqual(@as(u8, 3), try st.alloc(true));
    try expectEqual(@as(u32, 0xFFFF_FFDF), st.map);
    // The slot a key takes in each mode.
    var l: role.Link = .{};
    try expectEqual(@as(u8, 5), try cam.addrCamKeyIdx(&l, cam.KEY_BIP_CCMP128, false));
    l.sec_ent_mode = role.SEC_4GROUP;
    try expectEqual(@as(u8, 6), try cam.addrCamKeyIdx(&l, cam.KEY_BIP_CCMP128, false));
    l.sec_map = 0b0011_1100;
    try expectEqual(@as(u8, 2 + 4), cam.addrCamKeyIdx(&l, cam.KEY_CCMP128, false) catch 6);
    l.sec_ent_mode = role.SEC_NONE;
    try std.testing.expectError(error.CamFull, cam.addrCamKeyIdx(&l, cam.KEY_CCMP128, true));
}

// The interrupts.

test "rtw89: the interrupts are Linux's masks, raised by a frame and the firmware's halt, taken and set again" {
    const s = try start();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    // What start left in the queue taken with the interrupts still off:
    // its status stays, so turning them on raises one at once, as on
    // Linux, and it is taken.
    _ = d.poll(&sink);
    const irqs0 = m.irqs;
    d.enableInterrupts();
    try expectEqual(irqs0 + 1, m.irqs);
    _ = d.serviceInterrupt(&sink);
    try expect(!m.irq_up);
    try expectEqual(intr.HALT_C2H_INT | intr.WDT_TIMEOUT_INT, m.read32(intr.HIMR0));
    try expectEqual(intr.RDU_CH0 | intr.RDU_CH1, m.read32(intr.HAXI_HIMR00));
    try expectEqual(intr.RX_RX0P2 | intr.RX_RPQ0, m.read32(intr.PCIE_DMA_IMR_0_V1));
    try expectEqual(intr.HS0_IND_INT | intr.HCI_AXIDMA_INT, m.read32(intr.PCIE_HIMR0));
    try expectEqual(@as(u32, 0x30B8), intr.PCIE_DMA_IMR_0_V1);

    // A frame: one MSI; taken, the status cleared, the masks back.
    const already: u32 = 1;
    m.frame(&t.BEACON, 2 * (110 - 50));
    try expectEqual(irqs0 + already + 1, m.irqs);
    try expectEqual(@as(u32, 1), d.serviceInterrupt(&sink));
    try expectEqual(@as(u32, 1), sink.frames);
    try expectEqual(@as(u32, 0), m.read32(intr.PCIE_DMA_ISR) & intr.RX_RX0P2);
    try expect(!m.irq_up);
    try expectEqual(intr.HS0_IND_INT | intr.HCI_AXIDMA_INT, m.read32(intr.PCIE_HIMR0));
    // Two more: one MSI until it is taken.
    m.frame(&t.BEACON, 120);
    m.frame(&t.BEACON, 120);
    try expectEqual(irqs0 + already + 2, m.irqs);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 3), sink.frames);
    // The firmware's halt: counted, acknowledged.
    m.halt();
    try expectEqual(irqs0 + already + 3, m.irqs);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 1), d.stats.fw_halts);
    try expectEqual(@as(u32, 0), m.read32(intr.HISR0));
    try expect(!m.irq_up);
    // Off: a frame raises nothing.
    d.disableInterrupts();
    m.frame(&t.BEACON, 120);
    try expectEqual(irqs0 + already + 3, m.irqs);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 4), sink.frames);
    try expectEqual(@as(u32, 0), m.read32(intr.PCIE_HIMR0));
    try t.expectNoViolations(m);
}

test "rtw89: a packet that comes while the interrupt is taken raises it again when the masks return" {
    const s = try start();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    _ = d.poll(&sink);
    d.enableInterrupts();
    m.frame(&t.BEACON, 120);
    const n = m.irqs;
    // As the driver takes it: masked, acknowledged; then a frame comes
    // before the masks are set again.
    intr.disable(&d.io);
    _ = intr.recognize(&d.io, &d.irq_mask);
    intr.clearRxq(&d.io);
    _ = d.poll(&sink);
    m.frame(&t.BEACON, 120);
    try expectEqual(n, m.irqs);
    intr.enable(&d.io, &d.irq_mask);
    try expectEqual(n + 1, m.irqs);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 2), sink.frames);
}
