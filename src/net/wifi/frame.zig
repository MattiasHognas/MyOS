//! 802.11 MAC frames as a station sees them: the frame control field,
//! the MAC header of management and data frames (with the QoS control
//! field, a fourth address and the HT control field), the bodies of the
//! management frames a station needs to find a network and join it
//! (beacon, probe request and response, authentication, association
//! request and response, deauthentication and disassociation), and data
//! frames carrying an LLC/SNAP header (how EAPOL travels).
//!
//! Layouts from IEEE Std 802.11-2020, clause 9. Every field is little
//! endian except the LLC/SNAP EtherType, which is big endian. What a
//! frame says came from the air: every length is checked before it is
//! read.

const std = @import("std");

pub const Addr = [6]u8;
pub const broadcast: Addr = @splat(0xff);

pub const Error = error{ Truncated, Unsupported, NoSpace };

pub const Type = enum(u2) { management = 0, control = 1, data = 2, extension = 3 };

/// Management subtypes.
pub const Mgmt = struct {
    pub const assoc_req: u4 = 0;
    pub const assoc_resp: u4 = 1;
    pub const reassoc_req: u4 = 2;
    pub const reassoc_resp: u4 = 3;
    pub const probe_req: u4 = 4;
    pub const probe_resp: u4 = 5;
    pub const beacon: u4 = 8;
    pub const disassoc: u4 = 10;
    pub const auth: u4 = 11;
    pub const deauth: u4 = 12;
    pub const action: u4 = 13;
};

/// Data subtypes: bit 3 says a QoS control field follows the addresses,
/// bit 2 that the frame carries no payload.
pub const DataSub = struct {
    pub const data: u4 = 0;
    pub const null_data: u4 = 4;
    pub const qos_data: u4 = 8;
    pub const qos_null: u4 = 12;
};

/// Flag bits of the frame control field (its second octet, as bits 8..15).
pub const FC_TO_DS: u16 = 0x0100;
pub const FC_FROM_DS: u16 = 0x0200;
pub const FC_MORE_FRAG: u16 = 0x0400;
pub const FC_RETRY: u16 = 0x0800;
pub const FC_PWR_MGT: u16 = 0x1000;
pub const FC_MORE_DATA: u16 = 0x2000;
pub const FC_PROTECTED: u16 = 0x4000;
pub const FC_ORDER: u16 = 0x8000;

pub const FrameControl = struct {
    raw: u16,

    pub fn make(t: Type, sub: u4, flags: u16) FrameControl {
        return .{ .raw = (@as(u16, @backingInt(t)) << 2) | (@as(u16, sub) << 4) | flags };
    }
    pub fn version(fc: FrameControl) u2 {
        return @truncate(fc.raw);
    }
    pub fn frameType(fc: FrameControl) Type {
        return @fromBackingInt(@intCast(@as(u2, @truncate(fc.raw >> 2))));
    }
    pub fn subtype(fc: FrameControl) u4 {
        return @truncate(fc.raw >> 4);
    }
    pub fn has(fc: FrameControl, flag: u16) bool {
        return fc.raw & flag != 0;
    }
    pub fn isQosData(fc: FrameControl) bool {
        return fc.frameType() == .data and fc.subtype() & 0x8 != 0;
    }
};

/// The MAC header of a management or data frame.
pub const Header = struct {
    fc: FrameControl,
    duration: u16,
    addr1: Addr,
    addr2: Addr,
    addr3: Addr,
    seq_ctrl: u16,
    addr4: ?Addr = null,
    qos: ?u16 = null,
    htc: ?u32 = null,
    /// Bytes from the start of the frame to the body.
    len: usize,

    pub fn seqNum(h: Header) u12 {
        return @truncate(h.seq_ctrl >> 4);
    }
    pub fn fragNum(h: Header) u4 {
        return @truncate(h.seq_ctrl);
    }
    pub fn tid(h: Header) u4 {
        return if (h.qos) |q| @truncate(q) else 0;
    }

    /// The destination, source and BSS of a data frame, from the two
    /// DS bits (clause 9.3.2.1, table 9-30).
    pub fn da(h: Header) Addr {
        return if (h.fc.has(FC_TO_DS)) h.addr3 else h.addr1;
    }
    pub fn sa(h: Header) Addr {
        if (h.fc.has(FC_TO_DS) and h.fc.has(FC_FROM_DS)) return h.addr4.?;
        return if (h.fc.has(FC_FROM_DS)) h.addr3 else h.addr2;
    }
    pub fn bssid(h: Header) ?Addr {
        const to = h.fc.has(FC_TO_DS);
        const from = h.fc.has(FC_FROM_DS);
        if (to and from) return null;
        if (to) return h.addr1;
        if (from) return h.addr2;
        return h.addr3;
    }
};

