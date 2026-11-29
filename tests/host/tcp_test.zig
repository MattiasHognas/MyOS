//! Host tests for TCP (`src/kernel/net/tcp.zig`): segments written and
//! read, exchanges checked step by step, two connections talking over a
//! wire that loses, reorders and repeats segments, and random segments
//! thrown at a connection.

const std = @import("std");
const net = @import("net_packet");
const tcp = net.tcp;
const Connection = tcp.Connection;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

const A: tcp.Endpoint = .{ .addr = net.ip(10, 0, 2, 15), .port = 40000 };
const B: tcp.Endpoint = .{ .addr = net.ip(10, 0, 2, 2), .port = 80 };

/// Short times, so that tests of timeouts are short to read.
const quick: tcp.Config = .{ .rto_initial = 1000, .rto_min = 200, .rto_max = 8000, .syn_retries = 3, .retries = 5, .time_wait = 2000, .keep_idle = 10_000, .keep_interval = 1000, .keep_count = 3 };

test "a segment with every option is read back as written; damage is refused" {
    var buf: [128]u8 = undefined;
    const s: tcp.Segment = .{
        .src_port = 40000,
        .dst_port = 80,
        .seq = 0xFFFF_FFF0,
        .ack = 77,
        .flags = .{ .syn = true, .ack = true },
        .window = 65535,
        .mss = 1460,
        .wscale = 7,
        .ts = .{ .val = 123456, .ecr = 654321 },
        .payload = "hello",
    };
    const len = tcp.write(&buf, s, A.addr, B.addr);
    try expectEqual(@as(usize, 20 + 20 + 5), len);
    const r = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expectEqual(s.seq, r.seq);
    try expectEqual(s.ack, r.ack);
    try expect(r.flags.syn and r.flags.ack and !r.flags.fin and !r.flags.rst);
    try expectEqual(@as(?u16, 1460), r.mss);
    try expectEqual(@as(?u8, 7), r.wscale);
    try expectEqual(@as(u32, 123456), r.ts.?.val);
    try expectEqual(@as(u32, 654321), r.ts.?.ecr);
    try expect(std.mem.eql(u8, r.payload, "hello"));
    try expectEqual(@as(u32, 6), r.seqLen()); // five bytes and the SYN

    try expect(tcp.parse(buf[0..len], A.addr, net.ip(10, 0, 2, 3)) == null); // not for that address
    var bad = buf;
    bad[len - 1] ^= 1;
    try expect(tcp.parse(bad[0..len], A.addr, B.addr) == null); // a byte of data changed
    try expect(tcp.parse(buf[0..19], A.addr, B.addr) == null); // shorter than a header
    // A header length past the segment, and one shorter than a header.
    for ([_]u8{ 0xF0, 0x40 }) |offset| {
        bad = buf;
        bad[12] = offset;
        fixChecksum(bad[0..len]);
        try expect(tcp.parse(bad[0..len], A.addr, B.addr) == null);
    }
    // An option that says it is longer than the header has room for.
    bad = buf;
    bad[21] = 40;
    fixChecksum(bad[0..len]);
    try expect(tcp.parse(bad[0..len], A.addr, B.addr) == null);
}

fn fixChecksum(seg: []u8) void {
    seg[16] = 0;
    seg[17] = 0;
    std.mem.writeInt(u16, seg[16..18], net.checksum(seg, net.pseudoSum(A.addr, B.addr, net.PROTO_TCP, @intCast(seg.len))), .big);
}

test "the reset that answers a segment for no connection" {
    var buf: [64]u8 = undefined;
    // To a SYN: its number acknowledged.
    var len = tcp.writeReset(&buf, .{ .src_port = 40000, .dst_port = 81, .seq = 1000, .flags = .{ .syn = true }, .window = 100 }, A.addr, B.addr).?;
    var r = tcp.parse(buf[0..len], B.addr, A.addr).?;
    try expect(r.flags.rst and r.flags.ack and r.ack == 1001 and r.seq == 0);
    try expect(r.src_port == 81 and r.dst_port == 40000);
    // To a segment with an acknowledgment: from the number it expects.
    len = tcp.writeReset(&buf, .{ .src_port = 40000, .dst_port = 81, .seq = 1000, .ack = 5555, .flags = .{ .ack = true }, .window = 100 }, A.addr, B.addr).?;
    r = tcp.parse(buf[0..len], B.addr, A.addr).?;
    try expect(r.flags.rst and !r.flags.ack and r.seq == 5555);
    // Never to a reset.
    try expect(tcp.writeReset(&buf, .{ .src_port = 1, .dst_port = 2, .seq = 0, .flags = .{ .rst = true }, .window = 0 }, A.addr, B.addr) == null);
}

