//! TCP segments as they come off the wire (`src/kernel/net/tcp.zig`'s
//! `parse`, and the frames around them, `packet.zig`): segments as other
//! systems write them, impossible option lengths, every single bit of a
//! segment damaged, and a seeded loop of damaged recorded segments thrown
//! at connections in every state, which must never read out of bounds or
//! panic (the test build checks every index and every overflow).

const std = @import("std");
const net = @import("net_packet");
const tcp = net.tcp;
const Connection = tcp.Connection;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

/// The peer, and us.
const PEER: tcp.Endpoint = .{ .addr = net.ip(192, 0, 2, 1), .port = 40000 };
const US: tcp.Endpoint = .{ .addr = net.ip(192, 168, 0, 1), .port = 8080 };

/// A segment from the peer to us, written byte by byte: `opts` as they
/// are (a multiple of four bytes), then `payload`; the checksum made.
fn segment(buf: []u8, opts: []const u8, flags: u8, seq: u32, ack: u32, win: u16, payload: []const u8) []u8 {
    const hl = 20 + opts.len;
    std.debug.assert(hl % 4 == 0);
    std.mem.writeInt(u16, buf[0..2], PEER.port, .big);
    std.mem.writeInt(u16, buf[2..4], US.port, .big);
    std.mem.writeInt(u32, buf[4..8], seq, .big);
    std.mem.writeInt(u32, buf[8..12], ack, .big);
    buf[12] = @intCast((hl / 4) << 4);
    buf[13] = flags;
    std.mem.writeInt(u16, buf[14..16], win, .big);
    @memset(buf[16..20], 0);
    @memcpy(buf[20..hl], opts);
    @memcpy(buf[hl..][0..payload.len], payload);
    const s = buf[0 .. hl + payload.len];
    fix(s);
    return s;
}

fn fix(s: []u8) void {
    s[16] = 0;
    s[17] = 0;
    std.mem.writeInt(u16, s[16..18], net.checksum(s, net.pseudoSum(PEER.addr, US.addr, net.PROTO_TCP, @intCast(s.len))), .big);
}

const SYN = 0x02;
const ACK = 0x10;
const FIN = 0x01;
const RST = 0x04;
const PSH = 0x08;

/// SYNs as systems write them (their options' order and padding, as
/// seen on the wire): Linux; Windows (no timestamps); macOS and the BSDs
/// (timestamps, then SACK-permitted, padded with an end-of-options);
/// an old stack with an MSS alone.
const Syn = struct { name: []const u8, opts: []const u8, mss: u16, wscale: ?u8, sack: bool, ts: bool };
const syns = [_]Syn{
    .{ .name = "Linux", .opts = &.{ 2, 4, 0x05, 0xb4, 4, 2, 8, 10, 0, 0, 0x30, 0x39, 0, 0, 0, 0, 1, 3, 3, 7 }, .mss = 1460, .wscale = 7, .sack = true, .ts = true },
    .{ .name = "Windows", .opts = &.{ 2, 4, 0x05, 0xb4, 1, 3, 3, 8, 1, 1, 4, 2 }, .mss = 1460, .wscale = 8, .sack = true, .ts = false },
    .{ .name = "BSD", .opts = &.{ 2, 4, 0x05, 0xb4, 1, 3, 3, 6, 1, 1, 8, 10, 0, 0, 0x30, 0x39, 0, 0, 0, 0, 4, 2, 0, 0 }, .mss = 1460, .wscale = 6, .sack = true, .ts = true },
    .{ .name = "old", .opts = &.{ 2, 4, 0x02, 0x18 }, .mss = 536, .wscale = null, .sack = false, .ts = false },
};

test "SYNs as Linux, Windows and the BSDs write them are read, and their options agreed" {
    var buf: [128]u8 = undefined;
    var rx: [65536]u8 = undefined;
    var tx: [65536]u8 = undefined;
    var out: [1600]u8 = undefined;
    for (syns) |syn| {
        const bytes = segment(&buf, syn.opts, SYN, 1000, 0, 64240, &.{});
        const s = tcp.parse(bytes, PEER.addr, US.addr) orelse return error.NotRead;
        try expect(s.flags.syn and !s.flags.ack);
        try expectEqual(@as(?u16, syn.mss), s.mss);
        try expectEqual(syn.wscale, s.wscale);
        try expectEqual(syn.sack, s.sack_permitted);
        try expectEqual(syn.ts, s.ts != null);
        if (s.ts) |t| try expect(t.val == 12345 and t.ecr == 0);
        // A listener answers with what was offered, and no more.
        var c = Connection.init(&rx, &tx);
        c.accept(0, US, PEER, s, 77);
        const len = c.transmit(0, &out).?;
        const a = tcp.parse(out[0..len], US.addr, PEER.addr).?;
        try expect(a.flags.syn and a.flags.ack and a.ack == 1001);
        try expectEqual(syn.sack, a.sack_permitted);
        try expectEqual(syn.ts, a.ts != null);
        try expectEqual(syn.wscale != null, a.wscale != null);
        try expectEqual(@min(syn.mss, tcp.DEFAULT_MSS) - @as(u16, if (syn.ts) 12 else 0), c.mss);
    }
}

