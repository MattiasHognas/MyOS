//! A channel as the RTL8922AE's radio code takes it (Linux's
//! `struct rtw89_chan`, `chan.c`): the centre and primary channel numbers,
//! the band and width, and what follows from them. Also the indexes the
//! firmware's power tables and the card's registers count channels by.
//! Imports nothing.

pub const Band = enum(u8) { g2 = 0, g5 = 1, g6 = 2 };
pub const BAND_NUM = 3;

/// A width, in Linux's numbering (`enum rtw89_bandwidth`).
pub const Width = enum(u8) { w20 = 0, w40 = 1, w80 = 2, w160 = 3, w320 = 4 };

/// A part of a band (`enum rtw89_subband`): the calibration and gain
/// tables are per part.
pub const Subband = enum(u8) {
    ch_2g = 0,
    ch_5g_band_1 = 1,
    ch_5g_band_3 = 3,
    ch_5g_band_4 = 4,
    ch_6g_band_idx0 = 5,
    ch_6g_band_idx1 = 6,
    ch_6g_band_idx2 = 7,
    ch_6g_band_idx3 = 8,
    ch_6g_band_idx4 = 9,
    ch_6g_band_idx5 = 10,
    ch_6g_band_idx6 = 11,
    ch_6g_band_idx7 = 12,
};

pub const Chan = struct {
    /// The centre channel's number.
    channel: u8,
    primary_channel: u8,
    band_type: Band,
    band_width: Width,
    /// The centre frequency, MHz.
    freq: u32,
    primary_freq: u32,
    subband_type: Subband,
    /// Where the primary 20 MHz lies (`enum rtw89_sc_offset`).
    pri_ch_idx: u8,
    pri_sb_idx: u8,
};

/// A channel number's frequency in MHz (`ieee80211_channel_to_frequency`),
/// 0 for none.
pub fn channelToFreq(ch: u8, band: Band) u32 {
    if (ch == 0) return 0;
    return switch (band) {
        .g2 => if (ch == 14) 2484 else if (ch < 14) 2407 + @as(u32, ch) * 5 else 0,
        .g5 => if (ch >= 182 and ch <= 196) 4000 + @as(u32, ch) * 5 else 5000 + @as(u32, ch) * 5,
        .g6 => if (ch == 2) 5935 else if (ch <= 233) 5950 + @as(u32, ch) * 5 else 0,
    };
}

pub const FreqChan = struct { band: Band, ch: u8 };

/// A frequency's band and channel number (null: not one the card has).
pub fn freqToChannel(freq: u32) ?FreqChan {
    if (freq == 2484) return .{ .band = .g2, .ch = 14 };
    if (freq >= 2412 and freq <= 2472 and (freq - 2407) % 5 == 0) return .{ .band = .g2, .ch = @intCast((freq - 2407) / 5) };
    if (freq >= 5180 and freq <= 5885 and freq % 5 == 0) return .{ .band = .g5, .ch = @intCast((freq - 5000) / 5) };
    if (freq == 5935) return .{ .band = .g6, .ch = 2 };
    if (freq >= 5955 and freq <= 7115 and freq % 5 == 0) return .{ .band = .g6, .ch = @intCast((freq - 5950) / 5) };
    return null;
}

/// `rtw89_get_subband_type`.
pub fn subbandOf(band: Band, center: u8) Subband {
    return switch (band) {
        .g2 => .ch_2g,
        .g5 => if (center >= 149 and center <= 177) .ch_5g_band_4 else if (center >= 100 and center <= 144) .ch_5g_band_3 else .ch_5g_band_1,
        .g6 => switch (center) {
            33...61 => .ch_6g_band_idx1,
            65...93 => .ch_6g_band_idx2,
            97...125 => .ch_6g_band_idx3,
            129...157 => .ch_6g_band_idx4,
            161...189 => .ch_6g_band_idx5,
            193...221 => .ch_6g_band_idx6,
            225...253 => .ch_6g_band_idx7,
            else => .ch_6g_band_idx0,
        },
    };
}

// `enum rtw89_sc_offset`.
pub const SC_DONT_CARE: u8 = 0;
pub const SC_20_UPPER: u8 = 1;
pub const SC_20_LOWER: u8 = 2;

fn primaryChanIdx(bw: Width, center_freq: u32, primary_freq: u32) u8 {
    switch (bw) {
        .w40 => return if (primary_freq > center_freq) SC_20_UPPER else SC_20_LOWER,
        .w80, .w160 => {
            if (primary_freq > center_freq) {
                const off = (primary_freq -% center_freq -% 10) / 20;
                return @truncate(SC_20_UPPER + off * 2);
            }
            const off = (center_freq -% primary_freq -% 10) / 20;
            return @truncate(SC_20_LOWER + off * 2);
        },
        else => return SC_DONT_CARE,
    }
}

fn primarySbIdx(center: u8, primary: u8, bw: Width) u8 {
    const ofst = [5]u8{ 0, 2, 6, 14, 30 };
    // (Linux computes this in a u8, wrapping as it does.)
    return (ofst[@backingInt(bw)] +% primary -% center) / 4;
}

