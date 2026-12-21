//! Host tests for route netlink's messages (`src/kernel/net/rtnetlink.zig`):
//! the requests musl, glibc and Go send read as they mean, the answers
//! byte for byte as Linux lays them out, dumps cut into datagrams, the
//! errors Linux gives for changes, and mutated requests that never read
//! or write past their buffers.

const std = @import("std");
const rt = @import("rtnetlink");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualSlices = testing.expectEqualSlices;
const expectEqualStrings = testing.expectEqualStrings;

fn ip(a: u8, b: u8, c: u8, d: u8) u32 {
    return @as(u32, a) << 24 | @as(u32, b) << 16 | @as(u32, c) << 8 | d;
}

const MAC = [6]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 };

/// QEMU's network as DHCP gives it.
const qemu: rt.Config = .{ .card = .{ .mac = MAC }, .address = ip(10, 0, 2, 15), .prefix = 24, .gateway = ip(10, 0, 2, 2) };

/// A request as a C library builds it: a header and `body`, the length
/// with the body but without the padding after it.
fn request(buf: []u8, kind: u16, flags: u16, seq: u32, body: []const u8) []u8 {
    const len = 16 + body.len;
    std.mem.writeInt(u32, buf[0..4], @intCast(len), .little);
    std.mem.writeInt(u16, buf[4..6], kind, .little);
    std.mem.writeInt(u16, buf[6..8], flags, .little);
    std.mem.writeInt(u32, buf[8..12], seq, .little);
    std.mem.writeInt(u32, buf[12..16], 0, .little);
    @memcpy(buf[16..][0..body.len], body);
    return buf[0..len];
}

fn only(bytes: []const u8) rt.Message {
    var it: rt.Messages = .{ .bytes = bytes };
    return it.next().?;
}

/// Every message of the dump `d` written into one buffer.
fn dumpAll(d: rt.Dump, cfg: rt.Config, buf: []u8, seq: u32, port: u32) usize {
    var w: rt.Writer = .{ .buf = buf };
    var i: usize = 0;
    while (true) : (i += 1) {
        switch (rt.dumpStep(d, cfg, i, &w, seq, port)) {
            .written, .skipped => {},
            .no_room => unreachable,
            .end => break,
        }
    }
    std.debug.assert(rt.writeDone(&w, seq, port));
    return w.len;
}

test "musl's, glibc's and Go's dump requests" {
    var buf: [64]u8 = undefined;
    // musl: `struct { nlmsghdr; rtgenmsg; }`, 20 bytes with its padding.
    var musl: [20]u8 = @splat(0);
    _ = request(&musl, rt.RTM_GETLINK, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 1, &.{rt.AF_UNSPEC});
    std.mem.writeInt(u32, musl[0..4], 20, .little);
    switch (rt.classify(only(&musl), false)) {
        .dump => |d| {
            try expectEqual(rt.DumpKind.link, d.kind);
            try expectEqual(@as(u8, 0), d.family);
        },
        else => return error.TestUnexpectedResult,
    }
    // Go: 17 bytes, no padding at all.
    const go = request(&buf, rt.RTM_GETADDR, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 1, &.{rt.AF_UNSPEC});
    try expectEqual(@as(usize, 17), go.len);
    var it: rt.Messages = .{ .bytes = go };
    const m = it.next().?;
    try expectEqual(@as(usize, 1), m.body.len);
    try expect(it.next() == null);
    try expect(rt.classify(m, false).dump.kind == .addr);
    // glibc: a family and three bytes of padding, counted.
    const glibc = request(&buf, rt.RTM_GETADDR, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 7, &.{ rt.AF_INET, 0, 0, 0 });
    try expectEqual(@as(u8, rt.AF_INET), rt.classify(only(glibc), false).dump.family);
}

test "a link, byte for byte" {
    var out: [512]u8 = undefined;
    var w: rt.Writer = .{ .buf = &out };
    var links: [rt.MAX_LINKS]rt.Link = undefined;
    const list = rt.links(&qemu, &links);
    try expectEqual(@as(usize, 2), list.len);
    try expect(rt.writeLink(&w, list[0], rt.NLM_F_MULTI, 1, 0x1234));
    const lo = [_]u8{
        0x68, 0, 0, 0, 0x10, 0, 0x02, 0, 1, 0, 0, 0, 0x34, 0x12, 0, 0, // 104 bytes, RTM_NEWLINK, multi, seq 1, port
        0, 0, 0x04, 0x03, 1, 0, 0, 0, 0x49, 0, 0x01, 0, 0, 0, 0, 0, // ARPHRD_LOOPBACK, index 1, UP|LOOPBACK|RUNNING|LOWER_UP
        7, 0, 3, 0, 'l', 'o', 0, 0, // IFLA_IFNAME
        8, 0, 13, 0, 0xE8, 0x03, 0, 0, // IFLA_TXQLEN 1000
        5, 0, 16, 0, 0, 0, 0, 0, // IFLA_OPERSTATE unknown
        5, 0, 17, 0, 0, 0, 0, 0, // IFLA_LINKMODE
        8, 0, 4, 0, 0, 0, 1, 0, // IFLA_MTU 65536
        5, 0, 33, 0, 1, 0, 0, 0, // IFLA_CARRIER: the loopback always has one
        10, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, // IFLA_ADDRESS
        10, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, // IFLA_BROADCAST
    };
    try expectEqualSlices(u8, &lo, out[0..w.len]);
    const at = w.len;
    try expect(rt.writeLink(&w, list[1], 0, 2, 9));
    const eth0 = out[at..w.len];
    try expectEqual(@as(usize, 108), eth0.len);
    // ARPHRD_ETHER, index 2, UP|BROADCAST|RUNNING|MULTICAST|LOWER_UP.
    try expectEqualSlices(u8, &.{ 0, 0, 1, 0, 2, 0, 0, 0, 0x43, 0x10, 0x01, 0 }, eth0[16..28]);
    try expectEqualSlices(u8, &.{ 9, 0, 3, 0, 'e', 't', 'h', '0', 0, 0, 0, 0 }, eth0[32..44]);
    try expectEqualSlices(u8, &.{ 5, 0, 16, 0, 6, 0, 0, 0 }, eth0[52..60]); // up
    try expectEqualSlices(u8, &.{ 8, 0, 4, 0, 0xDC, 0x05, 0, 0 }, eth0[68..76]); // 1500
    try expectEqualSlices(u8, &.{ 5, 0, 33, 0, 1, 0, 0, 0 }, eth0[76..84]); // a carrier
    try expectEqualSlices(u8, &(.{ 10, 0, 1, 0 } ++ MAC ++ .{ 0, 0 }), eth0[84..96]);
    try expectEqualSlices(u8, &.{ 10, 0, 2, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0 }, eth0[96..108]);
    // No cable: not running, and down.
    var unplugged = qemu;
    unplugged.card.?.carrier = false;
    const l = rt.links(&unplugged, &links)[1];
    try expectEqual(rt.IFF_UP | rt.IFF_BROADCAST | rt.IFF_MULTICAST, l.flags);
    try expectEqual(@as(u8, rt.IF_OPER_DOWN), l.operstate);
    try expect(!l.carrier);
    w = .{ .buf = &out };
    try expect(rt.writeLink(&w, l, 0, 3, 9));
    try expectEqualSlices(u8, &.{ 5, 0, 33, 0, 0, 0, 0, 0 }, out[76..84]); // IFLA_CARRIER 0
    // No card: the loopback interface alone.
    try expectEqual(@as(usize, 1), rt.links(&rt.Config{}, &links).len);
}

