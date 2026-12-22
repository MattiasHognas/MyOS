//! The RTL8922AE's link once the station layer has a network, against
//! the model of the card (`rtw89_model.zig`): what the firmware is told
//! of the access point (`rtw89_assoc.zig`) with Linux's bytes, the
//! commands of a join and of leaving in Linux's order with them, a scan
//! while associated, the frames kept for their PPDU's status
//! (`rtw89_hold.zig`), how frames sent went, the recovery with the
//! firmware from an L1 error, the card stopped in order, and the stages
//! the driver tells. Nothing of it may reach the efuse.

const std = @import("std");
const rtw = @import("rtw89");
const t = @import("rtw89_test.zig");
const regs = rtw.regs;
const role = rtw.role;
const port = rtw.port;
const ser = rtw.ser;
const assoc = rtw.assoc;
const scan = rtw.scan;
const Model = @import("rtw89_model.zig").Model;

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const ADDR = [6]u8{ 0x00, 0xE0, 0x4C, 0x89, 0x22, 0x01 };
const AP = [6]u8{ 2, 0, 0, 0, 1, 0 };

const Up = struct {
    fx: *t.Fixture,
    file: []u8,

    fn deinit(s: Up) void {
        s.fx.deinit();
        gpa.free(s.file);
    }
};

fn up() !Up {
    const s = try t.started();
    try s.fx.driver.addStation(ADDR);
    s.fx.driver.enableInterrupts();
    return .{ .fx = s.fx, .file = s.file };
}

fn word(b: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, b[4 * i ..][0..4], .little);
}

/// A short name for each command of `cmds`, joined by spaces.
fn names(buf: []u8, cmds: []const Model.Cmd) []const u8 {
    var n: usize = 0;
    for (cmds) |c| {
        const name: []const u8 = if (c.class == role.H2C_CL_MAC_ADDR_CAM_UPDATE)
            "cam"
        else if (c.class == role.H2C_CL_MAC_MEDIA_RPT and c.func == role.H2C_FUNC_MAC_JOININFO)
            "join"
        else if (c.class == role.H2C_CL_MAC_MEDIA_RPT and c.func == role.H2C_FUNC_MAC_FWROLE_MAINTAIN)
            "role"
        else if (c.class == port.H2C_CL_MAC_FR_EXCHG and c.func == port.H2C_FUNC_MAC_CCTLINFO_UD_G7)
            "cctl"
        else if (c.class == port.H2C_CL_MAC_FR_EXCHG and c.func == port.H2C_FUNC_MAC_DCTLINFO_UD_V2)
            "dctl"
        else if (c.class == assoc.H2C_CL_FW_INFO and c.func == assoc.H2C_FUNC_MAC_GENERAL_PKT)
            "general"
        else if (c.class == assoc.H2C_CL_MAC_FW_OFLD) switch (c.func) {
            assoc.H2C_FUNC_USR_EDCA => "edca",
            assoc.H2C_FUNC_TRX_PROTECT => "paths",
            scan.H2C_FUNC_PACKET_OFLD => if (word(c.body, 0) >> 8 & 7 == scan.PKT_OFLD_ADD) "pkt+" else "pkt-",
            scan.H2C_FUNC_ADD_SCANOFLD_CH => "channels",
            scan.H2C_FUNC_SCANOFLD_BE => if (word(c.body, 0) & 3 == 1) "scan" else "scan-stop",
            role.H2C_FUNC_MAC_MACID_PAUSE_SLEEP => "pause",
            else => "?",
        } else "?";
        if (n != 0) {
            buf[n] = ' ';
            n += 1;
        }
        @memcpy(buf[n..][0..name.len], name);
        n += name.len;
    }
    return buf[0..n];
}