/// Two connections and the wire between them.
const Net = struct {
    a: *Connection,
    b: *Connection,
    now: u64 = 0,
    /// Out of a hundred segments, how many are lost.
    loss: u8 = 0,
    /// Deliver in a random order, and some segments twice.
    shuffle: bool = false,
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0x7463_7031),
    frames: [256]Frame = undefined,
    count: usize = 0,
    /// Segments put on the wire, lost, and how many carried data again.
    sent: usize = 0,
    lost: usize = 0,

    const Frame = struct { to_b: bool, len: usize, bytes: [1600]u8 };

    /// Everything each side has to say goes on the wire.
    fn flush(self: *Net) void {
        for ([_]bool{ true, false }) |from_a| {
            const from = if (from_a) self.a else self.b;
            while (self.count < self.frames.len) {
                const f = &self.frames[self.count];
                f.len = from.transmit(self.now, &f.bytes) orelse break;
                f.to_b = from_a;
                self.count += 1;
                self.sent += 1;
            }
        }
    }

    /// One segment off the wire, to whom it is for (or nowhere: lost).
    fn deliver(self: *Net) !void {
        const random = self.prng.random();
        const i = if (self.shuffle) random.uintLessThan(usize, self.count) else 0;
        const f = self.frames[i];
        const again = self.shuffle and random.uintLessThan(u8, 20) == 0; // delivered, and left there
        if (!again) {
            std.mem.copyForwards(Frame, self.frames[i .. self.count - 1], self.frames[i + 1 .. self.count]);
            self.count -= 1;
        }
        if (random.uintLessThan(u8, 100) < self.loss) {
            self.lost += 1;
            return;
        }
        const to = if (f.to_b) self.b else self.a;
        const from = if (f.to_b) self.a else self.b;
        // What a connection writes, a connection reads.
        const s = tcp.parse(f.bytes[0..f.len], from.local.addr, to.local.addr) orelse return error.WroteWhatCannotBeRead;
        try expectEqual(to.local.port, s.dst_port);
        to.receive(self.now, s);
    }

    /// Move on: a segment delivered, or time to the next deadline. False
    /// when nothing is on the wire and nothing is waited for.
    fn step(self: *Net) !bool {
        self.flush();
        if (self.count != 0) {
            try self.deliver();
            // A millisecond for each segment: the wire takes time.
            self.now += 1;
            return true;
        }
        var next: ?u64 = self.a.nextDeadline();
        if (self.b.nextDeadline()) |d| next = if (next) |n| @min(n, d) else d;
        self.now = @max(self.now + 1, next orelse return false);
        return true;
    }

    /// Run until both sides say `state_a` and `state_b`, or give up.
    fn until(self: *Net, state_a: tcp.State, state_b: tcp.State) !void {
        for (0..100_000) |_| {
            if (self.a.state == state_a and self.b.state == state_b and self.count == 0) {
                self.flush();
                if (self.count == 0) return;
            }
            if (!try self.step()) break;
        }
        if (self.a.state != state_a or self.b.state != state_b) {
            std.debug.print("a: {t}, b: {t}; wanted {t}, {t}\n", .{ self.a.state, self.b.state, state_a, state_b });
            return error.NeverGotThere;
        }
    }
};

/// A pair of connections with buffers of `size`, `a` opened to `b`, the
/// SYN not yet answered.
fn pair(size: usize, a: *Connection, b: *Connection, bufs: *[4][]u8) !void {
    for (bufs) |*buf| buf.* = try testing.allocator.alloc(u8, size);
    a.* = Connection.init(bufs[0], bufs[1]);
    b.* = Connection.init(bufs[2], bufs[3]);
    a.config = quick;
    b.config = quick;
}

fn free(bufs: *[4][]u8) void {
    for (bufs) |buf| testing.allocator.free(buf);
}

