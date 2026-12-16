//! Host tests for the network protocols' packets (`src/kernel/net/packet.zig`):
//! the checksum against RFC 1071's example and a real IPv4 header, and each
//! packet written and read back; what is short or corrupted is
//! refused.

const std = @import("std");
const net = @import("net_packet");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

test "the Internet checksum: RFC 1071's example, odd lengths, a correct header sums to zero" {
    // RFC 1071, section 3: 00 01 f2 03 f4 f5 f6 f7 sums to 0xddf2.
    const data = [_]u8{ 0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7 };
    try expectEqual(@as(u32, 0xddf2), net.sum(&data, 0));
    try expectEqual(@as(u16, ~@as(u16, 0xddf2)), net.checksum(&data, 0));
    // An odd byte at the end counts as the high half of a word.
    try expectEqual(@as(u32, 0xAB00), net.sum(&[_]u8{0xAB}, 0));
    // A real IPv4 header (192.168.0.1 to 192.168.0.199, UDP, 115 bytes):
    // its checksum is 0xb861, and with it the header sums to all ones.
    var hdr = [_]u8{ 0x45, 0x00, 0x00, 0x73, 0x00, 0x00, 0x40, 0x00, 0x40, 0x11, 0x00, 0x00, 0xc0, 0xa8, 0x00, 0x01, 0xc0, 0xa8, 0x00, 0xc7 };
    try expectEqual(@as(u16, 0xb861), net.checksum(&hdr, 0));
    hdr[10] = 0xb8;
    hdr[11] = 0x61;
    try expectEqual(@as(u16, 0), net.checksum(&hdr, 0));
}

test "Ethernet: written and read back; too short is refused" {
    var frame: [64]u8 = undefined;
    const src: net.Mac = .{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 };
    net.writeEthernet(&frame, net.BROADCAST, src, net.ETHERTYPE_ARP);
    const e = net.parseEthernet(&frame).?;
    try expect(std.mem.eql(u8, &e.dst, &net.BROADCAST) and std.mem.eql(u8, &e.src, &src));
    try expectEqual(net.ETHERTYPE_ARP, e.ethertype);
    try expectEqual(@as(usize, 50), e.payload.len);
    try expect(net.parseEthernet(frame[0..13]) == null);
}

test "ARP: a request written and read back; other hardware or protocols refused" {
    var buf: [net.ARP_LEN]u8 = undefined;
    const a: net.Arp = .{ .op = net.ARP_REQUEST, .sender_mac = .{ 1, 2, 3, 4, 5, 6 }, .sender_ip = net.ip(10, 0, 2, 15), .target_mac = @splat(0), .target_ip = net.ip(10, 0, 2, 2) };
    net.writeArp(&buf, a);
    const b = net.parseArp(&buf).?;
    try expectEqual(a.op, b.op);
    try expectEqual(a.sender_ip, b.sender_ip);
    try expectEqual(a.target_ip, b.target_ip);
    try expect(std.mem.eql(u8, &a.sender_mac, &b.sender_mac));
    buf[1] = 6; // not Ethernet
    try expect(net.parseArp(&buf) == null);
    net.writeArp(&buf, a);
    buf[7] = 9; // no such operation
    try expect(net.parseArp(&buf) == null);
    try expect(net.parseArp(buf[0..27]) == null);
}

test "the ARP cache: found, updated, the oldest replaced" {
    var c: net.ArpCache = .{};
    try expect(c.lookup(net.ip(10, 0, 2, 2)) == null);
    c.insert(net.ip(10, 0, 2, 2), .{ 1, 1, 1, 1, 1, 1 });
    c.insert(net.ip(10, 0, 2, 2), .{ 2, 2, 2, 2, 2, 2 }); // updated, not added
    try expect(std.mem.eql(u8, &c.lookup(net.ip(10, 0, 2, 2)).?, &[_]u8{ 2, 2, 2, 2, 2, 2 }));
    // Fill it; the gateway, looked up meanwhile, stays; the oldest other goes.
    for (0..net.ArpCache.SIZE) |i| {
        c.insert(net.ip(10, 0, 3, @intCast(i)), .{ 3, 3, 3, 3, 3, @intCast(i) });
        _ = c.lookup(net.ip(10, 0, 2, 2));
    }
    try expect(c.lookup(net.ip(10, 0, 2, 2)) != null);
    try expect(c.lookup(net.ip(10, 0, 3, 0)) == null);
    try expect(c.lookup(net.ip(10, 0, 3, net.ArpCache.SIZE - 1)) != null);
}

