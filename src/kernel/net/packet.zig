//! The network protocols' packets, read and written in buffers: Ethernet,
//! ARP, IPv4, ICMP and UDP (TCP comes next to them). No kernel
//! dependencies: the stack (`stack.zig`) is the kernel's half, and this
//! half is tested on the host against packets worked out by hand and
//! taken from real traffic (`tests/host/net_test.zig`).
//!
//! Everything on the wire is big-endian. What is read is checked before
//! it is believed: lengths against the buffer, versions, checksums; a
//! packet that fails is null, and the caller drops it.

const std = @import("std");

/// DHCP's messages, carried in UDP.
pub const dhcp = @import("dhcp.zig");
/// TCP: segments and a connection's state machine.
pub const tcp = @import("tcp.zig");

pub const ETH_HEADER = 14;
pub const ETH_MIN_FRAME = 60; // without the checksum, which the card adds
pub const IP_HEADER = 20;
pub const UDP_HEADER = 8;
pub const ICMP_HEADER = 8;

pub const ETHERTYPE_IPV4: u16 = 0x0800;
pub const ETHERTYPE_ARP: u16 = 0x0806;
pub const PROTO_ICMP: u8 = 1;
pub const PROTO_TCP: u8 = 6;
pub const PROTO_UDP: u8 = 17;

pub const Mac = [6]u8;
pub const BROADCAST: Mac = @splat(0xFF);
/// The address that means everyone on this network (the limited broadcast).
pub const IP_BROADCAST: Ip = 0xFFFF_FFFF;

/// An IPv4 address as the number it is on the wire (big-endian order of
/// its bytes: 10.0.2.15 is 0x0A00020F).
pub const Ip = u32;

pub fn ip(a: u8, b: u8, c: u8, d: u8) Ip {
    return @as(u32, a) << 24 | @as(u32, b) << 16 | @as(u32, c) << 8 | d;
}

fn get16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}
fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}
fn put16(b: []u8, at: usize, v: u16) void {
    std.mem.writeInt(u16, b[at..][0..2], v, .big);
}
fn put32(b: []u8, at: usize, v: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], v, .big);
}

// ---------------------------------------------------------------------------
// The Internet checksum (RFC 1071): the ones' complement of the ones'
// complement sum of 16-bit words.

/// The sum of `data` as 16-bit big-endian words (a last odd byte padded
/// with zero), added to `initial`, not yet folded or complemented.
pub fn sum(data: []const u8, initial: u32) u32 {
    var s: u64 = initial;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) s += get16(data, i);
    if (i < data.len) s += @as(u16, data[i]) << 8;
    return fold(s);
}

fn fold(s: u64) u32 {
    var v = s;
    while (v >> 16 != 0) v = (v & 0xFFFF) + (v >> 16);
    return @intCast(v);
}

/// The checksum to put in a header: the complement of the folded sum.
pub fn checksum(data: []const u8, initial: u32) u16 {
    return ~@as(u16, @truncate(sum(data, initial)));
}

/// UDP's and TCP's pseudo-header: the addresses, the protocol and the
/// length, as the sum to start from.
pub fn pseudoSum(src: Ip, dst: Ip, proto: u8, len: u16) u32 {
    return fold(@as(u64, src >> 16) + (src & 0xFFFF) + (dst >> 16) + (dst & 0xFFFF) + proto + len);
}

// ---------------------------------------------------------------------------
// Ethernet

pub const Ethernet = struct {
    dst: Mac,
    src: Mac,
    ethertype: u16,
    payload: []const u8,
};

pub fn parseEthernet(frame: []const u8) ?Ethernet {
    if (frame.len < ETH_HEADER) return null;
    return .{
        .dst = frame[0..6].*,
        .src = frame[6..12].*,
        .ethertype = get16(frame, 12),
        .payload = frame[ETH_HEADER..],
    };
}

/// Write an Ethernet header at the start of `buf`; the payload goes after
/// it (`buf[ETH_HEADER..]`).
pub fn writeEthernet(buf: []u8, dst: Mac, src: Mac, ethertype: u16) void {
    @memcpy(buf[0..6], &dst);
    @memcpy(buf[6..12], &src);
    put16(buf, 12, ethertype);
}

