//! Frames sent by the RTL8922AE, as Linux's `rtw89` sends them on PCIe
//! for a BE chip: each frame behind a WD page (its descriptor in the
//! `rtw89_txwd_body_v2` and `rtw89_txwd_info_v2` layout,
//! `rtw89_core_fill_txdesc_v2`; the page's sequence number,
//! `rtw89_pci_tx_wp_info`; where the frame is, `rtw89_pci_fill_txaddr_info_v1`)
//! put on the TX channel its queue maps to (`rtw89_core_get_ch_dma`), and
//! given back when the card's release report for it comes in the release
//! reports' queue (`rtw89_pci_release_rpp`, `rtw89_pci_parse_rpp`).
//!
//! What goes in the descriptor follows `rtw89_core_tx_update_desc_info`:
//! a management frame on the band's management queue at the lowest rate
//! of the band, its fallback off; a data frame on its TID's access
//! category, its rate the firmware's, the band's lowest the floor of its
//! retries. No frame is encrypted by the card: the kernel's station layer
//! encrypts them, so every descriptor's security type is none. No
//! aggregation: the station layer makes no block-ack agreements.
//!
//! The pages and the frames' bytes are in DMA memory of the driver's own
//! (`SIZE`): `SLOTS` of `SLOT_SIZE` per channel used, the WD page at the
//! slot's start and the frame after it. A slot is busy from its frame's
//! send to its release report, as Linux keeps a WD page.

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const pci = @import("rtw89_pci.zig");

const bit = regs.bit;
const gm = regs.genmask;
const f = regs.field;

/// The TX channels used (`enum rtw89_tx_channel`): the four access
/// categories' and the first band's management.
pub const CH_ACH0 = 0;
pub const CH_ACH1 = 1;
pub const CH_ACH2 = 2;
pub const CH_ACH3 = 3;
pub const CH_MGMT_B0 = 8;
pub const CH_HI_B0 = 9;
pub const CH_MGMT_B1 = 10;
pub const CH_HI_B1 = 11;
pub const CHANNELS = [_]u8{ CH_ACH0, CH_ACH1, CH_ACH2, CH_ACH3, CH_MGMT_B0 };
pub const N_CH = CHANNELS.len;

/// Frames in flight per channel (Linux has 512 WD pages for each), a
/// slot's size and its WD page's (`RTW89_PCI_TXWD_PAGE_SIZE`).
pub const SLOTS = 32;
pub const SLOT_SIZE = 4096;
pub const WD_PAGE = 128;
pub const MAX_FRAME = SLOT_SIZE - WD_PAGE;
pub const SIZE = N_CH * SLOTS * SLOT_SIZE;

/// `enum rtw89_tx_qsel`.
pub const QSEL_BE_0: u8 = 0x00;
pub const QSEL_BK_0: u8 = 0x01;
pub const QSEL_VI_0: u8 = 0x02;
pub const QSEL_VO_0: u8 = 0x03;
pub const QSEL_B0_HI: u8 = 0x11;
pub const QSEL_B0_MGMT: u8 = 0x12;
pub const QSEL_B1_HI: u8 = 0x19;
pub const QSEL_B1_MGMT: u8 = 0x1a;

/// `RTW89_HW_RATE_CCK1`, `RTW89_HW_RATE_OFDM6`.
pub const RATE_CCK1: u16 = 0x0;
pub const RATE_OFDM6: u16 = 0x4;

/// A release report's status (`RTW89_TX_DONE`, ...).
pub const TX_DONE: u8 = 0;
pub const TX_RETRY_LIMIT: u8 = 1;
pub const TX_LIFE_TIME: u8 = 2;
pub const TX_MACID_DROP: u8 = 3;

