//! 802.11 elements (information elements): the walk over a frame's
//! elements, the few a station reads to choose a network (SSID, rates,
//! channel, RSN, RSN extension) and the RSN element it sends, and a
//! scan result summed up from a beacon or probe response.
//!
//! Layouts from IEEE Std 802.11-2020, clause 9.4.2. What the RSN
//! element accepts and refuses follows hostapd's parser
//! (`wpa_parse_wpa_ie_rsn`), which every AP a station meets has been
//! tested against.

const std = @import("std");
const frame = @import("frame.zig");

pub const Id = struct {
    pub const ssid: u8 = 0;
    pub const supported_rates: u8 = 1;
    pub const ds_params: u8 = 3;
    pub const tim: u8 = 5;
    pub const country: u8 = 7;
    pub const ht_caps: u8 = 45;
    pub const rsn: u8 = 48;
    pub const ext_rates: u8 = 50;
    pub const ht_operation: u8 = 61;
    pub const ext_caps: u8 = 127;
    pub const vendor: u8 = 221;
    pub const rsnx: u8 = 244;
    pub const extension: u8 = 255;
};

pub const Element = struct { id: u8, data: []const u8 };

/// Walks elements; `next` returns null at the end or at an element that
/// runs past the buffer, and `malformed` then tells which.
pub const Iterator = struct {
    buf: []const u8,
    pos: usize = 0,
    malformed: bool = false,

    pub fn next(it: *Iterator) ?Element {
        if (it.pos == it.buf.len) return null;
        if (it.buf.len - it.pos < 2) {
            it.malformed = true;
            return null;
        }
        const id = it.buf[it.pos];
        const len = it.buf[it.pos + 1];
        if (it.buf.len - it.pos - 2 < len) {
            it.malformed = true;
            return null;
        }
        const e: Element = .{ .id = id, .data = it.buf[it.pos + 2 ..][0..len] };
        it.pos += 2 + len;
        return e;
    }
};

pub fn iterate(ies: []const u8) Iterator {
    return .{ .buf = ies };
}

/// The first element with `id`, if the elements before it are whole.
pub fn find(ies: []const u8, id: u8) ?Element {
    var it = iterate(ies);
    while (it.next()) |e| if (e.id == id) return e;
    return null;
}

/// Whether every element fits.
pub fn valid(ies: []const u8) bool {
    var it = iterate(ies);
    while (it.next()) |_| {}
    return !it.malformed;
}

pub fn put(w: *frame.Writer, id: u8, data: []const u8) frame.Error!void {
    if (data.len > 255) return error.NoSpace;
    try w.byte(id);
    try w.byte(@intCast(data.len));
    try w.put(data);
}

// RSN.

/// A cipher or AKM suite: the OUI in the top three octets, the type in
/// the low one.
pub const Suite = u32;

pub fn suite(oui: u24, t: u8) Suite {
    return (@as(u32, oui) << 8) | t;
}

pub const OUI_IEEE: u24 = 0x000FAC;

pub const Cipher = struct {
    pub const use_group: Suite = 0x000FAC00;
    pub const wep40: Suite = 0x000FAC01;
    pub const tkip: Suite = 0x000FAC02;
    pub const ccmp128: Suite = 0x000FAC04;
    pub const wep104: Suite = 0x000FAC05;
    pub const bip_cmac128: Suite = 0x000FAC06;
    pub const group_not_allowed: Suite = 0x000FAC07;
    pub const gcmp128: Suite = 0x000FAC08;
    pub const gcmp256: Suite = 0x000FAC09;
    pub const ccmp256: Suite = 0x000FAC0A;
    pub const bip_gmac128: Suite = 0x000FAC0B;
    pub const bip_gmac256: Suite = 0x000FAC0C;
    pub const bip_cmac256: Suite = 0x000FAC0D;
};

pub const Akm = struct {
    pub const ieee8021x: Suite = 0x000FAC01;
    pub const psk: Suite = 0x000FAC02;
    pub const ft_psk: Suite = 0x000FAC04;
    pub const psk_sha256: Suite = 0x000FAC06;
    pub const sae: Suite = 0x000FAC08;
    pub const ft_sae: Suite = 0x000FAC09;
    pub const owe: Suite = 0x000FAC12;
    pub const sae_ext_key: Suite = 0x000FAC18;
};

fn isGroupMgmtCipher(s: Suite) bool {
    return switch (s) {
        Cipher.bip_cmac128, Cipher.bip_gmac128, Cipher.bip_gmac256, Cipher.bip_cmac256 => true,
        else => false,
    };
}

fn isGroupCipher(s: Suite) bool {
    return switch (s) {
        Cipher.wep40, Cipher.wep104, Cipher.tkip, Cipher.ccmp128, Cipher.gcmp128, Cipher.gcmp256, Cipher.ccmp256, Cipher.group_not_allowed => true,
        else => false,
    };
}