// ---------------------------------------------------------------------------
// ARP (RFC 826), Ethernet and IPv4 only

pub const ARP_LEN = 28;
pub const ARP_REQUEST: u16 = 1;
pub const ARP_REPLY: u16 = 2;

pub const Arp = struct {
    op: u16,
    sender_mac: Mac,
    sender_ip: Ip,
    target_mac: Mac,
    target_ip: Ip,
};

pub fn parseArp(p: []const u8) ?Arp {
    if (p.len < ARP_LEN) return null;
    if (get16(p, 0) != 1 or get16(p, 2) != ETHERTYPE_IPV4 or p[4] != 6 or p[5] != 4) return null;
    const op = get16(p, 6);
    if (op != ARP_REQUEST and op != ARP_REPLY) return null;
    return .{
        .op = op,
        .sender_mac = p[8..14].*,
        .sender_ip = get32(p, 14),
        .target_mac = p[18..24].*,
        .target_ip = get32(p, 24),
    };
}

/// Write an ARP packet into `buf` (at least `ARP_LEN` bytes).
pub fn writeArp(buf: []u8, a: Arp) void {
    put16(buf, 0, 1);
    put16(buf, 2, ETHERTYPE_IPV4);
    buf[4] = 6;
    buf[5] = 4;
    put16(buf, 6, a.op);
    @memcpy(buf[8..14], &a.sender_mac);
    put32(buf, 14, a.sender_ip);
    @memcpy(buf[18..24], &a.target_mac);
    put32(buf, 24, a.target_ip);
}

/// Who has which address, as ARP has said: a few entries, the oldest
/// replaced first. Under the caller's lock.
pub const ArpCache = struct {
    entries: [SIZE]Entry = @splat(.{}),
    clock: u64 = 0,

    pub const SIZE = 32;
    const Entry = struct { ip: Ip = 0, mac: Mac = @splat(0), used: u64 = 0 };

    pub fn lookup(self: *ArpCache, addr: Ip) ?Mac {
        for (&self.entries) |*e| {
            if (e.used != 0 and e.ip == addr) {
                self.clock += 1;
                e.used = self.clock;
                return e.mac;
            }
        }
        return null;
    }

    pub fn insert(self: *ArpCache, addr: Ip, mac: Mac) void {
        self.clock += 1;
        var oldest: *Entry = &self.entries[0];
        for (&self.entries) |*e| {
            if (e.used != 0 and e.ip == addr) {
                e.mac = mac;
                e.used = self.clock;
                return;
            }
            if (e.used < oldest.used) oldest = e;
        }
        oldest.* = .{ .ip = addr, .mac = mac, .used = self.clock };
    }
};

// ---------------------------------------------------------------------------
// IPv4 (RFC 791). Options are skipped; fragments are refused (dropped):
// nothing sends them to a host that does path MTU discovery, and
// reassembly is a later step.

pub const Ipv4 = struct {
    src: Ip,
    dst: Ip,
    proto: u8,
    ttl: u8,
    id: u16,
    /// Its header as it came (for an ICMP error, which quotes it).
    header: []const u8 = &.{},
    payload: []const u8,
};

pub fn parseIpv4(p: []const u8) ?Ipv4 {
    if (p.len < IP_HEADER) return null;
    if (p[0] >> 4 != 4) return null;
    const ihl = @as(usize, p[0] & 0xF) * 4;
    if (ihl < IP_HEADER or ihl > p.len) return null;
    const total = get16(p, 2);
    if (total < ihl or total > p.len) return null;
    if (checksum(p[0..ihl], 0) != 0) return null; // a correct header sums to all ones
    const frag = get16(p, 6);
    if (frag & 0x2000 != 0 or frag & 0x1FFF != 0) return null; // more fragments, or not the first
    return .{
        .src = get32(p, 12),
        .dst = get32(p, 16),
        .proto = p[9],
        .ttl = p[8],
        .id = get16(p, 4),
        .header = p[0..ihl],
        .payload = p[ihl..total],
    };
}

