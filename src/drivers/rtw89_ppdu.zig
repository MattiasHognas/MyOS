//! The status the RTL8922AE's MAC reports for each received PPDU: what
//! the MAC says of it, and the baseband's measurements, of which the
//! signal strength and the frequency offset are taken. Parsed as Linux's
//! `rtw89` parses it (`rtw89_core_rx_process_ppdu_sts` and what it calls
//! in `core.c`, `rtw8922a_convert_rpl_to_rssi` and `rtw8922a_query_ppdu`),
//! with every length the card gives checked against the bytes that are
//! there.

const std = @import("std");

const MAC_INFO_SIZE = 8;
const MAC_INFO_USR_SIZE = 4;
const MAC_RX_CNT_SIZE_V1 = 128;
/// `ppdu_max_usr`.
const MAX_USR = 16;
const PHY_STS_HDR_LEN = 8;
const VAR_LEN = 0xff;
const VAR_LEN_UNIT = 8;

/// How long each element of the status is (`rtw89_phy_gen_be`'s
/// `physt_ie_len`); `VAR_LEN`: its header says.
const ie_len_tab = [32]u8{
    32,      40,      24,      24,  8,       8,       8,       8,
    VAR_LEN, 8,       VAR_LEN, 176, VAR_LEN, VAR_LEN, VAR_LEN, VAR_LEN,
    VAR_LEN, VAR_LEN, 88,      56,  VAR_LEN, VAR_LEN, VAR_LEN, 0,
    24,      24,      24,      24,  32,      32,      32,      32,
};

const IE00_CMN_CCK = 0;
const IE01_CMN_OFDM = 1;
const IE09_FTR_0 = 9;
/// `RTW89_CCK_PKT`: a status of a kind below it is not of a frame.
const CCK_PKT = 11;
const HW_RATE_OFDM6 = 0x4;
pub const MAX_RSSI = 110;

/// What the status's descriptor says (`struct rtw89_rx_desc_info`).
pub const Desc = struct {
    /// The frame was to this station (`addr1_match`).
    to_self: bool = false,
    data_rate: u16 = 0,
    mac_id: u8 = 0,
    phy_idx: u8 = 0,
};

/// A PPDU's status (`struct rtw89_rx_phy_ppdu`).
pub const Ppdu = struct {
    /// The baseband's elements were read through.
    valid: bool = false,
    to_self: bool = false,
    mac_id: u8 = 0,
    phy_idx: u8 = 0,
    has_data: bool = false,
    has_bcn: bool = false,
    /// The signal, in half dB above -110 dBm: the mean, and each path's.
    rssi_avg: u8 = 0,
    rssi: [2]u8 = .{ 0, 0 },
    /// The channel the baseband says it was on (0: it does not say), as
    /// `rtw89_chan.zig`'s `decodeChanIdx` reads it.
    chan_idx: u8 = 0,
    /// The mean signal to noise ratio, when the frame was OFDM and to us.
    snr: ?u8 = null,
    /// The carrier frequency offset the baseband measured, when the frame
    /// was OFDM and to us: the frequency domain's (`cfo_src_fd`), signed,
    /// in a quarter kHz (S(12,2)).
    cfo: ?i16 = null,

    /// The signal in dBm as a frame of the PPDU gets it
    /// (`rtw8922a_query_ppdu`): the stronger path's.
    pub fn signalDbm(p: *const Ppdu) i8 {
        return rawToDbm(@max(p.rssi[0], p.rssi[1]));
    }

    /// The mean, as the station's average takes it.
    pub fn avgDbm(p: *const Ppdu) i8 {
        return rawToDbm(p.rssi_avg);
    }
};

/// `RTW89_RSSI_RAW_TO_DBM`.
pub fn rawToDbm(raw: u8) i8 {
    return @intCast(@as(i32, raw >> 1) - MAX_RSSI);
}

/// The signal of a frame from the 12 bits of the PHY's report in its
/// descriptor (`rtw8922a_phy_rpt_to_rssi`): quarter dB above -110 dBm.
/// Null: the report has none.
pub fn phyRptToDbm(rssi: u32) ?i8 {
    if (rssi <= 0x1 or (rssi >> 2) > MAX_RSSI) return null;
    return @intCast(@as(i32, @intCast(rssi >> 2)) - MAX_RSSI);
}

fn w(b: []const u8, i: usize) u32 {
    return std.mem.readInt(u32, b[i * 4 ..][0..4], .little);
}

fn bits(v: u32, hi: u5, lo: u5) u32 {
    return (v >> lo) & ((@as(u32, 2) << (hi - lo)) - 1);
}