test "an address, byte for byte, and one from DHCP" {
    var out: [512]u8 = undefined;
    var w: rt.Writer = .{ .buf = &out };
    var addrs: [2]rt.Addr = undefined;
    const list = rt.addrs(qemu, &addrs);
    try expectEqual(@as(usize, 2), list.len);
    try expect(rt.writeAddr(&w, list[1], rt.NLM_F_MULTI, 2, 7));
    const eth0 = [_]u8{
        0x58, 0, 0, 0, 0x14, 0, 0x02, 0, 2, 0, 0, 0, 7, 0, 0, 0, // 88 bytes, RTM_NEWADDR
        2, 24, 0x80, 0, 2, 0, 0, 0, // AF_INET /24 permanent, scope universe, index 2
        8, 0, 1, 0, 10, 0, 2, 15, // IFA_ADDRESS
        8, 0, 2, 0, 10, 0, 2, 15, // IFA_LOCAL
        8, 0, 4, 0, 10, 0, 2, 255, // IFA_BROADCAST
        9, 0, 3, 0, 'e', 't', 'h', '0', 0, 0, 0, 0, // IFA_LABEL
        8, 0, 8, 0, 0x80, 0, 0, 0, // IFA_FLAGS
        20, 0, 6, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0, // IFA_CACHEINFO, for ever
    };
    try expectEqualSlices(u8, &eth0, out[0..w.len]);
    // The loopback one: scope host, no broadcast.
    try expectEqual(@as(u32, ip(127, 0, 0, 1)), list[0].address);
    try expectEqual(@as(u8, rt.RT_SCOPE_HOST), list[0].scope);
    try expect(list[0].broadcast == null);
    // From DHCP: not permanent, valid for what is left of the lease.
    var leased = qemu;
    leased.lease_left = 3600;
    w = .{ .buf = &out };
    try expect(rt.writeAddr(&w, rt.addrs(leased, &addrs)[1], 0, 1, 1));
    try expectEqual(@as(u8, 0), out[18]);
    try expectEqual(@as(u32, 3600), std.mem.readInt(u32, out[w.len - 12 ..][0..4], .little));
    // No address: the loopback one alone.
    try expectEqual(@as(usize, 1), rt.addrs(.{ .card = .{ .mac = MAC } }, &addrs).len);
}

test "routes, byte for byte, and the route to one address" {
    var out: [1024]u8 = undefined;
    var w: rt.Writer = .{ .buf = &out };
    var all: [5]rt.Route = undefined;
    const list = rt.routes(qemu, &all);
    try expectEqual(@as(usize, 5), list.len);
    try expect(rt.writeRoute(&w, list[0], rt.NLM_F_MULTI, 3, 7));
    const default = [_]u8{
        52, 0, 0, 0, 0x18, 0, 0x02, 0, 3, 0, 0, 0, 7, 0, 0, 0, // RTM_NEWROUTE
        2, 0, 0, 0, 254, 3, 0, 1, 0, 0, 0, 0, // AF_INET, /0, main, boot, universe, unicast
        8, 0, 15, 0, 254, 0, 0, 0, // RTA_TABLE
        8, 0, 5, 0, 10, 0, 2, 2, // RTA_GATEWAY
        8, 0, 4, 0, 2, 0, 0, 0, // RTA_OIF
    };
    try expectEqualSlices(u8, &default, out[0..w.len]);
    // The subnet's: proto kernel, scope link, from the address.
    try expectEqual(ip(10, 0, 2, 0), list[1].dst);
    try expectEqual(@as(u8, 24), list[1].dst_len);
    try expectEqual(@as(u8, rt.RT_SCOPE_LINK), list[1].scope);
    try expectEqual(@as(?u32, ip(10, 0, 2, 15)), list[1].prefsrc);
    // Local ones for each address.
    for (list[2..]) |r| try expectEqual(@as(u8, rt.RT_TABLE_LOCAL), r.table);
    // With no address: the loopback's alone.
    try expectEqual(@as(usize, 2), rt.routes(.{}, &all).len);
    // Lookups: on the subnet, through the gateway, ourselves, nowhere.
    try expect(rt.lookup(qemu, ip(10, 0, 2, 3)).?.gateway == null);
    try expectEqual(@as(?u32, ip(10, 0, 2, 2)), rt.lookup(qemu, ip(8, 8, 8, 8)).?.gateway);
    try expectEqual(@as(u8, rt.RTN_LOCAL), rt.lookup(qemu, ip(10, 0, 2, 15)).?.type);
    try expectEqual(@as(u32, rt.LOOPBACK_INDEX), rt.lookup(qemu, ip(127, 1, 2, 3)).?.oif);
    var no_gw = qemu;
    no_gw.gateway = 0;
    try expect(rt.lookup(no_gw, ip(8, 8, 8, 8)) == null);
    try expect(rt.lookup(.{}, ip(10, 0, 2, 3)) == null);
}

test "acknowledgements and errors, byte for byte" {
    var req: [20]u8 = @splat(0);
    _ = request(&req, rt.RTM_GETLINK, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 5, &.{0});
    std.mem.writeInt(u32, req[0..4], 20, .little);
    const m = only(&req);
    var out: [64]u8 = undefined;
    const n = rt.writeError(&out, rt.E.INVAL, m, 9, false);
    try expectEqual(rt.errorSize(rt.E.INVAL, m, false), n);
    const want = [_]u8{
        40, 0, 0, 0, 2, 0, 0, 0, 5, 0, 0, 0, 9, 0, 0, 0, // NLMSG_ERROR, seq 5, our port
        0xEA, 0xFF, 0xFF, 0xFF, // -EINVAL
        20, 0, 0, 0, 18, 0, 0x01, 0x03, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // the request, whole
    };
    try expectEqualSlices(u8, &want, out[0..n]);
    // Capped: the header alone, and said so.
    const c = rt.writeError(&out, rt.E.INVAL, m, 9, true);
    try expectEqual(@as(usize, 36), c);
    try expectEqual(rt.NLM_F_CAPPED, std.mem.readInt(u16, out[6..8], .little));
    // An acknowledgement: error 0 and the header alone.
    const a = rt.writeError(&out, 0, m, 9, false);
    try expectEqual(@as(usize, 36), a);
    try expectEqual(@as(u32, 0), std.mem.readInt(u32, out[16..20], .little));
    try expectEqual(@as(u16, 0), std.mem.readInt(u16, out[6..8], .little));
    // The end of a dump.
    var w: rt.Writer = .{ .buf = &out };
    try expect(rt.writeDone(&w, 5, 9));
    try expectEqualSlices(u8, &.{ 20, 0, 0, 0, 3, 0, 2, 0, 5, 0, 0, 0, 9, 0, 0, 0, 0, 0, 0, 0 }, out[0..w.len]);
}