test "IPv4: written and read back; bad versions, lengths, checksums and fragments refused" {
    var buf: [64]u8 = undefined;
    @memcpy(buf[net.IP_HEADER..][0..4], "ping");
    net.writeIpv4(&buf, net.ip(10, 0, 2, 15), net.ip(10, 0, 2, 2), net.PROTO_ICMP, 7, 4);
    const p = net.parseIpv4(buf[0 .. net.IP_HEADER + 4]).?;
    try expectEqual(net.ip(10, 0, 2, 15), p.src);
    try expectEqual(net.ip(10, 0, 2, 2), p.dst);
    try expectEqual(net.PROTO_ICMP, p.proto);
    try expectEqual(@as(u16, 7), p.id);
    try expect(std.mem.eql(u8, p.payload, "ping"));
    // Padding after the datagram (a short frame filled out) is not payload.
    try expectEqual(@as(usize, 4), net.parseIpv4(buf[0..40]).?.payload.len);
    var bad = buf;
    bad[0] = 0x65; // version 6
    try expect(net.parseIpv4(bad[0..24]) == null);
    bad = buf;
    bad[15] ^= 1; // a bit of the source address: the checksum fails
    try expect(net.parseIpv4(bad[0..24]) == null);
    bad = buf;
    bad[2] = 0;
    bad[3] = 200; // longer than what came
    try expect(net.parseIpv4(bad[0..24]) == null);
    // Fragments are read, with where they go and whether more follow;
    // the reserved bit set is refused. Whole: not a fragment.
    try expect(!p.isFragment());
    for ([_]u16{ 0x2000, 0x0010, 0x2003, 0x1FFF, 0x8000 }) |frag| {
        bad = buf;
        std.mem.writeInt(u16, bad[6..8], frag, .big);
        std.mem.writeInt(u16, bad[10..12], 0, .big);
        std.mem.writeInt(u16, bad[10..12], net.checksum(bad[0..20], 0), .big);
        const f = net.parseIpv4(bad[0..24]) orelse {
            try expectEqual(@as(u16, 0x8000), frag);
            continue;
        };
        try expect(f.isFragment());
        try expectEqual(@as(usize, frag & 0x1FFF) * 8, f.frag_offset);
        try expectEqual(frag & 0x2000 != 0, f.more_fragments);
    }
}

test "ICMP echo: written and read back; a corrupted one refused" {
    var buf: [64]u8 = undefined;
    const len = net.writeIcmpEcho(&buf, net.ICMP_ECHO_REQUEST, 0x1234, 1, "abcdefgh");
    const e = net.parseIcmp(buf[0..len]).?;
    try expectEqual(net.ICMP_ECHO_REQUEST, e.type);
    try expectEqual(@as(u16, 0x1234), e.id);
    try expectEqual(@as(u16, 1), e.seq);
    try expect(std.mem.eql(u8, e.data, "abcdefgh"));
    buf[9] ^= 0xFF;
    try expect(net.parseIcmp(buf[0..len]) == null);
}