/// Open `a` to `b` over `n`: `b` answers the SYN as a listener would.
fn handshake(n: *Net, iss_a: u32, iss_b: u32) !void {
    n.a.connect(n.now, A, B, iss_a);
    var buf: [128]u8 = undefined;
    const len = n.a.transmit(n.now, &buf).?;
    const syn = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expect(syn.flags.syn and !syn.flags.ack and syn.seq == iss_a);
    n.b.accept(n.now, B, A, syn, iss_b);
    try n.until(.established, .established);
}

test "the handshake: numbers, options and windows agreed" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(256 * 1024, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    a.connect(0, A, B, 1000);
    var buf: [128]u8 = undefined;
    var len = a.transmit(0, &buf).?;
    const syn = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expect(syn.flags.syn and !syn.flags.ack);
    try expectEqual(@as(?u16, 1460), syn.mss);
    try expectEqual(@as(?u8, 3), syn.wscale); // 256 KiB in 16 bits: shifted by three
    try expect(syn.ts != null);
    try expect(a.transmit(0, &buf) == null); // said once, until the timer says again

    b.accept(0, B, A, syn, 5000);
    len = b.transmit(0, &buf).?;
    const synack = tcp.parse(buf[0..len], B.addr, A.addr).?;
    try expect(synack.flags.syn and synack.flags.ack and synack.seq == 5000 and synack.ack == 1001);
    try expectEqual(syn.ts.?.val, synack.ts.?.ecr);
    a.receive(3, synack);
    try expectEqual(tcp.State.established, a.state);
    len = a.transmit(3, &buf).?;
    const ack = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expect(!ack.flags.syn and ack.flags.ack and ack.seq == 1001 and ack.ack == 5001);
    try expectEqual(@as(u16, (256 * 1024) >> 3), ack.window); // scaled from here on
    b.receive(5, ack);
    try expectEqual(tcp.State.established, b.state);
    try expectEqual(@as(u16, 1448), a.mss); // 1460 less the timestamps
    try expectEqual(@as(u32, 65535), a.snd_wnd); // a SYN's window is not scaled: all it can say
    try expectEqual(@as(u32, 256 * 1024), b.snd_wnd);
    try expect(a.have_rtt and a.rto == quick.rto_min); // three milliseconds: the least timeout
    _ = &n;
}

test "a peer without options: no scaling, no timestamps, its MSS" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(256 * 1024, &a, &b, &bufs);
    defer free(&bufs);
    // A SYN as an old or small stack sends it.
    b.accept(0, B, A, .{ .src_port = A.port, .dst_port = B.port, .seq = 9, .flags = .{ .syn = true }, .window = 4000, .mss = 512 }, 100);
    var buf: [128]u8 = undefined;
    const len = b.transmit(0, &buf).?;
    const synack = tcp.parse(buf[0..len], B.addr, A.addr).?;
    try expect(synack.wscale == null and synack.ts == null);
    try expectEqual(@as(u16, 512), b.mss);
    try expect(!b.ts_ok and b.rcv_wscale == 0);
    try expectEqual(@as(u16, 65535), synack.window); // what 16 bits can say
}

/// Send `total` bytes from `a` to `b` and as many back, both programs
/// reading as they go, and check every byte.
fn exchange(n: *Net, total: usize) !void {
    var sent_a: usize = 0;
    var sent_b: usize = 0;
    var got_a: usize = 0;
    var got_b: usize = 0;
    var chunk: [3000]u8 = undefined;
    for (0..2_000_000) |_| {
        if (got_a == total and got_b == total) break;
        // Each side writes what its buffer takes: the byte at position i
        // is a function of i, so the reader can check it.
        inline for (.{ .{ n.a, &sent_a, 7 }, .{ n.b, &sent_b, 13 } }) |side| {
            const want = @min(chunk.len, total - side[1].*);
            for (chunk[0..want], 0..) |*c, i| c.* = @truncate((side[1].* + i) *% side[2]);
            side[1].* += side[0].send(chunk[0..want]);
        }
        inline for (.{ .{ n.a, &got_a, 13 }, .{ n.b, &got_b, 7 } }) |side| {
            const got = side[0].recv(&chunk);
            for (chunk[0..got], 0..) |c, i| try expectEqual(@as(u8, @truncate((side[1].* + i) *% side[2])), c);
            side[1].* += got;
        }
        if (!try n.step()) break;
    }
    try expectEqual(total, got_a);
    try expectEqual(total, got_b);
}