fn le16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}

/// The header of a management or data frame. Control and extension
/// frames are not taken.
pub fn parseHeader(frame: []const u8) Error!Header {
    if (frame.len < 24) return error.Truncated;
    const fc: FrameControl = .{ .raw = le16(frame[0..2]) };
    if (fc.version() != 0) return error.Unsupported;
    const t = fc.frameType();
    if (t != .management and t != .data) return error.Unsupported;
    var h: Header = .{
        .fc = fc,
        .duration = le16(frame[2..4]),
        .addr1 = frame[4..10].*,
        .addr2 = frame[10..16].*,
        .addr3 = frame[16..22].*,
        .seq_ctrl = le16(frame[22..24]),
        .len = 24,
    };
    if (t == .data and fc.has(FC_TO_DS) and fc.has(FC_FROM_DS)) {
        if (frame.len < h.len + 6) return error.Truncated;
        h.addr4 = frame[h.len..][0..6].*;
        h.len += 6;
    }
    if (fc.isQosData()) {
        if (frame.len < h.len + 2) return error.Truncated;
        h.qos = le16(frame[h.len..][0..2]);
        h.len += 2;
    }
    // The order bit means an HT control field in QoS data and in
    // management frames; in other data frames it is the strict order.
    if (fc.has(FC_ORDER) and (t == .management or fc.isQosData())) {
        if (frame.len < h.len + 4) return error.Truncated;
        h.htc = std.mem.readInt(u32, frame[h.len..][0..4], .little);
        h.len += 4;
    }
    return h;
}

/// A cursor writing into a caller's buffer.
pub const Writer = struct {
    buf: []u8,
    len: usize = 0,

    pub fn put(w: *Writer, bytes: []const u8) Error!void {
        if (w.buf.len - w.len < bytes.len) return error.NoSpace;
        @memcpy(w.buf[w.len..][0..bytes.len], bytes);
        w.len += bytes.len;
    }
    pub fn byte(w: *Writer, v: u8) Error!void {
        try w.put(&.{v});
    }
    pub fn u16le(w: *Writer, v: u16) Error!void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .little);
        try w.put(&b);
    }
    pub fn u16be(w: *Writer, v: u16) Error!void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .big);
        try w.put(&b);
    }
    pub fn u64le(w: *Writer, v: u64) Error!void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        try w.put(&b);
    }
    pub fn written(w: *const Writer) []u8 {
        return w.buf[0..w.len];
    }
};

/// Writes a three-address header: `seq` is the sequence number, the
/// fragment number is 0.
pub fn putHeader(w: *Writer, fc: FrameControl, a1: Addr, a2: Addr, a3: Addr, seq: u12) Error!void {
    try w.u16le(fc.raw);
    try w.u16le(0);
    try w.put(&a1);
    try w.put(&a2);
    try w.put(&a3);
    try w.u16le(@as(u16, seq) << 4);
}

// Management frame bodies.

/// Status codes this layer names (clause 9.4.1.9).
pub const Status = struct {
    pub const success: u16 = 0;
    pub const unspecified: u16 = 1;
    pub const anti_clogging_token_required: u16 = 76;
    pub const finite_cyclic_group_not_supported: u16 = 77;
    pub const unknown_password_identifier: u16 = 123;
    pub const sae_hash_to_element: u16 = 126;
};

/// Reason codes this layer names (clause 9.4.1.7).
pub const Reason = struct {
    pub const unspecified: u16 = 1;
    pub const prev_auth_not_valid: u16 = 2;
    pub const deauth_leaving: u16 = 3;
    pub const inactivity: u16 = 4;
    /// A frame of class 3 from a station not associated: what an AP that
    /// lost a station's state says, and what has a station with
    /// protected management frames ask by SA Query.
    pub const class3_from_nonassoc: u16 = 7;
    pub const microchip_mic_failure: u16 = 14;
    pub const fourway_handshake_timeout: u16 = 15;
    pub const group_key_update_timeout: u16 = 16;
    pub const ie_in_4way_differs: u16 = 17;
};