test "a dump in datagrams of any size is the same messages" {
    var whole: [2048]u8 = undefined;
    const kinds = [_]rt.DumpKind{ .link, .addr, .route };
    for (kinds) |k| {
        const d: rt.Dump = .{ .kind = k, .family = rt.AF_UNSPEC };
        const n = dumpAll(d, qemu, &whole, 1, 1);
        // In datagrams of `size` bytes: each message whole in one, none
        // cut, and together the same bytes.
        for ([_]usize{ 108, 128, 200, 300 }) |size| {
            var joined: [2048]u8 = undefined;
            var joined_len: usize = 0;
            var part: [300]u8 = undefined;
            var w: rt.Writer = .{ .buf = part[0..size] };
            var i: usize = 0;
            var parts: usize = 1;
            while (true) {
                switch (rt.dumpStep(d, qemu, i, &w, 1, 1)) {
                    .written, .skipped => i += 1,
                    .no_room => {
                        try expect(w.len != 0); // a message always fits a new one
                        @memcpy(joined[joined_len..][0..w.len], part[0..w.len]);
                        joined_len += w.len;
                        w = .{ .buf = part[0..size] };
                        parts += 1;
                    },
                    .end => break,
                }
            }
            if (!rt.writeDone(&w, 1, 1)) {
                @memcpy(joined[joined_len..][0..w.len], part[0..w.len]);
                joined_len += w.len;
                w = .{ .buf = part[0..size] };
                try expect(rt.writeDone(&w, 1, 1));
            }
            @memcpy(joined[joined_len..][0..w.len], part[0..w.len]);
            joined_len += w.len;
            try expectEqualSlices(u8, whole[0..n], joined[0..joined_len]);
            if (size == 100 and k == .link) try expect(parts >= 2);
        }
    }
}

test "dumps: IPv6 is empty, strict checking filters" {
    var out: [2048]u8 = undefined;
    var w: rt.Writer = .{ .buf = &out };
    try expectEqual(rt.Step.end, rt.dumpStep(.{ .kind = .addr, .family = rt.AF_INET6 }, qemu, 0, &w, 1, 1));
    try expectEqual(rt.Step.end, rt.dumpStep(.{ .kind = .route, .family = rt.AF_INET6 }, qemu, 0, &w, 1, 1));
    // An address dump of interface 2 only, asked for strictly.
    var buf: [64]u8 = undefined;
    const req = request(&buf, rt.RTM_GETADDR, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 1, &.{ rt.AF_INET, 0, 0, 0, 2, 0, 0, 0 });
    const strict = rt.classify(only(req), true).dump;
    try expectEqual(@as(u32, 2), strict.index);
    try expectEqual(@as(u32, 0), rt.classify(only(req), false).dump.index); // not without
    try expectEqual(rt.Step.skipped, rt.dumpStep(strict, qemu, 0, &w, 1, 1));
    try expectEqual(rt.Step.written, rt.dumpStep(strict, qemu, 1, &w, 1, 1));
    // A route dump of the main table only.
    const route_req = request(&buf, rt.RTM_GETROUTE, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 1, &.{ rt.AF_INET, 0, 0, 0, rt.RT_TABLE_MAIN, 0, 0, 0, 0, 0, 0, 0 });
    const main = rt.classify(only(route_req), true).dump;
    var written: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) switch (rt.dumpStep(main, qemu, i, &w, 1, 1)) {
        .written => written += 1,
        .skipped => {},
        .no_room => unreachable,
        .end => break,
    };
    try expectEqual(@as(usize, 2), written);
}

test "what is asked: not requests, unknown types, questions there are no answers to" {
    var buf: [64]u8 = undefined;
    // Not a request, or netlink's own type: nothing to answer.
    try expect(rt.classify(only(request(&buf, rt.RTM_GETLINK, rt.NLM_F_DUMP, 1, &.{0})), false) == .skip);
    try expect(rt.classify(only(request(&buf, rt.NLMSG_NOOP, rt.NLM_F_REQUEST, 1, &.{0})), false) == .skip);
    // No family: Linux says nothing either.
    try expect(rt.classify(only(request(&buf, rt.RTM_GETLINK, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 1, &.{})), false) == .skip);
    // Past the last type: EOPNOTSUPP, whoever asks.
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), rt.classify(only(request(&buf, 200, rt.NLM_F_REQUEST, 1, &.{0})), false).fail);
    // One address, a dump of neighbours: not here.
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), rt.classify(only(request(&buf, rt.RTM_GETADDR, rt.NLM_F_REQUEST, 1, &.{ 2, 0, 0, 0, 0, 0, 0, 0 })), false).fail);
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), rt.classify(only(request(&buf, 30, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 1, &.{0})), false).fail);
    // Changing a link: a change there is none of.
    try expect(rt.classify(only(request(&buf, rt.RTM_NEWLINK, rt.NLM_F_REQUEST, 1, @as([16]u8, @splat(0))[0..])), false) == .unsupported_change);
    // One link, by number or by name.
    var body: [24]u8 = @splat(0);
    std.mem.writeInt(u32, body[4..8], 2, .little);
    try expectEqual(@as(u32, 2), rt.classify(only(request(&buf, rt.RTM_GETLINK, rt.NLM_F_REQUEST, 1, body[0..16])), false).get_link.index);
    std.mem.writeInt(u32, body[4..8], 0, .little);
    @memcpy(body[16..24], &[_]u8{ 7, 0, rt.IFLA_IFNAME, 0, 'l', 'o', 0, 0 });
    const by_name = rt.classify(only(request(&buf, rt.RTM_GETLINK, rt.NLM_F_REQUEST, 1, &body)), false).get_link;
    try expectEqualSlices(u8, "lo", by_name.name);
    try expectEqual(@as(u32, 1), rt.findLink(&qemu, 0, by_name.name).?.index);
    try expect(rt.findLink(&qemu, 3, "") == null);
    try expect(rt.findLink(&qemu, 0, "wlan0") == null);
    try expectEqual(@as(u16, rt.E.INVAL), rt.classify(only(request(&buf, rt.RTM_GETLINK, rt.NLM_F_REQUEST, 1, body[0..16])), false).fail); // neither
    try expectEqual(@as(u16, rt.E.INVAL), rt.classify(only(request(&buf, rt.RTM_GETLINK, rt.NLM_F_REQUEST, 1, body[0..8])), false).fail); // short
}

/// An address request: `ifaddrmsg` and `IFA_LOCAL`.
fn addrRequest(buf: []u8, kind: u16, flags: u16, index: u32, addr: u32, prefix: u8) rt.Request {
    var body: [16]u8 = .{ rt.AF_INET, prefix, 0, 0, 0, 0, 0, 0, 8, 0, rt.IFA_LOCAL, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u32, body[4..8], index, .little);
    std.mem.writeInt(u32, body[12..16], addr, .big);
    return rt.classify(only(request(buf, kind, rt.NLM_F_REQUEST | flags, 1, &body)), false);
}

/// A route request: `rtmsg`, `RTA_DST` (for a prefix), `RTA_GATEWAY` (if not 0).
fn routeRequest(buf: []u8, kind: u16, flags: u16, dst: u32, dst_len: u8, gw: u32, table: u8) rt.Request {
    var body: [28]u8 = @splat(0);
    body[0] = rt.AF_INET;
    body[1] = dst_len;
    body[4] = table;
    body[7] = rt.RTN_UNICAST;
    var n: usize = 12;
    if (dst_len != 0) {
        @memcpy(body[n..][0..4], &[_]u8{ 8, 0, rt.RTA_DST, 0 });
        std.mem.writeInt(u32, body[n + 4 ..][0..4], dst, .big);
        n += 8;
    }
    if (gw != 0) {
        @memcpy(body[n..][0..4], &[_]u8{ 8, 0, rt.RTA_GATEWAY, 0 });
        std.mem.writeInt(u32, body[n + 4 ..][0..4], gw, .big);
        n += 8;
    }
    return rt.classify(only(request(buf, kind, rt.NLM_F_REQUEST | flags, 1, body[0..n])), false);
}

fn applied(r: rt.Request, cfg: rt.Config) rt.Outcome {
    return rt.apply(r.change, cfg);
}

fn refused(r: rt.Request, cfg: rt.Config) u16 {
    return switch (applied(r, cfg)) {
        .ok => 0,
        .err => |e| e,
    };
}