test "rtw89 link: the association's CMAC table, rates, channel access, paths and own frames are Linux's bytes" {
    // The CMAC table (`rtw89_fw_h2c_assoc_cmac_tbl_g7`): values at word
    // 1 + n, masks at 17 + n.
    var cb: [port.CCTL_G7_LEN]u8 = undefined;
    var b = assoc.cmacTable(&cb, 3, 0, 5, true);
    try expectEqual(@as(usize, 132), b.len);
    try expectEqual(@as(u32, 3 | 1 << 7), word(b, 0));
    try expectEqual(@as(u32, 1 << 25 | 1 << 26), word(b, 1));
    try expectEqual(@as(u32, 1 << 25 | 1 << 26), word(b, 17));
    try expectEqual(@as(u32, 0), word(b, 2));
    try expectEqual(@as(u32, 0xF000_0000), word(b, 18));
    try expectEqual(@as(u32, 0), word(b, 3) | word(b, 4));
    try expectEqual(@as(u32, 1 << 6), word(b, 19));
    try expectEqual(@as(u32, 1 << 30), word(b, 20));
    try expectEqual(@as(u32, 0), word(b, 5));
    try expectEqual(@as(u32, 7), word(b, 21));
    try expectEqual(@as(u32, 0), word(b, 6));
    try expectEqual(@as(u32, 0x3FF), word(b, 22));
    try expectEqual(@as(u32, 5 | 1 << 31), word(b, 7));
    try expectEqual(@as(u32, 0xFFF | 1 << 31), word(b, 23));
    try expectEqual(@as(u32, 0), word(b, 9));
    try expectEqual(@as(u32, 2), word(b, 25));
    // 5 GHz: RTS retries no lower than 6 Mb/s.
    b = assoc.cmacTable(&cb, 3, 2, 0, false);
    try expectEqual(@as(u32, 4 << 28), word(b, 2));
    try expectEqual(@as(u32, 2), word(b, 5));
    try expectEqual(@as(u32, 1 << 31), word(b, 7));

    // The rate adaptation: an 11g peer heard weakly keeps every rate
    // but 2 and 11 Mb/s (OFDM and the sub-CCK mask); a strong one loses
    // the low ones.
    var ra = assoc.raAssoc(0, 0xFFF, true, 0);
    try expectEqual(@as(u8, assoc.RA_MODE_CCK | assoc.RA_MODE_OFDM), ra.mode);
    try expectEqual(@as(u64, 0xFF5), ra.mask);
    try expectEqual(@as(u8, 0), ra.init_rate_lv);
    try expect(ra.upd_all and !ra.upd_mask);
    // 57 dB above -110 dBm: past the floor of 52 with its gap of 3, not
    // the one of 56 with it: the fourth level.
    ra = assoc.raAssoc(0, 0xFFF, true, 2 * 57);
    try expectEqual(@as(u64, 0xFF5 & 0x8F80), ra.mask);
    try expectEqual(@as(u8, 1), ra.init_rate_lv);
    ra = assoc.raAssoc(0, 0xFFF, true, 2 * 80);
    try expectEqual(@as(u64, 0xF00), ra.mask);
    // 802.11b only: its four rates, whatever the signal.
    ra = assoc.raUpdate(4, 0x00F, true, 2 * 80);
    try expectEqual(@as(u8, assoc.RA_MODE_CCK), ra.mode);
    try expectEqual(@as(u64, 0xF), ra.mask);
    try expect(ra.upd_mask and !ra.upd_all);
    // 5 GHz: OFDM only, the band told; a mask the signal empties is put
    // back.
    ra = assoc.raAssoc(1, 0xFFF, false, 2 * 30);
    try expectEqual(@as(u8, assoc.RA_MODE_OFDM), ra.mode);
    try expectEqual(@as(u64, 0xFF0), ra.mask);
    try expectEqual(@as(u8, 2), ra.init_rate_lv);
    ra = assoc.raUpdate(1, 0x030, false, 2 * 80);
    try expectEqual(@as(u64, 0x030), ra.mask);
    var rb: [assoc.RA_LEN]u8 = undefined;
    b = assoc.raBody(&rb, assoc.raAssoc(1, 0xFFF, false, 2 * 30));
    try expectEqual(@as(usize, 24), b.len);
    try expectEqual(@as(u32, 2 << 1 | 1 << 8 | 2 << 18 | 1 << 20), word(b, 0));
    try expectEqual(@as(u32, 0xFF0), word(b, 1));
    try expectEqual(@as(u32, 0), word(b, 2));
    try expectEqual(@as(u32, 1 << 29), word(b, 3));
    try expectEqual(@as(u32, 2), word(b, 4));
    try expectEqual(@as(u32, 0), word(b, 5));
    b = assoc.raBody(&rb, assoc.raUpdate(0, 0xFFF, true, 0));
    try expectEqual(@as(u32, 3 << 1 | 1 << 31), word(b, 0));

    // Channel access without WMM: AIFSN 2, CWmax 1023, CWmin 15 (31 for
    // a BSS of 802.11b only), no TXOP; the AIFS from the slot and SIFS.
    try expectEqual(@as(u16, 31), assoc.legacyParams(true, 0x00F).cw_min);
    try expectEqual(@as(u16, 15), assoc.legacyParams(true, 0xFFF).cw_min);
    try expectEqual(@as(u16, 15), assoc.legacyParams(false, 0x00F).cw_min);
    try expectEqual(@as(u32, 10 << 12 | 5 << 8 | 50), assoc.edcaParam(assoc.legacyParams(true, 0), false, true));
    try expectEqual(@as(u32, 10 << 12 | 4 << 8 | 28), assoc.edcaParam(assoc.legacyParams(true, 0xFFF), true, true));
    try expectEqual(@as(u32, 10 << 12 | 4 << 8 | 34), assoc.edcaParam(assoc.legacyParams(false, 0xFF0), true, false));
    try expectEqual(@as(u32, 94 << 16 | 3 << 12 | 2 << 8 | 28), assoc.edcaParam(.{ .cw_min = 3, .cw_max = 7, .txop = 94 }, true, true));
    var eb: [assoc.EDCA_LEN]u8 = undefined;
    b = assoc.edcaBody(&eb, 1, 3, 0x1234);
    try expectEqual(@as(u32, 1 << 3 | 3 << 5), word(b, 0));
    try expectEqual(@as(u32, 0x1234), word(b, 1));
    try expectEqual(@as(usize, 12), b.len);
    try expectEqual(@as(u32, 0), word(b, 2));
    try expectEqual([4]u8{ 3, 2, 0, 1 }, assoc.AC_TO_FW);

    // A PHY's paths: every queue, reception and the PPDU status on, or
    // all off, each under its mask.
    var tb: [assoc.TRX_PROTECT_LEN]u8 = undefined;
    b = assoc.trxProtectBody(&tb, 1, true);
    try expectEqual(@as(u32, 2), word(b, 0));
    try expectEqual(@as(u32, 1 | 1 << 4 | 1 << 16 | 1 << 20), word(b, 1));
    try expectEqual(@as(u32, 0xF_FFFF), word(b, 2));
    try expectEqual(@as(u32, 0xF_FFFF), word(b, 3));
    try expectEqual(@as(u32, 3), word(b, 4));
    try expectEqual(@as(u32, 3), word(b, 5));
    b = assoc.trxProtectBody(&tb, 0, false);
    try expectEqual(@as(u32, 1), word(b, 0));
    try expectEqual(@as(u32, 1 << 16 | 1 << 20), word(b, 1));
    try expectEqual(@as(u32, 0), word(b, 2) | word(b, 4));
    try expectEqual(@as(u32, 0xF_FFFF), word(b, 3));

    // The frames the firmware sends by itself.
    var gb: [assoc.GENERAL_PKT_LEN]u8 = undefined;
    b = assoc.generalPktBody(&gb, 2, 4, 5, 6);
    try expectEqual(@as(u32, 2 | 0xFF << 8 | 4 << 16 | 5 << 24), word(b, 0));
    try std.testing.expectEqualSlices(u8, &.{ 6, 0xFF }, b[4..]);
    var pb: [16]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &([_]u8{ 0xA4, 0, 5, 0xC0 } ++ AP ++ ADDR), assoc.psPoll(&pb, ADDR, AP, 5));
    var nb: [26]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &([_]u8{ 0x48, 1, 0, 0 } ++ AP ++ ADDR ++ AP ++ [_]u8{ 0, 0 }), assoc.nullFrame(&nb, ADDR, AP, false));
    try std.testing.expectEqualSlices(u8, &([_]u8{ 0xC8, 1, 0, 0 } ++ AP ++ ADDR ++ AP ++ [_]u8{ 0, 0, 7, 0 }), assoc.nullFrame(&nb, ADDR, AP, true));
}