/// Capability information bits (clause 9.4.1.4).
pub const CAP_ESS: u16 = 0x0001;
pub const CAP_IBSS: u16 = 0x0002;
pub const CAP_PRIVACY: u16 = 0x0010;
pub const CAP_SHORT_PREAMBLE: u16 = 0x0020;
pub const CAP_SPECTRUM_MGMT: u16 = 0x0100;
pub const CAP_SHORT_SLOT: u16 = 0x0400;

/// A beacon or a probe response.
pub const Beacon = struct {
    timestamp: u64,
    interval: u16,
    capability: u16,
    ies: []const u8,
};

pub fn parseBeacon(body: []const u8) Error!Beacon {
    if (body.len < 12) return error.Truncated;
    return .{
        .timestamp = std.mem.readInt(u64, body[0..8], .little),
        .interval = le16(body[8..10]),
        .capability = le16(body[10..12]),
        .ies = body[12..],
    };
}

/// Authentication algorithms (clause 9.4.1.1).
pub const AuthAlg = struct {
    pub const open: u16 = 0;
    pub const shared_key: u16 = 1;
    pub const fast_bss: u16 = 2;
    pub const sae: u16 = 3;
};

pub const Auth = struct {
    algorithm: u16,
    transaction: u16,
    status: u16,
    /// For SAE the commit or confirm fields; otherwise elements.
    rest: []const u8,
};

pub fn parseAuth(body: []const u8) Error!Auth {
    if (body.len < 6) return error.Truncated;
    return .{
        .algorithm = le16(body[0..2]),
        .transaction = le16(body[2..4]),
        .status = le16(body[4..6]),
        .rest = body[6..],
    };
}

pub const AssocReq = struct {
    capability: u16,
    listen_interval: u16,
    /// The AP the station is moving from, in a reassociation request.
    current_ap: ?Addr = null,
    ies: []const u8,
};

pub fn parseAssocReq(body: []const u8, reassoc: bool) Error!AssocReq {
    const fixed: usize = if (reassoc) 10 else 4;
    if (body.len < fixed) return error.Truncated;
    return .{
        .capability = le16(body[0..2]),
        .listen_interval = le16(body[2..4]),
        .current_ap = if (reassoc) body[4..10].* else null,
        .ies = body[fixed..],
    };
}

pub const AssocResp = struct {
    capability: u16,
    status: u16,
    /// The association id, without the two top bits the field sets.
    aid: u14,
    ies: []const u8,
};

pub fn parseAssocResp(body: []const u8) Error!AssocResp {
    if (body.len < 6) return error.Truncated;
    return .{
        .capability = le16(body[0..2]),
        .status = le16(body[2..4]),
        .aid = @truncate(le16(body[4..6])),
        .ies = body[6..],
    };
}

/// The reason code of a deauthentication or disassociation.
pub fn parseReason(body: []const u8) Error!u16 {
    if (body.len < 2) return error.Truncated;
    return le16(body[0..2]);
}

/// A probe request from `sa` to `da` (broadcast for a wildcard scan) in
/// BSS `bssid`, carrying the elements `ies` (SSID first, then rates).
pub fn buildProbeReq(buf: []u8, sa: Addr, da: Addr, bssid: Addr, seq: u12, ies: []const u8) Error![]u8 {
    var w: Writer = .{ .buf = buf };
    try putHeader(&w, .make(.management, Mgmt.probe_req, 0), da, sa, bssid, seq);
    try w.put(ies);
    return w.written();
}

/// An authentication frame from `sa` to the AP `bssid`; `rest` is the
/// algorithm's own part (empty for open system, the SAE fields for SAE).
pub fn buildAuth(buf: []u8, sa: Addr, bssid: Addr, seq: u12, alg: u16, transaction: u16, status: u16, rest: []const u8) Error![]u8 {
    var w: Writer = .{ .buf = buf };
    try putHeader(&w, .make(.management, Mgmt.auth, 0), bssid, sa, bssid, seq);
    try w.u16le(alg);
    try w.u16le(transaction);
    try w.u16le(status);
    try w.put(rest);
    return w.written();
}