test "addresses set and taken away, as Linux answers" {
    var buf: [64]u8 = undefined;
    const ADD = rt.NLM_F_CREATE | rt.NLM_F_EXCL; // `ip address add`
    const REPLACE = rt.NLM_F_CREATE | rt.NLM_F_REPLACE; // `ip address replace`
    const bare: rt.Config = .{ .card = .{ .mac = MAC } };
    // On a card with none: set, by hand.
    const set = applied(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, ip(192, 168, 1, 5), 24), bare).ok;
    try expectEqual(ip(192, 168, 1, 5), set.address);
    try expectEqual(@as(u8, 24), set.prefix);
    try expect(set.lease_left == null);
    // The same again: EEXIST; replaced with itself: nothing changes.
    try expectEqual(@as(u16, rt.E.EXIST), refused(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, ip(10, 0, 2, 15), 24), qemu));
    try expectEqual(qemu, applied(addrRequest(&buf, rt.RTM_NEWADDR, rt.NLM_F_REPLACE, 2, ip(10, 0, 2, 15), 24), qemu).ok);
    // A second address: the card holds one (EBUSY), unless it replaces it;
    // a gateway off the new subnet goes, one on it stays.
    try expectEqual(@as(u16, rt.E.BUSY), refused(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, ip(192, 168, 1, 5), 24), qemu));
    const moved = applied(addrRequest(&buf, rt.RTM_NEWADDR, REPLACE, 2, ip(192, 168, 1, 5), 24), qemu).ok;
    try expectEqual(@as(u32, 0), moved.gateway);
    try expectEqual(ip(10, 0, 2, 2), applied(addrRequest(&buf, rt.RTM_NEWADDR, REPLACE, 2, ip(10, 0, 2, 99), 16), qemu).ok.gateway);
    // Not an address for a card; no such interface; no card.
    try expectEqual(@as(u16, rt.E.INVAL), refused(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, ip(127, 0, 0, 2), 8), bare));
    try expectEqual(@as(u16, rt.E.INVAL), refused(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, ip(224, 0, 0, 1), 8), bare));
    try expectEqual(@as(u16, rt.E.INVAL), refused(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, 0, 8), bare));
    try expectEqual(@as(u16, rt.E.NODEV), refused(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 3, ip(10, 0, 0, 1), 8), bare));
    try expectEqual(@as(u16, rt.E.NODEV), refused(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, ip(10, 0, 0, 1), 8), .{}));
    // The loopback interface's is there, and it is the only one it has.
    try expectEqual(@as(u16, rt.E.EXIST), refused(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 1, ip(127, 0, 0, 1), 8), bare));
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), refused(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 1, ip(127, 0, 0, 2), 8), bare));
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), refused(addrRequest(&buf, rt.RTM_DELADDR, 0, 1, ip(127, 0, 0, 1), 8), bare));
    // Taken away: the one there is, with what goes with it.
    const gone = applied(addrRequest(&buf, rt.RTM_DELADDR, 0, 2, ip(10, 0, 2, 15), 24), qemu).ok;
    try expectEqual(rt.Config{ .card = qemu.card }, gone);
    try expectEqual(@as(u16, rt.E.ADDRNOTAVAIL), refused(addrRequest(&buf, rt.RTM_DELADDR, 0, 2, ip(10, 0, 2, 16), 24), qemu));
    try expectEqual(@as(u16, rt.E.ADDRNOTAVAIL), refused(addrRequest(&buf, rt.RTM_DELADDR, 0, 2, ip(10, 0, 2, 15), 24), bare));
    // Bad requests: a prefix past 32, an address of 3 bytes, a short body,
    // an attribute longer than the message, no address.
    try expectEqual(@as(u16, rt.E.INVAL), addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, ip(10, 0, 0, 1), 33).fail);
    var body: [16]u8 = .{ rt.AF_INET, 24, 0, 0, 2, 0, 0, 0, 7, 0, rt.IFA_LOCAL, 0, 10, 0, 0, 0 };
    try expectEqual(@as(u16, rt.E.INVAL), rt.classify(only(request(&buf, rt.RTM_NEWADDR, rt.NLM_F_REQUEST, 1, &body)), false).fail);
    try expectEqual(@as(u16, rt.E.INVAL), rt.classify(only(request(&buf, rt.RTM_NEWADDR, rt.NLM_F_REQUEST, 1, body[0..6])), false).fail);
    body[8] = 40;
    try expectEqual(@as(u16, rt.E.INVAL), rt.classify(only(request(&buf, rt.RTM_NEWADDR, rt.NLM_F_REQUEST, 1, &body)), false).fail);
    try expectEqual(@as(u16, rt.E.INVAL), rt.classify(only(request(&buf, rt.RTM_NEWADDR, rt.NLM_F_REQUEST, 1, body[0..8])), false).fail);
    // IPv6: a change there is none of.
    body[0] = rt.AF_INET6;
    try expect(rt.classify(only(request(&buf, rt.RTM_NEWADDR, rt.NLM_F_REQUEST, 1, body[0..8])), false) == .unsupported_change);
    // What a grant is asked about.
    try expectEqual(rt.Touched{ .net = ip(192, 168, 1, 5), .prefix = 32, .gateway = null }, rt.touched(addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, ip(192, 168, 1, 5), 24).change, qemu));
}