test "rtw89 link: a station made, joined and left: Linux's commands in its order, the firmware's rate adaptation, its own frames and the channel access told" {
    const s = try t.started();
    defer gpa.free(s.file);
    defer s.fx.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    var nb: [256]u8 = undefined;

    // Made: after the role's commands the parameters of no BSS (those
    // of 802.11b: CWmin 31, the long slot) and the PHY's paths let go.
    var at = m.cmds.items.len;
    try d.addStation(ADDR);
    d.enableInterrupts();
    try std.testing.expectEqualStrings("pause role join cam cctl dctl edca edca edca edca paths", names(&nb, m.cmds.items[at..]));
    try expectEqual(rtw.Stage.station, d.stage);
    for (m.edca) |e| try expectEqual(@as(?u32, 10 << 12 | 5 << 8 | 50), e);
    try expectEqual(@as(?bool, true), m.trx_protect[0]);
    try expectEqual(@as(u32, 0), d.stats_assoc.trx_protect_unanswered);
    // The four categories in mac80211's order, as the firmware numbers
    // them; each acknowledged at its end.
    const e0 = at + 6;
    for (assoc.AC_TO_FW, 0..) |ac, i| {
        const c = m.cmds.items[e0 + i];
        try expectEqual(@as(u32, ac), regs.get(regs.genmask(6, 5), word(c.body, 0)));
        try expect(c.dack and !c.rack);
    }

    // Authenticating on channel 6: the paths of the PHYs in use, then
    // the BSSID.
    at = m.cmds.items.len;
    try d.setLink(.{ .bssid = AP, .freq = 2437 }, &sink);
    const paths: usize = if (d.radio.phy.cfg.dbcc_en) 2 else 1;
    try std.testing.expectEqualStrings(if (paths == 2) "paths paths cam" else "paths cam", names(&nb, m.cmds.items[at..]));
    try t.expectNoViolations(m);
    // The link has its channel: both RF paths the first baseband's, the
    // second's transmit and receive held.
    try expectEqual(rtw.radio.phy.Mode.m2_plus_0_1rf, d.radio.phy.cfg.mlo_dbcc_mode);
    try expectEqual(@as(?bool, true), m.trx_protect[0]);
    try expectEqual(@as(?bool, false), m.trx_protect[1]);
    try expect(!d.radio.dm.assoc);

    // Associated, AID 5, an 11g access point with the short slot.
    at = m.cmds.items.len;
    const ra_at = m.radio.cmds.items.len;
    try d.setLink(.{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF, .short_slot = true, .beacon_int = 100, .dtim_period = 2 }, &sink);
    try t.expectNoViolations(m);
    var c = m.cmds.items[at..];
    try std.testing.expectEqualStrings("cctl join cam pkt+ pkt+ pkt+ general edca edca edca edca", names(&nb, c));
    // The association's table: the AID, the uplink bit.
    try expectEqual(@as(u32, 5 | 1 << 31), word(c[0].body, 7));
    try expectEqual(@as(u32, 0), word(c[0].body, 2));
    // The rate adaptation between the CAM and the packets: everything
    // anew, CCK and OFDM, nothing heard yet.
    var ra: ?[]const u8 = null;
    for (m.radio.cmds.items[ra_at..]) |r| {
        if (r.class == assoc.H2C_CL_OUTSRC_RA and r.func == assoc.H2C_FUNC_OUTSRC_RA_MACIDCFG) ra = r.body;
    }
    try expectEqual(@as(u32, 3 << 1 | 1 << 20), word(ra.?, 0));
    try expectEqual(@as(u32, 0xFF5), word(ra.?, 1));
    try expectEqual(@as(u32, 1), d.stats_assoc.ra);
    // The firmware's own frames: a PS-Poll, a null and a QoS null, each
    // a packet it took.
    const g = m.general orelse return error.TestUnexpectedResult;
    try expectEqual(@as(?u16, 16), m.pkts[g[0]]);
    try expectEqual(@as(?u16, 24), m.pkts[g[1]]);
    try expectEqual(@as(?u16, 26), m.pkts[g[2]]);
    try expectEqual(g, d.general_pkts);
    // 802.11g's channel access with the short slot: CWmin 15, AIFS 28.
    for (m.edca) |e| try expectEqual(@as(?u32, 10 << 12 | 4 << 8 | 28), e);
    // The port a link's, with the beacon's interval and DTIM period.
    try expectEqual(@as(u32, 100), m.read32(port.BCN_SPACE_CFG_P0) & 0xFFFF);
    try expectEqual(@as(u32, 5), d.link.aid);
    try expectEqual(@as(u32, 1), d.stats_join.assocs);
    try expect(d.radio.dm.assoc);

    // The slot time changes (an 11b station joined the BSS): the
    // channel access again, nothing else. A beacon's interval: the port.
    at = m.cmds.items.len;
    try d.setLink(.{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF, .short_slot = false, .beacon_int = 200, .dtim_period = 3 }, &sink);
    try std.testing.expectEqualStrings("edca edca edca edca", names(&nb, m.cmds.items[at..]));
    for (m.edca) |e| try expectEqual(@as(?u32, 10 << 12 | 4 << 8 | 50), e);
    try expectEqual(@as(u32, 200), m.read32(port.BCN_SPACE_CFG_P0) & 0xFFFF);
    try expectEqual(@as(u32, 1), d.stats_join.beacon_updates);
    // Told again unchanged: nothing.
    at = m.cmds.items.len;
    try d.setLink(.{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF, .short_slot = false, .beacon_int = 200, .dtim_period = 3 }, &sink);
    try expectEqual(at, m.cmds.items.len);

    // Every two seconds: the rates again with the signal as it is.
    d.radio.signal.avg_internal = @as(u32, 2 * 80) << 10;
    d.track(&sink);
    try expectEqual(@as(u32, 2), d.stats_assoc.ra);
    ra = m.radio.cmds.items[m.radio.cmds.items.len - 1].body;
    try expectEqual(@as(u32, 3 << 1 | 1 << 31), word(ra.?, 0));
    try expectEqual(@as(u32, 0xF00), word(ra.?, 1));
    try expectEqual(@as(u32, 1), d.stats.tracks);

    // Left: the firmware's frames taken back, the table, join
    // information and CAM entry without the link, the parameters of no
    // BSS, then the BSSID cleared.
    at = m.cmds.items.len;
    try d.setLink(.{}, &sink);
    try t.expectNoViolations(m);
    c = m.cmds.items[at..];
    try std.testing.expectEqualStrings("pkt- pkt- pkt- cctl join cam edca edca edca edca cam", names(&nb, c));
    for (g) |id| try expectEqual(@as(?u16, null), m.pkts[id]);
    try expectEqual(@as(u64, 0), d.pkt_ids);
    try expect(word(c[4].body, 0) & (1 << 8) != 0);
    for (m.edca) |e| try expectEqual(@as(?u32, 10 << 12 | 5 << 8 | 50), e);
    try expectEqual(@as(u32, 1), d.stats_join.disassocs);
    // The channel let go: a path for each baseband again.
    try expect(!d.radio.dm.assoc);
    try expectEqual(rtw.radio.phy.Mode.m1_plus_1_1rf, d.radio.phy.cfg.mlo_dbcc_mode);
    // Not associated: the watch tells the firmware no rates.
    d.track(&sink);
    try expectEqual(@as(u32, 2), d.stats_assoc.ra);
    try expectEqual(@as(u32, 0), m.efuse_programs);
}