/// A status packet read. Null: it is not one Linux would take (the MAC
/// marks it invalid, a length in it does not fit, the baseband's part is
/// not valid).
pub fn parse(pkt: []const u8, desc: Desc) ?Ppdu {
    var p: Ppdu = .{ .to_self = desc.to_self, .mac_id = desc.mac_id, .phy_idx = desc.phy_idx };

    // `rtw89_core_rx_process_mac_ppdu`.
    if (pkt.len < MAC_INFO_SIZE) return null;
    const w0 = w(pkt, 0);
    if (bits(w0, 27, 27) != 0) return null;
    const rx_cnt_valid = bits(w0, 29, 29) != 0;
    const plcp_size: usize = bits(w0, 23, 16) << 3;
    const usr_num: usize = bits(w0, 4, 0);
    if (usr_num > MAX_USR) return null;
    var at: usize = MAC_INFO_SIZE + usr_num * MAC_INFO_USR_SIZE;
    if (usr_num & 1 != 0) at += MAC_INFO_USR_SIZE;
    if (rx_cnt_valid) at += MAC_RX_CNT_SIZE_V1;
    at += plcp_size;
    if (at > pkt.len) return null;
    for (0..usr_num) |i| {
        // (Within the packet: the users are before `at`.)
        const u = w(pkt[MAC_INFO_SIZE..], i);
        if (u & 1 == 0) continue;
        p.mac_id = @intCast(bits(u, 15, 8));
        p.has_data = bits(u, 1, 1) != 0;
        p.has_bcn = bits(u, 4, 4) != 0;
        break;
    }
    const sts = pkt[at..];

    // `rtw89_core_rx_process_phy_ppdu`.
    if (sts.len < PHY_STS_HDR_LEN) return null;
    const h0 = w(sts, 0);
    if (bits(h0, 7, 7) == 0) return null;
    const len_from_header: usize = (bits(h0, 15, 8) << 3) + PHY_STS_HDR_LEN;
    if (len_from_header != sts.len) return null;
    const ie_map = bits(h0, 4, 0);
    p.rssi_avg = @intCast(bits(h0, 31, 24));
    const h1 = w(sts, 1);
    p.rssi = .{ @intCast(bits(h1, 7, 0)), @intCast(bits(h1, 15, 8)) };
    const hdr_2_en = bits(h0, 5, 5) != 0;
    var rx_path_en: u32 = 0;
    var pos: usize = PHY_STS_HDR_LEN;
    if (hdr_2_en) {
        // (Linux reads the second header without asking that it is there.)
        if (sts.len < 2 * PHY_STS_HDR_LEN) return p;
        rx_path_en = bits(w(sts, 2), 20, 16);
        pos += PHY_STS_HDR_LEN;
    }

    // `rtw89_core_rx_parse_phy_sts`.
    if (ie_map < CCK_PKT) return p;
    var rpl_avg: u8 = 0;
    var rpl_path = [2]u8{ 0, 0 };
    var rpl_fd = [2]u8{ 0, 0 };
    var bw_idx: u32 = 0;
    var seen_ie09 = false;
    while (pos < sts.len) {
        if (sts.len - pos < 4) return p;
        const ie = sts[pos..];
        const ih = w(ie, 0);
        // (The RTL8922D's 8 zero bytes after element 9.)
        if (seen_ie09 and sts.len - pos == 8 and ih == 0) break;
        const typ = bits(ih, 4, 0);
        const ie_len: usize = if (ie_len_tab[typ] != VAR_LEN) ie_len_tab[typ] else bits(ih, 11, 5) * VAR_LEN_UNIT;
        if (ie_len == 0 or ie_len > sts.len - pos) return p;
        const body = ie[0..ie_len];
        pos += ie_len;
        // Only a frame to us is read, but for the channel of any.
        if (!(p.to_self or typ == IE01_CMN_OFDM)) continue;
        switch (typ) {
            IE00_CMN_CCK => {
                // (32 bytes by the table.)
                rpl_avg = @truncate(bits(ih, 15, 7) >> 1);
                if (!hdr_2_en) rx_path_en = bits(w(body, 3), 31, 28);
                const w4 = w(body, 4);
                rpl_path = .{ @truncate(bits(w4, 8, 0) >> 1), @truncate(bits(w4, 17, 9) >> 1) };
            },
            IE01_CMN_OFDM => {
                // (40 bytes by the table.)
                p.chan_idx = @intCast(bits(ih, 23, 16));
                if (!hdr_2_en) rx_path_en = bits(ih, 31, 28);
                if (desc.data_rate < HW_RATE_OFDM6) continue;
                if (!p.to_self) continue;
                rpl_avg = @intCast(bits(ih, 15, 8));
                p.snr = @intCast(bits(w(body, 2), 5, 0));
                // `RTW89_PHY_STS_IE01_W1_FD_CFO`, sign-extended from bit
                // 11 (what `rtw89_phy_cfo_parse` is given).
                const fd_cfo: u12 = @intCast(bits(w(body, 1), 19, 8));
                p.cfo = @as(i12, @bitCast(fd_cfo));
                const w8 = w(body, 8);
                rpl_fd = .{ @intCast(bits(w8, 11, 4)), @intCast(bits(w8, 23, 16)) };
                bw_idx = bits(w(body, 5), 31, 29);
            },
            IE09_FTR_0 => seen_ie09 = true,
            else => {},
        }
    }

    // `rtw8922a_convert_rpl_to_rssi`.
    // By width: 5, 10, 20, 40, 80, 160, 80+80 MHz.
    const bw_compensate = [7]u8{ 0, 0, 0, 6, 12, 18, 0 };
    const compensate: u8 = if (bw_idx < bw_compensate.len) bw_compensate[bw_idx] else 0;
    for (0..2) |i| {
        if (rx_path_en & (@as(u32, 1) << @intCast(i)) == 0) {
            p.rssi[i] = 0;
            rpl_path[i] = 0;
            rpl_fd[i] = 0;
        }
        if (desc.data_rate >= HW_RATE_OFDM6) {
            var t: u16 = rpl_fd[i];
            if (t != 0) t += compensate;
            rpl_path[i] = @truncate(t);
        }
        p.rssi[i] = rpl_path[i];
    }
    p.rssi_avg = rpl_avg;
    p.valid = true;
    return p;
}