test "a megabyte each way through small buffers arrives whole and in order" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1000, 5000);
    try exchange(&n, 1 << 20);
    try expectEqual(@as(usize, 0), n.lost);
    try expect(a.err == null and b.err == null);
}

test "sequence numbers wrap in the middle of the data" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(16384, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 0xFFFF_F000, 0xFFFF_FFFE);
    try exchange(&n, 200_000);
}

test "a wire that loses, reorders and repeats segments still delivers every byte once" {
    for ([_]u8{ 2, 10, 25 }) |loss| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        try pair(32768, &a, &b, &bufs);
        defer free(&bufs);
        var n: Net = .{ .a = &a, .b = &b };
        try handshake(&n, 77, 99);
        n.loss = loss;
        n.shuffle = true;
        n.prng = std.Random.DefaultPrng.init(loss);
        // Enough tries that a run of losses does not end the connection.
        a.config.retries = 40;
        b.config.retries = 40;
        try exchange(&n, 150_000);
        try expect(n.lost != 0);
        try expect(a.err == null and b.err == null);
        // And closed in order over the same wire.
        a.close();
        b.close();
        try n.until(.closed, .closed);
    }
}

test "closing: one side, then the other; TIME-WAIT runs out" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    try expectEqual(@as(usize, 5), a.send("last!"));
    a.close();
    try expectEqual(@as(usize, 0), a.send("no more")); // closed for writing
    try n.until(.fin_wait_2, .close_wait);
    // What was written before the close came, and then the end.
    var buf: [16]u8 = undefined;
    try expectEqual(@as(usize, 5), b.recv(&buf));
    try expect(std.mem.eql(u8, buf[0..5], "last!") and b.peerClosed() and b.readable() == 0);
    // Half closed: the other side may go on sending.
    try expectEqual(@as(usize, 5), b.send("still"));
    try n.until(.fin_wait_2, .close_wait);
    try expectEqual(@as(usize, 5), a.recv(&buf));
    try expect(std.mem.eql(u8, buf[0..5], "still") and !a.peerClosed());
    b.close();
    try n.until(.time_wait, .closed);
    try expect(a.peerClosed());
    const entered = n.now;
    try n.until(.closed, .closed);
    try expect(n.now >= entered + quick.time_wait - 50 and a.err == null and b.err == null);
}

test "closing: both at once; a FIN sent again is answered from TIME-WAIT" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    a.close();
    b.close();
    try n.until(.time_wait, .time_wait);

    // One side closes; its peer's FIN is acknowledged, the acknowledgment
    // lost: the FIN comes again and is acknowledged again.
    try pairAgain(&a, &b, &bufs);
    n = .{ .a = &a, .b = &b };
    try handshake(&n, 10, 20);
    a.close();
    try n.until(.fin_wait_2, .close_wait);
    b.close();
    var seg: [128]u8 = undefined;
    const fin_len = b.transmit(n.now, &seg).?;
    const fin = tcp.parse(seg[0..fin_len], B.addr, A.addr).?;
    try expect(fin.flags.fin);
    a.receive(n.now, fin);
    try expectEqual(tcp.State.time_wait, a.state);
    var out: [128]u8 = undefined;
    _ = a.transmit(n.now, &out).?; // the acknowledgment, which is lost
    // The timer sends the FIN again.
    n.now = b.nextDeadline().?;
    const again_len = b.transmit(n.now, &seg).?;
    const again = tcp.parse(seg[0..again_len], B.addr, A.addr).?;
    try expect(again.flags.fin and again.seq == fin.seq);
    a.receive(n.now, again);
    const ack_len = a.transmit(n.now, &out).?;
    b.receive(n.now, tcp.parse(out[0..ack_len], A.addr, B.addr).?);
    try expectEqual(tcp.State.closed, b.state);
    try expect(a.time_wait_deadline.? == n.now + quick.time_wait); // and the wait began again
}

fn pairAgain(a: *Connection, b: *Connection, bufs: *[4][]u8) !void {
    a.* = Connection.init(bufs[0], bufs[1]);
    b.* = Connection.init(bufs[2], bufs[3]);
    a.config = quick;
    b.config = quick;
}