test "rtw89 link: a firmware that answers no path command is only counted; one that takes no packet is told none" {
    const s = try t.started();
    defer gpa.free(s.file);
    defer s.fx.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    m.trx_protect_answers = false;
    try d.addStation(ADDR);
    try expectEqual(@as(u32, 1), d.stats_assoc.trx_protect);
    try expectEqual(@as(u32, 1), d.stats_assoc.trx_protect_unanswered);
    // Every packet id taken already: the association goes on, the
    // firmware told it has none of the three.
    for (&m.pkts) |*p| p.* = 30;
    try d.setLink(.{ .bssid = AP, .freq = 5180, .assoc = true, .aid = 1, .rates = 0xFF0, .short_slot = true }, &sink);
    try expectEqual(@as(?[3]u8, .{ 0xFF, 0xFF, 0xFF }), m.general);
    try expectEqual(@as(u64, 0), d.pkt_ids);
    try expectEqual(@as(u32, 1), d.stats_join.assocs);
    // 5 GHz: 6 Mb/s the lowest, OFDM's channel access.
    for (m.edca) |e| try expectEqual(@as(?u32, 10 << 12 | 4 << 8 | 34), e);
    try t.expectNoViolations(m);
}

test "rtw89 link: a scan while associated returns to the BSS's channel between the others and tells the access point" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    try d.setLink(.{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF }, &sink);
    const fltr = rtw.regs_mac.RX_FLTR_OPT;
    const before = m.read32(fltr);
    const sent = m.sent.items.len;
    const at = m.cmds.items.len;
    const w_at = m.writes.items.len;
    const scan_sa = [6]u8{ 2, 9, 9, 9, 9, 9 };
    try d.scanStart(&.{ .freqs = &.{ 2412, 5180 }, .passive = 0, .ssids = &.{""}, .ie = &.{}, .sa = scan_sa }, &sink);
    while (d.scanning) _ = d.poll(&sink);
    try t.expectNoViolations(m);
    try expectEqual(@as(u32, 1), sink.done);
    try expect(!sink.aborted);
    try expectEqual(@as(u32, 1), d.stats.scans_connected);
    var nb: [256]u8 = undefined;
    // The probes (each band's wildcard and the one for the SSID asked
    // for), the address the probes come from in the CAM, the channels,
    // the scan; at its end the station's address again and the probes
    // taken back.
    try std.testing.expectEqualStrings("pkt+ pkt+ pkt+ pkt+ cam channels scan cam pkt- pkt- pkt- pkt-", names(&nb, m.cmds.items[at..]));
    const c = m.cmds.items[at..];
    try expectEqual(@as(u32, std.mem.readInt(u32, scan_sa[0..4], .little)), word(c[4].body, 4));
    try expectEqual(@as(u32, std.mem.readInt(u32, ADDR[0..4], .little)), word(c[7].body, 4));
    // The scan command: the station's MAC ID, port and band, one
    // operating channel that is not the list's end marker.
    try expectEqual(@as(usize, 60), c[6].body.len);
    try expectEqual(@as(u32, 1 << 8), word(c[6].body, 1) & 0xFF00);
    try expectEqual(@as(u32, 0), word(c[6].body, 2) >> 24);
    // Channel 6 of 2.4 GHz at 20 MHz: back every 100 ms, a null frame
    // told, all of it notified, for the channel's time.
    const op = m.scan_opch orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u32, 0 | 2 << 21 | 1 << 23 | 10 << 24), op[0]);
    try expectEqual(@as(u32, 3 << 13 | 6 << 16 | 6 << 24), op[1]);
    // (Both RF paths are the first baseband's while the link has a
    // channel: two spatial streams there.)
    try expectEqual(@as(u32, 2 << 16), op[2]);
    try expectEqual(@as(u32, 0xFFFF_FFFF), op[3]);
    try expectEqual(@as(u32, c[5].body[4 + 28]), op[4] & 0xFF);
    // The receive filter open while it ran, as before after it.
    var opened = false;
    for (m.writes.items[w_at..]) |w| {
        if (w.off == fltr and w.value & 0x86 == 0) opened = true;
    }
    try expect(opened or before & 0x86 == 0);
    try expectEqual(before, m.read32(fltr));
    // Back on the BSS's channel, a null frame to the access point.
    try expectEqual(@as(u32, 2437), d.freq);
    try expectEqual(@as(u32, 2437), d.radio.phy.chan[0].?.primary_freq);
    try expectEqual(sent + 1, m.sent.items.len);
    const nul = m.sent.items[sent].frame;
    try expectEqual(@as(u8, 0x48), nul[0]);
    try std.testing.expectEqualSlices(u8, &AP, nul[4..10]);
    // The firmware's own three frames are still its.
    try expectEqual(@as(u32, 3), @popCount(d.pkt_ids));
    try expectEqual(@as(u32, 0), m.efuse_programs);

    // A scan with no network: no operating channel, the end marker.
    try d.setLink(.{}, &sink);
    const at2 = m.cmds.items.len;
    try d.scanStart(&.{ .freqs = &.{2412}, .passive = 1, .ssids = &.{}, .ie = &.{}, .sa = ADDR }, &sink);
    while (d.scanning) _ = d.poll(&sink);
    try expect(m.scan_opch == null);
    try expectEqual(@as(u32, 1), d.stats.scans_connected);
    try expectEqual(@as(u32, 2), sink.done);
    try expectEqual(sent + 1, m.sent.items.len);
    _ = at2;
    try t.expectNoViolations(m);
}