test "UDP: written and read back with the pseudo-header; no checksum allowed; corruption refused" {
    var buf: [64]u8 = undefined;
    const src = net.ip(10, 0, 2, 15);
    const dst = net.ip(10, 0, 2, 3);
    const len = net.writeUdp(&buf, src, dst, 40000, 53, "query");
    const u = net.parseUdp(buf[0..len], src, dst).?;
    try expectEqual(@as(u16, 40000), u.src_port);
    try expectEqual(@as(u16, 53), u.dst_port);
    try expect(std.mem.eql(u8, u.data, "query"));
    // From another address: the pseudo-header differs, the checksum fails.
    try expect(net.parseUdp(buf[0..len], net.ip(10, 0, 2, 16), dst) == null);
    // No checksum (0) is taken as it is.
    buf[6] = 0;
    buf[7] = 0;
    try expect(net.parseUdp(buf[0..len], net.ip(10, 0, 2, 16), dst) != null);
    try expect(net.parseUdp(buf[0..7], src, dst) == null);
}

const dhcp = net.dhcp;

/// A server's answer of `kind` to the exchange `xid` of the card `mac`,
/// as QEMU's user networking sends it: 10.0.2.15/24, router 10.0.2.2,
/// name server 10.0.2.3, a day's lease. Its length.
fn serverReply(buf: []u8, kind: dhcp.Kind, xid: u32, mac: net.Mac) usize {
    @memset(buf, 0);
    buf[0] = 2;
    buf[1] = 1;
    buf[2] = 6;
    std.mem.writeInt(u32, buf[4..8], xid, .big);
    std.mem.writeInt(u32, buf[16..20], net.ip(10, 0, 2, 15), .big);
    @memcpy(buf[28..34], &mac);
    @memcpy(buf[236..240], &[_]u8{ 0x63, 0x82, 0x53, 0x63 });
    const options = [_]u8{
        53,  1,   @backingInt(kind),
        54,  4,   10,
        0,   2,   2,
        1,   4,   255,
        255, 255, 0,
        0, // a pad between options
        3,
        4,
        10,
        0,
        2,
        2,
        6,
        8,
        10,
        0,
        2,
        3,
        8,
        8,
        8,
        8, // two name servers: the first counts
        51,
        4,
        0,
        1,
        0x51,
        0x80,
        255,
    };
    @memcpy(buf[240..][0..options.len], &options);
    return 240 + options.len;
}

test "DHCP: a DISCOVER and a REQUEST as a server expects them" {
    var buf: [400]u8 = undefined;
    const mac: net.Mac = .{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 };
    var len = dhcp.writeDiscover(&buf, 0xDEADBEEF, mac);
    try expectEqual(@as(usize, dhcp.MIN_LEN), len); // padded to BOOTP's least
    try expectEqual(@as(u8, 1), buf[0]); // a request
    try expectEqual(@as(u32, 0xDEADBEEF), std.mem.readInt(u32, buf[4..8], .big));
    try expectEqual(@as(u8, 0x80), buf[10]); // answers by broadcast
    try expect(std.mem.eql(u8, buf[28..34], &mac));
    try expect(std.mem.eql(u8, buf[236..243], &[_]u8{ 0x63, 0x82, 0x53, 0x63, 53, 1, 1 }));
    try expect(std.mem.indexOfScalar(u8, buf[240..len], 255) != null); // ended
    // Its own message is not a server's answer.
    try expect(dhcp.parseReply(buf[0..len], 0xDEADBEEF, mac) == null);

    len = dhcp.writeRequest(&buf, 7, mac, net.ip(10, 0, 2, 15), net.ip(10, 0, 2, 2));
    try expect(std.mem.eql(u8, buf[240..255], &[_]u8{ 53, 1, 3, 50, 4, 10, 0, 2, 15, 54, 4, 10, 0, 2, 2 }));
}