/// RSN capabilities bits (clause 9.4.2.24.4).
pub const RSN_CAP_PREAUTH: u16 = 0x0001;
pub const RSN_CAP_MFPR: u16 = 0x0040;
pub const RSN_CAP_MFPC: u16 = 0x0080;

pub const max_suites = 4;

pub const Rsn = struct {
    version: u16 = 1,
    group: Suite = Cipher.ccmp128,
    pairwise: [max_suites]Suite = undefined,
    pairwise_count: usize = 0,
    akm: [max_suites]Suite = undefined,
    akm_count: usize = 0,
    capabilities: u16 = 0,
    pmkid_count: usize = 0,
    /// The PMKIDs, 16 octets each, as they stand in the element.
    pmkids: []const u8 = &.{},
    group_mgmt: ?Suite = null,

    pub fn pairwiseSuites(r: *const Rsn) []const Suite {
        return r.pairwise[0..r.pairwise_count];
    }
    pub fn akmSuites(r: *const Rsn) []const Suite {
        return r.akm[0..r.akm_count];
    }
    pub fn hasPairwise(r: *const Rsn, s: Suite) bool {
        return std.mem.indexOfScalar(Suite, r.pairwiseSuites(), s) != null;
    }
    pub fn hasAkm(r: *const Rsn, s: Suite) bool {
        return std.mem.indexOfScalar(Suite, r.akmSuites(), s) != null;
    }
};

pub const RsnError = error{ Truncated, BadVersion, BadSuite, BadCount };

fn readSuite(b: []const u8) Suite {
    return std.mem.readInt(u32, b[0..4], .big);
}

/// The body of an RSN element. Every field after the version may be
/// left off from the end; a list may hold more suites than `max_suites`,
/// and those past it are not kept. Bytes after the last known field are
/// a later revision's and are left alone.
pub fn parseRsn(body: []const u8) RsnError!Rsn {
    var r: Rsn = .{};
    if (body.len < 2) return error.Truncated;
    r.version = std.mem.readInt(u16, body[0..2], .little);
    if (r.version != 1) return error.BadVersion;
    var b = body[2..];
    // Without the rest, CCMP-128 for both and 802.1X are meant.
    r.pairwise[0] = Cipher.ccmp128;
    r.pairwise_count = 1;
    r.akm[0] = Akm.ieee8021x;
    r.akm_count = 1;
    if (b.len == 0) return r;
    if (b.len < 4) return error.Truncated;
    r.group = readSuite(b);
    if (!isGroupCipher(r.group)) return error.BadSuite;
    b = b[4..];

    if (b.len == 1) return error.Truncated;
    if (b.len >= 2) {
        const n = std.mem.readInt(u16, b[0..2], .little);
        b = b[2..];
        if (n == 0 or n > b.len / 4) return error.BadCount;
        r.pairwise_count = 0;
        for (0..n) |i| {
            const s = readSuite(b[i * 4 ..]);
            if (isGroupMgmtCipher(s) or s == Cipher.group_not_allowed) return error.BadSuite;
            if (r.pairwise_count < max_suites) {
                r.pairwise[r.pairwise_count] = s;
                r.pairwise_count += 1;
            }
        }
        b = b[n * 4 ..];
    }

    if (b.len == 1) return error.Truncated;
    if (b.len >= 2) {
        const n = std.mem.readInt(u16, b[0..2], .little);
        b = b[2..];
        if (n > b.len / 4) return error.BadCount;
        r.akm_count = 0;
        for (0..n) |i| {
            if (r.akm_count < max_suites) {
                r.akm[r.akm_count] = readSuite(b[i * 4 ..]);
                r.akm_count += 1;
            }
        }
        b = b[n * 4 ..];
    }

    // A lone octet where the capabilities are is ignored, as hostapd does.
    if (b.len < 2) return r;
    r.capabilities = std.mem.readInt(u16, b[0..2], .little);
    b = b[2..];

    if (b.len >= 2) {
        const n = std.mem.readInt(u16, b[0..2], .little);
        b = b[2..];
        if (n > b.len / 16) return error.BadCount;
        r.pmkid_count = n;
        r.pmkids = b[0 .. n * 16];
        b = b[n * 16 ..];
    }

    if (b.len >= 4) {
        const s = readSuite(b);
        if (!isGroupMgmtCipher(s)) return error.BadSuite;
        r.group_mgmt = s;
    }
    return r;
}

/// A whole RSN element: its id, its length, which must be the rest.
pub fn parseRsnElement(elem: []const u8) RsnError!Rsn {
    if (elem.len < 2 or elem[0] != Id.rsn) return error.Truncated;
    if (elem.len != @as(usize, elem[1]) + 2) return error.Truncated;
    return parseRsn(elem[2..]);
}

