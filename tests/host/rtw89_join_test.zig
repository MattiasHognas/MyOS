//! The RTL8922AE's station joining, against the model of the card
//! (`rtw89_model.zig`): its port's registers and its default CMAC and
//! DMAC tables as Linux sets them, the commands of a join and of leaving
//! in Linux's order (`rtw89_join.zig`), and the firmware's halt and
//! watchdog handled as Linux classes them (`rtw89_ser.zig`).

const std = @import("std");
const rtw = @import("rtw89");
const t = @import("rtw89_test.zig");
const regs = rtw.regs;
const role = rtw.role;
const port = rtw.port;
const ser = rtw.ser;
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

/// The station's network set, the frames heard meanwhile dropped.
fn link(d: anytype, want: rtw.join.LinkInfo) !void {
    var sink: t.Sink = .{};
    try d.setLink(want, &sink);
}

var core_buf: [32]Model.Cmd = undefined;

/// The commands of the role among `cmds`: join information and address
/// CAM entries (`rtw89_link_test.zig` has the others of a join).
fn core(cmds: []const Model.Cmd) []const Model.Cmd {
    var n: usize = 0;
    for (cmds) |c| {
        const join_info = c.class == role.H2C_CL_MAC_MEDIA_RPT and c.func == role.H2C_FUNC_MAC_JOININFO;
        if (join_info or c.class == role.H2C_CL_MAC_ADDR_CAM_UPDATE) {
            core_buf[n] = c;
            n += 1;
        }
    }
    return core_buf[0..n];
}

fn word(b: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, b[4 * i ..][0..4], .little);
}

test "rtw89: the default CMAC table is Linux's g7 one, the DMAC table's v2 every field cleared" {
    var c: [port.CCTL_G7_LEN]u8 = undefined;
    const b = port.defaultCmac(&c, 3);
    try expectEqual(@as(usize, 132), b.len);
    try expectEqual(@as(u32, 3 | 1 << 7), word(b, 0));
    // w0 to w7 and their masks (m at 17 + n).
    try expectEqual(@as(u32, 4), word(b, 1));
    try expectEqual(@as(u32, 0xFFF7_FFFF), word(b, 17));
    try expectEqual(@as(u32, 4 | 0xa << 16 | 4 << 28), word(b, 2));
    try expectEqual(@as(u32, 0xFFFF_FFFF), word(b, 18));
    try expectEqual(@as(u32, 0), word(b, 3) | word(b, 4));
    try expectEqual(@as(u32, 0xFFFF_0000), word(b, 5));
    try expectEqual(@as(u32, 0xFFFF_DFFF), word(b, 21));
    try expectEqual(@as(u32, 0x2AA), word(b, 6));
    try expectEqual(@as(u32, 0xFFFF_7FFF), word(b, 22));
    try expectEqual(@as(u32, 0xb << 12), word(b, 7));
    try expectEqual(@as(u32, 0x80FF_FFFF), word(b, 23));
    try expectEqual(@as(u32, 1 | 1 << 3 | 1 << 8 | 1 << 15 | 0xb << 16), word(b, 8));
    try expectEqual(@as(u32, 0xEFFF_EFFF), word(b, 24));
    try expectEqual(@as(u32, 0xFFFF), word(b, 25));
    try expectEqual(@as(u32, 0), word(b, 26) | word(b, 27) | word(b, 28) | word(b, 29) | word(b, 30));
    try expectEqual(@as(u32, 0xFFFF_FFFF), word(b, 31));
    try expectEqual(@as(u32, 0x0FFF_FFFF), word(b, 32));

    var d: [port.DCTL_V2_LEN]u8 = undefined;
    const e = port.defaultDmac(&d, 3);
    try expectEqual(@as(u32, 3 | 1 << 7), word(e, 0));
    for (1..17) |i| try expectEqual(@as(u32, 0), word(e, i));
    try expectEqual(@as(u32, 0xFFFF_FFE0), word(e, 17 + 4));
    try expectEqual(@as(u32, 0xFFFF_FF0F), word(e, 17 + 5));
    try expectEqual(@as(u32, 0xFFFF), word(e, 17 + 12));
    try expectEqual(@as(u32, 0), word(e, 17 + 13) | word(e, 17 + 15));
}