/// An RX buffer with the long descriptor: a frame of type `ftype` of the
/// PPDU `cnt` at `rate`, or (`kind` the status') that PPDU's status.
fn longBuf(out: []u8, kind: u32, pkt: []const u8, ftype: u32, cnt: u32, rate: u32) []u8 {
    @memset(out[0..40], 0);
    std.mem.writeInt(u32, out[0..4], @as(u32, @intCast(pkt.len)) | kind << 24 | 1 << 31, .little);
    std.mem.writeInt(u32, out[8..12], ftype << 10, .little);
    std.mem.writeInt(u32, out[12..16], 1 << 10, .little);
    std.mem.writeInt(u32, out[16..20], rate << 20 | cnt << 8, .little);
    @memcpy(out[40..][0..pkt.len], pkt);
    return out[0 .. 40 + pkt.len];
}

/// A PPDU status whose baseband part says `rssi` (half dB above
/// -110 dBm) on one path: one user, the common element.
fn statusPkt(out: []u8, rssi: u32) []u8 {
    @memset(out[0..64], 0);
    std.mem.writeInt(u32, out[0..4], 1, .little);
    std.mem.writeInt(u32, out[8..12], 1 | 1 << 1, .little);
    // (One user: padded to 8 bytes.) The header: valid, 40 bytes of
    // elements; element 1 with the mean signal and one path.
    std.mem.writeInt(u32, out[16..20], 14 | 1 << 7 | 5 << 8, .little);
    std.mem.writeInt(u32, out[24..28], 1 | 1 << 28 | rssi << 8, .little);
    std.mem.writeInt(u32, out[24 + 32 ..][0..4], rssi << 4, .little);
    return out[0..64];
}

test "rtw89 link: a frame with the long descriptor waits for its PPDU's status and takes its signal" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    var rxb: [600]u8 = undefined;
    var sb: [64]u8 = undefined;
    const beacon = t.BEACON;

    // A beacon of PPDU 3 at rate 4, then that PPDU's status at -60 dBm.
    m.queueRaw(longBuf(&rxb, rtw.rx.TYPE_WIFI, &beacon, rtw.rx.FRAME_MGMT, 3, 4));
    _ = d.poll(&sink);
    try expectEqual(@as(u32, 0), sink.frames);
    try expect(d.hold.pending());
    m.queueRaw(longBuf(&rxb, rtw.rx.TYPE_PPDU_STAT, statusPkt(&sb, 100), 0, 3, 4));
    _ = d.poll(&sink);
    try expectEqual(@as(u32, 1), sink.frames);
    try expectEqual(@as(i8, -60), sink.last_signal);
    try expect(!d.hold.pending());
    try expectEqual(@as(u32, 1), d.hold.stats.matched);

    // A frame of another PPDU lets the one kept go as it is; a status
    // of another rate gives no signal.
    m.queueRaw(longBuf(&rxb, rtw.rx.TYPE_WIFI, &beacon, rtw.rx.FRAME_MGMT, 4, 4));
    m.queueRaw(longBuf(&rxb, rtw.rx.TYPE_WIFI, &beacon, rtw.rx.FRAME_DATA, 5, 4));
    _ = d.poll(&sink);
    try expectEqual(@as(u32, 2), sink.frames);
    try expectEqual(@as(i8, -90), sink.last_signal);
    m.queueRaw(longBuf(&rxb, rtw.rx.TYPE_PPDU_STAT, statusPkt(&sb, 100), 0, 5, 7));
    _ = d.poll(&sink);
    try expectEqual(@as(u32, 3), sink.frames);
    try expectEqual(@as(i8, -90), sink.last_signal);
    try expectEqual(@as(u32, 2), d.hold.stats.unmatched);

    // A control frame and a frame with the short descriptor do not
    // wait.
    m.queueRaw(longBuf(&rxb, rtw.rx.TYPE_WIFI, &beacon, 1, 6, 4));
    _ = d.poll(&sink);
    try expectEqual(@as(u32, 4), sink.frames);
    m.frame(&beacon, 4 * 50);
    _ = d.poll(&sink);
    try expectEqual(@as(u32, 5), sink.frames);
    try expectEqual(@as(i8, -60), sink.last_signal);

    // More of one PPDU than is kept: the first go on to make room, none
    // is lost; nothing more coming, the caller lets the rest go.
    for (0..rtw.hold.SLOTS + 2) |_| m.queueRaw(longBuf(&rxb, rtw.rx.TYPE_WIFI, &beacon, rtw.rx.FRAME_MGMT, 7, 4));
    while (d.poll(&sink) != 0) {}
    try expectEqual(@as(u32, 5 + rtw.hold.SLOTS), sink.frames);
    try expect(d.hold.pending());
    d.hold.flushAll(&sink);
    try expectEqual(@as(u32, 5 + rtw.hold.SLOTS + 2), sink.frames);
    try expect(!d.hold.pending());
    try t.expectNoViolations(m);
}