/// An association request to `bssid` with the elements `ies` (SSID,
/// rates, RSN and the capabilities the station has).
pub fn buildAssocReq(buf: []u8, sa: Addr, bssid: Addr, seq: u12, capability: u16, listen_interval: u16, ies: []const u8) Error![]u8 {
    var w: Writer = .{ .buf = buf };
    try putHeader(&w, .make(.management, Mgmt.assoc_req, 0), bssid, sa, bssid, seq);
    try w.u16le(capability);
    try w.u16le(listen_interval);
    try w.put(ies);
    return w.written();
}

/// A deauthentication (`subtype` Mgmt.deauth) or disassociation
/// (Mgmt.disassoc) with its reason.
pub fn buildLeave(buf: []u8, subtype: u4, sa: Addr, da: Addr, bssid: Addr, seq: u12, reason: u16) Error![]u8 {
    std.debug.assert(subtype == Mgmt.deauth or subtype == Mgmt.disassoc);
    var w: Writer = .{ .buf = buf };
    try putHeader(&w, .make(.management, subtype, 0), da, sa, bssid, seq);
    try w.u16le(reason);
    return w.written();
}

// Data frames.

pub const ETH_P_PAE: u16 = 0x888E;
pub const ETH_P_IP: u16 = 0x0800;
pub const ETH_P_IPV6: u16 = 0x86DD;
pub const ETH_P_ARP: u16 = 0x0806;

const snap_prefix = [_]u8{ 0xAA, 0xAA, 0x03, 0x00, 0x00, 0x00 };

pub const Llc = struct { ethertype: u16, payload: []const u8 };

/// The EtherType and payload behind an RFC 1042 LLC/SNAP header.
pub fn parseLlcSnap(body: []const u8) ?Llc {
    if (body.len < 8 or !std.mem.eql(u8, body[0..6], &snap_prefix)) return null;
    return .{ .ethertype = std.mem.readInt(u16, body[6..8], .big), .payload = body[8..] };
}

/// A data frame from a station to its AP (To DS): QoS data with TID
/// `tid` when given, plain data otherwise, the payload behind an
/// LLC/SNAP header naming `ethertype`. The frame is not protected; the
/// cipher sets the bit when it encrypts.
pub fn buildDataToAp(buf: []u8, bssid: Addr, sa: Addr, da: Addr, seq: u12, tid: ?u4, ethertype: u16, payload: []const u8) Error![]u8 {
    var w: Writer = .{ .buf = buf };
    const sub = if (tid != null) DataSub.qos_data else DataSub.data;
    try putHeader(&w, .make(.data, sub, FC_TO_DS), bssid, sa, da, seq);
    if (tid) |t| try w.u16le(t);
    try w.put(&snap_prefix);
    try w.u16be(ethertype);
    try w.put(payload);
    return w.written();
}

/// A received data frame as an Ethernet frame would carry it.
pub const Ethernet = struct { da: Addr, sa: Addr, ethertype: u16, payload: []const u8 };

pub fn dataToEthernet(frame: []const u8) Error!Ethernet {
    const h = try parseHeader(frame);
    if (h.fc.frameType() != .data) return error.Unsupported;
    if (h.fc.subtype() & 0x4 != 0) return error.Unsupported; // no payload
    if (h.fc.has(FC_PROTECTED)) return error.Unsupported; // decrypt first
    if (h.qos) |q| if (q & 0x80 != 0) return error.Unsupported; // A-MSDU
    const llc = parseLlcSnap(frame[h.len..]) orelse return error.Unsupported;
    return .{ .da = h.da(), .sa = h.sa(), .ethertype = llc.ethertype, .payload = llc.payload };
}

// The AP's side: what an access point sends (the test's access point,
// a program on the virtual radio pair, uses these).

/// A beacon (`subtype` Mgmt.beacon, to broadcast) or a probe response
/// (Mgmt.probe_resp, to the station that asked) of BSS `bssid`.
pub fn buildBeacon(buf: []u8, subtype: u4, da: Addr, bssid: Addr, seq: u12, timestamp: u64, interval: u16, capability: u16, ies: []const u8) Error![]u8 {
    std.debug.assert(subtype == Mgmt.beacon or subtype == Mgmt.probe_resp);
    var w: Writer = .{ .buf = buf };
    try putHeader(&w, .make(.management, subtype, 0), da, bssid, bssid, seq);
    try w.u64le(timestamp);
    try w.u16le(interval);
    try w.u16le(capability);
    try w.put(ies);
    return w.written();
}