test "DHCP: a server's answer read; another exchange's, another card's and malformed ones refused" {
    var buf: [400]u8 = undefined;
    const mac: net.Mac = .{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 };
    const len = serverReply(&buf, .ack, 42, mac);
    const r = dhcp.parseReply(buf[0..len], 42, mac).?;
    try expectEqual(dhcp.Kind.ack, r.kind);
    try expectEqual(net.ip(10, 0, 2, 15), r.address);
    try expectEqual(net.ip(10, 0, 2, 2), r.server);
    try expectEqual(net.ip(255, 255, 255, 0), r.netmask);
    try expectEqual(net.ip(10, 0, 2, 2), r.router);
    try expectEqual(net.ip(10, 0, 2, 3), r.dns);
    try expectEqual(@as(u32, 86400), r.lease);

    try expect(dhcp.parseReply(buf[0..len], 43, mac) == null); // another exchange
    try expect(dhcp.parseReply(buf[0..len], 42, .{ 1, 2, 3, 4, 5, 6 }) == null); // another card
    try expect(dhcp.parseReply(buf[0..239], 42, mac) == null); // too short
    var bad = buf;
    bad[0] = 1; // a request, not a reply
    try expect(dhcp.parseReply(bad[0..len], 42, mac) == null);
    bad = buf;
    bad[237] = 0; // not the cookie
    try expect(dhcp.parseReply(bad[0..len], 42, mac) == null);
    bad = buf;
    bad[241] = 200; // the first option says it is longer than the message
    try expect(dhcp.parseReply(bad[0..len], 42, mac) == null);
    bad = buf;
    bad[240] = 60; // no message type: plain BOOTP
    try expect(dhcp.parseReply(bad[0..len], 42, mac) == null);
    // Cut anywhere inside the options: refused or read, never past the end
    // (the test build checks every index).
    for (240..len) |cut| _ = dhcp.parseReply(buf[0..cut], 42, mac);
}

test "DHCP and the packets under it: random and mutated bytes are refused or read, never trusted" {
    var prng = std.Random.DefaultPrng.init(0x4d794f53);
    const random = prng.random();
    const mac: net.Mac = .{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 };
    var buf: [400]u8 = undefined;
    for (0..50_000) |_| {
        var len = serverReply(&buf, .offer, 42, mac);
        // A few bytes changed, most often among the options; sometimes cut.
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            const at = if (random.boolean()) random.intRangeLessThan(usize, 240, len) else random.intRangeLessThan(usize, 0, len);
            buf[at] = random.int(u8);
        }
        if (random.uintLessThan(u8, 4) == 0) len = random.intRangeAtMost(usize, 0, len);
        _ = dhcp.parseReply(buf[0..len], 42, mac); // the test build checks every index
        // The same bytes as a frame: every parser on the way up.
        if (net.parseEthernet(buf[0..len])) |e| {
            _ = net.parseArp(e.payload);
            if (net.parseIpv4(e.payload)) |p| {
                try expect(p.payload.len <= e.payload.len);
                _ = net.parseIcmp(p.payload);
                if (net.parseUdp(p.payload, p.src, p.dst)) |u| try expect(u.data.len <= p.payload.len);
            }
        }
        random.bytes(buf[0..64]);
        if (net.parseIpv4(buf[0..random.intRangeAtMost(usize, 0, 64)])) |p| try expect(p.payload.len <= 64);
        _ = net.parseUdp(buf[0..random.intRangeAtMost(usize, 0, 64)], 1, 2);
    }
}

/// A UDP datagram in an IPv4 header, from `src`:40000 to `dst`:9, as it
/// would come in; `buf` holds it.
fn udpDatagram(buf: []u8, src: net.Ip, dst: net.Ip, data: []const u8) net.Ipv4 {
    const len = net.writeUdp(buf[net.IP_HEADER..], src, dst, 40000, 9, data);
    net.writeIpv4(buf, src, dst, net.PROTO_UDP, 0x77, len);
    return net.parseIpv4(buf[0 .. net.IP_HEADER + len]).?;
}