/// `rtw89_chan_create`.
pub fn create(center: u8, primary: u8, band: Band, width: Width) Chan {
    const cf = channelToFreq(center, band);
    const pf = channelToFreq(primary, band);
    return .{
        .channel = center,
        .primary_channel = primary,
        .band_type = band,
        .band_width = width,
        .freq = cf,
        .primary_freq = pf,
        .subband_type = subbandOf(band, center),
        .pri_ch_idx = primaryChanIdx(width, cf, pf),
        .pri_sb_idx = primarySbIdx(center, primary, width),
    };
}

/// A channel from its primary and centre frequencies (MHz) and width in
/// MHz, as the station layer names one. Null: not a channel of the card,
/// or the primary is not inside the width.
pub fn fromFreqs(primary_freq: u32, center_freq: u32, width_mhz: u32) ?Chan {
    const p = freqToChannel(primary_freq) orelse return null;
    // (A wide channel's centre is between 20 MHz channels' numbers but on
    // the same 5 MHz grid, so it has a number too.)
    const c = freqToChannel(center_freq) orelse return null;
    if (c.band != p.band) return null;
    const width: Width = switch (width_mhz) {
        20 => .w20,
        40 => .w40,
        80 => .w80,
        160 => .w160,
        else => return null,
    };
    const half = width_mhz / 2;
    if (width == .w20) {
        if (primary_freq != center_freq) return null;
    } else {
        const d = if (primary_freq > center_freq) primary_freq - center_freq else center_freq - primary_freq;
        if (d + 10 > half or (d + 10) % 20 != 0) return null;
    }
    return create(c.ch, p.ch, p.band, width);
}

/// The primary 20 MHz's place among a narrower transmission's choices
/// (`rtw89_phy_get_txsb`).
pub fn txsb(chan: *const Chan, dbw: Width) u8 {
    const cbw = chan.band_width;
    const pri = chan.primary_channel;
    const cen = chan.channel;
    if (cbw == dbw or cbw == .w20) return 0;
    const upper: u8 = if (pri > cen) 1 else 0;
    return switch (cbw) {
        .w40 => upper,
        .w80 => if (dbw == .w20) (pri -% cen +% 6) / 4 else upper,
        .w160 => if (dbw == .w20) (pri -% cen +% 14) / 4 else if (dbw == .w40) (pri -% cen +% 12) / 8 else upper,
        .w320 => if (dbw == .w20) (pri -% cen +% 30) / 4 else if (dbw == .w40) (pri -% cen +% 28) / 8 else if (dbw == .w80) (pri -% cen +% 24) / 16 else upper,
        .w20 => 0,
    };
}

const ch_base_table = [16]u8{ 1, 0xff, 36, 100, 132, 149, 0xff, 1, 33, 65, 97, 129, 161, 193, 225, 0xff };

/// A channel in the one byte the PHY reports it back in
/// (`rtw89_encode_chan_idx`).
pub fn encodeChanIdx(central_ch: u8, band: Band) u8 {
    var first: u8 = undefined;
    var last: u8 = undefined;
    switch (band) {
        .g2 => return central_ch & 0x0F,
        .g5 => {
            first = 2;
            last = 5;
        },
        .g6 => {
            first = 7;
            last = 14;
        },
    }
    var idx = last;
    while (idx >= first) : (idx -= 1) {
        if (central_ch >= ch_base_table[idx]) break;
    }
    if (idx < first) return 0;
    return (idx << 4) | (((central_ch - ch_base_table[idx]) >> 1) & 0x0F);
}

/// The reverse (`rtw89_decode_chan_idx`).
pub fn decodeChanIdx(chan_idx: u8) ?FreqChan {
    const idx = chan_idx >> 4;
    const off = chan_idx & 0x0F;
    if (idx == 0) return .{ .band = .g2, .ch = off };
    const base = ch_base_table[idx];
    if (base == 0xff) return null;
    return .{ .band = if (idx <= 5) .g5 else .g6, .ch = base + (off << 1) };
}

/// A channel's place in the power-limit tables of its band
/// (`rtw89_channel_to_idx`, `rtw89_channel_6g_to_idx`). Null: not in them.
pub fn limitIdx(band: Band, ch: u8) ?u8 {
    switch (band) {
        .g2 => return if (ch >= 1 and ch <= 14) ch - 1 else null,
        .g5 => return switch (ch) {
            36...64 => (ch - 36) / 2,
            100...144 => (ch - 100) / 2 + 15,
            149...177 => (ch - 149) / 2 + 38,
            else => null,
        },
        .g6 => return switch (ch) {
            1...29 => (ch - 1) / 2,
            33...61 => (ch - 3) / 2,
            65...93 => (ch - 5) / 2,
            97...125 => (ch - 7) / 2,
            129...157 => (ch - 9) / 2,
            161...189 => (ch - 11) / 2,
            193...221 => (ch - 13) / 2,
            225...253 => (ch - 15) / 2,
            else => null,
        },
    }
}