/// The WD's words (`BE_TXD_*`).
const BODY0_WD_PAGE = bit(7);
const BODY0_HDR_LLC_LEN = gm(15, 11);
const BODY0_CH_DMA = gm(19, 16);
const BODY0_WDINFO_EN = bit(22);
const BODY0_WP_OFFSET_V1 = gm(27, 24);
const BODY1_SEC_TYPE = gm(15, 12);
const BODY1_SEC_KEYID = gm(17, 16);
const BODY1_ADDR_INFO_NUM = gm(31, 26);
const BODY2_TXPKTSIZE = gm(13, 0);
const BODY2_AGG_EN = bit(14);
const BODY2_BK = bit(15);
const BODY2_QSEL = gm(22, 17);
const BODY2_TID_IND = bit(23);
const BODY2_MACID = gm(31, 24);
const BODY3_WIFI_SEQ = gm(11, 0);
const BODY3_MLO_FLAG = bit(12);
const BODY3_IS_MLD_SW_EN = bit(13);
const BODY6_UPD_WLAN_HDR = bit(13);
const BODY7_DATA_ER = bit(10);
const BODY7_GI_LTF = gm(15, 13);
const BODY7_DATARATE = gm(27, 16);
const BODY7_DATA_BW = gm(30, 28);
const BODY7_USERATE_SEL = bit(31);
const INFO0_MULTIPORT_ID = gm(6, 4);
const INFO0_DISDATAFB = bit(10);
const INFO0_DATA_LDPC = bit(11);
const INFO0_DATA_STBC = bit(12);
const INFO1_MAX_AGG_NUM = gm(7, 0);
const INFO1_DATA_RTY_LOWEST_RATE = gm(27, 16);
const INFO1_SW_DEFINE = gm(31, 28);
const INFO2_SPE_RPT_V1 = bit(30);
const INFO4_RTS_EN = bit(27);
const INFO4_HW_RTS_EN = bit(31);
pub const BODY_SIZE = 32;
pub const INFO_SIZE = 32;
/// `rtw89_pci_tx_wp_info` and its valid bit.
pub const WP_INFO_SIZE = 8;
const TXWP_VALID: u16 = 1 << 15;
/// `rtw89_pci_tx_addr_info_32_v1`: one per 2044 bytes, at most 10.
pub const ADDR_INFO_SIZE = 6;
const ADDR_INFO_MAX = 10;
const ADDR_LEN_MAX: u32 = (1 << 11) - 4;
const ADDR_LEN_MASK: u16 = 0x7FF;
const ADDR_HIGH_SHIFT = 11;
const ADDR_LS: u16 = 1 << 15;
/// The highest bus address the descriptors can point at: the high bits
/// are one of the 16 selectors the rings' reset set (`WP_ADDR_H_SEL`).
pub const IOVA_LIMIT: u64 = 16 << 32;

/// A release report's word (`struct rtw89_pci_rpp_fmt`).
const RPP_SEQ = gm(30, 16);
const RPP_TX_STATUS = gm(15, 13);
const RPP_QSEL = gm(12, 8);
const RPP_MACID = gm(7, 0);
pub const RPP_SIZE = 4;

/// What a WD says (`struct rtw89_tx_desc_info`, the fields this driver
/// sets).
pub const Desc = struct {
    pkt_size: u16,
    qsel: u8,
    ch_dma: u8,
    mac_id: u8 = 0,
    seq: u12 = 0,
    tid_indicate: bool = false,
    /// The header's length in 2-byte units, for a data frame.
    hdr_llc_len: u8 = 0,
    sw_mld: bool = false,
    port: u8 = 0,
    use_rate: bool = false,
    data_rate: u16 = 0,
    dis_data_fb: bool = false,
    data_retry_lowest_rate: u16 = 0,
    is_bmc: bool = false,
    addr_info_nr: u8 = 1,
};

fn put(out: []u8, i: usize, v: u32) void {
    std.mem.writeInt(u32, out[4 * i ..][0..4], v, .little);
}