test "ICMP port unreachable: the datagram's header and first 8 bytes quoted; read back as which datagram it was" {
    var original: [64]u8 = undefined;
    const us = net.ip(10, 0, 2, 15);
    const peer = net.ip(10, 0, 2, 2);
    const p = udpDatagram(&original, peer, us, "a long enough payload");
    try expectEqual(@as(usize, net.IP_HEADER), p.header.len);
    var buf: [128]u8 = undefined;
    const len = net.writeIcmpUnreachable(&buf, net.ICMP_PORT_UNREACHABLE, p);
    // RFC 792: type, code, checksum, 4 unused bytes, the header, 8 bytes.
    try expectEqual(@as(usize, net.ICMP_HEADER + net.IP_HEADER + 8), len);
    try expectEqual(@as(u8, 3), buf[0]);
    try expectEqual(@as(u8, 3), buf[1]);
    try expect(std.mem.eql(u8, buf[4..8], &[_]u8{ 0, 0, 0, 0 }));
    try expect(std.mem.eql(u8, buf[8..28], original[0..20]));
    try expect(std.mem.eql(u8, buf[28..36], original[20..28]));
    const e = net.parseIcmp(buf[0..len]).?; // the checksum is right
    const u = net.parseIcmpUnreachable(e).?;
    try expectEqual(net.ICMP_PORT_UNREACHABLE, u.code);
    try expectEqual(peer, u.src);
    try expectEqual(us, u.dst);
    try expectEqual(net.PROTO_UDP, u.proto);
    try expectEqual(@as(u16, 40000), u.src_port);
    try expectEqual(@as(u16, 9), u.dst_port);
    // A datagram with less than 8 bytes after its header is quoted whole.
    const short = net.Ipv4{ .src = peer, .dst = us, .proto = net.PROTO_UDP, .ttl = 64, .id = 1, .header = original[0..20], .payload = "abc" };
    try expectEqual(@as(usize, net.ICMP_HEADER + net.IP_HEADER + 3), net.writeIcmpUnreachable(&buf, 3, short));
    // What cannot be read as one is null: another type, a quote too short
    // for the ports, not IPv4, a header length past the quote.
    var quote: [28]u8 = original[0..28].*;
    try expect(net.parseIcmpUnreachable(.{ .type = 3, .code = 3, .id = 0, .seq = 0, .data = &quote }) != null);
    try expect(net.parseIcmpUnreachable(.{ .type = net.ICMP_ECHO_REPLY, .code = 0, .id = 0, .seq = 0, .data = &quote }) == null);
    try expect(net.parseIcmpUnreachable(.{ .type = 3, .code = 3, .id = 0, .seq = 0, .data = quote[0..27] }) == null);
    quote[0] = 0x65;
    try expect(net.parseIcmpUnreachable(.{ .type = 3, .code = 3, .id = 0, .seq = 0, .data = &quote }) == null);
    quote[0] = 0x46; // 24 bytes of header, then only 4
    try expect(net.parseIcmpUnreachable(.{ .type = 3, .code = 3, .id = 0, .seq = 0, .data = &quote }) == null);
    quote[0] = 0x44; // shorter than a header
    try expect(net.parseIcmpUnreachable(.{ .type = 3, .code = 3, .id = 0, .seq = 0, .data = &quote }) == null);
}

