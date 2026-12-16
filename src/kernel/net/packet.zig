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

/// The address `a.b.c.d`, in host order.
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

// Ethernet

/// An Ethernet frame's header, and its payload (within the frame).
pub const Ethernet = struct {
    dst: Mac,
    src: Mac,
    ethertype: u16,
    payload: []const u8,
};

/// Read an Ethernet frame; null if it is too short for a header.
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

// ARP (RFC 826), Ethernet and IPv4 only

pub const ARP_LEN = 28;
pub const ARP_REQUEST: u16 = 1;
pub const ARP_REPLY: u16 = 2;

/// An ARP packet for IPv4 over Ethernet.
pub const Arp = struct {
    op: u16,
    sender_mac: Mac,
    sender_ip: Ip,
    target_mac: Mac,
    target_ip: Ip,
};

/// Read an ARP packet; null if it is not IPv4 over Ethernet or too short.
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

    /// The hardware address of `addr`, if known (and marked recently used).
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

    /// Learn or refresh `addr`'s hardware address, putting out the least
    /// recently used entry when the table is full.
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

// IPv4 (RFC 791). Options are skipped. A fragment is read like a whole
// datagram, with where its payload goes (`frag_offset`) and whether more
// follow: the stack puts fragments back together (`reassembly.zig`)
// before anything above IP sees them.

/// Fragments put back together, a table of them with its limits.
pub const reassembly = @import("reassembly.zig");

/// An IPv4 header as it was read, and its payload (within the packet).
pub const Ipv4 = struct {
    src: Ip,
    dst: Ip,
    proto: u8,
    ttl: u8,
    id: u16,
    /// Its header as it came (for an ICMP error, which quotes it).
    header: []const u8 = &.{},
    payload: []const u8,
    /// A fragment: where its payload goes in the datagram (bytes), and
    /// whether more fragments follow it.
    frag_offset: usize = 0,
    more_fragments: bool = false,

    /// Whether it is only a part of a datagram.
    pub fn isFragment(self: Ipv4) bool {
        return self.more_fragments or self.frag_offset != 0;
    }
};

/// Read an IPv4 packet; null if it is not version 4, too short, or its
/// header checksum is wrong.
pub fn parseIpv4(p: []const u8) ?Ipv4 {
    if (p.len < IP_HEADER) return null;
    if (p[0] >> 4 != 4) return null;
    const ihl = @as(usize, p[0] & 0xF) * 4;
    if (ihl < IP_HEADER or ihl > p.len) return null;
    const total = get16(p, 2);
    if (total < ihl or total > p.len) return null;
    if (checksum(p[0..ihl], 0) != 0) return null; // a correct header sums to all ones
    const frag = get16(p, 6);
    if (frag & 0x8000 != 0) return null; // the reserved bit
    return .{
        .src = get32(p, 12),
        .dst = get32(p, 16),
        .proto = p[9],
        .ttl = p[8],
        .id = get16(p, 4),
        .header = p[0..ihl],
        .payload = p[ihl..total],
        .frag_offset = @as(usize, frag & 0x1FFF) * 8,
        .more_fragments = frag & 0x2000 != 0,
    };
}

/// The fragment of a datagram that `table` makes of `p` at `now_ms`: the
/// datagram whole once its last piece has come (with the first piece's
/// header), else null. `p` itself if it is no fragment.
pub fn reassemble(table: *reassembly.Table, now_ms: u64, p: Ipv4) ?Ipv4 {
    if (!p.isFragment()) return p;
    const d = table.add(now_ms, .{
        .key = .{ .src = p.src, .dst = p.dst, .proto = p.proto, .id = p.id },
        .offset = p.frag_offset,
        .more = p.more_fragments,
        .header = p.header,
        .data = p.payload,
    }) orelse return null;
    var whole = p;
    whole.header = d.header;
    whole.payload = d.data;
    whole.frag_offset = 0;
    whole.more_fragments = false;
    return whole;
}

/// The most payload one fragment carries in a frame of Ethernet's 1500
/// bytes (a multiple of 8, as every fragment but the last must be).
pub const FRAGMENT_ROOM = 1480;

