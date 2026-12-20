//! The RTL8922AE's driver sending and receiving frames, against the model
//! of the card (`rtw89_model.zig`): the WD's bytes against Linux's layout
//! (`rtw89_core_fill_txdesc_v2` and the `BE_TXD_*` fields, worked out by
//! hand from them), the frame's address entries, the TX rings' wrap, the
//! release reports giving the pages back and their statuses counted, and
//! received data frames handed on as Linux hands them to mac80211 with
//! software decryption.

const std = @import("std");
const rtw = @import("rtw89");
const t = @import("rtw89_test.zig");
const tx = rtw.tx;
const pci = rtw.pci;
const rxdata = rtw.rxdata;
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

/// The driver started, its station made, on 2412 MHz.
fn up() !Up {
    const s = try t.started();
    const d = &s.fx.driver;
    try d.addStation(ADDR);
    d.enableInterrupts();
    try tune(d, 2412);
    return .{ .fx = s.fx, .file = s.file };
}

/// The radio put on channel `freq`, the frames heard meanwhile dropped.
fn tune(d: anytype, freq: u32) !void {
    var sink: t.Sink = .{};
    try expect(d.setChannelFreq(freq, &sink));
}

fn word(b: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, b[4 * i ..][0..4], .little);
}

/// An authentication frame to the AP, sequence number `seq`.
fn auth(buf: *[30]u8, seq: u12) []const u8 {
    @memset(buf, 0);
    buf[0] = 0xB0;
    @memcpy(buf[4..10], &AP);
    @memcpy(buf[10..16], &ADDR);
    @memcpy(buf[16..22], &AP);
    std.mem.writeInt(u16, buf[22..24], @as(u16, seq) << 4, .little);
    return buf;
}

test "rtw89: a management frame's WD is Linux's: its queue and channel, the band's lowest rate, no fallback" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var b: [30]u8 = undefined;
    const f = auth(&b, 0x123);
    try d.send(f);
    try t.expectNoViolations(m);
    try expectEqual(@as(usize, 1), m.sent.items.len);
    const sf = m.sent.items[0];
    try expectEqual(@as(u32, tx.CH_MGMT_B0), sf.ch);
    try std.testing.expectEqualSlices(u8, f, sf.frame);
    const wd = &sf.wd;
    // Body: info on, channel 8, no header length, a WD page; one address
    // entry; queue B0_MGMT (0x12), 30 bytes, MAC ID 0; its sequence
    // number, an MLD software frame; the rate given: CCK 1 Mb/s.
    try expectEqual(@as(u32, 1 << 22 | 8 << 16 | 1 << 7), word(wd, 0));
    try expectEqual(@as(u32, 1 << 26), word(wd, 1));
    try expectEqual(@as(u32, 0x12 << 17 | 30), word(wd, 2));
    try expectEqual(@as(u32, 0x123 | 1 << 13), word(wd, 3));
    try expectEqual(@as(u32, 0), word(wd, 4) | word(wd, 5) | word(wd, 6));
    try expectEqual(@as(u32, 1 << 31), word(wd, 7));
    // Info: data fallback off; RTS for a unicast frame, by the hardware.
    try expectEqual(@as(u32, 1 << 10), word(wd, 8));
    try expectEqual(@as(u32, 0), word(wd, 9) | word(wd, 10) | word(wd, 11));
    try expectEqual(@as(u32, 1 << 27 | 1 << 31), word(wd, 12));
    // At 5 GHz: OFDM 6 Mb/s.
    try tune(d, 5180);
    try d.send(f);
    try expectEqual(@as(u32, 1 << 31 | 4 << 16), word(&m.sent.items[1].wd, 7));
}

test "rtw89: a QoS data frame goes on its TID's access category, its header's length given, the firmware's rate" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    try tune(d, 5180);
    // QoS data to a group address, TID 5, sequence 7: 26-byte header,
    // then 8 bytes of LLC and payload.
    var f: [34]u8 = @splat(0);
    f[0] = 0x88;
    f[1] = 0x01;
    @memset(f[4..10], 0xFF);
    @memcpy(f[10..16], &ADDR);
    @memcpy(f[16..22], &AP);
    std.mem.writeInt(u16, f[22..24], 7 << 4, .little);
    f[24] = 5;
    try d.send(&f);
    try t.expectNoViolations(m);
    const wd = &m.sent.items[0].wd;
    try expectEqual(@as(u32, tx.CH_ACH2), m.sent.items[0].ch);
    try expectEqual(@as(u32, 1 << 22 | 2 << 16 | 13 << 11 | 1 << 7), word(wd, 0));
    // VI_0 (2), the TID's second, 34 bytes.
    try expectEqual(@as(u32, 1 << 23 | 2 << 17 | 34), word(wd, 2));
    try expectEqual(@as(u32, 7), word(wd, 3));
    try expectEqual(@as(u32, 0), word(wd, 7));
    // Fallback on, its floor OFDM 6; no RTS to a group.
    try expectEqual(@as(u32, 0), word(wd, 8));
    try expectEqual(@as(u32, 4 << 16), word(wd, 9));
    try expectEqual(@as(u32, 1 << 31), word(wd, 12));
    // Plain data (no QoS) on BE's channel.
    var p: [32]u8 = @splat(0);
    p[0] = 0x08;
    p[1] = 0x01;
    @memcpy(p[4..10], &AP);
    try d.send(&p);
    try expectEqual(@as(u32, tx.CH_ACH0), m.sent.items[1].ch);
    try expectEqual(@as(u32, 12), (word(&m.sent.items[1].wd, 0) >> 11) & 0x1F);
}

