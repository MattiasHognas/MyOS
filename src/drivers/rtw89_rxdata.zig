//! Received frames as the RTL8922AE hands them, as far as a station of
//! the kernel's needs (`rtw89_core_query_rxdesc_v2` and
//! `rtw89_core_update_rx_status` in Linux's `core.c`).
//!
//! The card holds no keys (the kernel's station layer decrypts), so a
//! protected frame comes as it was on the air, its security header and
//! integrity check in it, flagged for software decryption; it is handed
//! on as it is. A frame the card says it decrypted could only be one of
//! a key the driver never set, and is dropped. An A-MPDU's MPDUs come one
//! to a buffer and are handed on one by one, in the order heard (the
//! station layer makes no block-ack agreement, so there is nothing to
//! reorder); an A-MSDU comes whole in its MPDU, its subframes the station
//! layer's, as mac80211's on Linux.

const std = @import("std");
const regs = @import("rtw89_regs.zig");

/// The descriptor's third word (`BE_RXD_*`).
const SEC_TYPE = regs.genmask(3, 0);
const HW_DEC = regs.bit(8);
const SW_DEC = regs.bit(9);
const AMPDU = regs.bit(11);
const AMSDU = regs.bit(13);

/// What the descriptor of a received frame says of its decryption and
/// aggregation.
pub const Flags = struct {
    sec_type: u8,
    hw_dec: bool,
    sw_dec: bool,
    ampdu: bool,
    amsdu: bool,

    /// The card decrypted it (`RX_FLAG_DECRYPTED`'s condition).
    pub fn decrypted(fl: Flags) bool {
        return fl.hw_dec and !fl.sw_dec;
    }
};

/// The flags of the descriptor at the start of `buf` (as `rx.parse`
/// takes it); null when it is too short to have them.
pub fn flags(buf: []const u8) ?Flags {
    if (buf.len < 16) return null;
    const d3 = std.mem.readInt(u32, buf[12..16], .little);
    return .{
        .sec_type = @intCast(regs.get(SEC_TYPE, d3)),
        .hw_dec = d3 & HW_DEC != 0,
        .sw_dec = d3 & SW_DEC != 0,
        .ampdu = d3 & AMPDU != 0,
        .amsdu = d3 & AMSDU != 0,
    };
}