test "impossible option lengths are refused; unknown options skipped; the end of the options ends them" {
    var buf: [128]u8 = undefined;
    const Case = struct { opts: []const u8, read: bool, mss: ?u16 = null };
    const five_blocks: [40]u8 = blk: {
        var b: [40]u8 = @splat(0);
        b[0] = 5;
        b[1] = 42;
        break :blk b;
    };
    const cases = [_]Case{
        .{ .opts = &.{ 2, 4, 1, 0 }, .read = true, .mss = 256 }, // as it should be
        .{ .opts = &.{ 5, 0, 0, 0 }, .read = false }, // a length of nothing
        .{ .opts = &.{ 2, 1, 0, 0 }, .read = false }, // shorter than its own two bytes
        .{ .opts = &.{ 2, 3, 1, 0 }, .read = false }, // an MSS of three bytes
        .{ .opts = &.{ 2, 5, 1, 0, 0, 0, 0, 0 }, .read = false }, // ...or five
        .{ .opts = &.{ 3, 4, 7, 0 }, .read = false }, // a window scale of four
        .{ .opts = &.{ 4, 3, 0, 0 }, .read = false }, // SACK-permitted of three
        .{ .opts = &.{ 5, 6, 0, 0, 0, 0, 0, 0 }, .read = false }, // SACK, not 2 + 8n
        .{ .opts = &.{ 8, 8, 0, 0, 0, 0, 0, 0 }, .read = false }, // timestamps of eight
        .{ .opts = &.{ 1, 1, 2, 8, 1, 0, 0, 0 }, .read = false }, // runs past the header
        .{ .opts = &.{ 1, 1, 1, 2 }, .read = false }, // a kind with no length byte
        .{ .opts = &.{ 30, 4, 9, 9, 2, 4, 1, 0 }, .read = true, .mss = 256 }, // unknown: skipped
        .{ .opts = &.{ 0, 0, 0, 0, 2, 4, 1, 0 }, .read = true, .mss = null }, // after the end: not read
        .{ .opts = &.{ 1, 1, 1, 1, 1, 1, 1, 1 }, .read = true, .mss = null }, // padding alone
        // Five SACK blocks: more than a header can hold.
        .{ .opts = &five_blocks, .read = false },
    };
    for (cases) |c| {
        const bytes = segment(&buf, c.opts, SYN, 1, 0, 100, &.{});
        const s = tcp.parse(bytes, PEER.addr, US.addr);
        try expectEqual(c.read, s != null);
        if (s) |seg| try expectEqual(c.mss, seg.mss);
    }
    // Four SACK blocks fit (34 bytes and two of padding), and are read.
    var four: [36]u8 = @splat(1);
    four[0] = 5;
    four[1] = 34;
    for (0..8) |i| std.mem.writeInt(u32, four[2 + 4 * i ..][0..4], @intCast(100 * (i + 1)), .big);
    const s = tcp.parse(segment(&buf, &four, ACK, 1, 1, 100, &.{}), PEER.addr, US.addr).?;
    try expectEqual(@as(u8, 4), s.sack_count);
    try expect(s.sack[3].left == 700 and s.sack[3].right == 800);
    // A header length shorter than a header, or past the segment.
    for ([_]u8{ 0x00, 0x40, 0xf0 }) |offset| {
        var b = buf;
        const seg = segment(&b, &.{}, ACK, 1, 1, 100, "data");
        seg[12] = offset;
        fix(seg);
        try expect(tcp.parse(seg, PEER.addr, US.addr) == null);
    }
}

