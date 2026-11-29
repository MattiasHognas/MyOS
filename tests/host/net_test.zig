//! Host tests for the network protocols' packets (`src/kernel/net/packet.zig`):
//! the checksum against RFC 1071's example and a real IPv4 header, and each
//! packet written and read back; what is short, corrupted or fragmented is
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
    // Fragments: more to come, or not the first.
    for ([_]u16{ 0x2000, 0x0010 }) |frag| {
        bad = buf;
        std.mem.writeInt(u16, bad[6..8], frag, .big);
        std.mem.writeInt(u16, bad[10..12], 0, .big);
        std.mem.writeInt(u16, bad[10..12], net.checksum(bad[0..20], 0), .big);
        try expect(net.parseIpv4(bad[0..24]) == null);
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