test "routes set and taken away, as Linux answers" {
    var buf: [64]u8 = undefined;
    const ADD = rt.NLM_F_CREATE | rt.NLM_F_EXCL;
    const REPLACE = rt.NLM_F_CREATE | rt.NLM_F_REPLACE;
    var no_gw = qemu;
    no_gw.gateway = 0;
    // A default route through a gateway on the subnet.
    try expectEqual(ip(10, 0, 2, 2), applied(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, 0, 0, ip(10, 0, 2, 2), rt.RT_TABLE_MAIN), no_gw).ok.gateway);
    try expectEqual(ip(10, 0, 2, 3), applied(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, 0, 0, ip(10, 0, 2, 3), rt.RT_TABLE_UNSPEC), no_gw).ok.gateway);
    // Without `NLM_F_CREATE` there is none to change: ENOENT.
    try expectEqual(@as(u16, rt.E.NOENT), refused(routeRequest(&buf, rt.RTM_NEWROUTE, 0, 0, 0, ip(10, 0, 2, 2), rt.RT_TABLE_MAIN), no_gw));
    // One there already: EEXIST, unless replaced.
    try expectEqual(@as(u16, rt.E.EXIST), refused(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, 0, 0, ip(10, 0, 2, 3), rt.RT_TABLE_MAIN), qemu));
    try expectEqual(@as(u16, rt.E.EXIST), refused(routeRequest(&buf, rt.RTM_NEWROUTE, rt.NLM_F_CREATE, 0, 0, ip(10, 0, 2, 3), rt.RT_TABLE_MAIN), qemu));
    try expectEqual(ip(10, 0, 2, 3), applied(routeRequest(&buf, rt.RTM_NEWROUTE, REPLACE, 0, 0, ip(10, 0, 2, 3), rt.RT_TABLE_MAIN), qemu).ok.gateway);
    // A gateway not on the subnet, ourselves, or no address at all.
    try expectEqual(@as(u16, rt.E.NETUNREACH), refused(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, 0, 0, ip(10, 0, 3, 1), rt.RT_TABLE_MAIN), no_gw));
    try expectEqual(@as(u16, rt.E.NETUNREACH), refused(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, 0, 0, ip(10, 0, 2, 15), rt.RT_TABLE_MAIN), no_gw));
    try expectEqual(@as(u16, rt.E.NETUNREACH), refused(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, 0, 0, ip(10, 0, 2, 2), rt.RT_TABLE_MAIN), .{ .card = .{ .mac = MAC } }));
    // A default route with no gateway, a route to another network, to
    // another table: not here.
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), refused(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, 0, 0, 0, rt.RT_TABLE_MAIN), no_gw));
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), refused(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, ip(192, 168, 0, 0), 16, ip(10, 0, 2, 2), rt.RT_TABLE_MAIN), qemu));
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), refused(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, 0, 0, ip(10, 0, 2, 2), 100), no_gw));
    // The subnet's route is there with the address.
    try expectEqual(@as(u16, rt.E.EXIST), refused(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, ip(10, 0, 2, 0), 24, 0, rt.RT_TABLE_MAIN), qemu));
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), refused(routeRequest(&buf, rt.RTM_DELROUTE, 0, ip(10, 0, 2, 0), 24, 0, rt.RT_TABLE_MAIN), qemu));
    // A destination with bits past its prefix.
    try expectEqual(@as(u16, rt.E.INVAL), routeRequest(&buf, rt.RTM_NEWROUTE, ADD, ip(10, 0, 2, 1), 24, 0, rt.RT_TABLE_MAIN).fail);
    // Taken away: the default route, with its gateway or any; none: ESRCH.
    try expectEqual(@as(u32, 0), applied(routeRequest(&buf, rt.RTM_DELROUTE, 0, 0, 0, 0, rt.RT_TABLE_MAIN), qemu).ok.gateway);
    try expectEqual(@as(u32, 0), applied(routeRequest(&buf, rt.RTM_DELROUTE, 0, 0, 0, ip(10, 0, 2, 2), rt.RT_TABLE_MAIN), qemu).ok.gateway);
    try expectEqual(@as(u16, rt.E.SRCH), refused(routeRequest(&buf, rt.RTM_DELROUTE, 0, 0, 0, ip(10, 0, 2, 3), rt.RT_TABLE_MAIN), qemu));
    try expectEqual(@as(u16, rt.E.SRCH), refused(routeRequest(&buf, rt.RTM_DELROUTE, 0, 0, 0, 0, rt.RT_TABLE_MAIN), no_gw));
    try expectEqual(@as(u16, rt.E.SRCH), refused(routeRequest(&buf, rt.RTM_DELROUTE, 0, ip(192, 168, 0, 0), 16, 0, rt.RT_TABLE_MAIN), qemu));
    // What a grant is asked about: the network and the gateway.
    try expectEqual(rt.Touched{ .net = 0, .prefix = 0, .gateway = ip(10, 0, 2, 2) }, rt.touched(routeRequest(&buf, rt.RTM_NEWROUTE, ADD, 0, 0, ip(10, 0, 2, 2), rt.RT_TABLE_MAIN).change, no_gw));
    try expectEqual(rt.Touched{ .net = 0, .prefix = 0, .gateway = ip(10, 0, 2, 2) }, rt.touched(routeRequest(&buf, rt.RTM_DELROUTE, 0, 0, 0, 0, rt.RT_TABLE_MAIN).change, qemu));
}

test "messages: alignment, and lengths that do not fit end the batch" {
    var buf: [128]u8 = @splat(0);
    // Two requests back to back, the first 17 bytes long and padded.
    _ = request(buf[0..], rt.RTM_GETLINK, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 1, &.{0});
    _ = request(buf[20..], rt.RTM_GETADDR, rt.NLM_F_DUMP | rt.NLM_F_REQUEST, 2, &.{0});
    var it: rt.Messages = .{ .bytes = buf[0..37] };
    try expectEqual(@as(u32, 1), it.next().?.header.seq);
    try expectEqual(@as(u32, 2), it.next().?.header.seq);
    try expect(it.next() == null);
    // A length shorter than a header, or past the end: no more.
    std.mem.writeInt(u32, buf[20..24], 15, .little);
    it = .{ .bytes = buf[0..37] };
    _ = it.next().?;
    try expect(it.next() == null);
    std.mem.writeInt(u32, buf[20..24], 18, .little);
    it = .{ .bytes = buf[0..37] };
    _ = it.next().?;
    try expect(it.next() == null);
    // Fewer bytes than a header.
    it = .{ .bytes = buf[0..15] };
    try expect(it.next() == null);
}

test "mutated requests never read or write past their buffers" {
    var prng = std.Random.DefaultPrng.init(0x6E6C_6B31);
    const random = prng.random();
    var seeds: [8][64]u8 = undefined;
    var lens: [8]usize = undefined;
    var buf: [64]u8 = undefined;
    const ADD = rt.NLM_F_CREATE | rt.NLM_F_EXCL;
    // Good requests of every kind, to start from.
    _ = addrRequest(&buf, rt.RTM_NEWADDR, ADD, 2, ip(10, 0, 0, 1), 8);
    lens[0] = 32;
    @memcpy(seeds[0][0..32], buf[0..32]);
    _ = routeRequest(&buf, rt.RTM_NEWROUTE, ADD, ip(10, 0, 0, 0), 8, ip(10, 0, 2, 2), rt.RT_TABLE_MAIN);
    lens[1] = 44;
    @memcpy(seeds[1][0..44], buf[0..44]);
    const kinds = [_]u16{ rt.RTM_GETLINK, rt.RTM_GETADDR, rt.RTM_GETROUTE, rt.RTM_DELADDR, rt.RTM_DELROUTE, rt.RTM_NEWLINK };
    for (kinds, 2..) |k, s| {
        var body: [32]u8 = @splat(0);
        body[0] = rt.AF_INET;
        @memcpy(body[16..24], &[_]u8{ 8, 0, 1, 0, 10, 0, 2, 2 });
        const r = request(&seeds[s], k, rt.NLM_F_REQUEST | if (s % 2 == 0) rt.NLM_F_DUMP else 0, 1, body[0..24]);
        lens[s] = r.len;
    }
    var out: [4096]u8 = undefined;
    var answered: usize = 0;
    for (0..60_000) |round| {
        const s = random.uintLessThan(usize, seeds.len);
        var m: [96]u8 = undefined;
        var len = lens[s];
        @memcpy(m[0..len], seeds[s][0..len]);
        // A few bytes changed, the end moved, or both.
        for (0..random.uintLessThan(usize, 4) + 1) |_| m[random.uintLessThan(usize, len)] = random.int(u8);
        if (round % 3 == 0) {
            const new_len = random.uintLessThan(usize, m.len);
            if (new_len > len) random.bytes(m[len..new_len]);
            len = new_len;
        }
        // Heap copies, so that reading one byte past the end is caught.
        const bytes = try testing.allocator.dupe(u8, m[0..len]);
        defer testing.allocator.free(bytes);
        var it: rt.Messages = .{ .bytes = bytes };
        while (it.next()) |msg| {
            try expect(@intFromPtr(msg.whole.ptr) + msg.whole.len <= @intFromPtr(bytes.ptr) + bytes.len);
            const cfg = if (random.boolean()) qemu else rt.Config{};
            const strict = random.boolean();
            switch (rt.classify(msg, strict)) {
                .change => |c| {
                    _ = rt.touched(c, cfg);
                    switch (rt.apply(c, cfg)) {
                        .ok => |n| try expect(n.prefix <= 32),
                        .err => |e| try expect(e != 0),
                    }
                },
                .dump => |d| {
                    const small = random.uintLessThan(usize, 200) + 1;
                    var w: rt.Writer = .{ .buf = out[0..small] };
                    var i: usize = 0;
                    while (i < 8) : (i += 1) switch (rt.dumpStep(d, cfg, i, &w, 1, 1)) {
                        .written, .skipped => {},
                        .no_room => w = .{ .buf = out[0..small] },
                        .end => break,
                    };
                    try expect(w.len <= small);
                },
                .get_link => |g| _ = rt.findLink(&cfg, g.index, g.name),
                .set_link => |l| _ = rt.setUp(&cfg, l.index, l.name, l.up),
                .get_route => |g| _ = rt.lookup(cfg, g.dst),
                .fail => |e| try expect(e != 0),
                .skip, .unsupported_change => {},
            }
            // An error repeats the request: never more than it says.
            const room = random.uintLessThan(usize, out.len);
            const n = rt.writeError(out[0..room], rt.E.INVAL, msg, 1, random.boolean());
            try expect(n <= room);
            answered += 1;
        }
    }
    try expect(answered > 10_000);
}