test "a SYN nobody answers is sent again, twice as long apart each time, then given up" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    a.connect(0, A, B, 1000);
    var buf: [128]u8 = undefined;
    var now: u64 = 0;
    var times: [8]u64 = undefined;
    var count: usize = 0;
    while (a.state != .closed) {
        if (a.transmit(now, &buf)) |len| {
            const s = tcp.parse(buf[0..len], A.addr, B.addr).?;
            try expect(s.flags.syn and s.seq == 1000);
            times[count] = now;
            count += 1;
        } else now = a.nextDeadline() orelse break;
    }
    // The first, then after 1, 2 and 4 seconds; given up 8 seconds later.
    try expectEqual(@as(usize, 4), count);
    try expect(std.mem.eql(u64, times[0..4], &.{ 0, 1000, 3000, 7000 }));
    try expectEqual(@as(?tcp.Error, .timed_out), a.err);
    try expectEqual(@as(u64, 15000), now);
}

test "a connection refused; a reset; a reset that is only near is asked about" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    // Nobody listens: the SYN is answered with a reset.
    a.connect(0, A, B, 1000);
    var buf: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    var len = a.transmit(0, &buf).?;
    len = tcp.writeReset(&out, tcp.parse(buf[0..len], A.addr, B.addr).?, A.addr, B.addr).?;
    a.receive(1, tcp.parse(out[0..len], B.addr, A.addr).?);
    try expect(a.state == .closed and a.err == .refused);

    // Open, then one side aborts.
    try pairAgain(&a, &b, &bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    _ = a.send("queued and dropped");
    a.abort();
    try n.until(.closed, .closed);
    try expect(b.err == .reset and a.err == null);

    // A reset whose number is in the window but not the next expected
    // could be a guess by someone off the path (RFC 5961): not obeyed.
    try pairAgain(&a, &b, &bufs);
    n = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    b.receive(n.now, .{ .src_port = A.port, .dst_port = B.port, .seq = b.rcv_nxt +% 100, .flags = .{ .rst = true }, .window = 0 });
    try expect(b.state == .established and b.err == null);
    len = b.transmit(n.now, &out).?; // "this is where I am"
    const challenge = tcp.parse(out[0..len], B.addr, A.addr).?;
    try expect(challenge.flags.ack and !challenge.flags.rst and challenge.ack == b.rcv_nxt);
    // The exact number is obeyed.
    b.receive(n.now, .{ .src_port = A.port, .dst_port = B.port, .seq = b.rcv_nxt, .flags = .{ .rst = true }, .window = 0 });
    try expect(b.state == .closed and b.err == .reset);
}

test "a lost segment is sent again after three repeated acknowledgments, without waiting for the timer" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(65536, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    var data: [20_000]u8 = undefined;
    for (&data, 0..) |*d, i| d.* = @truncate(i *% 31);
    try expectEqual(data.len, a.send(&data));
    // The first segment is lost; the rest arrive.
    n.flush();
    try expect(n.count >= 5);
    const lost_seq = tcp.parse(n.frames[0].bytes[0..n.frames[0].len], A.addr, B.addr).?.seq;
    std.mem.copyForwards(Net.Frame, n.frames[0 .. n.count - 1], n.frames[1..n.count]);
    n.count -= 1;
    const before = n.now;
    const cwnd_before = a.cwnd;
    var got: [20_000]u8 = undefined;
    var have: usize = 0;
    var resent_at: ?u64 = null;
    for (0..10_000) |_| {
        have += b.recv(got[have..]);
        if (have == data.len) break;
        n.flush();
        for (n.frames[0..n.count]) |f| {
            if (!f.to_b) continue;
            if (tcp.parse(f.bytes[0..f.len], A.addr, B.addr).?.seq == lost_seq and resent_at == null) resent_at = n.now;
        }
        if (!try n.step()) break;
    }
    try expect(std.mem.eql(u8, &data, &got));
    // Sent again long before the timer would have (200 ms at the least).
    try expect(resent_at.? - before < 50);
    try expect(a.cwnd < cwnd_before + 20_000 and a.ssthresh != 0xFFFF_FFFF); // and the window was cut
}