/// Write an IPv4 header (no options, "don't fragment") at the start of
/// `buf` for a payload of `payload_len` bytes after it.
pub fn writeIpv4(buf: []u8, src: Ip, dst: Ip, proto: u8, id: u16, payload_len: usize) void {
    buf[0] = 0x45;
    buf[1] = 0;
    put16(buf, 2, @intCast(IP_HEADER + payload_len));
    put16(buf, 4, id);
    put16(buf, 6, 0x4000); // don't fragment
    buf[8] = 64;
    buf[9] = proto;
    put16(buf, 10, 0);
    put32(buf, 12, src);
    put32(buf, 16, dst);
    put16(buf, 10, checksum(buf[0..IP_HEADER], 0));
}

// ---------------------------------------------------------------------------
// ICMP (RFC 792): echo

pub const ICMP_ECHO_REPLY: u8 = 0;
pub const ICMP_ECHO_REQUEST: u8 = 8;

pub const Icmp = struct {
    type: u8,
    code: u8,
    id: u16,
    seq: u16,
    data: []const u8,
};

pub fn parseIcmp(p: []const u8) ?Icmp {
    if (p.len < ICMP_HEADER) return null;
    if (checksum(p, 0) != 0) return null;
    return .{ .type = p[0], .code = p[1], .id = get16(p, 4), .seq = get16(p, 6), .data = p[ICMP_HEADER..] };
}

/// Write an echo request or reply with `data` into `buf`; its length.
pub fn writeIcmpEcho(buf: []u8, kind: u8, id: u16, seq: u16, data: []const u8) usize {
    buf[0] = kind;
    buf[1] = 0;
    put16(buf, 2, 0);
    put16(buf, 4, id);
    put16(buf, 6, seq);
    @memcpy(buf[ICMP_HEADER..][0..data.len], data);
    const len = ICMP_HEADER + data.len;
    put16(buf, 2, checksum(buf[0..len], 0));
    return len;
}

// ---------------------------------------------------------------------------
// UDP (RFC 768)

pub const Udp = struct {
    src_port: u16,
    dst_port: u16,
    data: []const u8,
};

/// Read a UDP datagram that came from `src` to `dst` (for the checksum).
pub fn parseUdp(p: []const u8, src: Ip, dst: Ip) ?Udp {
    if (p.len < UDP_HEADER) return null;
    const len = get16(p, 4);
    if (len < UDP_HEADER or len > p.len) return null;
    if (get16(p, 6) != 0) { // 0: no checksum (allowed over IPv4)
        if (checksum(p[0..len], pseudoSum(src, dst, PROTO_UDP, len)) != 0) return null;
    }
    return .{ .src_port = get16(p, 0), .dst_port = get16(p, 2), .data = p[UDP_HEADER..len] };
}

/// Write a UDP datagram with `data` into `buf`; its length.
pub fn writeUdp(buf: []u8, src: Ip, dst: Ip, src_port: u16, dst_port: u16, data: []const u8) usize {
    const len: u16 = @intCast(UDP_HEADER + data.len);
    put16(buf, 0, src_port);
    put16(buf, 2, dst_port);
    put16(buf, 4, len);
    put16(buf, 6, 0);
    @memcpy(buf[UDP_HEADER..][0..data.len], data);
    var c = checksum(buf[0..len], pseudoSum(src, dst, PROTO_UDP, len));
    if (c == 0) c = 0xFFFF; // 0 means none: all ones stands for it
    put16(buf, 6, c);
    return len;
}

// ---------------------------------------------------------------------------
// ICMP errors (RFC 792, RFC 1122 3.2.2): "destination unreachable", and
// when one may be sent at all.

pub const ICMP_DEST_UNREACHABLE: u8 = 3;
/// The code of "destination unreachable" that says nobody has the port.
pub const ICMP_PORT_UNREACHABLE: u8 = 3;

/// Whether ICMP `kind` is an error (an answer to a datagram that went
/// wrong), which no error may be sent for: destination unreachable,
/// source quench, redirect, time exceeded, parameter problem.
pub fn isIcmpError(kind: u8) bool {
    return switch (kind) {
        3, 4, 5, 11, 12 => true,
        else => false,
    };
}

/// A multicast address (224.0.0.0/4).
pub fn isMulticast(a: Ip) bool {
    return a >> 28 == 0xE;
}