test "ICMP errors: never for a broadcast or multicast, a source that is no single host, or an ICMP error" {
    var buf: [64]u8 = undefined;
    const us = net.ip(10, 0, 2, 15);
    const peer = net.ip(10, 0, 2, 2);
    const subnet_bcast = net.ip(10, 0, 2, 255);
    try expect(net.icmpErrorAllowed(udpDatagram(&buf, peer, us, "x"), false, subnet_bcast));
    try expect(net.icmpErrorAllowed(udpDatagram(&buf, net.ip(127, 0, 0, 1), net.ip(127, 0, 0, 1), "x"), false, 0));
    // In a frame to everyone on the wire.
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, peer, us, "x"), true, subnet_bcast));
    // To everyone, to a group.
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, peer, net.IP_BROADCAST, "x"), false, subnet_bcast));
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, peer, subnet_bcast, "x"), false, subnet_bcast));
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, peer, net.ip(224, 0, 0, 251), "x"), false, subnet_bcast));
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, peer, net.ip(239, 255, 255, 250), "x"), false, subnet_bcast));
    // From nobody in particular.
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, 0, us, "x"), false, subnet_bcast));
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, net.IP_BROADCAST, us, "x"), false, subnet_bcast));
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, subnet_bcast, us, "x"), false, subnet_bcast));
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, net.ip(224, 0, 0, 1), us, "x"), false, subnet_bcast));
    try expect(!net.icmpErrorAllowed(udpDatagram(&buf, net.ip(240, 0, 0, 1), us, "x"), false, subnet_bcast));
    // ICMP: an error is never answered; an echo request may be.
    var icmp: net.Ipv4 = .{ .src = peer, .dst = us, .proto = net.PROTO_ICMP, .ttl = 64, .id = 1, .payload = &[_]u8{ 3, 3, 0, 0 } };
    try expect(!net.icmpErrorAllowed(icmp, false, subnet_bcast));
    for ([_]u8{ 4, 5, 11, 12 }) |kind| {
        icmp.payload = &[_]u8{ kind, 0, 0, 0 };
        try expect(!net.icmpErrorAllowed(icmp, false, subnet_bcast));
    }
    icmp.payload = &[_]u8{ net.ICMP_ECHO_REQUEST, 0, 0, 0 };
    try expect(net.icmpErrorAllowed(icmp, false, subnet_bcast));
    icmp.payload = &.{};
    try expect(!net.icmpErrorAllowed(icmp, false, subnet_bcast));
}

test "the token bucket: a burst at once, then the rate, never more than the burst kept" {
    var b: net.TokenBucket = .{ .per_second = 1, .burst = 6 };
    var taken: usize = 0;
    for (0..20) |_| taken += @intFromBool(b.take(1000));
    try expectEqual(@as(usize, 6), taken);
    try expect(!b.take(1999)); // not quite a second
    try expect(b.take(2000));
    try expect(!b.take(2000));
    // A long quiet time fills it again, to the burst and no further.
    taken = 0;
    for (0..20) |_| taken += @intFromBool(b.take(1_000_000));
    try expectEqual(@as(usize, 6), taken);
    // A clock read late on another CPU (a time before the last) gives
    // nothing.
    try expect(!b.take(500));
    // Faster rates: 4 a second is one each 250 ms.
    var f: net.TokenBucket = .{ .per_second = 4, .burst = 1 };
    try expect(f.take(0));
    try expect(!f.take(249));
    try expect(f.take(250));
    // Over a long run, never more than the burst and the rate's share.
    var r: net.TokenBucket = .{ .per_second = 3, .burst = 5 };
    taken = 0;
    var t: u64 = 0;
    while (t < 100_000) : (t += 7) taken += @intFromBool(r.take(t));
    try expect(taken <= 5 + 300);
    try expect(taken >= 299);
}

/// Whether the options of the DHCP message in `m` have `code`.
fn hasOption(m: []const u8, code: u8) bool {
    var at: usize = 240;
    while (at < m.len and m[at] != 255) {
        if (m[at] == 0) {
            at += 1;
            continue;
        }
        if (m[at] == code) return true;
        at += 2 + m[at + 1];
    }
    return false;
}

test "DHCP: a REQUEST that renews and a RELEASE, as RFC 2131 has them" {
    var buf: [400]u8 = undefined;
    const mac: net.Mac = .{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 };
    const us = net.ip(10, 0, 2, 15);
    const server = net.ip(10, 0, 2, 2);
    // Renewing (to the server) and rebinding (to everyone) send the same:
    // the address in `ciaddr`, answers to it (no broadcast flag), and
    // neither the requested address nor the server's identifier.
    var len = dhcp.writeRenew(&buf, 9, mac, us);
    try expectEqual(@as(usize, dhcp.MIN_LEN), len);
    try expectEqual(@as(u8, 1), buf[0]);
    try expectEqual(@as(u32, 9), std.mem.readInt(u32, buf[4..8], .big));
    try expectEqual(@as(u8, 0), buf[10]);
    try expectEqual(us, std.mem.readInt(u32, buf[12..16], .big));
    try expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[16..20], .big)); // yiaddr: the server's to say
    try expect(std.mem.eql(u8, buf[28..34], &mac));
    try expect(std.mem.eql(u8, buf[240..243], &[_]u8{ 53, 1, 3 })); // a REQUEST
    try expect(!hasOption(buf[0..len], 50) and !hasOption(buf[0..len], 54));
    try expect(hasOption(buf[0..len], 55));
    // The first REQUEST, for comparison, has both.
    len = dhcp.writeRequest(&buf, 9, mac, us, server);
    try expect(hasOption(buf[0..len], 50) and hasOption(buf[0..len], 54));
    try expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[12..16], .big));
    // A RELEASE: the address, and which server it goes back to.
    len = dhcp.writeRelease(&buf, 10, mac, us, server);
    try expectEqual(@as(u8, 0), buf[10]);
    try expectEqual(us, std.mem.readInt(u32, buf[12..16], .big));
    try expect(std.mem.eql(u8, buf[240..249], &[_]u8{ 53, 1, 7, 54, 4, 10, 0, 2, 2 }));
    try expect(!hasOption(buf[0..len], 50));
}