test "interfaces through ioctl: numbers, names, flags, addresses" {
    var r: [rt.IFREQ]u8 = @splat(0);
    @memcpy(r[0..4], "eth0");
    try expectEqual(@as(u16, 0), rt.ifreq(rt.SIOCGIFINDEX, &r, &qemu));
    try expectEqual(@as(u32, 2), std.mem.readInt(u32, r[16..20], .little));
    try expectEqual(@as(u16, 0), rt.ifreq(rt.SIOCGIFADDR, &r, &qemu));
    try expectEqualSlices(u8, &.{ 2, 0, 0, 0, 10, 0, 2, 15 }, r[16..24]);
    try expectEqual(@as(u16, 0), rt.ifreq(rt.SIOCGIFNETMASK, &r, &qemu));
    try expectEqualSlices(u8, &.{ 255, 255, 255, 0 }, r[20..24]);
    try expectEqual(@as(u16, 0), rt.ifreq(rt.SIOCGIFHWADDR, &r, &qemu));
    try expectEqualSlices(u8, &(.{ 1, 0 } ++ MAC), r[16..24]);
    try expectEqual(@as(u16, 0), rt.ifreq(rt.SIOCGIFMTU, &r, &qemu));
    try expectEqual(@as(u32, 1500), std.mem.readInt(u32, r[16..20], .little));
    try expectEqual(@as(u16, 0), rt.ifreq(rt.SIOCGIFFLAGS, &r, &qemu));
    try expectEqual(@as(u16, 0x1043), std.mem.readInt(u16, r[16..18], .little));
    try expectEqual(@as(u16, rt.E.ADDRNOTAVAIL), rt.ifreq(rt.SIOCGIFADDR, &r, &rt.Config{ .card = .{ .mac = MAC } }));
    // By number: the name; none: ENODEV, as for a name there is none of.
    @memset(&r, 0xAA);
    std.mem.writeInt(u32, r[16..20], 1, .little);
    try expectEqual(@as(u16, 0), rt.ifreq(rt.SIOCGIFNAME, &r, &qemu));
    try expectEqualSlices(u8, "lo\x00\x00", r[0..4]);
    std.mem.writeInt(u32, r[16..20], 3, .little);
    try expectEqual(@as(u16, rt.E.NODEV), rt.ifreq(rt.SIOCGIFNAME, &r, &qemu));
    @memset(&r, 'x'); // a name with no NUL in its 16 bytes
    try expectEqual(@as(u16, rt.E.NODEV), rt.ifreq(rt.SIOCGIFINDEX, &r, &qemu));
    try expect(rt.isIfreq(rt.SIOCGIFINDEX) and !rt.isIfreq(0x5421));
}

fn toldKind(t: rt.Told) u16 {
    return std.mem.readInt(u16, t.bytes[4..6], .little);
}

test "a change told: nothing for none; the link down and up; an address replaced; the gateway gone" {
    var buf: [rt.TOLD_BYTES]u8 = undefined;
    var list: [rt.TOLD_MAX]rt.Told = undefined;
    try expectEqual(@as(usize, 0), rt.changes(qemu, qemu, &buf, &list).len);

    // The link down: one RTM_NEWLINK for eth0, without RUNNING and
    // LOWER_UP, which are the flags that changed; nobody asked (sequence
    // and port 0), and its length is the datagram's.
    var down = qemu;
    down.card.?.carrier = false;
    var told = rt.changes(qemu, down, &buf, &list);
    try expectEqual(@as(usize, 1), told.len);
    try expectEqual(rt.RTMGRP_LINK, told[0].group);
    try expectEqual(rt.RTM_NEWLINK, toldKind(told[0]));
    try expectEqual(@as(u32, @intCast(told[0].bytes.len)), std.mem.readInt(u32, told[0].bytes[0..4], .little));
    try expectEqualSlices(u8, &@as([8]u8, @splat(0)), told[0].bytes[8..16]);
    try expectEqual(@as(i32, 2), std.mem.readInt(i32, told[0].bytes[20..24], .little));
    try expectEqual(rt.IFF_UP | rt.IFF_BROADCAST | rt.IFF_MULTICAST, std.mem.readInt(u32, told[0].bytes[24..28], .little));
    try expectEqual(rt.IFF_RUNNING | rt.IFF_LOWER_UP, std.mem.readInt(u32, told[0].bytes[28..32], .little));
    // And up again: the flags back, the same two changed.
    told = rt.changes(down, qemu, &buf, &list);
    try expectEqual(@as(usize, 1), told.len);
    try expect(std.mem.readInt(u32, told[0].bytes[24..28], .little) & rt.IFF_RUNNING != 0);
    try expectEqual(rt.IFF_RUNNING | rt.IFF_LOWER_UP, std.mem.readInt(u32, told[0].bytes[28..32], .little));

    // The address replaced: the old one gone, the new one come, then the
    // routes that named the old one gone and those of the new one come
    // (the subnet's and the local one; the default route does not name
    // the address, and stays).
    var other = qemu;
    other.address = ip(10, 0, 2, 77);
    told = rt.changes(qemu, other, &buf, &list);
    try expectEqual(@as(usize, 2 + 2 + 2), told.len);
    try expectEqual(rt.RTM_DELADDR, toldKind(told[0]));
    try expectEqual(rt.RTMGRP_IPV4_IFADDR, told[0].group);
    try expect(std.mem.indexOf(u8, told[0].bytes, &.{ 8, 0, rt.IFA_LOCAL, 0, 10, 0, 2, 15 }) != null);
    try expectEqual(rt.RTM_NEWADDR, toldKind(told[1]));
    try expect(std.mem.indexOf(u8, told[1].bytes, &.{ 8, 0, rt.IFA_LOCAL, 0, 10, 0, 2, 77 }) != null);
    var gone: usize = 0;
    var come: usize = 0;
    for (told[2..]) |t| {
        try expectEqual(rt.RTMGRP_IPV4_ROUTE, t.group);
        if (toldKind(t) == rt.RTM_DELROUTE) gone += 1;
        if (toldKind(t) == rt.RTM_NEWROUTE) come += 1;
    }
    try expectEqual(@as(usize, 2), gone);
    try expectEqual(@as(usize, 2), come);

    // The gateway gone: the default route alone.
    var no_gw = qemu;
    no_gw.gateway = 0;
    told = rt.changes(qemu, no_gw, &buf, &list);
    try expectEqual(@as(usize, 1), told.len);
    try expectEqual(rt.RTM_DELROUTE, toldKind(told[0]));
    try expect(std.mem.indexOf(u8, told[0].bytes, &.{ 8, 0, rt.RTA_GATEWAY, 0, 10, 0, 2, 2 }) != null);

    // No address at all: the address and its three routes gone.
    var none = qemu;
    none.address = 0;
    told = rt.changes(qemu, none, &buf, &list);
    try expectEqual(@as(usize, 1 + 3), told.len);
    try expectEqual(rt.RTM_DELADDR, toldKind(told[0]));
    for (told[1..]) |t| try expectEqual(rt.RTM_DELROUTE, toldKind(t));
}