/// Whether the datagram `p` may be answered with an ICMP error (RFC 1122
/// 3.2.2): not when it came to a broadcast or multicast address, or in a
/// frame to everyone on the wire (`link_broadcast`); not when its source
/// is no single host (0.0.0.0, a broadcast, multicast or reserved
/// address); not when it is an ICMP error itself, or one that cannot be
/// read. `subnet_broadcast` is this network's broadcast address (0: none
/// known). Errors answering errors could go back and forth for ever, and
/// errors to a broadcast would come from every host at once.
pub fn icmpErrorAllowed(p: Ipv4, link_broadcast: bool, subnet_broadcast: Ip) bool {
    if (link_broadcast) return false;
    if (p.dst == IP_BROADCAST or isMulticast(p.dst) or (subnet_broadcast != 0 and p.dst == subnet_broadcast)) return false;
    if (p.src == 0 or p.src == IP_BROADCAST or p.src >> 28 >= 0xE or (subnet_broadcast != 0 and p.src == subnet_broadcast)) return false;
    if (p.proto == PROTO_ICMP) {
        if (p.payload.len < 1 or isIcmpError(p.payload[0])) return false;
    }
    return true;
}

/// Write "destination unreachable" with `code` into `buf`, quoting the
/// datagram that could not be delivered: its IP header and the first 8
/// bytes of what it carried (RFC 792: enough for the sender to tell which
/// of its ports it came from). Its length; `buf` must hold
/// `ICMP_HEADER + 60 + 8` bytes.
pub fn writeIcmpUnreachable(buf: []u8, code: u8, original: Ipv4) usize {
    const quoted = @min(original.payload.len, 8);
    buf[0] = ICMP_DEST_UNREACHABLE;
    buf[1] = code;
    put16(buf, 2, 0);
    put32(buf, 4, 0); // unused
    @memcpy(buf[ICMP_HEADER..][0..original.header.len], original.header);
    @memcpy(buf[ICMP_HEADER + original.header.len ..][0..quoted], original.payload[0..quoted]);
    const len = ICMP_HEADER + original.header.len + quoted;
    put16(buf, 2, checksum(buf[0..len], 0));
    return len;
}

/// What an ICMP error says about the datagram it answers: which one it
/// was (its two ends, its protocol and, for UDP and TCP, its ports) and
/// why it could not be delivered.
pub const Unreachable = struct {
    code: u8,
    src: Ip,
    dst: Ip,
    proto: u8,
    src_port: u16,
    dst_port: u16,
};

/// Read a "destination unreachable" message (already checked by
/// `parseIcmp`); null if it is something else, or what it quotes is not
/// an IPv4 header with at least 8 bytes after it.
pub fn parseIcmpUnreachable(e: Icmp) ?Unreachable {
    if (e.type != ICMP_DEST_UNREACHABLE) return null;
    const q = e.data;
    if (q.len < IP_HEADER or q[0] >> 4 != 4) return null;
    const ihl = @as(usize, q[0] & 0xF) * 4;
    if (ihl < IP_HEADER or ihl + 8 > q.len) return null;
    return .{
        .code = e.code,
        .src = get32(q, 12),
        .dst = get32(q, 16),
        .proto = q[9],
        .src_port = get16(q, ihl),
        .dst_port = get16(q, ihl + 2),
    };
}

/// A token bucket: at most `burst` at once, and `per_second` more each
/// second after that. For what must be limited in rate, such as the ICMP
/// errors sent (RFC 1812 4.3.2.8): a flood of datagrams to closed ports
/// must not become a flood of answers. Times are milliseconds of any
/// clock that only goes forward.
pub const TokenBucket = struct {
    per_second: u32,
    burst: u32,
    /// What is there, in thousandths of a token.
    milli: u64 = std.math.maxInt(u64),
    last_ms: u64 = 0,

    /// Take one token at `now_ms`; false if there is none.
    pub fn take(self: *TokenBucket, now_ms: u64) bool {
        const full = @as(u64, self.burst) * 1000;
        if (self.milli == std.math.maxInt(u64)) {
            self.milli = full; // full at first
            self.last_ms = now_ms;
        }
        const elapsed = now_ms -| self.last_ms;
        self.last_ms = @max(self.last_ms, now_ms);
        self.milli = @min(full, self.milli +| elapsed *| self.per_second);
        if (self.milli < 1000) return false;
        self.milli -= 1000;
        return true;
    }
};
