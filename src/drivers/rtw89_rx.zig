//! What the RTL8922AE hands the host in its RX queue: each buffer an RX
//! descriptor (`struct rtw89_rxdesc_short_v2`, or the long one) and a
//! packet of a kind it names: a received frame, a report, a C2H message
//! from the firmware (`rtw89_core_query_rxdesc_v2`, `rtw89_core_rx` in
//! Linux's `core.c`); and a C2H message's header (`rtw89_fw_c2h_parse_attr`).

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const ppdu = @import("rtw89_ppdu.zig");

/// The packet kinds (`enum rtw89_core_rx_type`).
pub const TYPE_WIFI: u8 = 0;
pub const TYPE_PPDU_STAT: u8 = 1;
pub const TYPE_C2H: u8 = 10;

const SHORT_SIZE = 24;
const LONG_SIZE = 40;
const PHY_RPT_SIZE = 8;

const RPKT_LEN = regs.genmask(13, 0);
const SHIFT = regs.genmask(15, 14);
const DRV_INFO_SZ = regs.genmask(19, 18);
const HDR_CNV_SZ = regs.genmask(21, 20);
const PHY_RPT_SZ = regs.genmask(23, 22);
const RPKT_TYPE = regs.genmask(29, 24);
const BB_SEL = regs.bit(30);
const LONG_RXD = regs.bit(31);
const FRAME_TYPE = regs.genmask(11, 10);
const CRC32_ERR = regs.bit(6);
const ICV_ERR = regs.bit(7);
const A1_MATCH = regs.bit(10);
const PHY_RSSI = regs.genmask(11, 0);
const MAC_ID = regs.genmask(7, 0);
const RX_DATARATE = regs.genmask(31, 20);
const PPDU_CNT = regs.genmask(10, 8);
/// `enum rtw89_rx_frame_type`.
pub const FRAME_MGMT: u2 = 0;
pub const FRAME_DATA: u2 = 2;

/// One RX descriptor, read.
pub const Desc = struct {
    kind: u8,
    /// The packet, within the buffer.
    payload: []const u8,
    /// The second PHY's (the second band's).
    bb_sel: bool,
    crc_err: bool,
    icv_err: bool,
    addr1_match: bool,
    /// The station the MAC took the frame to be of, and its rate
    /// (`enum rtw89_hw_rate`).
    mac_id: u8,
    data_rate: u16,
    /// The signal in dBm from the PHY's report the descriptor carries,
    /// when it carries one.
    rssi_dbm: ?i8,
    /// The long descriptor; the frame's type (`enum rtw89_rx_frame_type`:
    /// 0 management, 1 control, 2 data); and which PPDU it was in, a
    /// count the PPDU's status packet repeats.
    long: bool,
    frame_type: u2,
    ppdu_cnt: u8,
};

fn word(b: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, b[4 * i ..][0..4], .little);
}

/// The descriptor at the start of `buf` (the bytes after the buffer's
/// info word), or null when what it says does not fit the buffer.
pub fn parse(buf: []const u8) ?Desc {
    if (buf.len < SHORT_SIZE) return null;
    const d0 = word(buf, 0);
    const d3 = word(buf, 3);
    const long = d0 & LONG_RXD != 0;
    const rxd_len: usize = if (long) LONG_SIZE else SHORT_SIZE;
    const shift: usize = regs.get(SHIFT, d0) << 1;
    const drv: usize = regs.get(DRV_INFO_SZ, d0) << 3;
    const phy: usize = regs.get(PHY_RPT_SZ, d0) << 3;
    const cnv: usize = regs.get(HDR_CNV_SZ, d0) << 4;
    const size: usize = regs.get(RPKT_LEN, d0);
    const start = rxd_len + shift + drv + phy + cnv;
    if (start > buf.len or size > buf.len - start) return null;
    var rssi: ?i8 = null;
    if (phy == PHY_RPT_SIZE and rxd_len + PHY_RPT_SIZE <= buf.len) {
        // `rtw8922a_phy_rpt_to_rssi`: quarter dB steps above -110.
        rssi = ppdu.phyRptToDbm(regs.get(PHY_RSSI, std.mem.readInt(u32, buf[rxd_len..][0..4], .little)));
    }
    return .{
        .kind = @intCast(regs.get(RPKT_TYPE, d0)),
        .payload = buf[start..][0..size],
        .bb_sel = d0 & BB_SEL != 0,
        .crc_err = d3 & CRC32_ERR != 0,
        .icv_err = d3 & ICV_ERR != 0,
        .addr1_match = d3 & A1_MATCH != 0,
        .mac_id = @intCast(regs.get(MAC_ID, word(buf, 2))),
        .data_rate = @intCast(regs.get(RX_DATARATE, word(buf, 4))),
        .rssi_dbm = rssi,
        .long = long,
        .frame_type = @intCast(regs.get(FRAME_TYPE, word(buf, 2))),
        .ppdu_cnt = @intCast(regs.get(PPDU_CNT, word(buf, 4))),
    };
}

