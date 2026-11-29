//! DHCP messages (RFC 2131, options of RFC 2132), written and read in
//! buffers: what a client sends to be given an address (DISCOVER, then
//! REQUEST) and what a server answers (OFFER, ACK, NAK). No kernel
//! dependencies, like `packet.zig`; the exchange itself is the stack's
//! (`stack.configure`). Host-tested in `tests/host/net_test.zig`.
//!
//! A message is BOOTP's fixed 236 bytes, a four-byte cookie, then
//! options: a code, a length, that many bytes. What a server sends is not
//! believed before it is checked: it must be a reply, to this exchange
//! (`xid`), for this card, and every option must lie inside the message.

const std = @import("std");
const packet = @import("packet.zig");

const Ip = packet.Ip;
const Mac = packet.Mac;

pub const CLIENT_PORT: u16 = 68;
pub const SERVER_PORT: u16 = 67;

/// BOOTP's fixed part and the cookie.
pub const HEADER = 240;
/// The least a message is on the wire (BOOTP's 300 bytes): shorter ones
/// are padded, as some servers and relays drop them otherwise.
pub const MIN_LEN = 300;

const COOKIE = [4]u8{ 0x63, 0x82, 0x53, 0x63 };

pub const Kind = enum(u8) { discover = 1, offer = 2, request = 3, decline = 4, ack = 5, nak = 6, release = 7, _ };

const OPT_PAD = 0;
const OPT_MASK = 1;
const OPT_ROUTER = 3;
const OPT_DNS = 6;
const OPT_REQUESTED = 50;
const OPT_LEASE = 51;
const OPT_KIND = 53;
const OPT_SERVER = 54;
const OPT_PARAMETERS = 55;
const OPT_END = 255;

fn put32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .big);
}
fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

/// The fixed part of a request from the card `mac` in the exchange `xid`,
/// asking for answers by broadcast (the client has no address to be sent
/// to yet). The options go at `HEADER`.
fn writeHeader(buf: []u8, xid: u32, mac: Mac) void {
    @memset(buf[0..MIN_LEN], 0);
    buf[0] = 1; // a request
    buf[1] = 1; // Ethernet
    buf[2] = 6;
    put32(buf, 4, xid);
    buf[10] = 0x80; // flags: broadcast
    @memcpy(buf[28..34], &mac);
    @memcpy(buf[236..240], &COOKIE);
}

/// The options that say what the client wants to be told.
fn writeParameters(buf: []u8, at: usize) usize {
    buf[at] = OPT_PARAMETERS;
    buf[at + 1] = 4;
    buf[at + 2] = OPT_MASK;
    buf[at + 3] = OPT_ROUTER;
    buf[at + 4] = OPT_DNS;
    buf[at + 5] = OPT_LEASE;
    return at + 6;
}

/// Write a DISCOVER into `buf` (at least `MIN_LEN` bytes); its length.
pub fn writeDiscover(buf: []u8, xid: u32, mac: Mac) usize {
    writeHeader(buf, xid, mac);
    var at: usize = HEADER;
    buf[at] = OPT_KIND;
    buf[at + 1] = 1;
    buf[at + 2] = @intFromEnum(Kind.discover);
    at = writeParameters(buf, at + 3);
    buf[at] = OPT_END;
    return @max(at + 1, MIN_LEN);
}

/// Write a REQUEST for `address`, as `server` offered it; its length.
pub fn writeRequest(buf: []u8, xid: u32, mac: Mac, address: Ip, server: Ip) usize {
    writeHeader(buf, xid, mac);
    var at: usize = HEADER;
    buf[at] = OPT_KIND;
    buf[at + 1] = 1;
    buf[at + 2] = @intFromEnum(Kind.request);
    at += 3;
    buf[at] = OPT_REQUESTED;
    buf[at + 1] = 4;
    put32(buf, at + 2, address);
    at += 6;
    buf[at] = OPT_SERVER;
    buf[at + 1] = 4;
    put32(buf, at + 2, server);
    at = writeParameters(buf, at + 6);
    buf[at] = OPT_END;
    return @max(at + 1, MIN_LEN);
}

/// What a server said. Fields it did not send are zero.
pub const Reply = struct {
    kind: Kind,
    /// The address offered or given.
    address: Ip,
    server: Ip = 0,
    netmask: Ip = 0,
    router: Ip = 0,
    dns: Ip = 0,
    /// Seconds the address is the client's.
    lease: u32 = 0,
};

/// Read a server's message, if it is an answer in the exchange `xid` to
/// the card `mac`; null for anything else or anything malformed.
pub fn parseReply(p: []const u8, xid: u32, mac: Mac) ?Reply {
    if (p.len < HEADER) return null;
    if (p[0] != 2 or p[1] != 1 or p[2] != 6) return null; // a reply, Ethernet
    if (get32(p, 4) != xid) return null;
    if (!std.mem.eql(u8, p[28..34], &mac)) return null;
    if (!std.mem.eql(u8, p[236..240], &COOKIE)) return null;
    var r: Reply = .{ .kind = @enumFromInt(0), .address = get32(p, 16) };
    var seen_kind = false;
    var at: usize = HEADER;
    while (at < p.len) {
        const code = p[at];
        if (code == OPT_END) break;
        if (code == OPT_PAD) {
            at += 1;
            continue;
        }
        if (at + 2 > p.len) return null;
        const len: usize = p[at + 1];
        const value = at + 2;
        if (value + len > p.len) return null;
        switch (code) {
            OPT_KIND => if (len == 1) {
                r.kind = @enumFromInt(p[value]);
                seen_kind = true;
            } else return null,
            OPT_MASK => if (len == 4) {
                r.netmask = get32(p, value);
            } else return null,
            // The first of each list: one router, one name server.
            OPT_ROUTER => if (len >= 4 and len % 4 == 0) {
                r.router = get32(p, value);
            } else return null,
            OPT_DNS => if (len >= 4 and len % 4 == 0) {
                r.dns = get32(p, value);
            } else return null,
            OPT_LEASE => if (len == 4) {
                r.lease = get32(p, value);
            } else return null,
            OPT_SERVER => if (len == 4) {
                r.server = get32(p, value);
            } else return null,
            else => {},
        }
        at = value + len;
    }
    if (!seen_kind) return null; // plain BOOTP, not DHCP
    return r;
}
