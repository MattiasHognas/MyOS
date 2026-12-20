//! The RTL8922AE's security CAM: keys put on the card so it encrypts and
//! decrypts frames itself, as Linux's `rtw89` does for a BE chip
//! (`cam.c`: `rtw89_cam_sec_key_add`, `rtw89_cam_sec_key_del`). Nothing
//! calls it yet: the kernel's station layer keeps the keys and encrypts
//! in software, and the card sends and takes every frame as it is.
//!
//! A key takes one entry of the card's 32 (two for a 256-bit key), which
//! the firmware writes (`H2C_FUNC_MAC_SEC_UPD`, one command per 128 bits);
//! then one of the seven security entries of the station's address CAM
//! entry points at it, chosen by the key's kind (`sec_ent_mode`: pairwise
//! keys in 0 and 1, group keys in 2 to 4, BIP in 5 and 6), and the
//! firmware is told of the address CAM entry again, both in its DMAC
//! table (`rtw89_fw_h2c_dctl_sec_cam_v2`) and in the CAM itself
//! (`rtw89_fw_h2c_cam`). A key taken away is only unpointed: an entry no
//! address CAM entry points at is not used.

const std = @import("std");
const regs = @import("rtw89_regs.zig");
const role = @import("rtw89_role.zig");

pub const H2C_CL_MAC_SEC_CAM: u32 = 0xa;
pub const H2C_FUNC_MAC_SEC_UPD: u32 = 0x1;
pub const H2C_CL_MAC_FR_EXCHG: u32 = 0x5;
pub const H2C_FUNC_MAC_DCTLINFO_UD_V2: u32 = 0xc;

pub const Error = error{
    /// A cipher the card does not take (the station encrypts in software).
    Unsupported,
    /// A key longer than 256 bits.
    BadKey,
    /// No security CAM entry free, or no address CAM entry for its kind.
    CamFull,
    /// A key that was not set.
    NoKey,
};

/// The card's entries (`scam_num`) and an entry's length (`RTW89_SEC_CAM_LEN`).
pub const SCAM_NUM = 32;
const SEC_CAM_LEN: u32 = 20;
pub const SEC_KEY_CMD_LEN = 24;
pub const DCTL_V2_LEN = 33 * 4;

/// `enum rtw89_sec_key_type`.
pub const KEY_WEP40: u8 = 1;
pub const KEY_WEP104: u8 = 2;
pub const KEY_TKIP: u8 = 3;
pub const KEY_CCMP128: u8 = 6;
pub const KEY_CCMP256: u8 = 7;
pub const KEY_GCMP128: u8 = 8;
pub const KEY_GCMP256: u8 = 9;
pub const KEY_BIP_CCMP128: u8 = 10;

/// The cipher suites (IEEE 802.11's selectors, `WLAN_CIPHER_SUITE_*`).
pub const SUITE_WEP40: u32 = 0x000FAC01;
pub const SUITE_TKIP: u32 = 0x000FAC02;
pub const SUITE_CCMP: u32 = 0x000FAC04;
pub const SUITE_WEP104: u32 = 0x000FAC05;
pub const SUITE_AES_CMAC: u32 = 0x000FAC06;
pub const SUITE_GCMP: u32 = 0x000FAC08;
pub const SUITE_GCMP_256: u32 = 0x000FAC09;
pub const SUITE_CCMP_256: u32 = 0x000FAC0A;

/// A key as the station layer gives it.
pub const Key = struct {
    cipher: u32,
    /// Its index (0 to 3; 4 and 5 for BIP).
    idx: u8,
    pairwise: bool,
    key: []const u8,
};

/// The card's kind for a cipher and whether it takes two entries
/// (`rtw89_cam_sec_key_add`; this chip does TKIP in hardware).
pub fn keyType(cipher: u32) ?struct { kind: u8, ext: bool } {
    return switch (cipher) {
        SUITE_WEP40 => .{ .kind = KEY_WEP40, .ext = false },
        SUITE_WEP104 => .{ .kind = KEY_WEP104, .ext = false },
        SUITE_TKIP => .{ .kind = KEY_TKIP, .ext = false },
        SUITE_CCMP => .{ .kind = KEY_CCMP128, .ext = false },
        SUITE_CCMP_256 => .{ .kind = KEY_CCMP256, .ext = true },
        SUITE_GCMP => .{ .kind = KEY_GCMP128, .ext = false },
        SUITE_GCMP_256 => .{ .kind = KEY_GCMP256, .ext = true },
        SUITE_AES_CMAC => .{ .kind = KEY_BIP_CCMP128, .ext = false },
        else => null,
    };
}