/// The pieces a payload of `len` bytes is sent in, each at most `room`
/// bytes (a multiple of 8): where each one begins, how long it is, and
/// whether more follow.
pub const Fragments = struct {
    len: usize,
    room: usize = FRAGMENT_ROOM,
    at: usize = 0,

    /// One piece: where it begins in the payload, its length, and whether
    /// more follow.
    pub const Piece = struct { offset: usize, len: usize, more: bool };

    /// The next piece, or null when the payload is all sent.
    pub fn next(self: *Fragments) ?Piece {
        if (self.at >= self.len) return null;
        const n = @min(self.room, self.len - self.at);
        const piece: Piece = .{ .offset = self.at, .len = n, .more = self.at + n < self.len };
        self.at += n;
        return piece;
    }
};

/// Write one fragment of a datagram into `buf`: an IPv4 header for the
/// piece `piece` and the piece itself, taken from the datagram's payload,
/// which is `head` followed by `tail` (a UDP header and its data, without
/// copying them together first). Its length.
pub fn writeFragment(buf: []u8, src: Ip, dst: Ip, proto: u8, id: u16, piece: Fragments.Piece, head: []const u8, tail: []const u8) usize {
    writeIpv4(buf, src, dst, proto, id, piece.len);
    put16(buf, 6, @intCast(piece.offset / 8 | if (piece.more) @as(usize, 0x2000) else 0));
    put16(buf, 10, 0);
    put16(buf, 10, checksum(buf[0..IP_HEADER], 0));
    const to = buf[IP_HEADER..][0..piece.len];
    const end = piece.offset + piece.len;
    // What of `head` lies in the piece, then what of `tail`.
    const h_from = @min(piece.offset, head.len);
    const h_to = @min(end, head.len);
    @memcpy(to[0 .. h_to - h_from], head[h_from..h_to]);
    const t_from = piece.offset -| head.len;
    const t_to = end -| head.len;
    @memcpy(to[h_to - h_from ..], tail[t_from..t_to]);
    return IP_HEADER + piece.len;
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

/// The length of the IPv4 header at the start of `datagram`, as its
/// first byte says; null if that is shorter than a header or longer than
/// the datagram.
pub fn rawHeaderLen(datagram: []const u8) ?usize {
    if (datagram.len < IP_HEADER) return null;
    const len = @as(usize, datagram[0] & 0x0f) * 4;
    return if (len < IP_HEADER or len > datagram.len) null else len;
}

/// What the kernel sets in the header of a datagram a raw socket's
/// program wrote whole (`IPPROTO_RAW`, `IP_HDRINCL`), as Linux's
/// `raw_send_hdrinc`: the total length and the checksum always, the
/// source address (`src`) and the identification (`id`) where the
/// program left them 0. The rest stays as written. `b` holds a header
/// `rawHeaderLen` took.
pub fn fillRawHeader(b: []u8, src: Ip, id: u16) void {
    const len = rawHeaderLen(b).?;
    put16(b, 2, @intCast(b.len));
    if (get16(b, 4) == 0) put16(b, 4, id);
    if (get32(b, 12) == 0) put32(b, 12, src);
    put16(b, 10, 0);
    put16(b, 10, checksum(b[0..len], 0));
}

// ICMP (RFC 792): echo

pub const ICMP_ECHO_REPLY: u8 = 0;
pub const ICMP_ECHO_REQUEST: u8 = 8;

/// An ICMP message: its type and code, the echo's identifier and
/// sequence number, and what follows the header.
pub const Icmp = struct {
    type: u8,
    code: u8,
    id: u16,
    seq: u16,
    data: []const u8,
};

/// Read an ICMP message; null if it is too short or its checksum is wrong.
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

// UDP (RFC 768)

/// A UDP datagram's ports and data (within the packet).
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

/// Write only the header of a UDP datagram with `data` into `hdr`, its
/// checksum over `data` where it is: for a datagram sent in fragments,
/// whose data is not copied into one buffer (`writeFragment`).
pub fn writeUdpHeader(hdr: *[UDP_HEADER]u8, src: Ip, dst: Ip, src_port: u16, dst_port: u16, data: []const u8) void {
    const len: u16 = @intCast(UDP_HEADER + data.len);
    put16(hdr, 0, src_port);
    put16(hdr, 2, dst_port);
    put16(hdr, 4, len);
    put16(hdr, 6, 0);
    // (The header is 8 bytes, an even number: the data's words line up.)
    var c = ~@as(u16, @truncate(sum(data, sum(hdr, pseudoSum(src, dst, PROTO_UDP, len)))));
    if (c == 0) c = 0xFFFF;
    put16(hdr, 6, c);
}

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