/// The picture with a Wi-Fi station's interface beside the card (its
/// storage `store`).
fn withWlan(store: *[1]rt.Other, up: bool, carrier: bool) rt.Config {
    var c = qemu;
    store[0] = .{ .index = 3, .mac = .{ 0x02, 0x4d, 0x79, 0x4f, 0x53, 0x00 }, .up = up, .carrier = carrier, .name_len = 5 };
    @memcpy(store[0].name[0..5], "wlan0");
    c.others = store;
    return c;
}

test "an interface beside the stack's: listed, asked for, brought up" {
    var links: [rt.MAX_LINKS]rt.Link = undefined;
    var s1: [1]rt.Other = undefined;
    var s2: [1]rt.Other = undefined;
    var s3: [1]rt.Other = undefined;
    const down = withWlan(&s1, false, false);
    const list = rt.links(&down, &links);
    try expectEqual(@as(usize, 3), list.len);
    try expectEqualStrings("wlan0", list[2].name);
    try expectEqual(rt.IFF_BROADCAST | rt.IFF_MULTICAST, list[2].flags);
    try expectEqual(@as(u8, rt.IF_OPER_DOWN), list[2].operstate);
    const joined = withWlan(&s2, true, true);
    try expectEqual(rt.IFF_UP | rt.IFF_BROADCAST | rt.IFF_MULTICAST | rt.IFF_RUNNING | rt.IFF_LOWER_UP, rt.links(&joined, &links)[2].flags);
    // Up, but no link yet: up and not running.
    const alone = withWlan(&s3, true, false);

    try expectEqual(rt.IFF_UP | rt.IFF_BROADCAST | rt.IFF_MULTICAST, rt.links(&alone, &links)[2].flags);
    // In a dump, after the card.
    var buf: [1024]u8 = undefined;
    const n = dumpAll(.{ .kind = .link, .family = 0 }, down, &buf, 1, 1);
    var it: rt.Messages = .{ .bytes = buf[0..n] };
    var seen: usize = 0;
    while (it.next()) |m| : (seen += 1) {
        if (m.header.type == rt.NLMSG_DONE) break;
        if (seen == 2) try expectEqual(@as(u32, 3), std.mem.readInt(u32, m.body[4..8], .little));
    }
    try expectEqual(@as(usize, 3), seen);
    // Through ioctl.
    var r: [rt.IFREQ]u8 = @splat(0);
    @memcpy(r[0..5], "wlan0");
    try expectEqual(@as(u16, 0), rt.ifreq(rt.SIOCGIFINDEX, &r, &down));
    try expectEqual(@as(u32, 3), std.mem.readInt(u32, r[16..20], .little));
    try expectEqual(@as(u16, 0), rt.ifreq(rt.SIOCGIFHWADDR, &r, &down));
    try expectEqualSlices(u8, &.{ 1, 0, 0x02, 0x4d, 0x79, 0x4f, 0x53, 0x00 }, r[16..24]);
    try expectEqual(@as(u16, rt.E.ADDRNOTAVAIL), rt.ifreq(rt.SIOCGIFADDR, &r, &down));
    // Brought up by SIOCSIFFLAGS, by number or name through route netlink.
    std.mem.writeInt(u16, r[16..18], @intCast(rt.IFF_UP), .little);
    const set = rt.setFlags(&r, &down);
    try expectEqual(@as(u32, 3), set.other.index);
    try expect(set.other.up);
    try expectEqual(rt.SetUp.done, rt.setUp(&down, rt.CARD_INDEX, "", true));
    try expectEqual(@as(u16, rt.E.OPNOTSUPP), rt.setUp(&down, rt.LOOPBACK_INDEX, "", false).err);
    try expectEqual(@as(u16, rt.E.NODEV), rt.setUp(&down, 9, "", true).err);
    @memcpy(r[0..5], "wlan9");
    try expectEqual(@as(u16, rt.E.NODEV), rt.setFlags(&r, &down).err);
    var body: [16]u8 = @splat(0);
    std.mem.writeInt(u32, body[4..8], 3, .little);
    std.mem.writeInt(u32, body[8..12], rt.IFF_UP, .little);
    std.mem.writeInt(u32, body[12..16], rt.IFF_UP, .little);
    var req: [64]u8 = undefined;
    const s = rt.classify(only(request(&req, rt.RTM_NEWLINK, rt.NLM_F_REQUEST | rt.NLM_F_ACK, 1, &body)), false).set_link;
    try expectEqual(@as(u32, 3), s.index);
    try expect(s.up);
    // Anything but up or down is not here.
    std.mem.writeInt(u32, body[12..16], rt.IFF_UP | 0x100, .little);
    try expectEqual(rt.Request.unsupported_change, rt.classify(only(request(&req, rt.RTM_SETLINK, rt.NLM_F_REQUEST, 1, &body)), false));
}

/// A Wi-Fi station beside the card (`wlan0`, number 3), up, with no
/// address yet.
fn wlan(o: *rt.Other) void {
    o.* = .{ .index = 3, .mac = .{ 0x02, 0, 0, 0, 0, 1 }, .up = true, .carrier = true, .name_len = 5 };
    @memcpy(o.name[0..5], "wlan0");
}

fn addrChange(index: u32, local: u32, prefix: u8) rt.AddrChange {
    return .{ .index = index, .local = local, .peer = local, .prefix = prefix, .flags = rt.NLM_F_CREATE | rt.NLM_F_EXCL };
}