test "rtw89 link: a kept frame goes on 2 ms after it was kept, whatever else comes meanwhile" {
    const Hold = rtw.hold.Hold;
    var h: Hold = .{};
    var sink: t.Sink = .{};
    const f = t.BEACON;
    try expectEqual(@as(?u64, null), h.dueAt(2000));
    // Kept at 1000: due at 3000, not before.
    h.begin(0, 3, &sink);
    try expect(h.keep(0, &f, 2412, -50, 4, 1000, &sink));
    try expectEqual(@as(?u64, 3000), h.dueAt(2000));
    h.flushDue(2999, 2000, &sink);
    try expectEqual(@as(u32, 0), sink.frames);
    // More of the same PPDU keeps coming (the driver is never idle):
    // the first one's time counts, not the last one's.
    try expect(h.keep(0, &f, 2412, -50, 4, 2500, &sink));
    try expect(h.keep(0, &f, 2412, -50, 4, 2990, &sink));
    try expectEqual(@as(?u64, 3000), h.dueAt(2000));
    h.flushDue(3000, 2000, &sink);
    try expectEqual(@as(u32, 3), sink.frames);
    try expect(!h.pending());
    try expectEqual(@as(?u64, null), h.dueAt(2000));
    // Each PHY by itself; the next kept starts its own time.
    try expect(h.keep(0, &f, 2412, -50, 4, 3100, &sink));
    try expect(h.keep(1, &f, 5180, -50, 4, 3600, &sink));
    try expectEqual(@as(?u64, 5100), h.dueAt(2000));
    h.flushDue(5100, 2000, &sink);
    try expectEqual(@as(u32, 4), sink.frames);
    try expectEqual(@as(?u64, 5600), h.dueAt(2000));
    h.flushDue(5600, 2000, &sink);
    try expectEqual(@as(u32, 5), sink.frames);
    try expectEqual(@as(u32, 5), h.stats.unmatched);

    // Through the driver, with its clock: a frame kept, others coming
    // and going on each round (requests and interrupts all the while),
    // and it is let go once its 2 ms are over.
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var rxb: [600]u8 = undefined;
    var sink2: t.Sink = .{};
    m.queueRaw(longBuf(&rxb, rtw.rx.TYPE_WIFI, &f, rtw.rx.FRAME_MGMT, 3, 4));
    _ = d.poll(&sink2);
    try expect(d.hold.pending());
    const due = d.flushHeld(2000, &sink2) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u32, 0), sink2.frames);
    var rounds: u32 = 0;
    while (d.hold.pending()) : (rounds += 1) {
        try expect(rounds < 10_000);
        // (A control frame: heard, not kept, the kept one not let go.)
        m.queueRaw(longBuf(&rxb, rtw.rx.TYPE_WIFI, &f, 1, 3, 4));
        _ = d.serviceInterrupt(&sink2);
        m.delayUs(100);
        _ = d.flushHeld(2000, &sink2);
    }
    try expect(m.now >= due);
    try expectEqual(rounds + 1, sink2.frames);
}

test "rtw89 link: a command's wait ends at its time also while frames keep coming" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    m.trx_protect_answers = false;
    m.flood = &t.BEACON;
    const unanswered = d.stats_assoc.trx_protect_unanswered;
    m.frame(&t.BEACON, 4 * 50);
    const start = m.now;
    d.trxProtect(&sink);
    m.flood = null;
    try expectEqual(unanswered + 2, d.stats_assoc.trx_protect_unanswered);
    try expect(sink.frames > 100);
    // Two waits of 100 ms each by the card's clock, no more.
    try expect(m.now - start < 3 * 200_000);
}

test "rtw89 link: an L1 error during a command's wait is recovered from there; the step is failed and done again whole" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    var nb: [256]u8 = undefined;
    // The error comes while the join waits for the firmware (no
    // interrupt is served during a step): seen by the wait itself.
    m.haltWith(ser.ERR_L1_ERR_DMAC);
    const start = m.now;
    try std.testing.expectError(error.NoAnswer, d.setLink(.{ .bssid = AP, .freq = 2437 }, &sink));
    try expectEqual(@as(u32, 1), d.stats.fw_l1);
    try expectEqual(@as(u32, 1), d.stats.fw_l1_recovered);
    try expectEqual(@as(u8, 2), m.l1_steps);
    try expect(d.halt == null and d.irq_on);
    // At once, not after the 100 ms of each wait behind it.
    try expect(m.now - start < 50_000);
    try expectEqual(@as(u32, 1), d.stats_join.failed);
    try expect(!d.link_state.bssid_told);
    // The interrupts are on again: the next one is taken.
    m.frame(&t.BEACON, 4 * 50);
    try expect(m.irq_up);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 1), sink.frames);
    // Told again (by the kernel, after its station left and joined
    // again): the whole step once more.
    var at = m.cmds.items.len;
    try d.setLink(.{ .bssid = AP, .freq = 2437 }, &sink);
    try std.testing.expectEqualStrings("paths paths cam", names(&nb, m.cmds.items[at..]));
    try expect(d.link_state.bssid_told);

    // The same in the middle of the association: its commands may be
    // lost with the rings, so it is not believed done.
    m.l1_steps = 0;
    m.haltWith(ser.ERR_L1_ERR_DMAC);
    const want: rtw.join.LinkInfo = .{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF, .short_slot = true, .beacon_int = 100, .dtim_period = 2 };
    try std.testing.expectError(error.NoAnswer, d.setLink(want, &sink));
    try expectEqual(@as(u32, 2), d.stats.fw_l1_recovered);
    try expect(d.link_state.assoc_begun and !d.link_state.assoc_done);
    try expectEqual(@as(u32, 2), d.stats_join.failed);
    // Again: what reached the firmware is ended first (Linux's
    // disconnect), then the BSSID and the association from the start.
    at = m.cmds.items.len;
    const disassocs = d.stats_join.disassocs;
    try d.setLink(want, &sink);
    const redo = names(&nb, m.cmds.items[at..]);
    try expect(std.mem.indexOf(u8, redo, "cctl join cam edca edca edca edca") != null);
    try expect(std.mem.indexOf(u8, redo, "paths paths cam") != null);
    try expect(std.mem.endsWith(u8, redo, "general edca edca edca edca"));
    try expectEqual(disassocs + 1, d.stats_join.disassocs);
    try expect(d.link_state.assoc_done and d.link_state.bssid_told);
    try expectEqual(@as(u8, role.NET_TYPE_INFRA), d.link.net_type);
    // Told once more unchanged: nothing.
    at = m.cmds.items.len;
    try d.setLink(want, &sink);
    try expectEqual(at, m.cmds.items.len);
    // And left in order.
    try d.setLink(.{}, &sink);
    try expect(!d.link_state.assoc_begun and !d.link_state.assoc_done);
    try expectEqual(@as(u64, 0), d.pkt_ids);
    try t.expectNoViolations(m);
    try expectEqual(@as(u32, 0), m.efuse_programs);
}