/// The WD's body and info (`rtw89_core_fill_txdesc_v2`, with its info
/// always on as Linux has it for management and data frames).
pub fn fillWd(out: *[BODY_SIZE + INFO_SIZE]u8, d: Desc) void {
    @memset(out, 0);
    put(out, 0, f(BODY0_WDINFO_EN, 1) | f(BODY0_CH_DMA, d.ch_dma) | f(BODY0_HDR_LLC_LEN, d.hdr_llc_len) | BODY0_WD_PAGE);
    put(out, 1, f(BODY1_ADDR_INFO_NUM, d.addr_info_nr));
    put(out, 2, f(BODY2_TID_IND, @intFromBool(d.tid_indicate)) | f(BODY2_QSEL, d.qsel) |
        f(BODY2_TXPKTSIZE, d.pkt_size) | f(BODY2_MACID, d.mac_id));
    put(out, 3, f(BODY3_WIFI_SEQ, d.seq) | f(BODY3_IS_MLD_SW_EN, @intFromBool(d.sw_mld)));
    put(out, 7, f(BODY7_USERATE_SEL, @intFromBool(d.use_rate)) | f(BODY7_DATARATE, d.data_rate));
    const info = out[BODY_SIZE..];
    put(info, 0, f(INFO0_DISDATAFB, @intFromBool(d.dis_data_fb)) | f(INFO0_MULTIPORT_ID, d.port));
    put(info, 1, f(INFO1_DATA_RTY_LOWEST_RATE, d.data_retry_lowest_rate));
    put(info, 4, f(INFO4_RTS_EN, @intFromBool(!d.is_bmc)) | INFO4_HW_RTS_EN);
}

/// Where the frame is, in pieces of at most 2044 bytes
/// (`rtw89_pci_fill_txaddr_info_v1`); the bytes written, and the count in
/// `n`. Null when the frame is too long for ten pieces.
pub fn fillAddrInfo(out: []u8, len: u32, iova: u64, n: *u8) ?usize {
    var remain = len;
    var dma = iova;
    var i: usize = 0;
    while (remain > 0) : (i += 1) {
        if (i == ADDR_INFO_MAX or (i + 1) * ADDR_INFO_SIZE > out.len) return null;
        const l = @min(remain, ADDR_LEN_MAX);
        remain -= l;
        var opt: u16 = @intCast(l & ADDR_LEN_MASK);
        opt |= @as(u16, @truncate((dma >> 32) & 0xF)) << ADDR_HIGH_SHIFT;
        if (remain == 0) opt |= ADDR_LS;
        const e = out[i * ADDR_INFO_SIZE ..][0..ADDR_INFO_SIZE];
        std.mem.writeInt(u16, e[0..2], opt, .little);
        std.mem.writeInt(u16, e[2..4], @truncate(dma), .little);
        std.mem.writeInt(u16, e[4..6], @truncate(dma >> 16), .little);
        dma += l;
    }
    n.* = @intCast(i);
    return i * ADDR_INFO_SIZE;
}

/// A queue's channel on PCIe (`rtw89_core_get_ch_dma`).
pub fn chDma(qsel: u8) u8 {
    return switch (qsel) {
        0x00, 0x04, 0x08, 0x0c => CH_ACH0,
        0x01, 0x05, 0x09, 0x0d => CH_ACH1,
        0x02, 0x06, 0x0a, 0x0e => CH_ACH2,
        0x03, 0x07, 0x0b, 0x0f => CH_ACH3,
        QSEL_B0_MGMT => CH_MGMT_B0,
        QSEL_B0_HI => CH_HI_B0,
        QSEL_B1_MGMT => CH_MGMT_B1,
        QSEL_B1_HI => CH_HI_B1,
        else => CH_ACH0,
    };
}

/// A TID's queue and whether it is the second of its category
/// (`rtw89_core_get_qsel`, `rtw89_core_get_tid_indicate`).
pub fn qselOfTid(tid: u8) u8 {
    return switch (tid) {
        1, 2 => QSEL_BK_0,
        4, 5 => QSEL_VI_0,
        6, 7 => QSEL_VO_0,
        else => QSEL_BE_0,
    };
}
pub fn tidIndicate(tid: u8) bool {
    return tid == 2 or tid == 3 or tid == 5 or tid == 7;
}

/// The 802.11 header's length (`ieee80211_hdrlen`), 0 for a frame
/// shorter than it.
pub fn headerLen(frame: []const u8) usize {
    if (frame.len < 2) return 0;
    const fc = std.mem.readInt(u16, frame[0..2], .little);
    const kind = (fc >> 2) & 3;
    const order = fc & 0x8000 != 0;
    var n: usize = 24;
    switch (kind) {
        0 => {
            if (order) n += 4;
        },
        2 => {
            if (fc & 0x0300 == 0x0300) n += 6;
            if ((fc >> 4) & 0x8 != 0) {
                n += 2;
                if (order) n += 4;
            }
        },
        // Control frames: as `ieee80211_hdrlen` gives the common ones.
        else => n = if ((fc >> 4) & 0xF == 0xC or (fc >> 4) & 0xF == 0xD) 10 else 16,
    }
    return if (n <= frame.len) n else 0;
}