test "DHCP: a lease's times (T1 at half, T2 at seven eighths, or as the server says) and when to ask again" {
    // A day from QEMU's server, at 5 s of the clock.
    const r: dhcp.Reply = .{ .kind = .ack, .address = net.ip(10, 0, 2, 15), .server = net.ip(10, 0, 2, 2), .lease = 86400 };
    const l = dhcp.Lease.fromReply(r, 5000);
    try expectEqual(@as(u64, 5000 + 43_200_000), l.t1_ms);
    try expectEqual(@as(u64, 5000 + 75_600_000), l.t2_ms);
    try expectEqual(@as(u64, 5000 + 86_400_000), l.end_ms);
    try expectEqual(r.server, l.server);
    try expectEqual(dhcp.Lease.Phase.bound, l.phase(5000));
    try expectEqual(dhcp.Lease.Phase.bound, l.phase(l.t1_ms - 1));
    try expectEqual(dhcp.Lease.Phase.renewing, l.phase(l.t1_ms));
    try expectEqual(dhcp.Lease.Phase.rebinding, l.phase(l.t2_ms));
    try expectEqual(dhcp.Lease.Phase.expired, l.phase(l.end_ms));
    // Bound: the next thing is T1. Renewing: half of what is left to T2,
    // not sooner than the least (60 s), not past T2.
    try expectEqual(l.t1_ms, l.nextAt(5000, 60_000));
    try expectEqual(l.t1_ms + (l.t2_ms - l.t1_ms) / 2, l.nextAt(l.t1_ms, 60_000));
    try expectEqual(l.t2_ms, l.nextAt(l.t2_ms - 60_000, 60_000)); // half of 60 s is less than the least
    try expectEqual(l.t2_ms, l.nextAt(l.t2_ms - 1, 60_000));
    // Rebinding: half of what is left to the end, likewise.
    try expectEqual(l.t2_ms + (l.end_ms - l.t2_ms) / 2, l.nextAt(l.t2_ms, 60_000));
    try expectEqual(l.end_ms, l.nextAt(l.end_ms - 10, 60_000));
    try expectEqual(l.end_ms + 3, l.nextAt(l.end_ms + 3, 60_000)); // run out: now
    // Asked again and again with no answer: each ask comes later, the
    // times stay inside the phase, and T2 and the end are reached.
    var now = l.t1_ms;
    var asks: usize = 0;
    while (l.phase(now) != .expired) : (asks += 1) {
        const next = l.nextAt(now, 60_000);
        try expect(next > now);
        now = next;
        try expect(asks < 100);
    }
    try expect(asks > 4);
    // T1 and T2 as the server said, when they make sense.
    var given = r;
    given.renewal = 600;
    given.rebinding = 1200;
    const s = dhcp.Lease.fromReply(given, 0);
    try expectEqual(@as(u64, 600_000), s.t1_ms);
    try expectEqual(@as(u64, 1_200_000), s.t2_ms);
    for ([_][2]u32{ .{ 1200, 600 }, .{ 600, 86400 }, .{ 0, 1200 }, .{ 600, 0 }, .{ 90000, 95000 } }) |times| {
        given.renewal = times[0];
        given.rebinding = times[1];
        const d = dhcp.Lease.fromReply(given, 0);
        try expectEqual(@as(u64, 43_200_000), d.t1_ms);
        try expectEqual(@as(u64, 75_600_000), d.t2_ms);
    }
    // An odd number of seconds: T2 is still seven eighths, to the ms.
    var odd = r;
    odd.lease = 7;
    const o = dhcp.Lease.fromReply(odd, 0);
    try expectEqual(@as(u64, 3500), o.t1_ms);
    try expectEqual(@as(u64, 6125), o.t2_ms);
    // An infinite lease is never renewed.
    var forever = r;
    forever.lease = dhcp.INFINITE;
    const f = dhcp.Lease.fromReply(forever, 1);
    try expectEqual(dhcp.Lease.Phase.bound, f.phase(std.math.maxInt(u64) - 1));
    // The server's T1 and T2 are read from its answer.
    var buf: [400]u8 = undefined;
    const mac: net.Mac = .{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 };
    var len = serverReply(&buf, .ack, 42, mac);
    len -= 1; // the end option, moved after these
    @memcpy(buf[len..][0..13], &[_]u8{ 58, 4, 0, 0, 0x02, 0x58, 59, 4, 0, 0, 0x04, 0xB0, 255 });
    const parsed = dhcp.parseReply(buf[0 .. len + 13], 42, mac).?;
    try expectEqual(@as(u32, 600), parsed.renewal);
    try expectEqual(@as(u32, 1200), parsed.rebinding);
    buf[len + 1] = 3; // a length that is not 4
    try expect(dhcp.parseReply(buf[0 .. len + 13], 42, mac) == null);
}