test "rtw89: a long frame is in pieces of 2044 bytes, the last marked, the high address selected" {
    var out: [60]u8 = undefined;
    var n: u8 = 0;
    try expectEqual(@as(?usize, 12), tx.fillAddrInfo(&out, 3000, 0x1_2345_6780, &n));
    try expectEqual(@as(u8, 2), n);
    try expectEqual(@as(u16, 2044 | 1 << 11), std.mem.readInt(u16, out[0..2], .little));
    try expectEqual(@as(u16, 0x6780), std.mem.readInt(u16, out[2..4], .little));
    try expectEqual(@as(u16, 0x2345), std.mem.readInt(u16, out[4..6], .little));
    try expectEqual(@as(u16, 956 | 1 << 11 | 1 << 15), std.mem.readInt(u16, out[6..8], .little));
    try expectEqual(@as(u32, 0x2345_6780 + 2044), std.mem.readInt(u16, out[8..10], .little) | @as(u32, std.mem.readInt(u16, out[10..12], .little)) << 16);
    // Through the card: gathered whole.
    const s = try up();
    defer s.deinit();
    const big = try gpa.alloc(u8, tx.MAX_FRAME);
    defer gpa.free(big);
    for (big, 0..) |*x, i| x.* = @truncate(i * 7);
    var b: [30]u8 = undefined;
    @memcpy(big[0..24], auth(&b, 1)[0..24]);
    try s.fx.driver.send(big);
    try t.expectNoViolations(s.fx.model);
    try std.testing.expectEqualSlices(u8, big, s.fx.model.sent.items[0].frame);
    // Longer than a slot: refused.
    const too = try gpa.alloc(u8, tx.MAX_FRAME + 1);
    defer gpa.free(too);
    @memcpy(too[0..24], big[0..24]);
    try std.testing.expectError(error.BadFrame, s.fx.driver.send(too));
}

test "rtw89: the TX ring wraps, each page given back by its release report, the statuses counted" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    var b: [30]u8 = undefined;
    // More frames than the ring has descriptors, a few at a time.
    var sent: u32 = 0;
    while (sent < pci.TX_LEN * 2 + 3) : (sent += 1) {
        try d.send(auth(&b, @intCast(sent & 0xFFF)));
        if (sent % 5 == 4) _ = d.serviceInterrupt(&sink);
    }
    _ = d.serviceInterrupt(&sink);
    try t.expectNoViolations(m);
    try expectEqual(sent, @as(u32, @intCast(m.sent.items.len)));
    try expectEqual(sent, d.txq.stats.done);
    try expectEqual(@as(u32, 0), d.txq.inFlight(tx.CH_MGMT_B0));
    try expectEqual(@as(u32, 0), d.txq.stats.bad_rpp);
    // The sequence numbers the card saw are the pages', in turn.
    for (m.sent.items[0..tx.SLOTS], 0..) |sf, i| try expectEqual(@as(u16, @intCast(i)), sf.seq);
    // Statuses: out of retries, dropped.
    m.tx_status = tx.TX_RETRY_LIMIT;
    try d.send(auth(&b, 1));
    m.tx_status = tx.TX_MACID_DROP;
    try d.send(auth(&b, 2));
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 1), d.txq.stats.retry_limit);
    try expectEqual(@as(u32, 1), d.txq.stats.dropped);
}