test "a second device: its own address, subnet and default route, through route netlink" {
    var others: [1]rt.Other = undefined;
    wlan(&others[0]);
    var cfg = qemu;
    cfg.others = &others;

    // An address on wlan0 (`ip address add 192.168.50.2/24 dev wlan0`):
    // the card keeps its own.
    const add = rt.apply(.{ .new_addr = addrChange(3, ip(192, 168, 50, 2), 24) }, cfg);
    const n = add.ok.other_changed.?;
    try expectEqual(@as(u32, 3), n.index);
    try expectEqual(ip(192, 168, 50, 2), n.address);
    try expectEqual(@as(u8, 24), n.prefix);
    try expectEqual(qemu.address, add.ok.address);
    others[0] = n;
    // A second one on it is EBUSY, as on the card; the same one EEXIST;
    // on an interface that is not there ENODEV.
    try expectEqual(rt.E.BUSY, rt.apply(.{ .new_addr = addrChange(3, ip(192, 168, 50, 3), 24) }, cfg).err);
    try expectEqual(rt.E.EXIST, rt.apply(.{ .new_addr = addrChange(3, ip(192, 168, 50, 2), 24) }, cfg).err);
    try expectEqual(rt.E.NODEV, rt.apply(.{ .new_addr = addrChange(9, ip(192, 168, 50, 2), 24) }, cfg).err);

    // Both addresses told, each on its interface and named by it.
    var as: [rt.MAX_ADDRS]rt.Addr = undefined;
    const al = rt.addrs(cfg, &as);
    try expectEqual(@as(usize, 3), al.len);
    try expectEqual(@as(u32, 3), al[2].index);
    try expectEqualStrings("wlan0", al[2].label);
    try expectEqual(ip(192, 168, 50, 255), al[2].broadcast.?);

    // Its subnet goes over wlan0, the rest over the card; its address is
    // local.
    const near = rt.lookup(cfg, ip(192, 168, 50, 1)).?;
    try expectEqual(@as(u32, 3), near.oif);
    try expectEqual(ip(192, 168, 50, 2), near.prefsrc.?);
    try expect(near.gateway == null);
    const far = rt.lookup(cfg, ip(192, 0, 2, 1)).?;
    try expectEqual(@as(u32, 2), far.oif);
    try expectEqual(qemu.gateway, far.gateway.?);
    try expectEqual(rt.RTN_LOCAL, rt.lookup(cfg, ip(192, 168, 50, 2)).?.type);

    // A default route through the AP with a metric (`ip route add default
    // via 192.168.50.1 dev wlan0 metric 600`): the card's (metric 0)
    // still wins.
    const gw: rt.RouteChange = .{ .dst = 0, .dst_len = 0, .gateway = ip(192, 168, 50, 1), .oif = 3, .metric = 600, .table = rt.RT_TABLE_MAIN, .kind = rt.RTN_UNICAST, .flags = rt.NLM_F_CREATE | rt.NLM_F_EXCL };
    others[0] = rt.apply(.{ .new_route = gw }, cfg).ok.other_changed.?;
    try expectEqual(@as(u32, 600), others[0].metric);
    try expectEqual(@as(u32, 2), rt.lookup(cfg, ip(192, 0, 2, 1)).?.oif);
    try expectEqual(rt.E.EXIST, rt.apply(.{ .new_route = gw }, cfg).err);
    // A gateway not on its subnet is ENETUNREACH.
    var off = gw;
    off.gateway = ip(10, 9, 9, 9);
    try expectEqual(rt.E.NETUNREACH, rt.apply(.{ .new_route = off }, cfg).err);

    // The routes: the card's default, then wlan0's with its metric; the
    // subnets; the local ones; the loopback's.
    var rs: [rt.MAX_ROUTES]rt.Route = undefined;
    const rl = rt.routes(cfg, &rs);
    try expectEqual(@as(usize, 8), rl.len);
    try expectEqual(@as(u32, 2), rl[0].oif);
    try expectEqual(@as(u32, 3), rl[1].oif);
    try expectEqual(@as(u32, 600), rl[1].priority);
    try expectEqual(@as(u32, 3), rl[3].oif);
    try expectEqual(@as(u8, 24), rl[3].dst_len);
    try expectEqual(rt.RTN_LOCAL, rl[5].type);
    try expectEqual(@as(u32, 3), rl[5].oif);
    // Its metric told as RTA_PRIORITY.
    var wb: [512]u8 = undefined;
    var w: rt.Writer = .{ .buf = &wb };
    try expect(rt.writeRoute(&w, rl[1], 0, 1, 0));
    try expect(std.mem.indexOf(u8, wb[0..w.len], &.{ 8, 0, rt.RTA_PRIORITY, 0, 88, 2, 0, 0 }) != null);

    // With the card's default route gone, the rest goes over wlan0.
    var no_card_gw = cfg;
    no_card_gw.gateway = 0;
    const via = rt.lookup(no_card_gw, ip(192, 0, 2, 1)).?;
    try expectEqual(@as(u32, 3), via.oif);
    try expectEqual(ip(192, 168, 50, 1), via.gateway.?);
    try expectEqual(ip(192, 168, 50, 2), via.prefsrc.?);

    // The change told: wlan0's address, its subnet and local routes and
    // its default one; nothing of the card's.
    var before_others: [1]rt.Other = undefined;
    wlan(&before_others[0]);
    var before = cfg;
    before.others = &before_others;
    var buf: [rt.TOLD_BYTES]u8 = undefined;
    var list: [rt.TOLD_MAX]rt.Told = undefined;
    const told = rt.changes(before, cfg, &buf, &list);
    try expectEqual(@as(usize, 1 + 3), told.len);
    try expectEqual(rt.RTM_NEWADDR, toldKind(told[0]));
    try expectEqual(@as(i32, 3), std.mem.readInt(i32, told[0].bytes[20..24], .little));
    for (told[1..]) |t| try expectEqual(rt.RTM_NEWROUTE, toldKind(t));

    // Its default route taken away by its gateway, then its address:
    // its routes go with it.
    const del_gw: rt.RouteChange = .{ .dst = 0, .dst_len = 0, .gateway = ip(192, 168, 50, 1), .oif = 3, .table = rt.RT_TABLE_MAIN, .kind = rt.RTN_UNICAST, .flags = 0 };
    const no_gw = rt.apply(.{ .del_route = del_gw }, cfg).ok.other_changed.?;
    try expectEqual(@as(u32, 0), no_gw.gateway);
    try expectEqual(qemu.gateway, rt.apply(.{ .del_route = del_gw }, cfg).ok.gateway);
    const gone = rt.apply(.{ .del_addr = addrChange(3, ip(192, 168, 50, 2), 24) }, cfg).ok.other_changed.?;
    try expectEqual(@as(u32, 0), gone.address);
    try expectEqual(@as(u32, 0), gone.gateway);
    try expectEqual(rt.E.ADDRNOTAVAIL, rt.apply(.{ .del_addr = addrChange(3, ip(192, 168, 50, 9), 24) }, cfg).err);
    others[0] = gone;
    try expectEqual(@as(u32, 2), rt.lookup(cfg, ip(192, 168, 50, 1)).?.oif);
}

test "a second device: the card's routes and changes told as before when it has no address" {
    var others: [1]rt.Other = undefined;
    wlan(&others[0]);
    var cfg = qemu;
    cfg.others = &others;
    var a: [rt.MAX_ROUTES]rt.Route = undefined;
    var b: [rt.MAX_ROUTES]rt.Route = undefined;
    const with = rt.routes(cfg, &a);
    const without = rt.routes(qemu, &b);
    try expectEqual(without.len, with.len);
    for (with, without) |x, y| try expect(std.meta.eql(x, y));
}

test "a second device's address from DHCP: its lifetime the lease's, its default route DHCP's, until set by hand" {
    var others: [1]rt.Other = undefined;
    wlan(&others[0]);
    others[0].address = ip(192, 168, 50, 2);
    others[0].prefix = 24;
    others[0].gateway = ip(192, 168, 50, 1);
    others[0].metric = 600;
    others[0].lease_left = 3000;
    var cfg = qemu;
    cfg.others = &others;

    var as: [rt.MAX_ADDRS]rt.Addr = undefined;
    const al = rt.addrs(cfg, &as);
    try expectEqual(@as(u32, 3000), al[2].valid);
    var rs: [rt.MAX_ROUTES]rt.Route = undefined;
    const rl = rt.routes(cfg, &rs);
    try expectEqual(@as(u32, 3), rl[1].oif);
    try expectEqual(rt.RTPROT_DHCP, rl[1].protocol);
    try expectEqual(rt.RTPROT_BOOT, rl[0].protocol); // (the card's, set by hand)

    // Another address in its place (`ip address replace`): set by hand,
    // for ever; taken away, its lease too.
    var replace = addrChange(3, ip(192, 168, 50, 3), 24);
    replace.flags |= rt.NLM_F_REPLACE;
    const n = rt.apply(.{ .new_addr = replace }, cfg).ok.other_changed.?;
    try expect(n.lease_left == null);
    const gone = rt.apply(.{ .del_addr = addrChange(3, ip(192, 168, 50, 2), 24) }, cfg).ok.other_changed.?;
    try expect(gone.lease_left == null and gone.address == 0);
}