test "rtw89: the station's port and tables follow Linux's vif_init: the port first, the tables after the CAM" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    try t.expectNoViolations(m);
    // The port on, no link, listening only.
    const cfg = m.read32(port.PORT_CFG_P0);
    try expect(cfg & port.PORT_FUNC_EN != 0);
    try expectEqual(@as(u32, 0), cfg & (port.NET_TYPE_MASK | port.RX_BSSID_FIT_EN | port.TSF_UDT_EN | port.BCNTX_EN | port.TBTT_PROHIB_EN));
    try expectEqual(@as(u32, 100), m.read32(port.BCN_SPACE_CFG_P0) & 0xFFFF);
    try expectEqual(@as(u32, 2 | 200 << 16), m.read32(port.TBTT_PROHIB_P0) & 0x0FFF_00FF);
    try expectEqual(@as(u32, 160), m.read32(port.BCNERLYINT_CFG_P0) & 0xFFF);
    try expectEqual(@as(u16, 5), m.read16(port.TBTTERLYINT_CFG_P0) & 0xFFF);
    try expectEqual(@as(u16, 1 << 8), m.read16(port.TBTT_AGG_P0) & 0xFF00);
    try expectEqual(@as(u8, 0), m.read8(port.P0MB_HGQ_WINDOW_CFG_0));
    try expectEqual(@as(u8, 3), m.read8(port.WMTX_MOREDATA_TSFT_STMP_CTL) & 3);
    // The port's registers before the first command of the station, the
    // tables last: the CMAC's with its end acknowledged.
    var first_cmd: usize = 0;
    for (m.cmds.items, 0..) |c, i| if (c.class == role.H2C_CL_MAC_FW_OFLD and c.func == role.H2C_FUNC_MAC_MACID_PAUSE_SLEEP) {
        first_cmd = i;
    };
    var port_at: usize = 0;
    for (m.writes.items, 0..) |w, i| if (w.off == port.PORT_CFG_P0) {
        port_at = i;
    };
    try expect(port_at < m.cmds.items[first_cmd].at);
    var n: usize = 0;
    for (m.cmds.items, 0..) |c, i| if (c.class == port.H2C_CL_MAC_FR_EXCHG and c.func == port.H2C_FUNC_MAC_DCTLINFO_UD_V2) {
        n = i + 1;
    };
    try expect(n >= 2 and n - 2 > first_cmd);
    try expectEqual(@as(u8, port.H2C_FUNC_MAC_CCTLINFO_UD_G7), m.cmds.items[n - 2].func);
    try expect(m.cmds.items[n - 2].dack);
    try expectEqual(@as(u8, port.H2C_FUNC_MAC_DCTLINFO_UD_V2), m.cmds.items[n - 1].func);
    try expect(!m.cmds.items[n - 1].dack and !m.cmds.items[n - 1].rack);
    try expectEqual(@as(u32, 1), m.cctls);
}

test "rtw89: a join: the BSSID to the address CAM before its frames, then the join information, the CAM with the AID, the port linked; leaving undoes it" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var at = m.cmds.items.len;

    // Authenticating: the BSSID known.
    try link(d, .{ .bssid = AP, .freq = 2437 });
    try t.expectNoViolations(m);
    var c = core(m.cmds.items[at..]);
    try expectEqual(@as(usize, 1), c.len);
    try expectEqual(@as(u8, role.H2C_CL_MAC_ADDR_CAM_UPDATE), c[0].class);
    // The BSSID as the peer and in the BSSID CAM, no link yet.
    try expectEqual(@as(u32, 0x0122 | 2 << 16), word(c[0].body, 5));
    try expectEqual(@as(u32, 1 << 16), word(c[0].body, 6));
    try expectEqual(@as(u32, 0), regs.get(regs.genmask(2, 1), word(c[0].body, 2)));
    try expectEqual(@as(u32, 1 | 0x3F << 2 | 2 << 16), word(c[0].body, 13));
    try expectEqual(@as(u32, 2437), d.home_freq);
    // The radio on it and the channel calibrated, before the BSS's
    // frames.
    try expectEqual(@as(u32, 2437), d.radio.phy.chan[0].?.primary_freq);
    try expectEqual(rtw.radio.rfk.Result.ok, d.radio.rfk.results[@backingInt(rtw.radio.rfk.Kind.iqk)]);
    // Told again unchanged: nothing.
    at = m.cmds.items.len;
    try link(d, .{ .bssid = AP, .freq = 2437 });
    try expectEqual(at, m.cmds.items.len);

    // Associated, AID 5.
    at = m.cmds.items.len;
    try link(d, .{ .bssid = AP, .freq = 2437, .assoc = true, .aid = 5, .rates = 0xFFF });
    try t.expectNoViolations(m);
    c = core(m.cmds.items[at..]);
    try expectEqual(@as(usize, 2), c.len);
    try expectEqual(@as(u8, role.H2C_FUNC_MAC_JOININFO), c[0].func);
    // Joined (no dis_conn), the infrastructure network type.
    try expectEqual(@as(u32, 0), word(c[0].body, 0) & (1 << 8));
    try expectEqual(@as(u32, role.NET_TYPE_INFRA), regs.get(regs.genmask(25, 24), word(c[0].body, 0)));
    try expectEqual(@as(u8, role.H2C_CL_MAC_ADDR_CAM_UPDATE), c[1].class);
    try expectEqual(@as(u32, 5), word(c[1].body, 9) & 0xFFF);
    try expectEqual(@as(u32, 2), regs.get(regs.genmask(2, 1), word(c[1].body, 2)));
    // The port after them: linked, the BSSID filter and the TSF's update on.
    const cfg = m.read32(port.PORT_CFG_P0);
    try expectEqual(@as(u32, 2), regs.get(port.NET_TYPE_MASK, cfg));
    try expect(cfg & port.RX_BSSID_FIT_EN != 0 and cfg & port.TSF_UDT_EN != 0 and cfg & port.TBTT_PROHIB_EN != 0);
    var last_port: usize = 0;
    for (m.writes.items, 0..) |w, i| if (w.off == port.PORT_CFG_P0) {
        last_port = i;
    };
    try expect(last_port > c[1].at);
    try expectEqual(@as(u32, 1), d.stats_join.assocs);

    // Left: unlinked (join information and CAM), then the BSSID cleared.
    at = m.cmds.items.len;
    try link(d, .{});
    try t.expectNoViolations(m);
    c = core(m.cmds.items[at..]);
    try expectEqual(@as(usize, 3), c.len);
    try expectEqual(@as(u8, role.H2C_FUNC_MAC_JOININFO), c[0].func);
    try expect(word(c[0].body, 0) & (1 << 8) != 0);
    try expectEqual(@as(u32, 0), word(c[1].body, 9) & 0xFFF);
    try expectEqual(@as(u32, 0x0122), word(c[2].body, 5));
    try expectEqual(@as(u32, 0), word(c[2].body, 6));
    try expectEqual(@as(u32, 1), d.stats_join.disassocs);
    try expectEqual(@as(u8, role.NET_TYPE_NO_LINK), d.link.net_type);

    // Straight to another AP while associated: the old one left first.
    try link(d, .{ .bssid = AP, .assoc = true, .aid = 1, .rates = 0xFFF });
    const other = [6]u8{ 2, 0, 0, 0, 2, 0 };
    at = m.cmds.items.len;
    try link(d, .{ .bssid = other, .assoc = true, .aid = 7, .rates = 0xFFF });
    c = core(m.cmds.items[at..]);
    try expectEqual(@as(usize, 5), c.len);
    try expectEqual(@as(u8, role.H2C_FUNC_MAC_JOININFO), c[0].func);
    try expect(word(c[0].body, 0) & (1 << 8) != 0);
    try expectEqual(@as(u32, 7), word(c[4].body, 9) & 0xFFF);
    try t.expectNoViolations(m);
}