/// The band's lowest rate (`rtw89_core_get_mgmt_rate`, `_get_data_rate`
/// without the BSS's rates): CCK's 1 Mb/s at 2.4 GHz, OFDM's 6 above.
pub fn lowestRate(freq: u32) u16 {
    return if (freq != 0 and freq < 3000) RATE_CCK1 else RATE_OFDM6;
}

/// The descriptor of `frame` for the link `mac_id` on band `band` at
/// `freq` (`rtw89_core_tx_update_desc_info`), or null for a frame too
/// short to have a header.
pub fn descOf(frame: []const u8, mac_id: u8, band: u8, freq: u32) ?Desc {
    const hlen = headerLen(frame);
    if (hlen == 0 or frame.len > std.math.maxInt(u14)) return null;
    const fc = std.mem.readInt(u16, frame[0..2], .little);
    const seq: u12 = if (hlen >= 24) @truncate(std.mem.readInt(u16, frame[22..24], .little) >> 4) else 0;
    const bmc = frame[4] & 1 != 0;
    var d: Desc = .{ .pkt_size = @intCast(frame.len), .qsel = 0, .ch_dma = 0, .mac_id = mac_id, .seq = seq, .is_bmc = bmc };
    if ((fc >> 2) & 3 == 0) {
        // Management (`rtw89_core_tx_update_mgmt_info`).
        d.qsel = if (band == 1) QSEL_B1_MGMT else QSEL_B0_MGMT;
        d.sw_mld = true;
        d.use_rate = true;
        d.dis_data_fb = true;
        d.data_rate = lowestRate(freq);
    } else {
        // Data (`rtw89_core_tx_update_data_info`, `_update_llc_hdr`).
        var tid: u8 = 0;
        if ((fc >> 2) & 3 == 2 and (fc >> 4) & 0x8 != 0) {
            const qos_at = if (fc & 0x0300 == 0x0300) @as(usize, 30) else 24;
            tid = frame[qos_at] & 7;
        }
        d.qsel = qselOfTid(tid);
        d.tid_indicate = tidIndicate(tid);
        d.hdr_llc_len = @intCast(hlen >> 1);
        d.data_retry_lowest_rate = lowestRate(freq);
    }
    d.ch_dma = chDma(d.qsel);
    return d;
}

/// A release report: the page it gives back and how its frame went.
pub const Rpp = struct { seq: u16, qsel: u8, status: u8, mac_id: u8 };

pub fn parseRpp(word: u32) Rpp {
    return .{
        .seq = @intCast(regs.get(RPP_SEQ, word)),
        .qsel = @intCast(regs.get(RPP_QSEL, word)),
        .status = @intCast(regs.get(RPP_TX_STATUS, word)),
        .mac_id = @intCast(regs.get(RPP_MACID, word)),
    };
}

pub const Error = error{
    /// No slot or descriptor free on its channel.
    TxFull,
    /// Too long for a slot, or too short to be a frame.
    BadFrame,
    /// No DMA memory for frames was given.
    NoTxMemory,
};

/// How sending went, counted since the start (a frame's status as its
/// release report gave it).
pub const Stats = struct {
    sent: u32 = 0,
    full: u32 = 0,
    bad: u32 = 0,
    done: u32 = 0,
    retry_limit: u32 = 0,
    life_time: u32 = 0,
    dropped: u32 = 0,
    /// Release reports for no frame in flight, or of a channel not used.
    bad_rpp: u32 = 0,
};

fn chIndex(ch: u8) ?usize {
    for (CHANNELS, 0..) |c, i| if (c == ch) return i;
    return null;
}