test "a reader that stops: the window closes, is probed, opens again" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(4096, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    var data: [12_000]u8 = undefined;
    for (&data, 0..) |*d, i| d.* = @truncate(i *% 17);
    var sent: usize = a.send(&data);
    // Nobody reads: what fits the receiver's buffer goes, then nothing.
    for (0..2000) |_| {
        sent += a.send(data[sent..]);
        if (b.readable() == 4096 and a.snd_wnd == 0) break;
        _ = try n.step();
    }
    try expectEqual(@as(usize, 4096), b.readable());
    try expectEqual(@as(u32, 0), a.snd_wnd);
    // Probed for a long time: the connection stays (more than `retries`
    // timeouts), and no byte gets past the closed window.
    const start = n.now;
    while (n.now < start + 200_000) {
        if (!try n.step()) break; // nothing more will happen: the checks below say what did
    }
    try expect(a.state == .established and a.err == null);
    try expectEqual(@as(usize, 4096), b.readable());
    // The reader comes back: everything arrives.
    var got: [12_000]u8 = undefined;
    var have: usize = 0;
    const resumed = n.now;
    for (0..100_000) |_| {
        sent += a.send(data[sent..]);
        have += b.recv(got[have..]);
        if (have == data.len) break;
        _ = try n.step();
    }
    try expect(std.mem.eql(u8, &data, &got));
    try expect(n.now - resumed < 3000); // at once, not at the probes' pace
}

test "a segment with an older timestamp than the last is dropped and answered (PAWS)" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b, .now = 50_000 };
    try handshake(&n, 1, 2);
    _ = a.send("new");
    try n.until(.established, .established);
    try expectEqual(@as(usize, 3), b.readable());
    // In the window, but stamped long ago.
    b.receive(n.now, .{ .src_port = A.port, .dst_port = B.port, .seq = b.rcv_nxt, .ack = b.snd_nxt, .flags = .{ .ack = true }, .window = 1000, .ts = .{ .val = 10, .ecr = 0 }, .payload = "stale" });
    try expectEqual(@as(usize, 3), b.readable());
    var out: [128]u8 = undefined;
    try expect(b.transmit(n.now, &out) != null);
}

test "keepalive: a peer that answers stays; one that is gone is given up" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    a.setKeepalive(n.now, true);
    // Idle for a minute: probes go, answers come, nothing else happens.
    const sent_before = n.sent;
    while (n.now < 60_000) {
        if (!try n.step()) break;
    }
    try expect(a.state == .established and b.state == .established);
    try expect(n.sent - sent_before >= 8 and a.keep_sent <= 1);
    // The peer vanishes: three probes unanswered, then the end.
    n.loss = 100;
    const vanished = n.now;
    try n.until(.closed, .established);
    try expectEqual(@as(?tcp.Error, .timed_out), a.err);
    try expect(n.now - vanished <= quick.keep_idle + 4 * quick.keep_interval + 100);
}

test "random and mutated segments at an open connection: refused or handled, its numbers stay in order" {
    var prng = std.Random.DefaultPrng.init(0x66757a7a);
    const random = prng.random();
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    var raw: [1600]u8 = undefined;
    var now: u64 = 0;
    for (0..300) |round| {
        try pairAgain(&a, &b, &bufs);
        var n: Net = .{ .a = &a, .b = &b, .now = now };
        try handshake(&n, random.int(u32), random.int(u32));
        for (0..400) |_| {
            now = n.now;
            switch (random.uintLessThan(u8, 10)) {
                // A segment near what the connection expects, with random
                // flags, lengths and options.
                0...5 => {
                    const near = random.uintLessThan(u8, 4) != 0;
                    const s: tcp.Segment = .{
                        .src_port = A.port,
                        .dst_port = B.port,
                        .seq = if (near) b.rcv_nxt +% random.uintLessThan(u32, 20000) -% 5000 else random.int(u32),
                        .ack = if (near) b.snd_una +% random.uintLessThan(u32, 4000) -% 1000 else random.int(u32),
                        .flags = @bitCast(random.int(u8)),
                        .window = random.int(u16),
                        .mss = if (random.boolean()) random.int(u16) else null,
                        .wscale = if (random.boolean()) random.uintLessThan(u8, 15) else null,
                        .ts = if (random.boolean()) .{ .val = random.int(u32), .ecr = random.int(u32) } else null,
                        .payload = raw[0..random.uintLessThan(usize, 1400)],
                    };
                    // Through the wire's form, as it would come.
                    const len = tcp.write(&out, s, A.addr, B.addr);
                    b.receive(n.now, tcp.parse(out[0..len], A.addr, B.addr).?);
                },
                // Bytes that are no segment at all, with a right checksum.
                6 => {
                    const len = random.intRangeAtMost(usize, 20, 200);
                    random.bytes(raw[0..len]);
                    fixChecksum(raw[0..len]);
                    if (tcp.parse(raw[0..len], A.addr, B.addr)) |s| b.receive(n.now, s);
                },
                7 => _ = b.send(raw[0..random.uintLessThan(usize, 1600)]),
                8 => _ = b.recv(raw[0..random.uintLessThan(usize, 1600)]),
                else => n.now += random.uintLessThan(u64, 3000),
            }
            if (round % 7 == 0 and random.uintLessThan(u16, 300) == 0) b.close();
            // Whatever it says in answer can be read, and its numbers hold.
            for (0..64) |_| {
                const len = b.transmit(n.now, &out) orelse break;
                const s = tcp.parse(out[0..len], B.addr, A.addr) orelse return error.WroteWhatCannotBeRead;
                try expect(s.payload.len <= b.mss);
            }
            try expect(b.rx.len <= b.rx.buf.len and b.tx.len <= b.tx.buf.len);
            try expect(@as(i32, @bitCast(b.snd_nxt -% b.snd_una)) >= 0);
            try expect(@as(i32, @bitCast(b.snd_max -% b.snd_nxt)) >= 0);
            try expect(b.snd_max -% b.snd_una <= b.tx.buf.len + 2);
            if (b.state == .closed) break;
        }
    }
}