/// The entries in use and what each holds (`struct rtw89_cam_info`).
pub const State = struct {
    map: u32 = 0,
    kind: [SCAM_NUM]u8 = @splat(0),
    ext: [SCAM_NUM]bool = @splat(false),

    fn used(s: *const State, i: usize) bool {
        return s.map >> @intCast(i) & 1 != 0;
    }

    /// `rtw89_cam_get_avail_sec_cam`: the first free entry, or the first
    /// free pair for a 256-bit key.
    pub fn alloc(s: *State, ext: bool) Error!u8 {
        var i: usize = 0;
        while (i < SCAM_NUM) : (i += 1) {
            if (s.used(i)) continue;
            if (!ext) {
                s.map |= @as(u32, 1) << @intCast(i);
                return @intCast(i);
            }
            if (i + 1 >= SCAM_NUM) break;
            if (s.used(i + 1)) continue;
            s.map |= @as(u32, 3) << @intCast(i);
            return @intCast(i);
        }
        return error.CamFull;
    }

    pub fn free(s: *State, idx: u8) void {
        const n: u32 = if (s.ext[idx]) 3 else 1;
        s.map &= ~(n << @intCast(idx));
        s.ext[idx] = false;
        s.kind[idx] = 0;
    }
};

fn put(out: []u8, i: usize, v: u32) void {
    std.mem.writeInt(u32, out[4 * i ..][0..4], v, .little);
}

/// `rtw89_cam_get_sec_key_cmd`: one command for entry `idx` (the second
/// half of a 256-bit key in `idx + 1`).
pub fn secKeyCmd(out: *[SEC_KEY_CMD_LEN]u8, idx: u8, kind: u8, key: *const [32]u8, second: bool) []u8 {
    const at: usize = if (second) 16 else 0;
    put(out, 0, (idx + @intFromBool(second)) | SEC_CAM_LEN << 16);
    put(out, 1, @as(u32, kind) | @as(u32, @intFromBool(second)) << 4);
    for (0..4) |i| put(out, 2 + i, std.mem.readInt(u32, key[at + 4 * i ..][0..4], .little));
    return out;
}

/// `rtw89_cam_get_addr_cam_key_idx`: which of the address CAM entry's
/// seven a key takes.
pub fn addrCamKeyIdx(l: *const role.Link, kind: u8, pairwise: bool) Error!u8 {
    const free = struct {
        fn from(map: u8, lo: u8, hi: u8) ?u8 {
            var i = lo;
            while (i <= hi) : (i += 1) if (map >> @intCast(i) & 1 == 0) return i;
            return null;
        }
    }.from;
    return switch (l.sec_ent_mode) {
        role.SEC_ALL_UNI => free(l.sec_map, 0, 6),
        role.SEC_NORMAL => if (kind == KEY_BIP_CCMP128) free(l.sec_map, 5, 6) else if (pairwise) free(l.sec_map, 0, 1) else free(l.sec_map, 2, 4),
        role.SEC_4GROUP => if (kind == KEY_BIP_CCMP128) free(l.sec_map, 6, 6) else if (pairwise) free(l.sec_map, 0, 1) else free(l.sec_map, 2, 5),
        else => null,
    } orelse error.CamFull;
}