/// A C2H message's header (`struct rtw89_c2h_hdr`): its category, class
/// and function, its length with the header.
pub const C2H_HDR_LEN = 8;
pub const C2h = struct {
    cat: u8,
    class: u8,
    func: u8,
    /// The whole message, header included, as long as it says.
    msg: []const u8,
};

/// The categories and the classes and functions the driver acts on
/// (`enum rtw89_fw_c2h_category`, `rtw89_mac_c2h_*`).
pub const C2H_CAT_MAC: u8 = 1;
pub const C2H_CLASS_INFO: u8 = 0;
pub const C2H_CLASS_OFLD: u8 = 1;
pub const C2H_FUNC_REC_ACK: u8 = 0;
pub const C2H_FUNC_DONE_ACK: u8 = 1;
pub const C2H_FUNC_LOG: u8 = 2;
pub const C2H_FUNC_PKT_OFLD_RSP: u8 = 2;
pub const C2H_FUNC_SCANOFLD_RSP: u8 = 9;

pub fn parseC2h(p: []const u8) ?C2h {
    if (p.len < C2H_HDR_LEN) return null;
    const w0 = word(p, 0);
    const len: usize = regs.get(regs.genmask(13, 0), word(p, 1));
    if (len < C2H_HDR_LEN or len > p.len) return null;
    return .{
        .cat = @intCast(regs.get(regs.genmask(1, 0), w0)),
        .class = @intCast(regs.get(regs.genmask(7, 2), w0)),
        .func = @intCast(regs.get(regs.genmask(15, 8), w0)),
        .msg = p[0..len],
    };
}

/// A done acknowledgement (`struct rtw89_c2h_done_ack`): the H2C it
/// answers and what it returned.
pub const DoneAck = struct { cat: u8, class: u8, func: u8, ret: u8, seq: u8 };

pub fn doneAck(c: C2h) ?DoneAck {
    if (c.msg.len < 12) return null;
    const w2 = word(c.msg, 2);
    return .{
        .cat = @intCast(regs.get(regs.genmask(1, 0), w2)),
        .class = @intCast(regs.get(regs.genmask(7, 2), w2)),
        .func = @intCast(regs.get(regs.genmask(15, 8), w2)),
        .ret = @intCast(regs.get(regs.genmask(23, 16), w2)),
        .seq = @intCast(regs.get(regs.genmask(31, 24), w2)),
    };
}

/// A packet offload's answer (`struct rtw89_c2h_pkt_ofld_rsp`): the id,
/// the operation, the length taken (0: refused).
pub const PktOfldRsp = struct { id: u8, op: u8, len: u16 };

pub fn pktOfldRsp(c: C2h) ?PktOfldRsp {
    if (c.msg.len < 12) return null;
    const w2 = word(c.msg, 2);
    return .{
        .id = @intCast(regs.get(regs.genmask(7, 0), w2)),
        .op = @intCast(regs.get(regs.genmask(10, 8), w2)),
        .len = @intCast(regs.get(regs.genmask(31, 16), w2)),
    };
}

/// A scan's report (`struct rtw89_c2h_scanofld`): the channel, why, how.
pub const ScanRsp = struct { pri_ch: u8, reason: u8, status: u8, band: u8 };

pub const SCAN_ENTER_CH: u8 = 3;
pub const SCAN_LEAVE_CH: u8 = 4;
pub const SCAN_END: u8 = 5;
pub const SCAN_STATUS_SUCCESS: u8 = 1;

pub fn scanRsp(c: C2h) ?ScanRsp {
    if (c.msg.len < 24) return null;
    const w2 = word(c.msg, 2);
    const w5 = word(c.msg, 5);
    return .{
        .pri_ch = @intCast(regs.get(regs.genmask(7, 0), w2)),
        .reason = @intCast(regs.get(regs.genmask(19, 16), w2)),
        .status = @intCast(regs.get(regs.genmask(23, 20), w2)),
        .band = @intCast(regs.get(regs.genmask(25, 24), w5)),
    };
}