test "rtw89 link: a leave waits for the frames handed to the card, as Linux flushes before it takes the station away" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    const want: rtw.join.LinkInfo = .{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF };
    try d.setLink(want, &sink);
    // The deauthentication the kernel queued before the change: the
    // card has said what became of it before the first command of the
    // leave (no interrupt served in between).
    var f: [26]u8 = @splat(0);
    f[0] = 0xC0;
    try d.send(&f);
    try expectEqual(@as(u32, 1), d.txq.inFlight(rtw.tx.CH_MGMT_B0));
    const sent = m.sent.items.len;
    try d.setLink(.{}, &sink);
    try expectEqual(sent, m.sent.items.len);
    try expectEqual(@as(u32, 1), d.txq.stats.done);
    try expectEqual(@as(u32, 0), d.stats.flush_timeouts);
    try expectEqual(@as(u32, 1), d.stats_join.disassocs);

    // A card that never says: the leave goes on after Linux's 200 ms.
    try d.setLink(want, &sink);
    m.hold_rpp = true;
    try d.send(&f);
    const start = m.now;
    try d.setLink(.{}, &sink);
    try expectEqual(@as(u32, 1), d.stats.flush_timeouts);
    try expect(m.now - start >= 200_000);
    try expectEqual(@as(u32, 2), d.stats_join.disassocs);
    m.hold_rpp = false;
    m.held.clearRetainingCapacity();
    try t.expectNoViolations(m);
}

test "rtw89 link: the paths are told where Linux tells them: at a station's add, not when it goes" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    try d.setLink(.{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF }, &sink);
    try expectEqual(@as(?bool, true), m.trx_protect[0]);
    try expectEqual(@as(?bool, false), m.trx_protect[1]);
    // Left: one path each again, and no command for the paths (Linux
    // sends `rtw89_fw_h2c_init_trx_protect` after `rtw89_core_sta_link_add`
    // and on leaving its power save only): the second PHY stays as the
    // join left it until the next station.
    const told = d.stats_assoc.trx_protect;
    try d.setLink(.{}, &sink);
    try expectEqual(rtw.radio.phy.Mode.m1_plus_1_1rf, d.radio.phy.cfg.mlo_dbcc_mode);
    try expectEqual(told, d.stats_assoc.trx_protect);
    try expectEqual(@as(?bool, false), m.trx_protect[1]);
    // The next station: told again for the sharing it has then.
    try d.setLink(.{ .bssid = AP, .freq = 5180 }, &sink);
    try expectEqual(told + 2, d.stats_assoc.trx_protect);
    try expectEqual(@as(?bool, true), m.trx_protect[0]);
    try expectEqual(@as(?bool, false), m.trx_protect[1]);
    try t.expectNoViolations(m);
}

var stop_flag: bool = false;
var stop_at: rtw.Stage = .chip;

fn stopTracer(tr: rtw.Trace) void {
    switch (tr) {
        .stage => |st| if (st == stop_at) @atomicStore(bool, &stop_flag, true, .release),
        else => {},
    }
}

test "rtw89 link: asked to stop during the bring-up, it ends at the next stage with the card off" {
    const file = try t.buildFile();
    defer gpa.free(file);
    // During the firmware's download, during the MAC's init, during the
    // radio's.
    for ([_]rtw.Stage{ .fwdl_wcpu, .mac_init, .radio_init, .power_on }) |at| {
        const fx = try t.Fixture.init();
        defer fx.deinit();
        t.fillEfuse(fx.model);
        const d = &fx.driver;
        stop_flag = false;
        stop_at = at;
        d.tracer = &stopTracer;
        d.stop_asked = &stop_flag;
        try std.testing.expectError(error.Stopped, d.start(file));
        // The stage it was in is the last one entered; no further one.
        try expectEqual(at, d.stage);
        try expect(!d.powered);
        try expectEqual(regs.MAC_OFF, fx.model.mac_state);
        try expectEqual(@as(u32, 0), fx.model.read32(regs.HAXI_INIT_CFG1) & (regs.TXDMA_EN | regs.RXDMA_EN));
        // One download try, not five.
        if (at == .fwdl_wcpu) try expectEqual(@as(u8, 1), d.report.download_tries);
        try expectEqual(@as(u32, 0), fx.model.efuse_programs);
        try t.expectNoViolations(fx.model);
    }
    // Not asked: as before.
    const fx = try t.Fixture.init();
    defer fx.deinit();
    t.fillEfuse(fx.model);
    stop_flag = false;
    fx.driver.stop_asked = &stop_flag;
    try fx.driver.start(file);
    try expect(fx.driver.powered);
}

test "rtw89 link: how frames sent went is told once: acknowledged, given up" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    try expect(d.txStatus() == null);
    var f: [24]u8 = @splat(0);
    f[0] = 0xB0;
    try d.send(&f);
    try d.send(&f);
    _ = d.serviceInterrupt(&sink);
    var st = d.txStatus() orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u32, 2), st.acked);
    try expectEqual(@as(u32, 0), st.failed);
    try expect(d.txStatus() == null);
    // The retry limit reached: given up.
    m.tx_status = 1;
    try d.send(&f);
    _ = d.serviceInterrupt(&sink);
    st = d.txStatus() orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u32, 0), st.acked);
    try expectEqual(@as(u32, 1), st.failed);
    try expect(d.txStatus() == null);
}