/// `rtw89_fw_h2c_dctl_sec_cam_v2`'s body (`rtw89_cam_fill_dctl_sec_cam_info_v2`
/// for one link, not MLD): the address CAM entry's security part, each
/// word with its mask.
pub fn dctlSecCam(out: *[DCTL_V2_LEN]u8, l: *const role.Link) []u8 {
    @memset(out, 0);
    const w = struct {
        fn at(i: usize) usize {
            return 1 + i;
        }
        fn m(i: usize) usize {
            return 17 + i;
        }
    };
    put(out, 0, (l.mac_id & 0x7F) | regs.bit(7));
    put(out, w.m(2), regs.bit(31));
    var w4: u32 = 0;
    inline for (0..role.SEC_IN_ADDR_CAM) |i| w4 |= regs.field(regs.genmask(19 + 2 * i, 18 + 2 * i), l.sec_keyid[i]);
    put(out, w.at(4), w4);
    put(out, w.m(4), regs.genmask(31, 18));
    put(out, w.at(5), @as(u32, l.sec_map) << 8 | @as(u32, l.sec_ent[0]) << 24);
    put(out, w.m(5), regs.genmask(31, 8));
    put(out, w.at(6), std.mem.readInt(u32, l.sec_ent[1..5], .little));
    put(out, w.m(6), 0xFFFF_FFFF);
    put(out, w.at(7), @as(u32, l.sec_ent[5]) | @as(u32, l.sec_ent[6]) << 8);
    put(out, w.m(7), regs.genmask(15, 0));
    return out;
}

fn sendDctl(drv: anytype, l: *const role.Link) !void {
    var b: [DCTL_V2_LEN]u8 = undefined;
    try drv.sendH2c(H2C_CL_MAC_FR_EXCHG, H2C_FUNC_MAC_DCTLINFO_UD_V2, dctlSecCam(&b, l), false, false);
}

/// A key set on the card (`rtw89_cam_sec_key_install`): its entry or
/// entries written, then pointed at by the station's address CAM entry.
/// The entry it took (`hw_key_idx`), which `remove` takes.
pub fn install(drv: anytype, s: *State, l: *role.Link, k: Key) !u8 {
    if (k.key.len > 32) return error.BadKey;
    const t = keyType(k.cipher) orelse return error.Unsupported;
    const idx = try s.alloc(t.ext);
    s.kind[idx] = t.kind;
    s.ext[idx] = t.ext;
    errdefer s.free(idx);
    var key: [32]u8 = @splat(0);
    @memcpy(key[0..k.key.len], k.key);
    defer std.crypto.secureZero(u8, &key);
    var b: [SEC_KEY_CMD_LEN]u8 = undefined;
    defer std.crypto.secureZero(u8, &b);
    try drv.sendH2c(H2C_CL_MAC_SEC_CAM, H2C_FUNC_MAC_SEC_UPD, secKeyCmd(&b, idx, t.kind, &key, false), true, false);
    if (t.ext) try drv.sendH2c(H2C_CL_MAC_SEC_CAM, H2C_FUNC_MAC_SEC_UPD, secKeyCmd(&b, idx, t.kind, &key, true), true, false);
    // `__rtw89_cam_attach_sec_cam`.
    if (t.kind == KEY_WEP40 or t.kind == KEY_WEP104) l.sec_ent_mode = role.SEC_ALL_UNI;
    const slot = try addrCamKeyIdx(l, t.kind, k.pairwise);
    l.sec_keyid[slot] = k.idx & 3;
    l.sec_ent[slot] = idx;
    l.sec_map |= @as(u8, 1) << @intCast(slot);
    errdefer l.sec_map &= ~(@as(u8, 1) << @intCast(slot));
    try sendDctl(drv, l);
    try role.sendCam(drv, l, null, role.ROLE_INFO_CHANGE);
    return idx;
}

/// A key taken off (`rtw89_cam_sec_key_del`): the address CAM entries
/// that point at it cleared, the firmware told when `inform`, its entry
/// free again.
pub fn remove(drv: anytype, s: *State, l: *role.Link, idx: u8, inform: bool) !void {
    if (idx >= SCAM_NUM or s.map >> @intCast(idx) & 1 == 0 or s.kind[idx] == 0) return error.NoKey;
    defer s.free(idx);
    for (0..role.SEC_IN_ADDR_CAM) |i| {
        if (l.sec_map >> @intCast(i) & 1 != 0 and l.sec_ent[i] == idx) l.sec_map &= ~(@as(u8, 1) << @intCast(i));
    }
    if (!inform) return;
    try sendDctl(drv, l);
    try role.sendCam(drv, l, null, role.ROLE_INFO_CHANGE);
}