/// Writes an RSN element for an association request: one pairwise
/// cipher, one AKM, the capabilities, the PMKIDs if any, and the group
/// management cipher if protected management frames are on.
pub fn putRsn(w: *frame.Writer, r: *const Rsn) frame.Error!void {
    var body: [2 + 4 + 2 + 4 * max_suites + 2 + 4 * max_suites + 2 + 2 + 16 * 4 + 4]u8 = undefined;
    var bw: frame.Writer = .{ .buf = &body };
    try bw.u16le(r.version);
    try putSuite(&bw, r.group);
    try bw.u16le(@intCast(r.pairwise_count));
    for (r.pairwiseSuites()) |s| try putSuite(&bw, s);
    try bw.u16le(@intCast(r.akm_count));
    for (r.akmSuites()) |s| try putSuite(&bw, s);
    try bw.u16le(r.capabilities);
    if (r.pmkid_count > 0 or r.group_mgmt != null) {
        try bw.u16le(@intCast(r.pmkid_count));
        try bw.put(r.pmkids);
    }
    if (r.group_mgmt) |s| try putSuite(&bw, s);
    try put(w, Id.rsn, bw.written());
}

fn putSuite(w: *frame.Writer, s: Suite) frame.Error!void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, s, .big);
    try w.put(&b);
}

/// RSN extension capability bits (clause 9.4.2.241): the first octet's
/// low four bits are the field's length less one.
pub const RSNX_SAE_H2E: u5 = 5;
pub const RSNX_SAE_PK: u5 = 6;

pub fn rsnxHas(data: []const u8, bit: u5) bool {
    const byte = bit / 8;
    if (byte >= data.len) return false;
    return data[byte] & (@as(u8, 1) << @intCast(bit % 8)) != 0;
}

// What a scan finds.

pub const Security = enum { open, wep, wpa2_psk, wpa3_sae, wpa2_wpa3, enterprise, other };

pub const Bss = struct {
    bssid: frame.Addr,
    ssid: [32]u8 = undefined,
    ssid_len: usize = 0,
    channel: ?u8 = null,
    capability: u16,
    interval: u16,
    rsn: ?Rsn = null,
    /// The RSN element as the AP sent it: the 4-way handshake's third
    /// message must carry the same bytes.
    rsn_elem: []const u8 = &.{},
    sae_h2e: bool = false,
    /// Rates in units of 500 kbit/s, the basic-rate bit cleared.
    max_rate: u8 = 0,

    pub fn ssidSlice(b: *const Bss) []const u8 {
        return b.ssid[0..b.ssid_len];
    }

    pub fn security(b: *const Bss) Security {
        const r = b.rsn orelse return if (b.capability & frame.CAP_PRIVACY != 0) .wep else .open;
        const psk = r.hasAkm(Akm.psk) or r.hasAkm(Akm.psk_sha256);
        const sae = r.hasAkm(Akm.sae) or r.hasAkm(Akm.sae_ext_key);
        if (psk and sae) return .wpa2_wpa3;
        if (sae) return .wpa3_sae;
        if (psk) return .wpa2_psk;
        if (r.hasAkm(Akm.ieee8021x)) return .enterprise;
        return .other;
    }
};

pub const ScanError = error{ Truncated, Unsupported, NoSpace, Malformed } || RsnError;

/// What a beacon or probe response says of its network.
pub fn parseScanResult(f: []const u8) ScanError!Bss {
    const h = try frame.parseHeader(f);
    if (h.fc.frameType() != .management) return error.Unsupported;
    const sub = h.fc.subtype();
    if (sub != frame.Mgmt.beacon and sub != frame.Mgmt.probe_resp) return error.Unsupported;
    const bcn = try frame.parseBeacon(f[h.len..]);
    var bss: Bss = .{ .bssid = h.addr3, .capability = bcn.capability, .interval = bcn.interval };
    var it = iterate(bcn.ies);
    while (it.next()) |e| switch (e.id) {
        Id.ssid => {
            if (e.data.len > 32) return error.Malformed;
            @memcpy(bss.ssid[0..e.data.len], e.data);
            bss.ssid_len = e.data.len;
        },
        Id.ds_params => if (e.data.len >= 1) {
            bss.channel = e.data[0];
        },
        Id.supported_rates, Id.ext_rates => for (e.data) |rate| {
            bss.max_rate = @max(bss.max_rate, rate & 0x7f);
        },
        Id.rsn => {
            bss.rsn = try parseRsn(e.data);
            const start = @intFromPtr(e.data.ptr) - @intFromPtr(f.ptr) - 2;
            bss.rsn_elem = f[start..][0 .. e.data.len + 2];
        },
        Id.rsnx => bss.sae_h2e = rsnxHas(e.data, RSNX_SAE_H2E),
        else => {},
    };
    if (it.malformed) return error.Malformed;
    return bss;
}