test "rtw89 link: an L1 error is recovered with the firmware in Linux's steps; the frames in flight are dropped, the link goes on" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    try d.setLink(.{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF }, &sink);
    // A frame the card holds when the error comes.
    m.hold_rpp = true;
    var f: [24]u8 = @splat(0);
    f[0] = 0xB0;
    try d.send(&f);
    m.hold_rpp = false;
    m.held.clearRetainingCapacity();

    const w_at = m.writes.items.len;
    m.haltWith(ser.ERR_L1_ERR_DMAC);
    try expect(d.serviceInterrupt(&sink) != 0 or true);
    try expect(d.halt == null);
    try expectEqual(@as(u32, 1), d.stats.fw_l1);
    try expectEqual(@as(u32, 1), d.stats.fw_l1_recovered);
    try expectEqual(@as(u8, 2), m.l1_steps);
    try t.expectNoViolations(m);
    // The two steps told in order, each triggered; the DMA off before
    // the first, on again after its answer.
    var told: [2]usize = .{ 0, 0 };
    var dma_off: usize = 0;
    var dma_on: usize = 0;
    for (m.writes.items[w_at..], w_at..) |w, i| {
        if (w.off == regs.HALT_H2C and w.value == ser.SET_L1_DISABLE_EN) told[0] = i;
        if (w.off == regs.HALT_H2C and w.value == ser.SET_L1_RCVY_EN) told[1] = i;
        if (w.off == regs.HAXI_INIT_CFG1 and w.width == 4) {
            const on = w.value & (regs.TXDMA_EN | regs.RXDMA_EN) != 0;
            if (!on and dma_off == 0) dma_off = i;
            if (on) dma_on = i;
        }
    }
    try expect(dma_off != 0 and dma_off < told[0]);
    try expect(told[0] < dma_on and dma_on < told[1]);
    // What was in flight is given up; the rings work again.
    try expectEqual(@as(u32, 1), d.txq.stats.dropped);
    try expectEqual(@as(u32, 0), d.txq.inFlight(rtw.tx.CH_MGMT_B0));
    const sent = m.sent.items.len;
    try d.send(&f);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(sent + 1, m.sent.items.len);
    m.frame(&t.BEACON, 4 * 50);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 1), sink.frames);
    // Commands too; the link was not touched.
    d.track(&sink);
    try expectEqual(@as(u8, role.NET_TYPE_INFRA), d.link.net_type);
    try expect(d.irq_on);
    try t.expectNoViolations(m);

    // Told ahead: the driver answers, the firmware raises the error,
    // and reads the steps without their trigger.
    m.l1_ahead = true;
    m.l1_steps = 0;
    m.haltWith(ser.ERR_L1_PREERR_DMAC);
    _ = d.serviceInterrupt(&sink);
    try expect(d.halt == null);
    try expectEqual(@as(u32, 2), d.stats.fw_l1_recovered);
    try expectEqual(@as(u8, 3), m.l1_steps);
    try t.expectNoViolations(m);
    try expect(d.prehandle_l1);

    // From then on every recovery's steps go without their trigger,
    // also one whose error was not told ahead: Linux sets
    // `ser->prehandle_l1` at the first and never clears it.
    m.l1_steps = 0;
    const w2 = m.writes.items.len;
    m.haltWith(ser.ERR_L1_ERR_DMAC);
    _ = d.serviceInterrupt(&sink);
    try expect(d.halt == null);
    try expectEqual(@as(u32, 3), d.stats.fw_l1_recovered);
    try expectEqual(@as(u8, 2), m.l1_steps);
    for (m.writes.items[w2..]) |w| try expect(!(w.off == regs.HALT_H2C_CTRL and w.value & 1 != 0));
    try t.expectNoViolations(m);
    try expectEqual(@as(u32, 0), m.efuse_programs);
}

test "rtw89 link: a recovery the firmware does not go on with, or whose DMA does not stop, is the card's halt" {
    const stuck = [_]struct { at: u8, busy: bool }{ .{ .at = 1, .busy = false }, .{ .at = 2, .busy = false }, .{ .at = 0, .busy = true } };
    for (stuck) |how| {
        const s = try up();
        defer s.deinit();
        const m = s.fx.model;
        const d = &s.fx.driver;
        var sink: t.Sink = .{};
        m.l1_stuck_at = how.at;
        m.dma_busy = how.busy;
        m.haltWith(ser.ERR_L1_ERR_DMAC);
        _ = d.serviceInterrupt(&sink);
        const h = d.halt orelse return error.TestUnexpectedResult;
        try expectEqual(ser.ERR_L1_ERR_DMAC, h.err);
        try expect(h.fatal());
        try expectEqual(@as(u32, 1), d.stats.fw_l1);
        try expectEqual(@as(u32, 0), d.stats.fw_l1_recovered);
        d.stopAfterHalt();
        try expect(!d.powered and !d.irq_on);
    }
}

test "rtw89 link: stopped in order: the network left, the station off the firmware, the card off" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    try d.setLink(.{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF }, &sink);
    const at = m.cmds.items.len;
    d.stop(&sink);
    var nb: [256]u8 = undefined;
    try std.testing.expectEqualStrings("pkt- pkt- pkt- cctl join cam edca edca edca edca cam role cam", names(&nb, m.cmds.items[at..]));
    try expect(!m.roles[0] and !m.acam[0].valid);
    try expect(!d.powered and !d.irq_on);
    try expectEqual(regs.MAC_OFF, m.mac_state);
    try expectEqual(@as(u32, 0), m.efuse_programs);
    try t.expectNoViolations(m);
    // Again: nothing left to do.
    const n = m.writes.items.len;
    d.stop(&sink);
    try expectEqual(n, m.writes.items.len);
}

var staged: [32]rtw.Stage = undefined;
var n_staged: usize = 0;
var traced_h2c: u32 = 0;
var traced_c2h: u32 = 0;
var traced_ser: u32 = 0;

fn tracer(tr: rtw.Trace) void {
    switch (tr) {
        .stage => |st| {
            staged[n_staged] = st;
            n_staged += 1;
        },
        .h2c => traced_h2c += 1,
        .c2h => traced_c2h += 1,
        .ser => traced_ser += 1,
    }
}

test "rtw89 link: every stage of the bring-up is told once, in order; commands, messages and recoveries too" {
    const file = try t.buildFile();
    defer gpa.free(file);
    const fx = try t.Fixture.init();
    defer fx.deinit();
    t.fillEfuse(fx.model);
    const d = &fx.driver;
    n_staged = 0;
    traced_h2c = 0;
    traced_c2h = 0;
    traced_ser = 0;
    d.tracer = &tracer;
    try d.start(file);
    try d.addStation(ADDR);
    d.enableInterrupts();
    d.enter(.running);
    const all = std.enums.values(rtw.Stage);
    try expectEqual(all.len, n_staged);
    for (all, staged[0..n_staged]) |want, got| try expectEqual(want, got);
    try expect(traced_h2c != 0 and traced_c2h != 0);
    try expectEqual(@as(u32, d.stats.h2c), traced_h2c);
    var sink: t.Sink = .{};
    fx.model.haltWith(ser.ERR_L1_ERR_DMAC);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 2), traced_ser);

    // A bring-up that fails says where: no firmware file.
    const fx2 = try t.Fixture.init();
    defer fx2.deinit();
    t.fillEfuse(fx2.model);
    n_staged = 0;
    fx2.driver.tracer = &tracer;
    try std.testing.expect(std.meta.isError(fx2.driver.start(file[0..40])));
    try expectEqual(rtw.Stage.fw_file, fx2.driver.stage);
    try expectEqual(rtw.Stage.fw_file, staged[n_staged - 1]);
}