/// The frames in flight and the memory they are in.
pub const Tx = struct {
    mem: ?pci.Region = null,
    busy: [N_CH][SLOTS]bool = @splat(@splat(false)),
    next: [N_CH]u8 = @splat(0),
    stats: Stats = .{},

    /// Over `mem`, if the descriptors can point at all of it.
    pub fn init(mem: ?pci.Region) Tx {
        const r = mem orelse return .{};
        if (r.mem.len < SIZE or r.iova + SIZE > IOVA_LIMIT) return .{};
        return .{ .mem = r };
    }

    pub fn inFlight(t: *const Tx, ch: u8) u32 {
        const i = chIndex(ch) orelse return 0;
        var n: u32 = 0;
        for (t.busy[i]) |b| n += @intFromBool(b);
        return n;
    }

    fn freeSlot(t: *Tx, i: usize) ?u8 {
        var k: usize = 0;
        while (k < SLOTS) : (k += 1) {
            const s: u8 = @intCast((t.next[i] + k) % SLOTS);
            if (!t.busy[i][s]) return s;
        }
        return null;
    }

    /// `frame` sent with descriptor `d` (`rtw89_pci_tx_write`): copied
    /// into a free slot behind its WD page, the page put on its channel.
    pub fn send(t: *Tx, rings: *pci.Rings, io: anytype, frame: []const u8, d0: Desc) Error!void {
        const mem = t.mem orelse return error.NoTxMemory;
        if (frame.len == 0 or frame.len > MAX_FRAME) {
            t.stats.bad += 1;
            return error.BadFrame;
        }
        const i = chIndex(d0.ch_dma) orelse {
            t.stats.bad += 1;
            return error.BadFrame;
        };
        const ch = d0.ch_dma;
        if (rings.txAvail(ch) == 0) _ = rings.reclaimTx(io, ch);
        const s = (if (rings.txAvail(ch) == 0) null else t.freeSlot(i)) orelse {
            t.stats.full += 1;
            return error.TxFull;
        };
        const off = (i * SLOTS + s) * SLOT_SIZE;
        const page = mem.mem[off..][0..SLOT_SIZE];
        const iova = mem.iova + off;
        @memcpy(page[WD_PAGE..][0..frame.len], frame);
        var d = d0;
        const wp = page[BODY_SIZE + INFO_SIZE ..][0..WP_INFO_SIZE];
        std.mem.writeInt(u16, wp[0..2], @as(u16, s) | TXWP_VALID, .little);
        @memset(wp[2..], 0);
        const addr = page[BODY_SIZE + INFO_SIZE + WP_INFO_SIZE .. WD_PAGE];
        const alen = fillAddrInfo(addr, @intCast(frame.len), iova + WD_PAGE, &d.addr_info_nr) orelse {
            t.stats.bad += 1;
            return error.BadFrame;
        };
        fillWd(page[0 .. BODY_SIZE + INFO_SIZE], d);
        t.busy[i][s] = true;
        t.next[i] = @intCast((s + 1) % SLOTS);
        rings.submitTx(io, ch, iova, @intCast(BODY_SIZE + INFO_SIZE + WP_INFO_SIZE + alen));
        t.stats.sent += 1;
    }

    /// A release report taken: its page given back, its frame's status
    /// counted (`rtw89_pci_release_rpp`).
    pub fn release(t: *Tx, word: u32) void {
        const r = parseRpp(word);
        const i = chIndex(chDma(r.qsel)) orelse {
            t.stats.bad_rpp += 1;
            return;
        };
        if (r.seq >= SLOTS or !t.busy[i][r.seq]) {
            t.stats.bad_rpp += 1;
            return;
        }
        t.busy[i][r.seq] = false;
        switch (r.status) {
            TX_DONE => t.stats.done += 1,
            TX_RETRY_LIMIT => t.stats.retry_limit += 1,
            TX_LIFE_TIME => t.stats.life_time += 1,
            else => t.stats.dropped += 1,
        }
    }

    /// The release reports in one buffer of the release reports' queue,
    /// after its RX descriptor (`rtw89_pci_release_tx_skbs`).
    pub fn releaseBuffer(t: *Tx, reports: []const u8) void {
        var at: usize = 0;
        while (at + RPP_SIZE <= reports.len) : (at += RPP_SIZE) {
            t.release(std.mem.readInt(u32, reports[at..][0..4], .little));
        }
    }

    /// Every frame in flight dropped (the card stopped: Linux's
    /// `rtw89_pci_release_pending_txwd_skb`).
    pub fn dropAll(t: *Tx) void {
        for (&t.busy) |*c| for (c) |*b| {
            if (b.*) t.stats.dropped += 1;
            b.* = false;
        };
    }
};