test "a segment with any single bit damaged is refused by its checksum; so is an IPv4 header" {
    var buf: [128]u8 = undefined;
    const data = "every bit of this is checked";
    const seg = segment(&buf, &.{ 1, 1, 8, 10, 0, 0, 1, 0, 0, 0, 2, 0 }, ACK | PSH, 0x12345678, 0x9abcdef0, 501, data);
    try expect(tcp.parse(seg, PEER.addr, US.addr) != null);
    for (0..seg.len * 8) |bit| {
        seg[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        try expect(tcp.parse(seg, PEER.addr, US.addr) == null);
        seg[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
    }
    // Nor for another pair of addresses (the pseudo-header).
    try expect(tcp.parse(seg, PEER.addr, net.ip(192, 168, 0, 2)) == null);
    var frame: [net.IP_HEADER + 128]u8 = undefined;
    net.writeIpv4(&frame, PEER.addr, US.addr, net.PROTO_TCP, 7, seg.len);
    @memcpy(frame[net.IP_HEADER..][0..seg.len], seg);
    const ip = frame[0 .. net.IP_HEADER + seg.len];
    try expect(net.parseIpv4(ip) != null);
    for (0..net.IP_HEADER * 8) |bit| {
        ip[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        try expect(net.parseIpv4(ip) == null);
        ip[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
    }
}

/// Segments as they came on a real exchange, to be damaged: SYNs of each
/// kind, an acknowledgment with timestamps and three SACK blocks, data,
/// a FIN, resets.
fn recorded(buf: *[12][160]u8, lens: *[12]usize) usize {
    var n: usize = 0;
    for (syns) |syn| {
        lens[n] = segment(&buf[n], syn.opts, SYN, 1000, 0, 64240, &.{}).len;
        n += 1;
    }
    const sack_ts = [_]u8{ 1, 1, 8, 10, 0, 0, 0x30, 0x40, 0, 0, 0, 9, 1, 1, 5, 26 } ++ [_]u8{ 0, 0, 0x0b, 0xb9, 0, 0, 0x0f, 0xa1, 0, 0, 0x13, 0x89, 0, 0, 0x17, 0x71, 0, 0, 0x1b, 0x59, 0, 0, 0x1f, 0x41 };
    lens[n] = segment(&buf[n], &sack_ts, ACK, 1001, 78, 501, &.{}).len;
    n += 1;
    lens[n] = segment(&buf[n], &.{ 1, 1, 8, 10, 0, 0, 0x30, 0x41, 0, 0, 0, 9 }, ACK | PSH, 1001, 78, 501, "GET / HTTP/1.1\r\nHost: x\r\n\r\n").len;
    n += 1;
    lens[n] = segment(&buf[n], &.{}, ACK | FIN, 1001, 78, 501, &.{}).len;
    n += 1;
    lens[n] = segment(&buf[n], &.{}, RST, 1001, 0, 0, &.{}).len;
    n += 1;
    lens[n] = segment(&buf[n], &.{}, RST | ACK, 1001, 78, 0, &.{}).len;
    n += 1;
    lens[n] = segment(&buf[n], &.{ 2, 4, 0x05, 0xb4, 4, 2, 8, 10, 0, 0, 0x30, 0x39, 0, 0, 0, 7, 1, 3, 3, 7 }, SYN | ACK, 1000, 78, 65160, &.{}).len;
    n += 1;
    return n;
}

/// What must hold of a connection whatever came: its buffers within
/// their sizes, its numbers in order, what it sends readable.
fn checkConn(c: *Connection, now: u64, out: *[1600]u8) !void {
    for (0..64) |_| {
        const len = c.transmit(now, out) orelse break;
        const s = tcp.parse(out[0..len], c.local.addr, c.remote.addr) orelse return error.WroteWhatCannotBeRead;
        try expect(s.payload.len <= @max(c.mss, 1));
    }
    try expect(c.rx.len <= c.rx.buf.len and c.tx.len <= c.tx.buf.len);
    try expect(@as(i32, @bitCast(c.snd_nxt -% c.snd_una)) >= 0);
    try expect(@as(i32, @bitCast(c.snd_max -% c.snd_nxt)) >= 0);
    try expect(c.pipe() <= 2 * (c.tx.buf.len + 2));
}

test "recorded segments damaged at random, 200 000 times: refused or handled at every state, never out of bounds" {
    var prng = std.Random.DefaultPrng.init(0x7769_7265);
    const random = prng.random();
    var rec: [12][160]u8 = undefined;
    var rec_len: [12]usize = undefined;
    const count = recorded(&rec, &rec_len);
    // A connection at each of its first states, with small buffers: one
    // listening (made anew by each SYN), one that sent its SYN, one open
    // with data both ways.
    var rx: [3][4096]u8 = undefined;
    var tx: [3][4096]u8 = undefined;
    var out: [1600]u8 = undefined;
    var frame: [net.ETH_HEADER + net.IP_HEADER + 200]u8 = undefined;
    var now: u64 = 0;
    var parsed: usize = 0;
    var damaged_refused: usize = 0;
    var conns: [3]Connection = undefined;
    for (0..200_000) |round| {
        if (round % 500 == 0) {
            for (&conns, 0..) |*c, i| c.* = Connection.init(&rx[i], &tx[i]);
            conns[1].connect(now, US, PEER, 77);
            _ = conns[1].transmit(now, &out);
            // The open one: a SYN taken, our SYN+ACK sent and answered.
            conns[2].accept(now, US, PEER, tcp.parse(rec[0][0..rec_len[0]], PEER.addr, US.addr).?, 77);
            _ = conns[2].transmit(now, &out);
            conns[2].receive(now, tcp.parse(segment(&out, &.{ 1, 1, 8, 10, 0, 0, 0x30, 0x40, 0, 0, 0, 0 }, ACK, 1001, 78, 501, &.{}), PEER.addr, US.addr).?);
            try expectEqual(tcp.State.established, conns[2].state);
            var answer: [600]u8 = @splat(0x41);
            _ = conns[2].send(&answer);
            try checkConn(&conns[2], now, &out);
        }
        now += random.uintLessThan(u64, 50);
        const k = random.uintLessThan(usize, count);
        var buf: [200]u8 = undefined;
        var len = rec_len[k];
        @memcpy(buf[0..len], rec[k][0..len]);
        // One to four kinds of damage.
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            switch (random.uintLessThan(u8, 6)) {
                0 => if (len != 0) {
                    buf[random.uintLessThan(usize, len)] ^= @as(u8, 1) << random.int(u3);
                },
                1 => if (len != 0) {
                    buf[random.uintLessThan(usize, len)] = random.int(u8);
                },
                2 => buf[12] = (buf[12] & 0x0f) | (@as(u8, random.int(u4)) << 4), // the header's length (kept in the buffer if cut)
                3 => if (len > 21) {
                    buf[random.intRangeLessThan(usize, 20, len)] = random.uintLessThan(u8, 48); // an option's kind or length
                },
                4 => len = random.uintLessThan(usize, len + 1), // cut short
                else => {
                    const more = random.uintLessThan(usize, buf.len - len + 1);
                    random.bytes(buf[len..][0..more]);
                    len += more;
                },
            }
        }
        const fixed = random.uintLessThan(u8, 4) != 0;
        if (fixed and len >= 18) fix(buf[0..len]);
        const seg = tcp.parse(buf[0..len], PEER.addr, US.addr) orelse {
            damaged_refused += 1;
            continue;
        };
        parsed += 1;
        try expect(seg.payload.len <= len and seg.sack_count <= tcp.MAX_SACK_BLOCKS);
        try expect(@intFromPtr(seg.payload.ptr) >= @intFromPtr(&buf) and @intFromPtr(seg.payload.ptr) + seg.payload.len <= @intFromPtr(&buf) + len);
        // At a listener: a SYN makes a connection.
        if (seg.flags.syn and !seg.flags.ack and !seg.flags.rst) {
            conns[0] = Connection.init(&rx[0], &tx[0]);
            conns[0].accept(now, US, PEER, seg, random.int(u32));
            try checkConn(&conns[0], now, &out);
        } else {
            var reset: [64]u8 = undefined;
            if (tcp.writeReset(&reset, seg, PEER.addr, US.addr)) |n| try expect(tcp.parse(reset[0..n], US.addr, PEER.addr) != null);
        }
        // At the one that sent its SYN, and the open one.
        for (conns[1..]) |*c| {
            c.receive(now, seg);
            try checkConn(c, now, &out);
            if (c.state == .established and random.uintLessThan(u8, 8) == 0) _ = c.recv(out[0..random.uintLessThan(usize, 1600)]);
        }
        // The same bytes in a frame, through every parser on the way up.
        if (len <= 200) {
            net.writeEthernet(&frame, .{ 1, 2, 3, 4, 5, 6 }, .{ 7, 8, 9, 10, 11, 12 }, net.ETHERTYPE_IPV4);
            net.writeIpv4(frame[net.ETH_HEADER..], PEER.addr, US.addr, net.PROTO_TCP, @truncate(round), len);
            @memcpy(frame[net.ETH_HEADER + net.IP_HEADER ..][0..len], buf[0..len]);
            const whole = net.ETH_HEADER + net.IP_HEADER + len;
            if (random.boolean()) frame[random.uintLessThan(usize, net.ETH_HEADER + net.IP_HEADER)] = random.int(u8);
            const cut = if (random.uintLessThan(u8, 8) == 0) random.uintLessThan(usize, whole + 1) else whole;
            if (net.parseEthernet(frame[0..cut])) |e| {
                if (net.parseIpv4(e.payload)) |p| {
                    try expect(p.payload.len <= e.payload.len);
                    if (tcp.parse(p.payload, p.src, p.dst)) |s2| try expect(s2.payload.len <= p.payload.len);
                }
            }
        }
    }
    // Both ways taken many times: most damage refused, much read anyway.
    try expect(parsed > 50_000 and damaged_refused > 50_000);
}