test "rtw89: the firmware's halt: its code read and cleared, L0 only counted, L1, L2 and a crash stop the card" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};

    // L0: the firmware's own.
    m.haltWith(ser.ERR_L0_ERR_CMAC0);
    _ = d.serviceInterrupt(&sink);
    try expect(d.halt == null);
    try expectEqual(@as(u32, 1), d.stats.fw_l0);
    try expectEqual(@as(u32, 0), m.read32(regs.HALT_C2H) | m.read32(regs.HALT_C2H_CTRL));

    // A halt whose code never comes: Linux only warns.
    m.halt();
    _ = d.serviceInterrupt(&sink);
    try expect(d.halt == null);
    try expectEqual(@as(u32, 2), d.stats.fw_halts);

    // An assertion: its scenario's code, fatal.
    m.haltWith(3 << 28 | 0x1234);
    _ = d.serviceInterrupt(&sink);
    const h = d.halt orelse return error.TestUnexpectedResult;
    try expectEqual(ser.ERR_ASSERTION, h.err);
    try expectEqual(ser.Level.l2, h.level);
    try expectEqual(@as(u32, 0), m.read32(regs.HALT_C2H) | m.read32(regs.HALT_C2H_CTRL));

    // Stopped: frames in flight dropped, interrupts off, powered off.
    m.hold_rpp = true;
    var f: [24]u8 = @splat(0);
    f[0] = 0xB0;
    try d.send(&f);
    d.stopAfterHalt();
    try expect(!d.powered and !d.irq_on);
    try expectEqual(@as(u32, 1), d.txq.stats.dropped);
    try expectEqual(@as(u32, 0), d.txq.inFlight(rtw.tx.CH_MGMT_B0));
    try t.expectNoViolations(m);
}

test "rtw89: the watchdog is an L2 error; Linux's levels for the codes" {
    const s = try up();
    defer s.deinit();
    var sink: t.Sink = .{};
    s.fx.model.watchdog();
    _ = s.fx.driver.serviceInterrupt(&sink);
    const h = s.fx.driver.halt orelse return error.TestUnexpectedResult;
    try expectEqual(ser.ERR_L2_ERR_WDT_TIMEOUT_INT, h.err);
    try expect(h.fatal());
    try expectEqual(@as(u32, 1), s.fx.driver.stats.watchdogs);

    try expectEqual(ser.Level.l0, ser.level(ser.ERR_L0_RESET_DONE));
    try expectEqual(ser.Level.l1, ser.level(ser.ERR_L1_ERR_DMAC));
    try expectEqual(ser.Level.l1, ser.level(ser.ERR_L0_PROMOTE_TO_L1));
    try expectEqual(ser.Level.l2, ser.level(ser.ERR_L1_PROMOTE_TO_L2));
    try expectEqual(ser.Level.l2, ser.level(0x2300));
    try expectEqual(ser.Level.l2, ser.level(ser.ERR_RXI300));
    try expectEqual(ser.Level.unknown, ser.level(0x0500));
    try expect(!(ser.Halt{ .err = 0x500, .level = .unknown }).fatal());
}