/// An authentication frame from the AP `bssid` to station `da`.
pub fn buildAuthReply(buf: []u8, da: Addr, bssid: Addr, seq: u12, alg: u16, transaction: u16, status: u16, rest: []const u8) Error![]u8 {
    var w: Writer = .{ .buf = buf };
    try putHeader(&w, .make(.management, Mgmt.auth, 0), da, bssid, bssid, seq);
    try w.u16le(alg);
    try w.u16le(transaction);
    try w.u16le(status);
    try w.put(rest);
    return w.written();
}

/// An association response to station `da`: its status and, on success,
/// its association id (sent with the two top bits set).
pub fn buildAssocResp(buf: []u8, da: Addr, bssid: Addr, seq: u12, capability: u16, status: u16, aid: u14, ies: []const u8) Error![]u8 {
    var w: Writer = .{ .buf = buf };
    try putHeader(&w, .make(.management, Mgmt.assoc_resp, 0), da, bssid, bssid, seq);
    try w.u16le(capability);
    try w.u16le(status);
    try w.u16le(@as(u16, aid) | 0xC000);
    try w.put(ies);
    return w.written();
}

/// A data frame from the AP to station `da` (From DS), from `sa` behind
/// the AP, the payload behind an LLC/SNAP header naming `ethertype`.
pub fn buildDataFromAp(buf: []u8, da: Addr, bssid: Addr, sa: Addr, seq: u12, ethertype: u16, payload: []const u8) Error![]u8 {
    var w: Writer = .{ .buf = buf };
    try putHeader(&w, .make(.data, DataSub.data, FC_FROM_DS), da, bssid, sa, seq);
    try w.put(&snap_prefix);
    try w.u16be(ethertype);
    try w.put(payload);
    return w.written();
}

// Action frames.

/// Action categories this layer names (clause 9.4.1.11).
pub const Category = struct {
    pub const public: u8 = 4;
    pub const ht: u8 = 7;
    pub const sa_query: u8 = 8;
    pub const unprotected_wnm: u8 = 11;
    pub const self_protected: u8 = 15;
    pub const unprotected_dmg: u8 = 20;
    pub const vht: u8 = 21;
    pub const unprotected_s1g: u8 = 22;
    pub const vendor_specific: u8 = 127;
};

/// Whether an action frame of `category` is a robust management frame,
/// protected once management frames are (clause 9.4.1.11, Table 9-51;
/// as Linux's `_ieee80211_is_robust_mgmt_frame`): all but the categories
/// that are sent before or without keys.
pub fn isRobustAction(category: u8) bool {
    return switch (category & 0x7f) {
        Category.public, Category.ht, Category.unprotected_wnm, Category.self_protected, Category.unprotected_dmg, Category.vht, Category.unprotected_s1g, Category.vendor_specific => false,
        else => true,
    };
}

/// SA Query's actions (clause 9.6.9) and its transaction identifier's
/// length.
pub const SaQuery = struct {
    pub const request: u8 = 0;
    pub const response: u8 = 1;
    pub const ID_LEN = 2;
};

/// An SA Query request or response from `sa` to `da` in the BSS `bssid`
/// with the transaction identifier `id`.
pub fn buildSaQuery(buf: []u8, action: u8, sa: Addr, da: Addr, bssid: Addr, seq: u12, id: [SaQuery.ID_LEN]u8) Error![]u8 {
    var w: Writer = .{ .buf = buf };
    try putHeader(&w, FrameControl.make(.management, Mgmt.action, 0), da, sa, bssid, seq);
    try w.byte(Category.sa_query);
    try w.byte(action);
    try w.put(&id);
    return w.written();
}

pub const SaQueryFrame = struct { action: u8, id: [SaQuery.ID_LEN]u8 };

/// An action frame's body, if it is an SA Query.
pub fn parseSaQuery(body: []const u8) ?SaQueryFrame {
    if (body.len < 2 + SaQuery.ID_LEN or body[0] != Category.sa_query) return null;
    if (body[1] != SaQuery.request and body[1] != SaQuery.response) return null;
    return .{ .action = body[1], .id = body[2..4].* };
}