test "rtw89: with every page in flight a frame is refused until the reports come" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    var b: [30]u8 = undefined;
    m.hold_rpp = true;
    for (0..tx.SLOTS) |i| try d.send(auth(&b, @intCast(i)));
    try std.testing.expectError(error.TxFull, d.send(auth(&b, 99)));
    try expectEqual(@as(u32, 1), d.txq.stats.full);
    try expectEqual(@as(u32, tx.SLOTS), d.txq.inFlight(tx.CH_MGMT_B0));
    // Data goes on its own channel meanwhile.
    var p: [32]u8 = @splat(0);
    p[0] = 0x08;
    try d.send(&p);
    m.releaseHeld();
    _ = d.serviceInterrupt(&sink);
    try t.expectNoViolations(m);
    try expectEqual(@as(u32, 0), d.txq.inFlight(tx.CH_MGMT_B0));
    try expectEqual(@as(u32, tx.SLOTS + 1), d.txq.stats.done);
    try d.send(auth(&b, 100));
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 0), d.txq.inFlight(tx.CH_MGMT_B0));
    // Reports for pages not in flight (on the management queue, and on
    // the beacon queue, which maps to the first data channel): counted,
    // nothing given back.
    m.releaseReports(&.{ 5 << 16 | 0x12 << 8, 3 << 16 | 0x10 << 8 });
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 2), d.txq.stats.bad_rpp);
    try expectEqual(@as(u32, tx.SLOTS + 2), d.txq.stats.done);
}

test "rtw89: received data frames: protected ones handed on as they are, one the card decrypted dropped, A-MPDU's MPDUs in order" {
    const s = try up();
    defer s.deinit();
    const m = s.fx.model;
    const d = &s.fx.driver;
    var sink: t.Sink = .{};
    // A protected data frame from the AP, for software decryption: the
    // card's security type CCMP (6), `SW_DEC`.
    var f: [48]u8 = @splat(0xA5);
    f[0] = 0x08;
    f[1] = 0x42;
    @memcpy(f[4..10], &ADDR);
    m.next_d3 = 6 | 1 << 9;
    m.frame(&f, 0);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 1), sink.frames);
    try std.testing.expectEqualSlices(u8, &f, sink.last[0..f.len]);
    // Decrypted by the card (it holds no keys): dropped.
    m.next_d3 = 6 | 1 << 8;
    m.frame(&f, 0);
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 1), sink.frames);
    try expectEqual(@as(u32, 1), d.stats.rx_decrypted);
    // An A-MPDU's three MPDUs, each in its buffer: all, in order.
    for (0..3) |i| {
        f[22] = @intCast(i << 4);
        m.next_d3 = 1 << 11 | 1 << 9;
        m.frame(&f, 0);
    }
    _ = d.serviceInterrupt(&sink);
    try expectEqual(@as(u32, 4), sink.frames);
    try expectEqual(@as(u8, 2 << 4), sink.last[22]);
    try t.expectNoViolations(m);
}

test "rtw89: a received descriptor's flags read as Linux's query_rxdesc_v2 reads them" {
    var buf: [24]u8 = @splat(0);
    std.mem.writeInt(u32, buf[12..16], 9 | 1 << 8 | 1 << 11 | 1 << 13, .little);
    const fl = rxdata.flags(&buf).?;
    try expectEqual(@as(u8, 9), fl.sec_type);
    try expect(fl.hw_dec and !fl.sw_dec and fl.ampdu and fl.amsdu and fl.decrypted());
    std.mem.writeInt(u32, buf[12..16], 1 << 8 | 1 << 9, .little);
    try expect(!rxdata.flags(&buf).?.decrypted());
    try expect(rxdata.flags(buf[0..15]) == null);
}

test "rtw89: the queue a frame takes and the channel it maps to, as Linux's tables" {
    try expectEqual(@as(u8, tx.QSEL_BE_0), tx.qselOfTid(0));
    try expectEqual(@as(u8, tx.QSEL_BE_0), tx.qselOfTid(3));
    try expectEqual(@as(u8, tx.QSEL_BK_0), tx.qselOfTid(1));
    try expectEqual(@as(u8, tx.QSEL_VO_0), tx.qselOfTid(7));
    try expect(tx.tidIndicate(3) and !tx.tidIndicate(0) and tx.tidIndicate(7) and !tx.tidIndicate(6));
    try expectEqual(@as(u8, 0), tx.chDma(0x0c));
    try expectEqual(@as(u8, 3), tx.chDma(0x07));
    try expectEqual(@as(u8, 8), tx.chDma(tx.QSEL_B0_MGMT));
    try expectEqual(@as(u8, 11), tx.chDma(tx.QSEL_B1_HI));
    // Headers: management, a 4-address QoS data frame, too short.
    try expectEqual(@as(usize, 24), tx.headerLen(&([_]u8{ 0xB0, 0 } ++ @as([22]u8, @splat(0)))));
    try expectEqual(@as(usize, 32), tx.headerLen(&([_]u8{ 0x88, 0x03 } ++ @as([30]u8, @splat(0)))));
    try expectEqual(@as(usize, 0), tx.headerLen(&([_]u8{ 0x08, 0 } ++ @as([10]u8, @splat(0)))));
}