test "a raw socket's datagram: its header's length checked; total length, checksum, and the source and identification left 0 filled in" {
    // A datagram as a DHCP client or ping write one for an `IPPROTO_RAW` socket:
    // 0 where the kernel fills in, a UDP payload of 8 bytes.
    var d = [_]u8{ 0x45, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x40, 0x11, 0x12, 0x34, 0, 0, 0, 0, 192, 168, 50, 1 } ++ [_]u8{ 0, 68, 0, 67, 0, 8, 0, 0 };
    try expectEqual(@as(?usize, 20), net.rawHeaderLen(&d));
    net.fillRawHeader(&d, net.ip(192, 168, 50, 2), 0x0102);
    const p = net.parseIpv4(&d).?;
    try expectEqual(net.ip(192, 168, 50, 2), p.src);
    try expectEqual(net.ip(192, 168, 50, 1), p.dst);
    try expectEqual(@as(u16, 28), std.mem.readInt(u16, d[2..4], .big));
    try expectEqual(@as(u16, 0x0102), std.mem.readInt(u16, d[4..6], .big));
    try expectEqual(@as(u16, 0), net.checksum(d[0..20], 0));
    // What the program set stays: its source and identification.
    var e = d;
    e[4] = 0xaa;
    e[15] = 9;
    net.fillRawHeader(&e, net.ip(10, 0, 0, 1), 0x0303);
    try expectEqual(@as(u8, 0xaa), e[4]);
    try expectEqual(net.ip(192, 168, 50, 9), net.parseIpv4(&e).?.src);
    try expectEqual(@as(u16, 0), net.checksum(e[0..20], 0));
    // Shorter than a header, a header length under 5 words or past the end.
    try expect(net.rawHeaderLen(d[0..19]) == null);
    var short = d;
    short[0] = 0x44;
    try expect(net.rawHeaderLen(&short) == null);
    var long = d;
    long[0] = 0x48;
    try expect(net.rawHeaderLen(long[0..28]) == null);
    const padded = long ++ @as([4]u8, @splat(0));
    try expectEqual(@as(?usize, 32), net.rawHeaderLen(&padded));
}