test "the congestion window: ten segments at first, more as they are acknowledged, one after a timeout" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(256 * 1024, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    // The peer's window is told scaled from its first segment after the SYN.
    _ = b.send("x");
    try n.until(.established, .established);
    try expectEqual(@as(u32, 256 * 1024), a.snd_wnd);
    const data = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(data);
    @memset(data, 0x5A);
    try expectEqual(data.len, a.send(data));
    // The peer would take it all; the wire is not to be flooded: ten
    // segments (RFC 6928), then as many more as are acknowledged.
    n.flush();
    try expectEqual(@as(usize, 10), n.count);
    while (n.count != 0) try n.deliver();
    n.flush(); // b acknowledges each one
    while (n.count != 0) try n.deliver();
    n.flush();
    try expectEqual(@as(usize, 20), n.count); // slow start: doubled
    // All of these are lost, and the timer runs out: one segment, no more.
    n.count = 0;
    n.now = a.nextDeadline().?;
    n.flush();
    try expectEqual(@as(usize, 1), n.count);
    try expectEqual(@as(u32, a.mss), a.cwnd);
    // And from there everything still arrives.
    var got: usize = 0;
    var sink: [4096]u8 = undefined;
    for (0..100_000) |_| {
        got += b.recv(&sink);
        if (got == data.len) break;
        if (!try n.step()) break;
    }
    try expectEqual(data.len, got);
}

test "a window that opens with little left to send: sent at once, not at the probes' pace" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(4096, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    // A buffer's worth and a hundred bytes: when the window opens there
    // is one small segment to send, and nothing after it whose arrival
    // would tell the sender that the probe's byte never got in.
    var data: [4096 + 100]u8 = undefined;
    for (&data, 0..) |*d, i| d.* = @truncate(i *% 29);
    var sent: usize = 0;
    for (0..2000) |_| {
        sent += a.send(data[sent..]);
        if (b.readable() == 4096 and a.snd_wnd == 0 and sent == data.len) break;
        _ = try n.step();
    }
    try expectEqual(data.len, sent);
    const start = n.now;
    while (n.now < start + 60_000) {
        if (!try n.step()) break;
    }
    try expectEqual(quick.rto_max, a.rto); // the probes are far apart by now
    // The probe that is due goes out and is answered: the next is far off.
    n.flush();
    while (n.count != 0) {
        try n.deliver();
        n.flush();
    }
    try expect(a.rto_deadline.? > n.now + 5000 and a.snd_wnd == 0);
    var got: [4096 + 100]u8 = undefined;
    var have: usize = 0;
    const resumed = n.now;
    for (0..10_000) |_| {
        have += b.recv(got[have..]);
        if (have == data.len) break;
        if (!try n.step()) break;
    }
    try expect(std.mem.eql(u8, &data, &got));
    try expect(n.now - resumed < 500);
}
