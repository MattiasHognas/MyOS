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
    const len = tcp.write(&buf, &s, A.addr, B.addr);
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
    /// Segments that carried nothing but an acknowledgment (and a
    /// window): from `a`, from `b`.
    pure_acks: [2]usize = .{ 0, 0 },

    const Frame = struct { to_b: bool, len: usize, bytes: [1600]u8 };

    /// Everything each side has to say goes on the wire.
    fn flush(self: *Net) void {
        self.flushFrom(true);
        self.flushFrom(false);
    }

    /// What one side has to say goes on the wire.
    fn flushFrom(self: *Net, from_a: bool) void {
        {
            const from = if (from_a) self.a else self.b;
            while (self.count < self.frames.len) {
                const f = &self.frames[self.count];
                f.len = from.transmit(self.now, &f.bytes) orelse break;
                f.to_b = from_a;
                self.count += 1;
                self.sent += 1;
                const s = tcp.parse(f.bytes[0..f.len], from.local.addr, from.remote.addr).?;
                if (s.payload.len == 0 and !s.flags.syn and !s.flags.fin and !s.flags.rst) self.pure_acks[@intFromBool(!from_a)] += 1;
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
    try handshakeSack(n, iss_a, iss_b, true);
}

/// The same, with SACK or (the SYN's offer taken off) without.
fn handshakeSack(n: *Net, iss_a: u32, iss_b: u32, sack: bool) !void {
    n.a.connect(n.now, A, B, iss_a);
    var buf: [128]u8 = undefined;
    const len = n.a.transmit(n.now, &buf).?;
    var syn = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expect(syn.flags.syn and !syn.flags.ack and syn.seq == iss_a and syn.sack_permitted);
    syn.sack_permitted = sack;
    n.b.accept(n.now, B, A, syn, iss_b);
    try n.until(.established, .established);
    try expect(n.a.sack_ok == sack and n.b.sack_ok == sack);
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
    try expect(syn.sack_permitted); // offered
    try expect(a.transmit(0, &buf) == null); // said once, until the timer says again

    b.accept(0, B, A, syn, 5000);
    len = b.transmit(0, &buf).?;
    const synack = tcp.parse(buf[0..len], B.addr, A.addr).?;
    try expect(synack.flags.syn and synack.flags.ack and synack.seq == 5000 and synack.ack == 1001);
    try expectEqual(syn.ts.?.val, synack.ts.?.ecr);
    try expect(synack.sack_permitted and a.sack_ok == false); // agreed once a has the answer
    a.receive(3, synack);
    try expectEqual(tcp.State.established, a.state);
    len = a.transmit(3, &buf).?;
    const ack = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expect(!ack.flags.syn and ack.flags.ack and ack.seq == 1001 and ack.ack == 5001);
    // Scaled from here on, and in whole segments (181 of 1448 bytes).
    try expectEqual(@as(u16, (181 * 1448) >> 3), ack.window);
    b.receive(5, ack);
    try expectEqual(tcp.State.established, b.state);
    try expectEqual(@as(u16, 1448), a.mss); // 1460 less the timestamps
    try expectEqual(@as(u32, 65535), a.snd_wnd); // a SYN's window is not scaled: all it can say
    try expectEqual(@as(u32, 181 * 1448), b.snd_wnd); // (256 KiB in whole segments)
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
    try expect(!synack.sack_permitted and !b.sack_ok); // not offered: not echoed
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
        // (Idle, with nothing on the wire: done, unless something waits to
        // be read.)
        if (!try n.step() and n.a.readable() == 0 and n.b.readable() == 0) break;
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
    // How many segments the exchange may take, and how long (simulated
    // milliseconds), on average over sixteen runs with seeds of their own
    // (one seed alone says more about that seed than about the protocol).
    // With one seed each: before segments out of order were kept (and
    // with no SACK) it took 1260, 1310 and 1042 segments (loss 2, 10,
    // 25); then 661, 653, 653 with SACK and 669, 706, 680 without; with
    // acknowledgments delayed 598, 550, 553 and 598, 534, 588. Over the
    // sixteen seeds, with SACK, before RFC 6675's recovery: 596, 557, 575
    // segments in 895, 1709, 29744 ms (more than twice NewReno's time at
    // 25 %: a window cut small finds no loss without a timeout); with it
    // 576, 568, 573 in 672, 1350, 13822 ms. Without SACK (NewReno, the
    // same before and after): 598, 579, 598 in 923, 1516, 12782 ms. With
    // D-SACK and the undo of recoveries it shows were not needed: 594,
    // 573, 577 in 759, 1339, 18831 ms (over 64 seeds 593, 565, 573 in
    // 724, 1342, 12778 ms against 579, 558, 571 in 702, 1397, 12075
    // without the undo: a window put back is no gain on a wire that
    // delivers a segment a millisecond whatever is sent, and the time at
    // 25 % swings with a few long runs of timeouts). Avoiding the silly
    // window: with SACK 508, 507, 535 in 590, 1066, 7574 ms (no fraction of
    // a segment sent for what the congestion window grew by); NewReno 593,
    // 583, 599 in 831, 1701, 20530 ms, which is its tail of timeouts
    // again: over 64 seeds 599, 580, 607 in 828, 1780, 28516 ms after and
    // 613, 578, 609 in 924, 1732, 28397 before (with SACK 501, 506, 532 in
    // 580, 1226, 10619 after, 593, 565, 573 in 724, 1342, 12778 before).
    // RACK-TLP (RFC 8985) for what is lost, with SACK: 544, 536, 549 in
    // 587, 843, 8091 ms; over 64 seeds 540, 526, 542 in 583, 1009, 7974
    // (timeouts a run 0, 2.3, 17.5 against 0.5, 5.7, 20.4 before). This
    // wire's reordering is many times its least round trip (which the
    // millisecond clock reads as 0 or 1), where RFC 8985's window (a
    // quarter of that, at least 1 ms here) cannot wait for it: recoveries
    // went from about 13 a run to 31 at 2 % (about 11 segments lost), each
    // undone when D-SACKs show it, which costs the extra segments. With
    // PRR (RFC 6937) in recovery: 540, 524, 538 in 576, 958, 4987 ms; over
    // 64 seeds 541, 524, 536 in 582, 895, 10610.
    const runs = [_]struct { loss: u8, sack: bool, most: usize, ms: u64 }{
        .{ .loss = 2, .sack = true, .most = 560, .ms = 700 },
        .{ .loss = 10, .sack = true, .most = 560, .ms = 1400 },
        .{ .loss = 25, .sack = true, .most = 580, .ms = 14_000 },
        .{ .loss = 2, .sack = false, .most = 650, .ms = 1100 },
        .{ .loss = 10, .sack = false, .most = 650, .ms = 2100 }, // (1908 since a window told again smaller is not taken: 1728 before)
        .{ .loss = 25, .sack = false, .most = 650, .ms = 25_000 },
    };
    const seeds = 16;
    for (runs) |run| {
        var total: usize = 0;
        var took: u64 = 0;
        for (0..seeds) |seed| {
            var a: Connection = undefined;
            var b: Connection = undefined;
            var bufs: [4][]u8 = undefined;
            try pair(32768, &a, &b, &bufs);
            defer free(&bufs);
            var n: Net = .{ .a = &a, .b = &b };
            try handshakeSack(&n, 77, 99, run.sack);
            n.loss = run.loss;
            n.shuffle = true;
            n.prng = std.Random.DefaultPrng.init(run.loss + 1000 * seed);
            // Enough tries that a run of losses does not end the connection.
            a.config.retries = 40;
            b.config.retries = 40;
            const before = n.sent;
            const t0 = n.now;
            try exchange(&n, 150_000);
            total += n.sent - before;
            took += n.now - t0;
            try expect(n.lost != 0);
            try expect(a.err == null and b.err == null);
            // And closed in order over the same wire.
            a.close();
            b.close();
            try n.until(.closed, .closed);
        }
        try expect(total / seeds <= run.most and took / seeds <= run.ms);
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

test "TIME-WAIT: a new SYN of the same ends may end it, an old one may not" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1000, 2000);
    a.close(); // `a` closes first: it sits out TIME-WAIT
    try n.until(.fin_wait_2, .close_wait);
    b.close();
    try n.until(.time_wait, .closed);
    const old = a;
    const syn: tcp.Segment = .{ .src_port = B.port, .dst_port = A.port, .seq = a.rcv_nxt +% 100_000, .flags = .{ .syn = true }, .window = 65535 };
    // With timestamps (as they agreed): a newer one is a new connection,
    // an older one is not, whatever the numbers say; none: the numbers.
    try expect(a.ts_ok);
    var with_ts = syn;
    with_ts.ts = .{ .val = a.ts_recent +% 1, .ecr = 0 };
    try expect(a.takesNewSyn(with_ts));
    with_ts.ts = .{ .val = a.ts_recent -% 1, .ecr = 0 };
    try expect(!a.takesNewSyn(with_ts));
    try expect(a.takesNewSyn(syn));
    var below = syn;
    below.seq = a.rcv_nxt -% 1; // the old SYN, or anything before the old FIN
    try expect(!a.takesNewSyn(below));
    var acked = syn;
    acked.flags.ack = true;
    try expect(!a.takesNewSyn(acked));
    // Only in TIME-WAIT.
    try expect(!b.takesNewSyn(syn));
    a.ts_ok = false;
    try expect(a.takesNewSyn(syn) and !a.takesNewSyn(below));
    a = old;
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
    try fastRetransmit(true);
    try fastRetransmit(false); // NewReno alone
}

fn fastRetransmit(sack: bool) !void {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(65536, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshakeSack(&n, 1, 2, sack);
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
    var delacks_due: usize = 0;
    var recoveries: usize = 0;
    var dsacks: usize = 0;
    var fins_held: usize = 0;
    for (0..300) |round| {
        try pairAgain(&a, &b, &bufs);
        var n: Net = .{ .a = &a, .b = &b, .now = now };
        try handshake(&n, random.int(u32), random.int(u32));
        if (random.boolean()) b.quick_acks = 0; // past the first segments
        for (0..400) |_| {
            now = n.now;
            switch (random.uintLessThan(u8, 12)) {
                // A segment near what the connection expects, with random
                // flags, lengths and options.
                0...5 => {
                    const near = random.uintLessThan(u8, 4) != 0;
                    var s: tcp.Segment = .{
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
                    if (random.uintLessThan(u8, 3) == 0) randomSack(random, &s, b.snd_una);
                    // Through the wire's form, as it would come.
                    const len = tcp.write(&out, &s, A.addr, B.addr);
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
                // Data where the connection is, or beyond, as a peer that
                // lost something would send it next, with SACK blocks of
                // what it says it holds of the connection's own.
                9, 10 => {
                    var s: tcp.Segment = .{
                        .src_port = A.port,
                        .dst_port = B.port,
                        .seq = b.rcv_nxt +% (if (random.boolean()) 0 else random.uintLessThan(u32, 10000)),
                        .ack = b.snd_una,
                        .flags = .{ .ack = true },
                        .window = random.int(u16),
                        .payload = raw[0..random.intRangeAtMost(usize, 1, 1400)],
                    };
                    if (random.boolean()) randomSack(random, &s, b.snd_una);
                    const len = tcp.write(&out, &s, A.addr, B.addr);
                    b.receive(n.now, tcp.parse(out[0..len], A.addr, B.addr).?);
                },
                else => n.now += random.uintLessThan(u64, 3000),
            }
            if (round % 7 == 0 and random.uintLessThan(u16, 300) == 0) b.close();
            // Nagle and the delayed acknowledgments, switched now and then.
            if (random.uintLessThan(u8, 40) == 0) b.setNodelay(random.boolean());
            if (random.uintLessThan(u8, 40) == 0) b.setQuickack(random.boolean());
            if (b.delack_deadline) |d| delacks_due += @intFromBool(d <= n.now);
            dsacks += @intFromBool(b.dsack != null);
            fins_held += @intFromBool(b.fin_seq != null);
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
            try checkRanges(&b);
            try checkScoreboard(&b);
            recoveries += @intFromBool(b.in_recovery and b.sack_ok);
            // An acknowledgment that waits does so for at most 40 ms.
            if (b.delack_deadline) |d| try expect(d > n.now and d <= n.now + b.config.delack);
            // So does a small segment held back, with nothing on the wire: 1 s.
            if (b.sws_deadline) |d| try expect(d > n.now and d <= n.now + 1000);
            if (b.state == .closed) break;
        }
    }
    try expect(delacks_due > 50); // (the timer ran out, many times)
    try expect(recoveries > 50); // (and SACK's recovery was in it, many times)
    try expect(dsacks > 50 and fins_held > 10); // (D-SACK told, and FINs beyond a gap held)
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
    try expectEqual(@as(u32, 181 * 1448), a.snd_wnd); // (256 KiB in whole segments)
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
    // All of these are lost. First the tail loss probe (RFC 8985, 7): the
    // last segment again, the window as it was; then the timer runs out:
    // one segment, no more.
    n.count = 0;
    n.now = a.nextDeadline().?;
    n.flush();
    try expectEqual(@as(usize, 1), n.count);
    try expect(a.tlp_end != null and a.cwnd > a.mss);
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

// ---------------------------------------------------------------------
// Segments out of order kept, and SACK

fn seqBefore(x: u32, y: u32) bool {
    return @as(i32, @bitCast(x -% y)) < 0;
}

/// Up to four SACK blocks near `una`, sensible or not.
fn randomSack(random: std.Random, s: *tcp.Segment, una: u32) void {
    s.sack_count = random.uintLessThan(u8, tcp.MAX_SACK_BLOCKS + 1);
    for (s.sack[0..s.sack_count]) |*blk| {
        const left = if (random.uintLessThan(u8, 8) == 0) random.int(u32) else una +% random.uintLessThan(u32, 12000) -% 2000;
        blk.* = .{ .left = left, .right = left +% random.uintLessThan(u32, 5000) -% 500 };
    }
}

/// What must hold of the ranges a connection keeps, whatever came: those
/// held are in order, apart, after `rcv_nxt` and inside the free part of
/// its receive buffer (none at all without one); those the peer said it
/// holds are in order, apart, after `snd_una` and within the data sent.
fn checkRanges(c: *const Connection) !void {
    const held = c.held.slice();
    try expect(held.len <= c.held.items.len);
    if (c.rx.buf.len == 0) try expectEqual(@as(usize, 0), held.len);
    var prev: ?u32 = null;
    for (held) |r| {
        try expect(seqBefore(c.rcv_nxt, r.left) and seqBefore(r.left, r.right));
        try expect(r.right -% c.rcv_nxt <= (c.rx.buf.len - c.rx.len));
        if (prev) |p| try expect(seqBefore(p, r.left));
        prev = r.right;
    }
    // A FIN that came beyond a gap: nothing passes it.
    if (c.fin_seq) |f| {
        try expect(!c.fin_received and seqBefore(c.rcv_nxt, f));
        for (held) |r| try expect(!seqBefore(f, r.right));
    }
    const sacked = c.sacked.slice();
    try expect(sacked.len <= c.sacked.items.len);
    const data_end = c.snd_una +% @as(u32, @intCast(c.tx.len));
    prev = null;
    for (sacked) |r| {
        try expect(seqBefore(c.snd_una, r.left) and seqBefore(r.left, r.right) and !seqBefore(data_end, r.right));
        if (prev) |p| try expect(seqBefore(p, r.left));
        prev = r.right;
    }
}

/// What must hold of the SACK scoreboard (RFC 6675) and RACK's runs
/// (RFC 8985), whatever came: the runs cover what is out, in order, and
/// nothing else; what is taken to be on the wire is at most twice what is
/// out (a byte counts twice at the most, for a copy sent again that was
/// not lost); recovery waits for a point that was sent; a probe's end was
/// sent.
fn checkScoreboard(c: *const Connection) !void {
    if (c.state == .closed or !c.syn_acked) return;
    const out = c.snd_max -% c.snd_una;
    if (c.sack_ok and out != 0) {
        const runs = c.xmit.slice();
        try expect(runs.len != 0 and runs.len <= tcp.SentRuns.N);
        try expectEqual(c.snd_una, c.xmit.start);
        try expectEqual(c.snd_max, runs[runs.len - 1].end);
        var prev = c.xmit.start;
        for (runs) |r| {
            try expect(seqBefore(prev, r.end));
            prev = r.end;
        }
    }
    const pipe = c.pipe();
    if (c.in_recovery and c.sack_ok) {
        try expect(!seqBefore(c.snd_max, c.recover) and seqBefore(c.snd_una, c.recover));
    }
    if (c.tlp_end) |e| try expect(!seqBefore(c.snd_max, e) and !seqBefore(e, c.snd_una));
    try expect(pipe <= 2 * out);
    // (An unsigned count that went below zero would be far above.)
    try expect(pipe <= 2 * (c.tx.buf.len + 2));
}

/// The bytes of the stream the tests' peer sends: byte `i` is `pattern[i]`.
var pattern: [40_000]u8 = undefined;

fn fillPattern() void {
    for (&pattern, 0..) |*p, i| p.* = @truncate(i *% 7 +% i / 251);
}

/// Give `c` the bytes `from..to` of the stream, as its peer would send
/// them; `start` is the sequence number of the stream's first byte.
fn give(c: *Connection, now: u64, start: u32, from: usize, to: usize) void {
    c.receive(now, .{
        .src_port = c.remote.port,
        .dst_port = c.local.port,
        .seq = start +% @as(u32, @intCast(from)),
        .ack = c.snd_nxt,
        .flags = .{ .ack = true },
        .window = 0xFFFF,
        .payload = pattern[from..to],
    });
}

/// What `c` says now: the last segment it puts on the wire (null: none).
fn answer(c: *Connection, now: u64, out: *[1600]u8) ?tcp.Segment {
    var last: ?tcp.Segment = null;
    for (0..64) |_| {
        const len = c.transmit(now, out) orelse break;
        last = tcp.parse(out[0..len], c.local.addr, c.remote.addr).?;
    }
    return last;
}

/// Read what `c` has and check it is the stream from byte `at` on; how much.
fn readStream(c: *Connection, at: usize) !usize {
    var got: [40_000]u8 = undefined;
    const n = c.recv(&got);
    try expect(std.mem.eql(u8, got[0..n], pattern[at..][0..n]));
    return n;
}

fn expectHeld(c: *const Connection, start: u32, ranges: []const [2]usize) !void {
    const held = c.held.slice();
    try expectEqual(ranges.len, held.len);
    for (held, ranges) |h, r| {
        try expectEqual(start +% @as(u32, @intCast(r[0])), h.left);
        try expectEqual(start +% @as(u32, @intCast(r[1])), h.right);
    }
}

fn expectBlocks(s: tcp.Segment, start: u32, blocks: []const [2]usize) !void {
    try expectEqual(blocks.len, s.sack_count);
    for (s.sack[0..s.sack_count], blocks) |b, r| {
        try expectEqual(start +% @as(u32, @intCast(r[0])), b.left);
        try expectEqual(start +% @as(u32, @intCast(r[1])), b.right);
    }
}

/// `b`, open with `a` over `n`, receive buffers of `size`; the sequence
/// number of the first byte `a` sends.
fn opened(size: usize, a: *Connection, b: *Connection, bufs: *[4][]u8, n: *Net) !u32 {
    fillPattern();
    try pair(size, a, b, bufs);
    n.* = .{ .a = a, .b = b };
    try handshake(n, 0xFFFF_F000, 5000); // so that the numbers wrap on the way
    return b.rcv_nxt;
}

test "the SACK option and SACK-permitted are read back as written; malformed SACK options are refused" {
    var buf: [128]u8 = undefined;
    var s: tcp.Segment = .{ .src_port = 1, .dst_port = 2, .seq = 10, .ack = 20, .flags = .{ .ack = true }, .window = 100, .sack_count = 4 };
    for (&s.sack, 0..) |*b, i| b.* = .{ .left = 0xFFFF_FF00 +% @as(u32, @intCast(i)) * 1000, .right = 0xFFFF_FF00 +% @as(u32, @intCast(i)) * 1000 +% 500 };
    // Without timestamps all four fit.
    var len = tcp.write(&buf, &s, A.addr, B.addr);
    try expectEqual(@as(usize, 20 + 36), len);
    var r = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expectEqual(@as(u8, 4), r.sack_count);
    for (s.sack, r.sack) |x, y| try expect(x.left == y.left and x.right == y.right);
    // With them, three: the header has room for no more.
    s.ts = .{ .val = 1, .ecr = 2 };
    len = tcp.write(&buf, &s, A.addr, B.addr);
    try expectEqual(@as(usize, 20 + 12 + 28), len);
    r = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expectEqual(@as(u8, 3), r.sack_count);
    for (s.sack[0..3], r.sack[0..3]) |x, y| try expect(x.left == y.left and x.right == y.right);
    try expectEqual(@as(u32, 1), r.ts.?.val);
    // A SYN with everything: the longest SYN header.
    const syn: tcp.Segment = .{ .src_port = 1, .dst_port = 2, .seq = 10, .flags = .{ .syn = true }, .window = 100, .mss = 1460, .wscale = 7, .ts = .{ .val = 1, .ecr = 0 }, .sack_permitted = true };
    len = tcp.write(&buf, &syn, A.addr, B.addr);
    try expectEqual(@as(usize, 20 + 24), len);
    r = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expect(r.sack_permitted and r.mss.? == 1460 and r.wscale.? == 7 and r.ts.?.val == 1 and r.sack_count == 0);

    // One block, no timestamps: the option is bytes 22 (kind) and 23
    // (length) after two of padding.
    s = .{ .src_port = 1, .dst_port = 2, .seq = 10, .ack = 20, .flags = .{ .ack = true }, .window = 100, .sack_count = 1 };
    s.sack[0] = .{ .left = 500, .right = 100 }; // reversed: read as it is, judged by the connection
    len = tcp.write(&buf, &s, A.addr, B.addr);
    try expectEqual(@as(usize, 32), len);
    try expectEqual(@as(u8, 5), buf[22]);
    r = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expect(r.sack_count == 1 and r.sack[0].left == 500 and r.sack[0].right == 100);
    // Two blocks whose bytes all read as padding, so that a length cut
    // short would still leave a header that reads: lengths that are no
    // whole number of blocks, no block at all, or past the header.
    s.sack_count = 2;
    s.sack[0] = .{ .left = 0x0101_0101, .right = 0x0101_0101 };
    s.sack[1] = s.sack[0];
    len = tcp.write(&buf, &s, A.addr, B.addr);
    try expectEqual(@as(usize, 40), len);
    try expectEqual(@as(u8, 2), tcp.parse(buf[0..len], A.addr, B.addr).?.sack_count);
    for ([_]u8{ 2, 3, 9, 11, 17, 19, 26 }) |bad_len| {
        var bad = buf;
        bad[23] = bad_len;
        fixChecksum(bad[0..len]);
        try expect(tcp.parse(bad[0..len], A.addr, B.addr) == null);
    }
}

test "data out of order is held, and given to the reader when the gap before it is filled" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(8192, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    // 5000 bytes in order and read: what comes next is put round the
    // end of the ring.
    give(&b, n.now, start, 0, 5000);
    try expectEqual(@as(usize, 5000), try readStream(&b, 0));
    const told = answer(&b, n.now, &out).?;
    try expect(told.sack_count == 0 and told.ack == start +% 5000);

    give(&b, n.now, start, 6000, 9000);
    try expectEqual(@as(usize, 0), b.readable());
    try expectEqual(start +% 5000, b.rcv_nxt);
    try expectHeld(&b, start, &.{.{ 6000, 9000 }});
    // Told at once: the same acknowledgment, the block, the same window.
    const dup = answer(&b, n.now, &out).?;
    try expectEqual(start +% 5000, dup.ack);
    try expectBlocks(dup, start, &.{.{ 6000, 9000 }});
    try expectEqual(told.window, dup.window);

    give(&b, n.now, start, 5000, 6000);
    try expectEqual(@as(usize, 4000), b.readable());
    try expectEqual(start +% 9000, b.rcv_nxt);
    try expectHeld(&b, start, &.{});
    try expectEqual(@as(usize, 4000), try readStream(&b, 5000));
    const done = answer(&b, n.now, &out).?;
    try expect(done.sack_count == 0 and done.ack == start +% 9000);
}

test "several gaps, filled in any order; the range changed last is told first" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(8192, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    give(&b, n.now, start, 1000, 1500);
    give(&b, n.now, start, 3000, 3500);
    give(&b, n.now, start, 2000, 2500);
    give(&b, n.now, start, 4000, 4500);
    try expectHeld(&b, start, &.{ .{ 1000, 1500 }, .{ 2000, 2500 }, .{ 3000, 3500 }, .{ 4000, 4500 } });
    // Four held, three told (with timestamps there is room for no more).
    try expectBlocks(answer(&b, n.now, &out).?, start, &.{ .{ 4000, 4500 }, .{ 2000, 2500 }, .{ 3000, 3500 } });
    // A gap between two closed: one range, the newest.
    give(&b, n.now, start, 1500, 2000);
    try expectHeld(&b, start, &.{ .{ 1000, 2500 }, .{ 3000, 3500 }, .{ 4000, 4500 } });
    try expectBlocks(answer(&b, n.now, &out).?, start, &.{ .{ 1000, 2500 }, .{ 4000, 4500 }, .{ 3000, 3500 } });
    give(&b, n.now, start, 3500, 4000);
    try expectHeld(&b, start, &.{ .{ 1000, 2500 }, .{ 3000, 4500 } });
    give(&b, n.now, start, 0, 1000);
    try expectEqual(@as(usize, 2500), b.readable());
    try expectHeld(&b, start, &.{.{ 3000, 4500 }});
    give(&b, n.now, start, 2500, 3000);
    try expectEqual(@as(usize, 4500), b.readable());
    try expectHeld(&b, start, &.{});
    try expectEqual(@as(usize, 4500), try readStream(&b, 0));
}

test "overlapping and repeated segments: every byte given to the reader once, in order" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(8192, &a, &b, &bufs, &n);
    defer free(&bufs);
    give(&b, n.now, start, 1000, 2000);
    give(&b, n.now, start, 1000, 2000); // the same again
    try expectHeld(&b, start, &.{.{ 1000, 2000 }});
    give(&b, n.now, start, 1500, 2500); // over its end
    try expectHeld(&b, start, &.{.{ 1000, 2500 }});
    give(&b, n.now, start, 500, 1200); // over its start
    try expectHeld(&b, start, &.{.{ 500, 2500 }});
    give(&b, n.now, start, 3000, 3200);
    give(&b, n.now, start, 2400, 3300); // over one and the next, and the gap between
    try expectHeld(&b, start, &.{.{ 500, 3300 }});
    give(&b, n.now, start, 0, 1800); // in order, and over what is held
    try expectEqual(@as(usize, 3300), b.readable());
    try expectHeld(&b, start, &.{});
    give(&b, n.now, start, 0, 1000); // all of it old
    give(&b, n.now, start, 3000, 4000); // part old
    try expectEqual(@as(usize, 4000), b.readable());
    try expectEqual(@as(usize, 4000), try readStream(&b, 0));
    try expectEqual(@as(usize, 0), b.readable());
}

test "a full list of ranges: a segment that touches none is dropped, one that touches one is kept" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(16384, &a, &b, &bufs, &n);
    defer free(&bufs);
    const most = b.held.items.len;
    for (0..most) |k| give(&b, n.now, start, k * 1000 + 500, k * 1000 + 1000);
    try expectEqual(most, b.held.count);
    const last = (most - 1) * 1000 + 1000;
    give(&b, n.now, start, last + 500, last + 800); // one more: no room
    try expectEqual(most, b.held.count);
    try expectEqual(start +% @as(u32, @intCast(last)), b.held.slice()[most - 1].right);
    give(&b, n.now, start, last - 200, last + 200); // the last grows
    try expectEqual(most, b.held.count);
    try expectEqual(start +% @as(u32, @intCast(last + 200)), b.held.slice()[most - 1].right);
    // The gaps filled: everything up to the dropped one, which never was.
    for (0..most) |k| give(&b, n.now, start, k * 1000, k * 1000 + 500);
    try expectEqual(last + 200, b.readable());
    try expectHeld(&b, start, &.{});
    give(&b, n.now, start, last + 200, last + 800);
    try expectEqual(last + 800, try readStream(&b, 0));
}

test "a segment across the window's edge: what is inside is held, what is beyond is dropped" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(8192, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    give(&b, n.now, start, 8000, 8500);
    try expectHeld(&b, start, &.{.{ 8000, 8192 }});
    give(&b, n.now, start, 9000, 9100); // all of it beyond: not taken, told so
    try expectHeld(&b, start, &.{.{ 8000, 8192 }});
    const told = answer(&b, n.now, &out).?;
    try expectEqual(start, told.ack);
    try expectEqual(@as(u16, 8192), told.window); // holding moves no edge
    give(&b, n.now, start, 0, 8000);
    try expectEqual(@as(usize, 8192), b.readable());
    const full = answer(&b, n.now, &out).?;
    try expect(full.ack == start +% 8192 and full.window == 0 and full.sack_count == 0);
    try expectEqual(@as(usize, 8192), try readStream(&b, 0));
    give(&b, n.now, start, 8192, 8500); // sent again once the window opens
    try expectEqual(@as(usize, 8500 - 8192), try readStream(&b, 8192));
}

test "an acknowledgment without timestamps carries four blocks; a full segment of data none" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    fillPattern();
    try pair(16384, &a, &b, &bufs);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    b.accept(0, B, A, .{ .src_port = A.port, .dst_port = B.port, .seq = 100, .flags = .{ .syn = true }, .window = 65535, .mss = 1460, .sack_permitted = true }, 7000);
    const synack = answer(&b, 0, &out).?;
    try expect(synack.sack_permitted and synack.ts == null and b.sack_ok);
    b.receive(1, .{ .src_port = A.port, .dst_port = B.port, .seq = 101, .ack = 7001, .flags = .{ .ack = true }, .window = 65535 });
    try expectEqual(tcp.State.established, b.state);
    const start: u32 = 101;
    for (0..5) |k| give(&b, 1, start, k * 1000 + 500, k * 1000 + 1000);
    try expectBlocks(answer(&b, 1, &out).?, start, &.{ .{ 4500, 5000 }, .{ 3500, 4000 }, .{ 2500, 3000 }, .{ 1500, 2000 } });
    // Data and blocks together are at most the MSS: a full segment has
    // no room for them, a short one has.
    try expectEqual(@as(usize, 1460 + 1000), b.send(pattern[0 .. 1460 + 1000]));
    var len = b.transmit(1, &out).?;
    var s = tcp.parse(out[0..len], B.addr, A.addr).?;
    try expect(s.payload.len == 1460 and s.sack_count == 0 and len <= 1460 + 20);
    len = b.transmit(1, &out).?;
    s = tcp.parse(out[0..len], B.addr, A.addr).?;
    try expect(s.payload.len == 1000 and s.sack_count == 4 and len <= 1460 + 20);
}

test "TIME-WAIT with its buffers taken away: what comes then does no harm" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(8192, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    give(&b, n.now, start, 1000, 2000);
    try expectEqual(@as(u8, 1), b.held.count);
    b.close();
    try n.until(.close_wait, .fin_wait_2);
    a.close();
    try n.until(.closed, .time_wait);
    try expectEqual(@as(u8, 0), b.held.count);
    // As the stack does with a connection nobody holds.
    b.rx = .{ .buf = &.{} };
    b.tx = .{ .buf = &.{} };
    for ([_]usize{ 0, 1000, 3000, 7000 }) |from| {
        give(&b, n.now, start, from, from + 500);
        _ = answer(&b, n.now, &out);
        try expectEqual(@as(u8, 0), b.held.count);
        try checkRanges(&b);
    }
    try expectEqual(tcp.State.time_wait, b.state);
}

/// `a` with `count` segments of data sent to `b` over `n`, of which those
/// in `lost` never arrive; everything else, and the answers, delivered.
fn sendLosing(n: *Net, count: usize, lost: []const usize) !void {
    try expectEqual(count * n.a.mss, n.a.send(pattern[0 .. count * n.a.mss]));
    n.flush();
    try expectEqual(count, n.count);
    var k: usize = count;
    while (k > 0) {
        k -= 1;
        if (std.mem.indexOfScalar(usize, lost, k) != null) {
            std.mem.copyForwards(Net.Frame, n.frames[k .. n.count - 1], n.frames[k + 1 .. n.count]);
            n.count -= 1;
        }
    }
    while (n.count != 0) {
        try n.deliver();
        n.flush();
    }
}

/// The sequence numbers and lengths of the data `a` puts on the wire now.
fn dataSent(n: *Net, out: [][2]u32) !usize {
    const had = n.count;
    n.flush();
    var k: usize = 0;
    for (n.frames[had..n.count]) |f| {
        if (!f.to_b) continue;
        const s = tcp.parse(f.bytes[0..f.len], A.addr, B.addr).?;
        if (s.payload.len == 0) continue;
        out[k] = .{ s.seq, @intCast(s.payload.len) };
        k += 1;
    }
    return k;
}

test "after a timeout what the peer said it holds is not sent again" {
    for ([_]bool{ true, false }) |sack| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        fillPattern();
        try pair(65536, &a, &b, &bufs);
        defer free(&bufs);
        var n: Net = .{ .a = &a, .b = &b };
        try handshakeSack(&n, 1, 2, sack);
        const una = a.snd_una;
        const mss: u32 = a.mss;
        // Four segments; the first and the third lost (two repeated
        // acknowledgments: not enough for a fast retransmit).
        try sendLosing(&n, 4, &.{ 0, 2 });
        try expect(!a.in_recovery);
        if (sack) {
            try expectEqual(@as(u8, 2), a.sacked.count);
            try expect(a.sacked.slice()[0].left == una +% mss and a.sacked.slice()[0].right == una +% 2 * mss);
            try expect(a.sacked.slice()[1].left == una +% 3 * mss and a.sacked.slice()[1].right == una +% 4 * mss);
            // RACK (RFC 8985) finds both lost once the reordering window
            // has gone by, without the timer, and sends both again...
            n.now = a.nextDeadline().?;
            var first: [16][2]u32 = undefined;
            try expectEqual(@as(usize, 2), try dataSent(&n, &first));
            try expect(first[0][0] == una and first[1][0] == una +% 2 * mss);
            try expect(a.in_recovery and a.retries == 0);
            n.count = 0; // ...lost again: now the timer.
        } else try expectEqual(@as(u8, 0), a.sacked.count);
        // The timer: the first segment again, alone.
        n.now = a.nextDeadline().?;
        var sent: [16][2]u32 = undefined;
        try expectEqual(@as(usize, 1), try dataSent(&n, &sent));
        try expect(sent[0][0] == una and sent[0][1] == mss);
        // Acknowledged up to the third; the window has grown. With SACK
        // only the third is sent again; without, the fourth goes too.
        var all: [16][2]u32 = undefined;
        var count: usize = 0;
        for (0..1000) |_| {
            if (b.readable() == 4 * mss or n.count == 0) break;
            try n.deliver();
            n.now += 1;
            count += try dataSent(&n, all[count..]);
        }
        try expectEqual(@as(usize, 4 * mss), try readStream(&b, 0));
        try expect(count >= 1 and all[0][0] == una +% 2 * mss and all[0][1] == mss);
        try expectEqual(@as(usize, if (sack) 1 else 2), count);
        try checkRanges(&a);
    }
}

test "the link back: what waits to be sent again goes now, with the backoff and the tries kept" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    fillPattern();
    try pair(65536, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    const una = a.snd_una;
    // Two segments, both lost; then two timeouts, their segments lost too.
    try sendLosing(&n, 2, &.{ 0, 1 });
    var sent: [16][2]u32 = undefined;
    for (0..2) |_| {
        n.now = a.nextDeadline().?;
        try expectEqual(@as(usize, 1), try dataSent(&n, &sent));
        n.count = 0; // lost
    }
    const retries = a.retries;
    const rto = a.rto;
    const due = a.nextDeadline().?;
    try expect(due > n.now + 1);
    // The link back: the timer is due now, not at `due`. What goes is the
    // first unacknowledged segment, counted as one more try, the backoff
    // doubled as by any timeout.
    a.linkUp(n.now);
    try expectEqual(n.now, a.nextDeadline().?);
    try expectEqual(@as(usize, 1), try dataSent(&n, &sent));
    try expect(sent[0][0] == una);
    try expectEqual(retries + 1, a.retries);
    try expectEqual(@min(rto * 2, a.config.rto_max), a.rto);
    // Nothing waiting: nothing to cut short.
    var idle: Connection = undefined;
    var idle_b: Connection = undefined;
    var idle_bufs: [4][]u8 = undefined;
    try pair(65536, &idle, &idle_b, &idle_bufs);
    defer free(&idle_bufs);
    var m: Net = .{ .a = &idle, .b = &idle_b };
    try handshake(&m, 1, 2);
    const before = idle.nextDeadline();
    idle.linkUp(m.now);
    try expectEqual(before, idle.nextDeadline());
}

test "a second timeout in a row forgets what the peer said it holds" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    fillPattern();
    try pair(65536, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    try sendLosing(&n, 4, &.{ 0, 2 });
    try expectEqual(@as(u8, 2), a.sacked.count);
    // RACK sends both again (lost), then the timer twice.
    n.now = a.nextDeadline().?;
    n.flush();
    n.count = 0;
    try expect(a.in_recovery and a.retries == 0);
    n.now = a.nextDeadline().?;
    n.flush();
    n.count = 0; // lost
    try expectEqual(@as(u8, 1), a.retries);
    try expectEqual(@as(u8, 2), a.sacked.count);
    n.now = a.nextDeadline().?;
    n.flush();
    // (A peer may have dropped what it held: everything is sent again.)
    try expectEqual(@as(u8, 0), a.sacked.count);
    for (0..1000) |_| {
        if (b.readable() == 4 * @as(usize, a.mss)) break;
        if (!try n.step()) break;
    }
    try expectEqual(4 * @as(usize, a.mss), try readStream(&b, 0));
}

test "both sides time out behind what the other has: their acknowledgments still get through" {
    for ([_]bool{ true, false }) |sack| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        fillPattern();
        try pair(65536, &a, &b, &bufs);
        defer free(&bufs);
        var n: Net = .{ .a = &a, .b = &b };
        try handshakeSack(&n, 1, 2, sack);
        // Two segments each way arrive, and every acknowledgment of them
        // is lost: each side has what the other sent, and neither knows.
        const mss: usize = a.mss;
        try expectEqual(2 * mss, a.send(pattern[0 .. 2 * mss]));
        try expectEqual(2 * mss, b.send(pattern[0 .. 2 * mss]));
        n.flush();
        try expectEqual(@as(usize, 4), n.count);
        while (n.count != 0) try n.deliver();
        n.flush();
        n.count = 0;
        try expect(a.snd_una != a.snd_max and b.snd_una != b.snd_max);
        try expect(b.rcv_nxt == a.snd_max and a.rcv_nxt == b.snd_max);
        // Both time out and go back to data the other has. An answer to a
        // segment of old data says where the other is, from the highest
        // number sent (as BSD): seen, not refused as old itself.
        n.now = @max(a.nextDeadline().?, b.nextDeadline().?);
        const t0 = n.now;
        for (0..1000) |_| {
            if (a.snd_una == a.snd_max and b.snd_una == b.snd_max) break;
            if (!try n.step()) break;
        }
        try expect(a.snd_una == a.snd_max and b.snd_una == b.snd_max);
        try expect(n.now - t0 < 100); // before another timeout
        try expectEqual(2 * mss, try readStream(&a, 0));
        try expectEqual(2 * mss, try readStream(&b, 0));
        try expect(a.err == null and b.err == null and a.state == .established);
    }
}

/// An acknowledgment from `b`'s side to `a` of nothing new, with `blocks`.
fn sackTo(a: *Connection, now: u64, blocks: []const tcp.SackBlock) void {
    var s: tcp.Segment = .{
        .src_port = B.port,
        .dst_port = A.port,
        .seq = a.rcv_nxt,
        .ack = a.snd_una,
        .flags = .{ .ack = true },
        .window = @intCast(a.snd_wnd >> a.snd_wscale),
        .sack_count = @intCast(blocks.len),
    };
    @memcpy(s.sack[0..blocks.len], blocks);
    a.receive(now, s);
}

test "SACK blocks that make no sense are passed over; the hole sent again ends where the peer's data starts" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    fillPattern();
    try pair(65536, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 0xFFFF_FFF0, 2);
    try expectEqual(@as(usize, 10_000), a.send(pattern[0..10_000]));
    n.flush();
    n.count = 0; // all of it still on its way
    const una = a.snd_una;
    const max = a.snd_max;
    try expectEqual(una +% 10_000, max);
    const nonsense = [_]tcp.SackBlock{
        .{ .left = una +% 2000, .right = una +% 1000 }, // reversed
        .{ .left = una +% 1000, .right = una +% 1000 }, // empty
        .{ .left = una +% 1000, .right = max +% 10 }, // beyond what was sent
        .{ .left = una -% 100, .right = una +% 500 }, // from before what is acknowledged
        .{ .left = una, .right = una +% 500 }, // the first byte, which the acknowledgment says is missing
        .{ .left = una +% 0x8000_0000, .right = una +% 0x8000_1000 }, // far off
        .{ .left = una -% 3000, .right = una -% 2000 }, // old (D-SACK)
    };
    // One at a time, and four in one option.
    for (nonsense) |blk| {
        sackTo(&a, n.now, &.{blk});
        try expectEqual(@as(u8, 0), a.sacked.count);
    }
    sackTo(&a, n.now, nonsense[0..4]);
    try expectEqual(@as(u8, 0), a.sacked.count);
    // Sensible ones, more than the list holds; and three repeated
    // acknowledgments, so the first segment goes again: up to where the
    // peer's first range starts, not a whole segment.
    sackTo(&a, n.now, &.{ .{ .left = una +% 500, .right = una +% 600 }, .{ .left = una +% 700, .right = una +% 800 }, .{ .left = una +% 900, .right = una +% 1000 }, .{ .left = una +% 1100, .right = una +% 1200 } });
    sackTo(&a, n.now, &.{ .{ .left = una +% 1300, .right = una +% 1400 }, .{ .left = una +% 1500, .right = una +% 1600 }, .{ .left = una +% 1700, .right = una +% 1800 }, .{ .left = una +% 1900, .right = una +% 2000 } });
    try expectEqual(@as(u8, 8), a.sacked.count);
    sackTo(&a, n.now, &.{ .{ .left = una +% 2100, .right = una +% 2200 }, .{ .left = una +% 550, .right = una +% 750 } });
    try expectEqual(@as(u8, 7), a.sacked.count); // no room for the first; the second joins two
    try expect(a.sacked.slice()[0].left == una +% 500 and a.sacked.slice()[0].right == una +% 800);
    try checkRanges(&a);
    try expect(a.in_recovery);
    var out: [1600]u8 = undefined;
    const len = a.transmit(n.now, &out).?;
    const resent = tcp.parse(out[0..len], A.addr, B.addr).?;
    try expect(resent.seq == una and resent.payload.len == 500);
}

test "a SACK block over the FIN: the data is skipped, the FIN still sent again" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    fillPattern();
    try pair(65536, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    try expectEqual(@as(usize, 1000), a.send(pattern[0..1000]));
    a.close();
    n.flush();
    n.count = 0;
    const una = a.snd_una;
    try expectEqual(una +% 1001, a.snd_max);
    sackTo(&a, n.now, &.{.{ .left = una +% 500, .right = una +% 1001 }});
    try expectEqual(@as(u8, 1), a.sacked.count);
    try expectEqual(una +% 1000, a.sacked.slice()[0].right); // the data only
    // RACK: the first 500 went before what is held, the FIN after it.
    n.now = a.nextDeadline().?;
    var out: [1600]u8 = undefined;
    var len = a.transmit(n.now, &out).?;
    var s = tcp.parse(out[0..len], A.addr, B.addr).?;
    try expect(s.seq == una and s.payload.len == 500 and !s.flags.fin);
    try expect(a.transmit(n.now, &out) == null);
    // The timer: the first 500 again, what is held skipped, the FIN.
    n.now = a.nextDeadline().?;
    len = a.transmit(n.now, &out).?;
    s = tcp.parse(out[0..len], A.addr, B.addr).?;
    try expect(s.seq == una and s.payload.len == 500 and !s.flags.fin);
    len = a.transmit(n.now, &out).?;
    s = tcp.parse(out[0..len], A.addr, B.addr).?;
    try expect(s.seq == una +% 1000 and s.payload.len == 0 and s.flags.fin);
}

// ---------------------------------------------------------------------
// Loss recovery by the SACK scoreboard (RFC 6675)

/// `a`, open to `b` over `n` with SACK (or not), with `count` segments of
/// data sent and all of them still on their way (taken off the wire).
fn outstanding(a: *Connection, b: *Connection, bufs: *[4][]u8, n: *Net, count: usize, sack: bool) !u32 {
    fillPattern();
    try pair(65536, a, b, bufs);
    n.* = .{ .a = a, .b = b };
    try handshakeSack(n, 0xFFFF_F000, 2, sack); // the numbers wrap on the way
    // (The peer's window, told scaled from its first segment after the
    // SYN, so that the tests' acknowledgments repeat it exactly.)
    _ = b.send("x");
    try n.until(.established, .established);
    try expect(a.snd_wnd > 60000 and (a.snd_wnd >> a.snd_wscale) << a.snd_wscale == a.snd_wnd);
    try expectEqual(count * a.mss, a.send(pattern[0 .. count * a.mss]));
    n.flush();
    try expectEqual(count, n.count);
    n.count = 0;
    return a.snd_una;
}

/// SACK blocks of whole segments: `{ from, to }` in segments from `una`.
fn segBlocks(a: *const Connection, una: u32, segs: []const [2]u32, out: []tcp.SackBlock) []tcp.SackBlock {
    const mss: u32 = a.mss;
    for (segs, 0..) |r, i| out[i] = .{ .left = una +% r[0] * mss, .right = una +% r[1] * mss };
    return out[0..segs.len];
}

test "RACK: lost once something sent after it came back, and a round trip and the reordering window have gone by" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const una = try outstanding(&a, &b, &bufs, &n, 10, true);
    defer free(&bufs);
    const mss: u32 = a.mss;
    var blocks: [4]tcp.SackBlock = undefined;
    // All ten went at `t0`. The peer holds 2: 0 and 1 went before it, but
    // with one segment SACKed and no reordering seen they wait out the
    // reordering window: a quarter of the least round trip, at least a
    // millisecond (RFC 8985, 6.2).
    const t0 = n.now;
    sackTo(&a, t0, segBlocks(&a, una, &.{.{ 2, 3 }}, &blocks));
    const reo = a.reoWnd();
    try expectEqual(@max(@min(a.min_rtt.? / 4, a.srtt), 1), reo);
    try expect(!a.isLost(una) and !a.in_recovery);
    try expectEqual(@as(?u64, t0 + reo), a.rack_deadline);
    try expectEqual(@as(?u64, t0 + reo), a.nextDeadline());
    var out: [1600]u8 = undefined;
    if (reo > 1) try expect(a.transmit(t0 + reo - 1, &out) == null);
    // The reordering timer: lost, recovery, sent again.
    const len = a.transmit(t0 + reo, &out).?;
    const s = tcp.parse(out[0..len], A.addr, B.addr).?;
    try expect(s.seq == una and s.payload.len == mss);
    try expect(a.in_recovery and a.isLost(una) and a.isLost(una +% mss));
    try expect(!a.isLost(una +% 2 * mss) and !a.isLost(una +% 3 * mss)); // held; sent after
    try expect(a.retries == 0);
}

test "RACK by the microsecond: a round trip of 300 us has a reordering window of 75, not a millisecond" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const una = try outstanding(&a, &b, &bufs, &n, 10, true);
    defer free(&bufs);
    var blocks: [4]tcp.SackBlock = undefined;
    // All ten went at `t0`, and the first acknowledgment (the peer holds
    // 2) comes 300 microseconds later, by a clock that has them: the
    // round trip is 300 us (in milliseconds: none at all), and 0 and 1
    // wait out a quarter of it.
    const t0 = n.now;
    a.clock_us = t0 * 1000 + 300;
    sackTo(&a, t0, segBlocks(&a, una, &.{.{ 2, 3 }}, &blocks));
    try expect(a.fine);
    try expectEqual(@as(u64, 300), a.rack_rtt);
    try expectEqual(@as(?u64, 300), a.min_rtt_us);
    try expect(!a.isLost(una) and !a.in_recovery);
    // (The timer counts milliseconds: the next one.)
    try expectEqual(@as(?u64, t0 + 1), a.rack_deadline);
    // Another acknowledgment 374 us after they went: not yet; at 380,
    // the round trip and the window have gone by: lost, in the same
    // millisecond. (By a millisecond clock they would wait a whole one.)
    a.clock_us = t0 * 1000 + 374;
    sackTo(&a, t0, segBlocks(&a, una, &.{.{ 2, 4 }}, &blocks));
    try expect(!a.isLost(una) and !a.in_recovery);
    a.clock_us = t0 * 1000 + 380;
    sackTo(&a, t0, segBlocks(&a, una, &.{.{ 2, 5 }}, &blocks));
    try expect(a.isLost(una) and a.in_recovery);
    // A microsecond of another millisecond is not this call's: the
    // millisecond's first is taken.
    var c: Connection = a;
    c.clock_us = (t0 + 7) * 1000 + 5;
    try expectEqual(t0 * 1000, c.microsForTest(t0));
}

test "RACK: a segment that only came late is not sent again, and the window then waits for such" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const una = try outstanding(&a, &b, &bufs, &n, 10, true);
    defer free(&bufs);
    const mss: u32 = a.mss;
    var blocks: [4]tcp.SackBlock = undefined;
    var out: [1600]u8 = undefined;
    const t0 = n.now;
    // 1 comes before 0; 0 comes within the window: never sent again.
    sackTo(&a, t0, segBlocks(&a, una, &.{.{ 1, 2 }}, &blocks));
    try expect(a.rack_deadline != null and !a.reordering_seen);
    ackTo(&a, t0, una +% 2 * mss);
    try expect(a.reordering_seen and !a.in_recovery and a.rack_deadline == null);
    try expect(a.transmit(t0 + 1000, &out) == null or a.snd_una == una +% 2 * mss);
    // Reordering seen, three SACKed above a hole no longer make it lost
    // at once (the count of three holds only while none is seen).
    sackTo(&a, t0, segBlocks(&a, una, &.{.{ 3, 6 }}, &blocks));
    try expect(!a.isLost(una +% 2 * mss) and !a.in_recovery);
    const reo = a.reoWnd();
    try expect(reo >= 1 and a.rack_deadline.? == t0 + reo);
    // A D-SACK (0 came twice) says the window was too small: it grows by
    // a quarter of the least round trip, once a round trip.
    try expectEqual(@as(u8, 1), a.reo_wnd_mult);
    sackTo(&a, t0, &.{ .{ .left = una, .right = una +% mss }, .{ .left = una +% 3 * mss, .right = una +% 6 * mss } });
    try expectEqual(@as(u8, 2), a.reo_wnd_mult);
    sackTo(&a, t0, &.{ .{ .left = una +% mss, .right = una +% 2 * mss }, .{ .left = una +% 3 * mss, .right = una +% 6 * mss } });
    try expectEqual(@as(u8, 2), a.reo_wnd_mult); // (the same round)
    try expectEqual(@max(@min(2 * a.min_rtt.? / 4, a.srtt), 1), a.reoWnd());
}

test "SetPipe by RACK's marks: what is neither held nor lost, and copies sent again" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const una = try outstanding(&a, &b, &bufs, &n, 10, true);
    defer free(&bufs);
    const mss: u32 = a.mss;
    var blocks: [4]tcp.SackBlock = undefined;
    // Ten segments out, nothing held: all ten on the wire.
    try expectEqual(10 * mss, a.pipe());
    // Held: 3, 5 and 7, three ranges: with no reordering seen the window
    // is nothing, and everything sent before 7 that is not held is lost
    // (0 to 2, 4, 6). On the wire: 8 and 9.
    sackTo(&a, n.now, segBlocks(&a, una, &.{ .{ 3, 4 }, .{ 5, 6 }, .{ 7, 8 } }, &blocks));
    for ([_]u32{ 0, 1, 2, 4, 6 }) |k| try expect(a.isLost(una +% k * mss));
    for ([_]u32{ 3, 5, 7, 8, 9 }) |k| try expect(!a.isLost(una +% k * mss));
    try expectEqual(@as(u32, 2) * mss, a.pipe());
    // Recovery began: the first lost goes again whatever the window, then
    // the next as the window (half of ten) leaves room: each copy counts.
    try expect(a.in_recovery and a.fast_retransmit);
    try expectEqual(@as(u32, 5) * mss, a.cwnd);
    var out: [1600]u8 = undefined;
    for ([_]u32{ 0, 1, 2 }) |k| {
        const len = a.transmit(n.now, &out).?;
        const s = tcp.parse(out[0..len], A.addr, B.addr).?;
        try expect(s.seq == una +% k * mss and s.payload.len == mss);
    }
    try expectEqual(@as(u32, 5) * mss, a.pipe());
    try expect(a.transmit(n.now, &out) == null);
    // 8 is held: room for one, the next lost: 4.
    sackTo(&a, n.now, segBlocks(&a, una, &.{.{ 7, 9 }}, &blocks));
    try expectEqual(@as(u32, 4) * mss, a.pipe());
    var len = a.transmit(n.now, &out).?;
    var s = tcp.parse(out[0..len], A.addr, B.addr).?;
    try expect(s.seq == una +% 4 * mss);
    try expect(a.transmit(n.now, &out) == null);
    // A round trip later 2's copy is held: the copies of 0 and 1, sent
    // before it, are lost too (lost copies sent again, which RFC 6675
    // could not find), and so is 9, sent before it and not held. On the
    // wire then: 4's copy alone, far below the threshold of five; PRR's
    // reduction bound (RFC 6937) lets what was delivered and a segment
    // more go, two, in order: 0 and 1.
    const later = n.now + a.min_rtt.? + 1;
    sackTo(&a, later, segBlocks(&a, una, &.{.{ 2, 4 }}, &blocks));
    try expect(a.isLost(una) and a.isLost(una +% mss) and !a.isLost(una +% 2 * mss));
    try expect(a.isLost(una +% 9 * mss) and !a.isLost(una +% 8 * mss));
    try expectEqual(@as(u32, 1) * mss, a.pipe());
    try expectEqual(@as(u32, 3) * mss, a.cwnd);
    for ([_]u32{ 0, 1 }) |k| {
        len = a.transmit(later, &out).?;
        s = tcp.parse(out[0..len], A.addr, B.addr).?;
        try expect(s.seq == una +% k * mss);
    }
    try expect(a.transmit(later, &out) == null);
    try checkRanges(&a);
    try checkScoreboard(&a);
}

test "NextSeg: the first lost part not sent again, a segment at most, never into what is held; the FIN with the last" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const una = try outstanding(&a, &b, &bufs, &n, 2, true);
    defer free(&bufs);
    const mss: u32 = a.mss;
    a.close();
    n.flush();
    n.count = 0; // the FIN too
    try expectEqual(una +% 2 * mss + 1, a.snd_max);
    // Nothing lost: nothing (what is only late is not sent again).
    try expect(a.nextSeg() == null);
    // Held: half of 1. All taken to be lost (as after a timeout).
    sackTo(&a, n.now, &.{.{ .left = una +% mss, .right = una +% mss + mss / 2 }});
    for (a.xmit.items[0..a.xmit.count]) |*r| r.lost = true;
    var r = a.nextSeg().?;
    try expect(r.seq == una and r.len == mss and !r.fin);
    // 0 sent again: the rest of 1 after what is held, with the FIN.
    a.xmit.paint(una, una +% mss, .{ .lost = true, .retrans = true, .ever = true });
    r = a.nextSeg().?;
    try expect(r.seq == una +% mss + mss / 2 and r.len == mss - mss / 2 and r.fin);
    // That sent again too: nothing.
    a.xmit.paint(r.seq, r.seq +% r.len + 1, .{ .lost = true, .retrans = true, .ever = true });
    try expect(a.nextSeg() == null);
}

test "TLP: the probe timeout is two round trips, more for one segment, never after the retransmission timeout" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const una = try outstanding(&a, &b, &bufs, &n, 10, true);
    defer free(&bufs);
    const mss: u32 = a.mss;
    const sent_at = n.now;
    const pto = @max(2 * a.srtt, Connection.PTO_MIN);
    try expectEqual(@as(?u64, @min(sent_at + pto, a.rto_deadline.?)), a.tlp_deadline);
    try expectEqual(a.tlp_deadline, a.nextDeadline());
    // It runs out: no new data, so the last segment goes again; the
    // retransmission timer runs from the probe; one probe at a time.
    const t = a.tlp_deadline.?;
    var out: [1600]u8 = undefined;
    const len = a.transmit(t, &out).?;
    const s = tcp.parse(out[0..len], A.addr, B.addr).?;
    try expect(s.seq == una +% 9 * mss and s.payload.len == mss);
    try expect(a.tlp_end.? == a.snd_max and a.tlp_retrans and a.rto_deadline.? == t + a.rto);
    try expect(a.transmit(t, &out) == null and a.tlp_deadline == null);
    try expectEqual(@as(u8, 0), a.retries);

    // One segment out: the longest delayed acknowledgment more, and the
    // retransmission timeout if that is sooner (the probe stands in).
    var c: Connection = undefined;
    var d: Connection = undefined;
    var bufs2: [4][]u8 = undefined;
    var m: Net = undefined;
    _ = try outstanding(&c, &d, &bufs2, &m, 1, true);
    defer free(&bufs2);
    try expectEqual(@as(?u64, @min(m.now + @max(2 * c.srtt + Connection.WC_DEL_ACK, Connection.PTO_MIN), c.rto_deadline.?)), c.tlp_deadline);
    // Not with anything SACKed, nor without SACK.
    var e: Connection = undefined;
    var f: Connection = undefined;
    var bufs3: [4][]u8 = undefined;
    var k: Net = undefined;
    _ = try outstanding(&e, &f, &bufs3, &k, 4, false);
    defer free(&bufs3);
    try expect(e.tlp_deadline == null);
}

test "TLP: the probe's SACK finds the loss before it, without the timer; a probe that repaired a loss cuts the window, a D-SACK of it does not" {
    for ([_]u8{ 0, 1, 2 }) |case| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        var n: Net = undefined;
        const una = try outstanding(&a, &b, &bufs, &n, 4, true);
        defer free(&bufs);
        const mss: u32 = a.mss;
        var out: [1600]u8 = undefined;
        const t = a.tlp_deadline.?;
        _ = a.transmit(t, &out).?; // 3 again
        const cwnd = a.cwnd;
        const later = t + a.min_rtt.? + 1;
        switch (case) {
            0 => {
                // 2 and 3 were lost: the probe is SACKed, 2 went before it
                // and is lost (RACK), recovery, no timeout.
                var blocks: [4]tcp.SackBlock = undefined;
                ackTo(&a, later, una +% 2 * mss);
                sackTo(&a, later, segBlocks(&a, una, &.{.{ 3, 4 }}, &blocks));
                if (!a.in_recovery) {
                    const when = a.rack_deadline.?;
                    _ = a.transmit(when, &out);
                }
                try expect(a.in_recovery and a.retries == 0 and a.isLost(una +% 2 * mss));
                try expect(a.tlp_end == null);
            },
            1 => {
                // Only 3 was lost: the probe repaired it. The answer to it
                // covers it; the next, past it, with no D-SACK: a loss
                // after all, and the window is cut (as Linux's CWR).
                ackTo(&a, later, a.snd_max);
                try expect(a.tlp_end != null and a.cwnd >= cwnd);
                try expectEqual(@as(usize, mss), a.send(pattern[0..mss]));
                _ = a.transmit(later, &out).?;
                const before = a.cwnd;
                ackTo(&a, later + 1, a.snd_max);
                try expect(a.tlp_end == null);
                // (Half the window as this acknowledgment grew it.)
                try expectEqual(@max((before + mss) / 2, 2 * mss), a.cwnd);
                try expectEqual(a.ssthresh, a.cwnd);
            },
            else => {
                // Nothing was lost (3 was only late): the D-SACK of the
                // probe says so, and the window stays.
                ackTo(&a, later, a.snd_max);
                const before = a.cwnd;
                sackTo(&a, later, &.{.{ .left = una +% 3 * mss, .right = una +% 4 * mss }});
                try expect(a.tlp_end == null and a.cwnd == before);
            },
        }
    }
}

test "recovery begins on what is held, before three repeated acknowledgments" {
    for ([_]bool{ true, false }) |one_block| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        var n: Net = undefined;
        const una = try outstanding(&a, &b, &bufs, &n, 10, true);
        defer free(&bufs);
        const mss: u32 = a.mss;
        var blocks: [4]tcp.SackBlock = undefined;
        // One acknowledgment (its predecessors lost) tells of three
        // segments held, in one range or in three.
        if (one_block)
            sackTo(&a, n.now, segBlocks(&a, una, &.{.{ 1, 4 }}, &blocks))
        else
            sackTo(&a, n.now, segBlocks(&a, una, &.{ .{ 1, 2 }, .{ 3, 4 }, .{ 5, 6 } }, &blocks));
        try expect(a.dup_acks == 1 and a.in_recovery);
        try expectEqual(a.snd_max, a.recover);
        var out: [1600]u8 = undefined;
        const len = a.transmit(n.now, &out).?;
        const s = tcp.parse(out[0..len], A.addr, B.addr).?;
        try expect(s.seq == una and s.payload.len == mss);
    }
    // Without SACK it takes three, as before.
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    _ = try outstanding(&a, &b, &bufs, &n, 10, false);
    defer free(&bufs);
    for (0..2) |_| sackTo(&a, n.now, &.{});
    try expect(!a.in_recovery);
    sackTo(&a, n.now, &.{});
    try expect(a.in_recovery);
}

test "before recovery, what the peer holds has left the wire: a window of three finds its loss without the timer" {
    for ([_]bool{ true, false }) |sack| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        var n: Net = undefined;
        const una = try outstanding(&a, &b, &bufs, &n, 3, sack);
        defer free(&bufs);
        const mss: u32 = a.mss;
        var blocks: [4]tcp.SackBlock = undefined;
        a.cwnd = 3 * mss; // (as after losses)
        try expectEqual(3 * @as(usize, mss), a.send(pattern[3 * mss .. 6 * mss]));
        var out: [1600]u8 = undefined;
        try expect(a.transmit(n.now, &out) == null); // the window is full
        // 0 is lost; 1, 2 and the new 3 and 4 arrive, each acknowledged.
        var sent: usize = 0;
        for (1..5) |k| {
            if (!sack and k == 4) break; // (without SACK nothing new went: no fourth)
            sackTo(&a, n.now, if (sack) segBlocks(&a, una, &.{.{ 1, @intCast(k + 1) }}, &blocks) else &.{});
            while (a.transmit(n.now, &out)) |len| {
                const s = tcp.parse(out[0..len], A.addr, B.addr).?;
                if (sack and k < 3) {
                    // One held, one segment off the wire: a new one goes.
                    try expectEqual(una +% @as(u32, @intCast(k + 2)) * mss, s.seq);
                    try expect(!a.in_recovery);
                }
                sent += 1;
                if (sent > 8) return error.TooMany;
            }
            if (!sack and k < 3) try expect(sent == 0 and !a.in_recovery);
        }
        if (sack) {
            // Three held above 0: lost, sent again, without a timeout.
            try expect(a.in_recovery and a.retries == 0);
            try expect(sent >= 3);
        } else {
            // NewReno: nothing new went before recovery; the three there
            // were bring it here (in a window of two it would wait for
            // the timer).
            try expect(a.in_recovery and sent >= 1);
        }
    }
}

test "with SACK every gap goes again in the first round trip; NewReno one a round trip" {
    for ([_]bool{ true, false }) |sack| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        fillPattern();
        try pair(65536, &a, &b, &bufs);
        defer free(&bufs);
        var n: Net = .{ .a = &a, .b = &b };
        try handshakeSack(&n, 1, 2, sack);
        const una = a.snd_una;
        const mss: u32 = a.mss;
        // Ten segments, three lost: 0, 4 and 7.
        try expectEqual(10 * @as(usize, mss), a.send(pattern[0 .. 10 * mss]));
        n.flush();
        try expectEqual(@as(usize, 10), n.count);
        var k: usize = 10;
        while (k > 0) {
            k -= 1;
            if (k == 0 or k == 4 or k == 7) {
                std.mem.copyForwards(Net.Frame, n.frames[k .. n.count - 1], n.frames[k + 1 .. n.count]);
                n.count -= 1;
            }
        }
        // The seven arrive, each acknowledged; the acknowledgments go
        // back; what `a` sends in answer is held on the wire, so this is
        // all it sends in one round trip.
        while (n.count != 0 and n.frames[0].to_b) {
            try n.deliver();
            n.flushFrom(false);
        }
        var resent: [16]u32 = undefined;
        var count: usize = 0;
        while (true) {
            var i: usize = 0;
            while (i < n.count and n.frames[i].to_b) i += 1;
            if (i == n.count) break; // only `a`'s answers left
            const f = n.frames[i];
            std.mem.copyForwards(Net.Frame, n.frames[i .. n.count - 1], n.frames[i + 1 .. n.count]);
            n.count -= 1;
            a.receive(n.now, tcp.parse(f.bytes[0..f.len], B.addr, A.addr).?);
            const had = n.count;
            n.flushFrom(true);
            for (n.frames[had..n.count]) |g| {
                const s = tcp.parse(g.bytes[0..g.len], A.addr, B.addr).?;
                if (s.payload.len != 0) {
                    resent[count] = (s.seq -% una) / mss;
                    count += 1;
                }
            }
        }
        if (sack) {
            try expectEqual(@as(usize, 3), count);
            try expect(resent[0] == 0 and resent[1] == 4 and resent[2] == 7);
        } else {
            try expectEqual(@as(usize, 1), count);
            try expect(resent[0] == 0);
        }
        // And everything arrives.
        for (0..1000) |_| {
            if (b.readable() == 10 * mss) break;
            if (!try n.step()) break;
        }
        try expectEqual(10 * @as(usize, mss), try readStream(&b, 0));
    }
}

test "a timeout in recovery: everything not held is lost, held data is not sent again, and recovery waits" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const una = try outstanding(&a, &b, &bufs, &n, 10, true);
    defer free(&bufs);
    const mss: u32 = a.mss;
    var blocks: [4]tcp.SackBlock = undefined;
    sackTo(&a, n.now, segBlocks(&a, una, &.{ .{ 2, 3 }, .{ 4, 5 }, .{ 6, 7 } }, &blocks));
    try expect(a.in_recovery);
    var out: [1600]u8 = undefined;
    while (a.transmit(n.now, &out) != null) {}
    // Nothing comes back: the timer.
    const max = a.snd_max;
    n.now = a.nextDeadline().?;
    var len = a.transmit(n.now, &out).?;
    var s = tcp.parse(out[0..len], A.addr, B.addr).?;
    try expect(!a.in_recovery and a.cwnd == mss and s.seq == una and s.payload.len == mss);
    try expectEqual(@as(u8, 3), a.sacked.count); // kept, the first time
    try expectEqual(max, a.recover);
    try expect(a.transmit(n.now, &out) == null); // one segment
    // More held, three repeated acknowledgments: no recovery before what
    // was sent before the timeout is acknowledged.
    for (0..3) |i| sackTo(&a, n.now, segBlocks(&a, una, &.{.{ 7, 8 + @as(u32, @intCast(i)) }}, &blocks));
    try expect(!a.in_recovery and a.dup_acks == 3);
    // 0 is acknowledged: the window grows to two, and going back sends 1
    // and skips what the peer holds (2), which still counts as on the
    // wire (as before RFC 6675: not counting it sent more into the lossy
    // wire): nothing more.
    ackTo(&a, n.now, una +% mss);
    len = a.transmit(n.now, &out).?;
    s = tcp.parse(out[0..len], A.addr, B.addr).?;
    try expect(s.seq == una +% mss);
    try expect(a.transmit(n.now, &out) == null);
    // 1 came (2 was held): 3 goes, and 5 after the skipped 4.
    ackTo(&a, n.now, una +% 3 * mss);
    for ([_]u32{ 3, 5 }) |k| {
        len = a.transmit(n.now, &out).?;
        s = tcp.parse(out[0..len], A.addr, B.addr).?;
        try expect(s.seq == una +% k * mss);
    }
    try expect(a.transmit(n.now, &out) == null);
    try expect(!a.in_recovery);
    try checkRanges(&a);

    // A timeout with no recovery before it sets the point too.
    var c: Connection = undefined;
    var d: Connection = undefined;
    var bufs2: [4][]u8 = undefined;
    var m: Net = undefined;
    const una2 = try outstanding(&c, &d, &bufs2, &m, 4, true);
    defer free(&bufs2);
    try expect(!c.in_recovery and c.recover == una2);
    // (First the tail loss probe, which sets no point.)
    m.now = c.nextDeadline().?;
    _ = c.transmit(m.now, &out).?;
    try expect(c.tlp_end != null and c.recover == una2);
    m.now = c.nextDeadline().?;
    _ = c.transmit(m.now, &out).?;
    try expectEqual(c.snd_max, c.recover);
}

// ---------------------------------------------------------------------
// D-SACK (RFC 2883), and a FIN that comes out of order

test "D-SACK: a segment that came twice is told first, once (RFC 2883, 4.1.1 to 4.1.3, and a part twice)" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(16384, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    // 4.1.1: in order, then the same again (its acknowledgment was lost):
    // the block is the segment, below the acknowledgment.
    give(&b, n.now, start, 0, 1000);
    _ = answer(&b, n.now, &out);
    give(&b, n.now, start, 0, 1000);
    var s = answer(&b, n.now, &out).?;
    try expectEqual(start +% 1000, s.ack);
    try expectBlocks(s, start, &.{.{ 0, 1000 }});
    try expect(tcp.Connection.isDsack(s));
    // Told once: the next acknowledgment has none.
    give(&b, n.now, start, 1000, 1100);
    b.setQuickack(true);
    s = answer(&b, n.now, &out).?;
    try expect(s.sack_count == 0 and s.ack == start +% 1100);
    // 4.1.2: held beyond a gap, then part of it again: the part, then
    // the range that holds it.
    give(&b, n.now, start, 2000, 3000);
    _ = answer(&b, n.now, &out);
    give(&b, n.now, start, 2000, 2500);
    s = answer(&b, n.now, &out).?;
    try expectEqual(start +% 1100, s.ack);
    try expectBlocks(s, start, &.{ .{ 2000, 2500 }, .{ 2000, 3000 } });
    try expect(tcp.Connection.isDsack(s));
    // 4.1.3: two held, the older one again: it, the range that holds
    // it (changed by it, so the newest), then the other.
    give(&b, n.now, start, 4000, 5000);
    _ = answer(&b, n.now, &out);
    give(&b, n.now, start, 2000, 3000);
    s = answer(&b, n.now, &out).?;
    try expectBlocks(s, start, &.{ .{ 2000, 3000 }, .{ 2000, 3000 }, .{ 4000, 5000 } });
    try expect(tcp.Connection.isDsack(s));
    // A segment that starts before what came in order and goes on: the
    // part that was here already.
    give(&b, n.now, start, 1000, 1500);
    s = answer(&b, n.now, &out).?;
    try expectEqual(start +% 1500, s.ack);
    try expectBlocks(s, start, &.{ .{ 1000, 1100 }, .{ 2000, 3000 }, .{ 4000, 5000 } });
    // Without one, the first block is an ordinary one.
    give(&b, n.now, start, 6000, 6100);
    s = answer(&b, n.now, &out).?;
    try expect(!tcp.Connection.isDsack(s) and s.sack_count == 3);
    try expectEqual(start +% 6000, s.sack[0].left);
    try expectEqual(@as(usize, 1500), try readStream(&b, 0));
}

test "D-SACK: a block that did not fit goes with the next acknowledgment" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(16384, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    give(&b, n.now, start, 0, 1000);
    _ = answer(&b, n.now, &out);
    give(&b, n.now, start, 0, 1000);
    // A full segment of data goes first: no room for a block in it.
    try expectEqual(@as(usize, 2 * b.mss), b.send(pattern[0 .. 2 * b.mss]));
    var len = b.transmit(n.now, &out).?;
    var s = tcp.parse(out[0..len], B.addr, A.addr).?;
    try expect(s.payload.len == b.mss and s.sack_count == 0);
    try expect(b.dsack != null);
    len = b.transmit(n.now, &out).?;
    s = tcp.parse(out[0..len], B.addr, A.addr).?;
    try expect(s.payload.len == b.mss and s.sack_count == 0);
    // The next one that has room carries it.
    b.ack_pending = true;
    len = b.transmit(n.now, &out).?;
    s = tcp.parse(out[0..len], B.addr, A.addr).?;
    try expectBlocks(s, start, &.{.{ 0, 1000 }});
    try expect(b.dsack == null);
}

test "D-SACK is recognised by the sender and taken for nothing held" {
    const ok = tcp.Connection.isDsack;
    const seg = struct {
        fn of(ack: u32, blocks: []const tcp.SackBlock) tcp.Segment {
            var s: tcp.Segment = .{ .src_port = 1, .dst_port = 2, .seq = 0, .ack = ack, .flags = .{ .ack = true }, .window = 100, .sack_count = @intCast(blocks.len) };
            @memcpy(s.sack[0..blocks.len], blocks);
            return s;
        }
    }.of;
    try expect(ok(seg(1000, &.{.{ .left = 500, .right = 1000 }}))); // below the acknowledgment
    try expect(ok(seg(1000, &.{ .{ .left = 2500, .right = 2600 }, .{ .left = 2000, .right = 3000 } }))); // inside the second
    try expect(!ok(seg(1000, &.{ .{ .left = 3000, .right = 4000 }, .{ .left = 1500, .right = 2000 } })));
    try expect(!ok(seg(1000, &.{ .{ .left = 2500, .right = 3500 }, .{ .left = 2000, .right = 3000 } }))); // not inside
    try expect(!ok(seg(1000, &.{.{ .left = 1000, .right = 900 }}))); // reversed
    try expect(!ok(seg(0xFFFF_FFF0, &.{.{ .left = 0xFFFF_FFF0, .right = 10 }}))); // above, across the wrap
    try expect(ok(seg(10, &.{.{ .left = 0xFFFF_FFF0, .right = 5 }}))); // below, across it

    // At a connection: no repeated acknowledgment counted, nothing held.
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const una = try outstanding(&a, &b, &bufs, &n, 6, true);
    defer free(&bufs);
    const mss: u32 = a.mss;
    var blocks: [4]tcp.SackBlock = undefined;
    sackTo(&a, n.now, segBlocks(&a, una, &.{.{ 2, 3 }}, &blocks));
    try expect(a.dup_acks == 1 and a.sacked.count == 1);
    // Part of what is held, again: told first, inside the second.
    sackTo(&a, n.now, &.{ .{ .left = una +% 2 * mss, .right = una +% 2 * mss + 100 }, .{ .left = una +% 2 * mss, .right = una +% 3 * mss } });
    try expect(a.dup_acks == 1 and a.sacked.count == 1);
    // Data below the acknowledgment, again, and a new range after it.
    ackTo(&a, n.now, una +% mss);
    sackTo(&a, n.now, &.{ .{ .left = una, .right = una +% mss }, .{ .left = una +% 4 * mss, .right = una +% 5 * mss } });
    try expectEqual(@as(u8, 2), a.sacked.count);
    try checkRanges(&a);
}

/// One frame off the wire, the `i`th.
fn takeFrame(n: *Net, i: usize) Net.Frame {
    const f = n.frames[i];
    std.mem.copyForwards(Net.Frame, n.frames[i .. n.count - 1], n.frames[i + 1 .. n.count]);
    n.count -= 1;
    return f;
}

/// `f` delivered to whom it is for.
fn deliverFrame(n: *Net, f: Net.Frame) void {
    const to = if (f.to_b) n.b else n.a;
    const from = if (f.to_b) n.a else n.b;
    to.receive(n.now, tcp.parse(f.bytes[0..f.len], from.local.addr, to.local.addr).?);
}

/// What `b` answers goes to `a` at once, and what `a` answers to that
/// waits on the wire.
fn answersToA(n: *Net) void {
    n.flushFrom(false);
    var i: usize = 0;
    while (i < n.count) {
        if (n.frames[i].to_b) {
            i += 1;
            continue;
        }
        deliverFrame(n, takeFrame(n, i));
        n.flushFrom(true);
    }
}

/// Ten segments from `a`; the first one comes last (`late`) or never;
/// the rest, and every answer, in order. What `a`'s window is then.
fn firstSegmentLate(late: bool) !struct { cwnd: u32, prior: u32, ssthresh: u32, undone: bool } {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    fillPattern();
    try pair(65536, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshakeSack(&n, 1, 2, true);
    const mss: u32 = a.mss;
    try expectEqual(10 * @as(usize, mss), a.send(pattern[0 .. 10 * mss]));
    n.flush();
    try expectEqual(@as(usize, 10), n.count);
    const first = takeFrame(&n, 0);
    // The other nine: three held above the first, and `a` recovers.
    for (0..9) |_| {
        deliverFrame(&n, takeFrame(&n, 0));
        answersToA(&n);
    }
    try expect(a.in_recovery and a.undo_marker != null);
    const prior = a.prior_cwnd;
    try expect(a.cwnd < prior);
    // `a` sent the first again: it is on the wire.
    try expectEqual(@as(usize, 1), n.count);
    const again = takeFrame(&n, 0);
    try expectEqual(a.snd_una, tcp.parse(again.bytes[0..again.len], A.addr, B.addr).?.seq);
    if (late) {
        // The first copy comes after all: everything acknowledged, then
        // the second copy, which the peer tells of (D-SACK).
        deliverFrame(&n, first);
        answersToA(&n);
        try expect(!a.in_recovery);
    }
    deliverFrame(&n, again);
    answersToA(&n);
    try expect(!a.in_recovery and a.snd_una == a.snd_max);
    try expectEqual(10 * @as(usize, mss), try readStream(&b, 0));
    return .{ .cwnd = a.cwnd, .prior = prior, .ssthresh = a.ssthresh, .undone = a.undo_marker == null };
}

test "D-SACK undoes a recovery that was not needed; one that was stays" {
    // The first segment was only late: the copy sent again came twice,
    // so the window is put back (as Linux does).
    const late = try firstSegmentLate(true);
    try expect(late.undone and late.cwnd >= late.prior and late.ssthresh == 0xFFFF_FFFF);
    // It was lost: nothing comes twice, the window stays halved.
    const lost = try firstSegmentLate(false);
    try expect(!lost.undone and lost.cwnd < lost.prior and lost.ssthresh != 0xFFFF_FFFF);
}

test "D-SACK of a segment the network copied, not one sent again, undoes nothing" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const una = try outstanding(&a, &b, &bufs, &n, 10, true);
    defer free(&bufs);
    const mss: u32 = a.mss;
    var blocks: [4]tcp.SackBlock = undefined;
    // Held: 1 to 3 and 5 to 8; lost: 0 and 4, both sent again.
    sackTo(&a, n.now, segBlocks(&a, una, &.{ .{ 1, 4 }, .{ 5, 9 } }, &blocks));
    try expect(a.in_recovery);
    var out: [1600]u8 = undefined;
    for ([_]u32{ 0, 4 }) |k| {
        const len = a.transmit(n.now, &out).?;
        try expectEqual(una +% k * mss, tcp.parse(out[0..len], A.addr, B.addr).?.seq);
    }
    try expect(a.transmit(n.now, &out) == null);
    try expectEqual(@as(u8, 2), a.undo_retrans);
    // 2 came twice (the network made a copy): not one sent again.
    sackTo(&a, n.now, &.{ .{ .left = una +% 2 * mss, .right = una +% 3 * mss }, .{ .left = una +% mss, .right = una +% 4 * mss } });
    try expect(a.undo_retrans == 2 and a.undo_marker != null and a.in_recovery);
    // 0 came twice, and is told of twice (the network made a copy of
    // one of them too, or of the acknowledgment), with 2 between: once.
    ackTo(&a, n.now, una +% 4 * mss);
    for ([_]u32{ 0, 2, 0 }) |k| sackTo(&a, n.now, &.{.{ .left = una +% k * mss, .right = una +% (k + 1) * mss }});
    try expect(a.undo_retrans == 1 and a.undo_marker != null);
    // Everything acknowledged: the recovery ends, the window halved.
    ackTo(&a, n.now, una +% 10 * mss);
    try expect(!a.in_recovery);
    const halved = a.cwnd;
    try expect(halved < a.prior_cwnd);
    // Then 4 came twice too: none of it was needed, and it is undone.
    sackTo(&a, n.now, &.{.{ .left = una +% 4 * mss, .right = una +% 5 * mss }});
    try expect(a.undo_marker == null and a.cwnd == a.prior_cwnd and a.ssthresh == a.prior_ssthresh);
}

test "undone in recovery the window stays when it ends; after a timeout nothing is undone" {
    for ([_]bool{ false, true }) |timeout| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        var n: Net = undefined;
        const una = try outstanding(&a, &b, &bufs, &n, 10, true);
        defer free(&bufs);
        const mss: u32 = a.mss;
        var blocks: [4]tcp.SackBlock = undefined;
        sackTo(&a, n.now, segBlocks(&a, una, &.{.{ 1, 4 }}, &blocks));
        var out: [1600]u8 = undefined;
        _ = a.transmit(n.now, &out).?; // 0 again
        const prior = a.prior_cwnd;
        if (timeout) {
            n.now = a.nextDeadline().?;
            _ = a.transmit(n.now, &out).?;
            try expect(a.cwnd == mss and a.undo_marker == null);
        }
        // 0 came, then its copy: told while recovery goes on.
        ackTo(&a, n.now, una +% 4 * mss);
        sackTo(&a, n.now, &.{.{ .left = una, .right = una +% mss }});
        if (timeout) {
            try expect(a.cwnd < prior and a.ssthresh != 0xFFFF_FFFF);
            continue;
        }
        try expect(a.in_recovery and a.cwnd == prior and a.ssthresh == 0xFFFF_FFFF);
        // Its end leaves the window as it was put back (not the threshold,
        // which is "none" again).
        ackTo(&a, n.now, una +% 10 * mss);
        try expect(!a.in_recovery and a.cwnd == prior);
    }
}

/// The bytes `from..to` of the stream and the FIN after them.
fn giveFin(c: *Connection, now: u64, start: u32, from: usize, to: usize) void {
    c.receive(now, .{
        .src_port = c.remote.port,
        .dst_port = c.local.port,
        .seq = start +% @as(u32, @intCast(from)),
        .ack = c.snd_nxt,
        .flags = .{ .ack = true, .fin = true },
        .window = 0xFFFF,
        .payload = pattern[from..to],
    });
}

test "a FIN beyond a gap is kept, taken when the gap is filled; nothing after it is taken" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(8192, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    giveFin(&b, n.now, start, 1000, 2000);
    try expect(b.state == .established and !b.peerClosed());
    try expectEqual(@as(?u32, start +% 2000), b.fin_seq);
    try expectHeld(&b, start, &.{.{ 1000, 2000 }});
    var s = answer(&b, n.now, &out).?;
    try expect(s.ack == start and s.sack_count == 1);
    // Data after the FIN: none of it taken.
    give(&b, n.now, start, 1500, 2500);
    give(&b, n.now, start, 3000, 3500);
    try expectHeld(&b, start, &.{.{ 1000, 2000 }});
    try checkRanges(&b);
    // The gap filled: everything, then the end.
    give(&b, n.now, start, 0, 1000);
    try expect(b.state == .close_wait and b.peerClosed() and b.fin_seq == null);
    try expectEqual(start +% 2001, b.rcv_nxt);
    s = answer(&b, n.now, &out).?;
    try expectEqual(start +% 2001, s.ack);
    try expectEqual(@as(usize, 2000), try readStream(&b, 0));

    // A FIN alone beyond a gap, and data that fills it exactly up to it.
    try pairAgain(&a, &b, &bufs);
    n = .{ .a = &a, .b = &b };
    try handshake(&n, 0xFFFF_F000, 5000);
    b.receive(n.now, .{ .src_port = A.port, .dst_port = B.port, .seq = start +% 700, .ack = b.snd_nxt, .flags = .{ .ack = true, .fin = true }, .window = 0xFFFF });
    try expectEqual(@as(?u32, start +% 700), b.fin_seq);
    give(&b, n.now, start, 0, 900); // more than there is: up to the FIN
    try expect(b.state == .close_wait and b.rcv_nxt == start +% 701);
    try expectEqual(@as(usize, 700), try readStream(&b, 0));

    // A FIN before what is held is not believed (a peer has one end).
    try pairAgain(&a, &b, &bufs);
    n = .{ .a = &a, .b = &b };
    try handshake(&n, 0xFFFF_F000, 5000);
    give(&b, n.now, start, 3000, 4000);
    giveFin(&b, n.now, start, 1000, 2000);
    try expect(b.fin_seq == null);
    // Nor one beyond the window.
    b.receive(n.now, .{ .src_port = A.port, .dst_port = B.port, .seq = start +% 8192 + 100, .ack = b.snd_nxt, .flags = .{ .ack = true, .fin = true }, .window = 0xFFFF });
    try expect(b.fin_seq == null);
    // One where data holds up to it, after another said elsewhere:
    // the first stays.
    giveFin(&b, n.now, start, 4000, 4500);
    try expectEqual(@as(?u32, start +% 4500), b.fin_seq);
    giveFin(&b, n.now, start, 4500, 5000);
    try expectEqual(@as(?u32, start +% 4500), b.fin_seq);
    b.receive(n.now, .{ .src_port = A.port, .dst_port = B.port, .seq = start +% 6000, .ack = b.snd_nxt, .flags = .{ .ack = true, .fin = true }, .window = 0xFFFF });
    try expectEqual(@as(?u32, start +% 4500), b.fin_seq);
    try checkRanges(&b);
}

// ---------------------------------------------------------------------
// Delayed acknowledgments, and Nagle's rule

/// The bytes `from..to` of the stream, as `give` does, with PSH set.
fn givePush(c: *Connection, now: u64, start: u32, from: usize, to: usize) void {
    c.receive(now, .{
        .src_port = c.remote.port,
        .dst_port = c.local.port,
        .seq = start +% @as(u32, @intCast(from)),
        .ack = c.snd_nxt,
        .flags = .{ .ack = true, .psh = true },
        .window = 0xFFFF,
        .payload = pattern[from..to],
    });
}

/// An acknowledgment from `b`'s side to `a` of everything up to `ack`.
fn ackTo(a: *Connection, now: u64, ack: u32) void {
    a.receive(now, .{
        .src_port = B.port,
        .dst_port = A.port,
        .seq = a.rcv_nxt,
        .ack = ack,
        .flags = .{ .ack = true },
        .window = @intCast(a.snd_wnd >> a.snd_wscale),
    });
}

test "a delayed acknowledgment: one segment waits 40 ms, the second full one is acknowledged at once, PSH changes nothing" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(65536, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    b.quick_acks = 0; // past the first segments of the connection
    const full: usize = a.mss; // what the peer sends when it has enough
    const t0 = n.now;

    give(&b, t0, start, 0, full);
    try expect(answer(&b, t0, &out) == null);
    try expectEqual(@as(?u64, t0 + 40), b.delack_deadline);
    try expectEqual(@as(?u64, t0 + 40), b.nextDeadline());
    try expect(answer(&b, t0 + 39, &out) == null);
    const late = answer(&b, t0 + 40, &out).?;
    try expect(late.ack == start +% @as(u32, @intCast(full)) and late.payload.len == 0);
    try expect(b.delack_deadline == null and b.nextDeadline() == null);

    // Every second full segment: at once.
    give(&b, t0 + 50, start, full, 2 * full);
    try expect(answer(&b, t0 + 50, &out) == null);
    give(&b, t0 + 51, start, 2 * full, 3 * full);
    const both = answer(&b, t0 + 51, &out).?;
    try expectEqual(start +% @as(u32, @intCast(3 * full)), both.ack);
    try expect(b.delack_deadline == null);

    // Small segments, pushed: they wait, from the first one on, until
    // more than a full segment has come.
    const at = 3 * full;
    givePush(&b, t0 + 100, start, at, at + 100);
    givePush(&b, t0 + 110, start, at + 100, at + 200);
    givePush(&b, t0 + 120, start, at + 200, at + 300);
    try expect(answer(&b, t0 + 120, &out) == null);
    try expectEqual(@as(?u64, t0 + 140), b.delack_deadline);
    give(&b, t0 + 130, start, at + 300, at + 300 + full);
    try expectEqual(start +% @as(u32, @intCast(at + 300 + full)), answer(&b, t0 + 130, &out).?.ack);
    try expectEqual(at + 300 + full, try readStream(&b, 0));
}

test "acknowledged at once: data out of order, a gap filled, old data, a full buffer, the FIN" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(8192, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    b.quick_acks = 0;
    const now = n.now;
    give(&b, now, start, 2000, 3000); // beyond a gap: a repeated acknowledgment with its block
    var s = answer(&b, now, &out).?;
    try expect(s.ack == start and s.sack_count == 1);
    give(&b, now, start, 0, 100); // a little of the gap filled
    s = answer(&b, now, &out).?;
    try expect(s.ack == start +% 100 and s.sack_count == 1);
    give(&b, now, start, 100, 2000); // the rest of it
    try expectEqual(start +% 3000, answer(&b, now, &out).?.ack);
    give(&b, now, start, 0, 1000); // here already: our acknowledgment was lost
    try expectEqual(start +% 3000, answer(&b, now, &out).?.ack);
    give(&b, now, start, 3000, 3100); // nothing urgent: waits
    try expect(answer(&b, now, &out) == null and b.delack_deadline != null);
    give(&b, now, start, 3100, 8100);
    _ = answer(&b, now, &out).?;
    // More than the buffer has room for: the window is closed, said now.
    give(&b, now, start, 8100, 8300);
    s = answer(&b, now, &out).?;
    try expect(s.ack == start +% 8192 and s.window == 0 and b.delack_deadline == null);
    try expectEqual(@as(usize, 8192), try readStream(&b, 0));
    _ = answer(&b, now, &out); // (the window opened)
    // The FIN.
    b.receive(now, .{ .src_port = A.port, .dst_port = B.port, .seq = start +% 8192, .ack = b.snd_nxt, .flags = .{ .ack = true, .fin = true }, .window = 0xFFFF, .payload = pattern[8192..8200] });
    s = answer(&b, now, &out).?;
    try expect(s.ack == start +% 8201 and b.state == .close_wait);
}

test "a window update is sent at once only when it matters" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(8192, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    b.quick_acks = 0;
    const now = n.now;
    give(&b, now, start, 0, 8192);
    try expectEqual(@as(u16, 0), answer(&b, now, &out).?.window); // full
    var sink: [8192]u8 = undefined;
    const step: u16 = b.mss; // (less than half the buffer)
    // A little read: nothing said, and asked, the window is still none:
    // it is told in whole segments (no silly window, RFC 1122 4.2.3.3).
    try expectEqual(@as(usize, 100), b.recv(sink[0..100]));
    try expect(answer(&b, now, &out) == null);
    try expectEqual(@as(usize, 1000), b.recv(sink[0..1000]));
    try expect(answer(&b, now, &out) == null);
    b.ack_pending = true;
    try expectEqual(@as(u16, 0), answer(&b, now, &out).?.window);
    // A segment's room: the peer, which knows of none, is told at once.
    try expectEqual(@as(usize, 400), b.recv(sink[0..400]));
    try expectEqual(step, answer(&b, now, &out).?.window);
    // Half the buffer: twice what it knows, in whole segments.
    try expectEqual(@as(usize, 2600), b.recv(sink[0..2600]));
    try expectEqual(2 * step, answer(&b, now, &out).?.window);
    // The rest: still twice what it knows (it knows less than half).
    try expectEqual(@as(usize, 4092), b.recv(&sink));
    try expectEqual(5 * step, answer(&b, now, &out).?.window);
    // Data comes, a delayed acknowledgment: the window told stays five
    // segments (8092 bytes of room), its right edge moved on by what came.
    give(&b, now, start, 8192, 8192 + 100);
    try expect(answer(&b, now, &out) == null); // (delayed)
    const later = answer(&b, b.delack_deadline.?, &out).?;
    try expectEqual(5 * step, later.window);
    try expectEqual(start +% 8292, later.ack);
    // Unread, the room shrinks below a step: what is left of the window
    // told is told (its edge never moves back), not a new small one.
    give(&b, now, start, 8292, 8292 + 5 * step - 100);
    const full = answer(&b, now, &out).?;
    try expect(full.window == 100 and full.ack == start +% 8292 + 5 * @as(u32, step) - 100);
    try expectEqual(@as(usize, 8292 + 5 * @as(usize, step) - 100 - 8192), b.recv(sink[0..300]) + b.recv(&sink));
    b.ack_pending = true;
    try expectEqual(5 * step, answer(&b, now, &out).?.window);
}

test "an acknowledgment rides on the data of the answer, and the connection is seen to be interactive" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(65536, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    b.quick_acks = 0;
    give(&b, n.now, start, 0, 100);
    try expect(b.delack_deadline != null and !b.pingpong);
    try expectEqual(@as(usize, 100), try readStream(&b, 0));
    try expectEqual(@as(usize, 6), b.send("answer"));
    const len = b.transmit(n.now + 1, &out).?;
    const s = tcp.parse(out[0..len], B.addr, A.addr).?;
    try expect(std.mem.eql(u8, s.payload, "answer") and s.ack == start +% 100);
    try expect(b.transmit(n.now + 1, &out) == null); // and no acknowledgment of its own
    try expect(b.delack_deadline == null and b.pingpong);
}

test "quick acknowledgments: the first segments at once, until the connection answers; TCP_QUICKACK" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    const start = try opened(65536, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    try expectEqual(@as(u8, tcp.QUICK_ACKS), b.quick_acks);
    try expect(b.quickack());
    var at: usize = 0;
    for (0..tcp.QUICK_ACKS) |_| {
        give(&b, n.now, start, at, at + 10);
        at += 10;
        try expectEqual(start +% @as(u32, @intCast(at)), answer(&b, n.now, &out).?.ack);
    }
    give(&b, n.now, start, at, at + 10);
    at += 10;
    try expect(answer(&b, n.now, &out) == null and b.delack_deadline != null);
    _ = answer(&b, b.delack_deadline.?, &out).?;

    // Another connection, which answers what comes: no more quick ones.
    try pairAgain(&a, &b, &bufs);
    n = .{ .a = &a, .b = &b };
    try handshake(&n, 0xFFFF_F000, 5000);
    give(&b, n.now, start, 0, 10);
    _ = answer(&b, n.now, &out).?; // the first: at once
    _ = b.send("ok");
    _ = answer(&b, n.now, &out).?;
    try expect(b.pingpong and !b.quickack() and b.quick_acks == tcp.QUICK_ACKS - 1);
    give(&b, n.now, start, 10, 20);
    try expect(answer(&b, n.now, &out) == null); // waits for the answer
    // None came in time: not interactive after all, quick again.
    _ = answer(&b, b.delack_deadline.?, &out).?;
    try expect(!b.pingpong);
    give(&b, n.now + 100, start, 20, 30);
    try expect(answer(&b, n.now + 100, &out) != null);

    // TCP_QUICKACK off: they wait; on: the one waiting goes now.
    b.setQuickack(false);
    try expect(!b.quickack());
    give(&b, n.now + 200, start, 30, 40);
    try expect(answer(&b, n.now + 200, &out) == null);
    b.setQuickack(true);
    try expect(b.quickack() and b.delack_deadline == null);
    try expectEqual(start +% 40, answer(&b, n.now + 200, &out).?.ack);
}

/// How many segments of data `c` puts on the wire now.
fn countData(c: *Connection, now: u64, out: *[1600]u8) !usize {
    var k: usize = 0;
    for (0..64) |_| {
        const len = c.transmit(now, out) orelse break;
        if (tcp.parse(out[0..len], c.local.addr, c.remote.addr).?.payload.len != 0) k += 1;
    }
    return k;
}

test "Nagle: a small segment waits while another is unacknowledged; not with NODELAY, not with the FIN" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    _ = try opened(65536, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    _ = a.send("abc");
    var s = answer(&a, n.now, &out).?;
    try expect(std.mem.eql(u8, s.payload, "abc"));
    _ = a.send("def");
    try expect(a.transmit(n.now, &out) == null); // held: "abc" is out there
    ackTo(&a, n.now, a.snd_max);
    s = answer(&a, n.now, &out).?;
    try expect(std.mem.eql(u8, s.payload, "def")); // let go by the acknowledgment
    // With more written, it goes as soon as it fills a segment.
    _ = a.send("ghi");
    try expect(a.transmit(n.now, &out) == null);
    _ = a.send(pattern[0 .. a.mss - 3]);
    s = answer(&a, n.now, &out).?;
    try expect(s.payload.len == a.mss and std.mem.eql(u8, s.payload[0..3], "ghi"));
    ackTo(&a, n.now, a.snd_max);
    // NODELAY: at once, however much is unacknowledged.
    a.setNodelay(true);
    _ = a.send("jkl");
    try expectEqual(@as(usize, 1), try countData(&a, n.now, &out));
    _ = a.send("mno");
    try expectEqual(@as(usize, 1), try countData(&a, n.now, &out));
    // The FIN takes what waits with it.
    a.setNodelay(false);
    _ = a.send("pqr");
    try expect(a.transmit(n.now, &out) == null);
    a.close();
    s = answer(&a, n.now, &out).?;
    try expect(std.mem.eql(u8, s.payload, "pqr") and s.flags.fin);
}

test "Minshall: the short tail of a long write goes at once; the next small one waits for the tail's acknowledgment" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    _ = try opened(65536, &a, &b, &bufs, &n);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    const mss: u32 = a.mss;
    const una = a.snd_una;
    // A full segment out there and no small one: a small one goes (plain
    // Nagle would hold it until the full one is acknowledged).
    _ = a.send(pattern[0 .. mss + 100]);
    try expectEqual(@as(usize, 2), try countData(&a, n.now, &out));
    _ = a.send(pattern[0..50]);
    try expect(a.transmit(n.now, &out) == null); // the 100 are out there
    ackTo(&a, n.now, una +% mss); // the full one only
    try expect(a.transmit(n.now, &out) == null);
    ackTo(&a, n.now, una +% mss + 100);
    try expectEqual(@as(usize, 1), try countData(&a, n.now, &out));
}

/// An acknowledgment from `b`'s side to `a` up to `ack`, telling `wnd`.
fn windowTo(a: *Connection, now: u64, ack: u32, wnd: u32) void {
    a.receive(now, .{
        .src_port = B.port,
        .dst_port = A.port,
        .seq = a.rcv_nxt,
        .ack = ack,
        .flags = .{ .ack = true },
        .window = @intCast(wnd >> a.snd_wscale),
    });
}

/// The lengths of the segments of data `c` puts on the wire now.
fn dataLengths(c: *Connection, now: u64, out: *[1600]u8, lens: []usize) !usize {
    var k: usize = 0;
    for (0..64) |_| {
        const len = c.transmit(now, out) orelse break;
        const s = tcp.parse(out[0..len], c.local.addr, c.remote.addr).?;
        if (s.payload.len == 0) continue;
        lens[k] = s.payload.len;
        k += 1;
    }
    return k;
}

test "the sender's silly window: a small window waits for the window to open, or the override timer" {
    for ([_]bool{ true, false }) |sack| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        var n: Net = undefined;
        const una = try outstanding(&a, &b, &bufs, &n, 0, sack);
        defer free(&bufs);
        const mss: u32 = a.mss;
        var out: [1600]u8 = undefined;
        var lens: [16]usize = undefined;
        try expect(a.max_sndwnd > 60000);
        // The peer's window is a segment and a little: a segment goes, the
        // little does not (more is waiting), and nothing else is out, so
        // the override timer is set.
        windowTo(&a, n.now, una, mss + 300);
        try expectEqual(@as(usize, 3 * mss), a.send(pattern[0 .. 3 * mss]));
        try expectEqual(@as(usize, 1), try dataLengths(&a, n.now, &out, &lens));
        try expectEqual(@as(usize, mss), lens[0]);
        try expect(a.sws_deadline == null); // (something is out: its acknowledgment comes)
        windowTo(&a, n.now, una +% mss, 300);
        try expectEqual(@as(usize, 0), try dataLengths(&a, n.now, &out, &lens));
        const due = a.sws_deadline.?;
        try expect(due > n.now and due <= n.now + 1000);
        try expectEqual(@as(?u64, due), a.nextDeadline());
        // The window opens to a segment: it goes at once, no timer.
        windowTo(&a, n.now, una +% mss, mss);
        try expectEqual(@as(usize, 1), try dataLengths(&a, n.now, &out, &lens));
        try expect(lens[0] == mss and a.sws_deadline == null);
        // Small again, nothing out after its acknowledgment: at the
        // override timeout the little goes anyway.
        windowTo(&a, n.now, una +% 2 * mss, 300);
        try expectEqual(@as(usize, 0), try dataLengths(&a, n.now, &out, &lens));
        const t = a.sws_deadline.?;
        try expectEqual(@as(usize, 0), try dataLengths(&a, t - 1, &out, &lens));
        try expectEqual(@as(usize, 1), try dataLengths(&a, t, &out, &lens));
        try expect(lens[0] == 300 and a.sws_deadline == null);
        // The last of what was written (all there is) is Nagle's to decide.
        windowTo(&a, t, una +% 2 * mss + 300, mss);
        try expectEqual(@as(usize, 1), try dataLengths(&a, t, &out, &lens));
        try expectEqual(@as(usize, mss - 300), lens[0]);
        // A closed window is still probed, a byte, once it has been closed
        // for a retransmission timeout (RFC 1122, 4.2.2.17).
        windowTo(&a, t, una +% 3 * mss, 0);
        try expectEqual(@as(usize, 2 * mss), a.send(pattern[0 .. 2 * mss]));
        try expectEqual(@as(usize, 0), try dataLengths(&a, t, &out, &lens));
        const probe_at = a.nextDeadline().?;
        try expectEqual(t + a.rto, probe_at);
        try expectEqual(@as(usize, 1), try dataLengths(&a, probe_at, &out, &lens));
        try expectEqual(@as(usize, 1), lens[0]);
    }
}

test "the sender's silly window: half the largest window the peer told goes, small as it is" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    fillPattern();
    try pair(65536, &a, &b, &bufs);
    defer free(&bufs);
    var out: [1600]u8 = undefined;
    var lens: [16]usize = undefined;
    // A peer with a buffer of 1000 bytes, no options: its window is
    // never a segment, and half of it is worth sending.
    b.accept(0, B, A, .{ .src_port = A.port, .dst_port = B.port, .seq = 100, .flags = .{ .syn = true }, .window = 1000, .mss = 1460 }, 7000);
    _ = answer(&b, 0, &out);
    b.receive(1, .{ .src_port = A.port, .dst_port = B.port, .seq = 101, .ack = 7001, .flags = .{ .ack = true }, .window = 1000 });
    try expect(b.state == .established and b.max_sndwnd == 1000);
    try expectEqual(@as(usize, 3000), b.send(pattern[0..3000]));
    try expectEqual(@as(usize, 1), try dataLengths(&b, 1, &out, &lens));
    try expectEqual(@as(usize, 1000), lens[0]);
    // 600 of it acknowledged, the window as before: 600 more (over half).
    b.receive(2, .{ .src_port = A.port, .dst_port = B.port, .seq = 101, .ack = 7001 + 600, .flags = .{ .ack = true }, .window = 1000 });
    try expectEqual(@as(usize, 1), try dataLengths(&b, 2, &out, &lens));
    try expectEqual(@as(usize, 600), lens[0]);
    // 300 more: under half, and more waits: not yet.
    b.receive(3, .{ .src_port = A.port, .dst_port = B.port, .seq = 101, .ack = 7001 + 900, .flags = .{ .ack = true }, .window = 1000 });
    try expectEqual(@as(usize, 0), try dataLengths(&b, 3, &out, &lens));
}

test "the sender's silly window: with SACK the fraction of a segment the congestion window grew by waits" {
    for ([_]bool{ true, false }) |sack| {
        var a: Connection = undefined;
        var b: Connection = undefined;
        var bufs: [4][]u8 = undefined;
        var n: Net = undefined;
        _ = try outstanding(&a, &b, &bufs, &n, 4, sack);
        defer free(&bufs);
        const mss: u32 = a.mss;
        var out: [1600]u8 = undefined;
        var lens: [16]usize = undefined;
        a.cwnd = 4 * mss + 100;
        try expectEqual(@as(usize, 2 * mss), a.send(pattern[0 .. 2 * mss]));
        const k = try dataLengths(&a, n.now, &out, &lens);
        if (sack) {
            try expectEqual(@as(usize, 0), k); // a segment's room, or nothing
        } else {
            // NewReno sends the fraction: it brings a repeated
            // acknowledgment, which a window cut small needs.
            try expect(k == 1 and lens[0] == 100);
        }
    }
}

/// A program at `a` writes a request in two pieces and waits for the
/// answer, which the program at `b` writes when it has the whole request:
/// how long that takes, in the simulated milliseconds of `n`.
fn writeWriteRead(n: *Net) !u64 {
    const t0 = n.now;
    try expectEqual(@as(usize, 5), n.a.send("HEAD "));
    n.flush();
    try expectEqual(@as(usize, 5), n.a.send("body\n"));
    var answered = false;
    var got: usize = 0;
    var buf: [64]u8 = undefined;
    for (0..10_000) |_| {
        if (!answered and n.b.readable() == 10) {
            try expectEqual(@as(usize, 10), n.b.recv(&buf));
            try expect(std.mem.eql(u8, buf[0..10], "HEAD body\n"));
            _ = n.b.send("answer");
            answered = true;
        }
        got += n.a.recv(buf[got..]);
        if (got == 6) break;
        if (!try n.step()) break;
    }
    try expectEqual(@as(usize, 6), got);
    return n.now - t0;
}

test "write, write, read: Nagle and delayed acknowledgments cost one delay; NODELAY none" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    var n: Net = undefined;
    _ = try opened(65536, &a, &b, &bufs, &n);
    defer free(&bufs);
    // A new connection: the first "HEAD " is acknowledged at once (quick).
    try expect(try writeWriteRead(&n) < 10);
    // From then on the server is seen to answer, and waits for the whole
    // request before it does: "body" waits for the acknowledgment of
    // "HEAD ", which waits 40 ms for an answer that waits for "body".
    for (0..3) |_| {
        const took = try writeWriteRead(&n);
        try expect(took >= 40 and took < 50);
    }
    a.setNodelay(true);
    for (0..3) |_| try expect(try writeWriteRead(&n) < 10);
}

/// Pure acknowledgments the receiver sends while a megabyte goes one way,
/// with acknowledgments delayed up to `delack` (0: none delayed).
fn bulkPureAcks(delack: u64) !usize {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(65536, &a, &b, &bufs);
    defer free(&bufs);
    a.config.delack = delack;
    b.config.delack = delack;
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    n.pure_acks = .{ 0, 0 };
    const total = 1 << 20;
    var chunk: [4096]u8 = undefined;
    @memset(&chunk, 0x42);
    var sent: usize = 0;
    var got: usize = 0;
    for (0..1_000_000) |_| {
        if (got == total) break;
        sent += a.send(chunk[0..@min(chunk.len, total - sent)]);
        got += b.recv(&chunk);
        if (!try n.step()) break;
    }
    try expectEqual(@as(usize, total), got);
    return n.pure_acks[1];
}

test "a megabyte one way: about half as many acknowledgments as segments of data" {
    const now = try bulkPureAcks(0);
    const delayed = try bulkPureAcks(40);
    const segments = (1 << 20) / 1448;
    try expect(now >= segments - 10); // one each, at once
    try expect(delayed * 10 >= now * 4 and delayed * 10 <= now * 6);
}

// ---------------------------------------------------------------------
// SYN cookies

const cookie = tcp.cookie;
const key: cookie.Key = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };

test "a SYN cookie is accepted with the MSS it carries, taken down to the table's" {
    const now: u64 = 5 * cookie.PERIOD + 1234;
    const cases = [_][2]u16{
        .{ 1460, 1460 }, .{ 9000, 1460 }, .{ 1459, 1440 }, .{ 1440, 1440 },
        .{ 1400, 1300 }, .{ 1300, 1300 }, .{ 1299, 536 },  .{ 536, 536 },
        .{ 100, 536 }, // less than the least: the least (as Linux)
    };
    for (cases) |c| {
        for ([_]u32{ 0, 1, 0x7FFF_FFFF, 0xFFFF_FFFF, 0x1234_5678 }) |isn| {
            const v = cookie.make(&key, B, A, isn, c[0], now);
            try expectEqual(@as(?u16, c[1]), cookie.check(&key, B, A, isn, v, now));
        }
    }
}

test "a SYN cookie with any field changed is refused, and so is one too old or from the future" {
    const now: u64 = 7 * cookie.PERIOD + 10;
    const isn: u32 = 0xDEAD_BEEF;
    const v = cookie.make(&key, B, A, isn, 1460, now);
    try expect(cookie.check(&key, B, A, isn, v, now) != null);
    // Another end, another number of the peer's, another key.
    const other_addr: tcp.Endpoint = .{ .addr = A.addr +% 1, .port = A.port };
    const other_port: tcp.Endpoint = .{ .addr = A.addr, .port = A.port +% 1 };
    try expect(cookie.check(&key, B, other_addr, isn, v, now) == null);
    try expect(cookie.check(&key, B, other_port, isn, v, now) == null);
    try expect(cookie.check(&key, other_addr, A, isn, v, now) == null);
    try expect(cookie.check(&key, .{ .addr = B.addr, .port = B.port + 1 }, A, isn, v, now) == null);
    try expect(cookie.check(&key, .{ .addr = B.addr +% 1, .port = B.port }, A, isn, v, now) == null);
    try expect(cookie.check(&key, A, B, isn, v, now) == null); // the ends swapped
    try expect(cookie.check(&key, B, A, isn +% 1, v, now) == null);
    var other_key = key;
    other_key[3] ^= 0x40;
    try expect(cookie.check(&other_key, B, A, isn, v, now) == null);
    // Any one bit of the cookie; but for the lowest two, which only move
    // the MSS's index (as in Linux's: the peer's own SYN says its MSS
    // anyway), never to the MSS it was made with.
    for (0..32) |bit| {
        const got = cookie.check(&key, B, A, isn, v ^ (@as(u32, 1) << @intCast(bit)), now);
        if (bit >= 2) try expect(got == null) else try expect(got != @as(?u16, 1460));
    }
    // Its age: this step and the next, not the one after, nor before it was made.
    try expect(cookie.check(&key, B, A, isn, v, now + cookie.PERIOD) != null);
    try expect(cookie.check(&key, B, A, isn, v, now + 2 * cookie.PERIOD) == null);
    try expect(cookie.check(&key, B, A, isn, v, now + 300 * cookie.PERIOD) == null);
    try expect(cookie.check(&key, B, A, isn, v, now - cookie.PERIOD) == null);
    // Random values pass a check by chance about four times in 2^24.
    var prng = std.Random.DefaultPrng.init(0x636f6f6b);
    var passed: usize = 0;
    for (0..200_000) |_| passed += @intFromBool(cookie.check(&key, B, A, isn, prng.random().int(u32), now) != null);
    try expect(passed <= 2);
}

test "the options a cookie's timestamp carries, and the timestamp is never later than now" {
    for ([_]u64{ 0, 63, 64, 1000, 0xFFFF_FFFF, 0x1_0000_0005 }) |now| {
        for ([_]?u8{ null, 0, 1, 7, 14 }) |w| {
            for ([_]bool{ false, true }) |sack| {
                const ts = cookie.timestamp(now, w, sack);
                const t: u32 = @truncate(now);
                try expect(t -% ts < 64);
                const o = cookie.options(ts);
                try expectEqual(w, o.wscale);
                try expectEqual(sack, o.sack);
            }
        }
    }
    try expectEqual(@as(?u8, null), cookie.options(0x3F).wscale); // 15: none
}

/// `a` opens to `b`, which is a listener that keeps nothing: it answers
/// with a cookie, and `b` is made from the ACK. `syn_change` alters the
/// SYN on its way (to take options off).
fn cookieHandshake(n: *Net, syn_change: *const fn (*tcp.Segment) void) !void {
    var buf: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    n.a.connect(n.now, A, B, 0xFFFF_FF00);
    var len = n.a.transmit(n.now, &buf).?;
    var syn = tcp.parse(buf[0..len], A.addr, B.addr).?;
    syn_change(&syn);
    const iss = cookie.make(&key, B, A, syn.seq, syn.mss orelse 536, n.now);
    len = cookie.writeSynAck(&out, syn, B, A, iss, n.b.rx.buf.len, n.now);
    n.now += 1;
    n.a.receive(n.now, tcp.parse(out[0..len], B.addr, A.addr).?);
    try expectEqual(tcp.State.established, n.a.state);
    len = n.a.transmit(n.now, &buf).?;
    const ack = tcp.parse(buf[0..len], A.addr, B.addr).?;
    try expect(ack.flags.ack and !ack.flags.syn);
    n.now += 1;
    const mss = cookie.check(&key, B, A, ack.seq -% 1, ack.ack -% 1, n.now).?;
    n.b.acceptCookie(n.now, B, A, ack, ack.ack -% 1, mss);
    try expectEqual(tcp.State.established, n.b.state);
}

fn keepAll(_: *tcp.Segment) void {}
fn noTimestamps(s: *tcp.Segment) void {
    s.ts = null;
}
fn smallMss(s: *tcp.Segment) void {
    s.mss = 1400;
}

test "a connection made from a cookie: the options carried by the timestamp, data both ways" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(256 * 1024, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b, .now = 3 * cookie.PERIOD };
    try cookieHandshake(&n, keepAll);
    // As the handshake a listener keeps would have agreed.
    try expect(b.ts_ok and a.ts_ok and b.sack_ok and a.sack_ok);
    try expectEqual(@as(u4, 3), b.snd_wscale); // a's: 256 KiB
    try expectEqual(@as(u4, 3), b.rcv_wscale);
    try expectEqual(@as(u4, 3), a.snd_wscale);
    try expectEqual(@as(u16, 1460 - 12), b.mss);
    try expectEqual(@as(u32, 181 * 1448), b.snd_wnd); // (256 KiB in whole segments)
    try exchange(&n, 300_000);
    a.close();
    b.close();
    try n.until(.closed, .closed);
}

test "a connection made from a cookie without timestamps: no window scale, no SACK; the MSS of the table" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(256 * 1024, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try cookieHandshake(&n, noTimestamps);
    try expect(!b.ts_ok and !a.ts_ok and !b.sack_ok and !a.sack_ok);
    try expect(b.snd_wscale == 0 and b.rcv_wscale == 0 and a.snd_wscale == 0 and a.rcv_wscale == 0);
    try expectEqual(@as(u16, 1460), b.mss);
    try exchange(&n, 100_000);

    try pairAgain(&a, &b, &bufs);
    n = .{ .a = &a, .b = &b };
    try cookieHandshake(&n, smallMss);
    try expectEqual(@as(u16, 1300 - 12), b.mss); // 1400 said, 1300 kept
    try exchange(&n, 100_000);
}

test "listeners that share a port: the same ends pick the same one, and many ends all of them alike" {
    // A key that is always this one, and ends that are always these: what
    // is counted below is the same in every run.
    const fixed_key: [16]u8 = "MyOS reuseport!!".*;
    const local: tcp.Endpoint = .{ .addr = 0x7F00_0001, .port = 8080 };
    const ENDS = 4096;
    for ([_]u64{ 2, 3, 4, 8 }) |n| {
        var got: [8]u32 = @splat(0);
        for (0..ENDS) |i| {
            // Clients as they come: a few addresses, ports one after another.
            const remote: tcp.Endpoint = .{ .addr = 0x0A00_0000 + @as(u32, @intCast(i % 7)), .port = @intCast(32768 + i) };
            const pick = tcp.pickAmong(tcp.endsHash(&fixed_key, local, remote), n);
            try expect(pick < n);
            try expectEqual(pick, tcp.pickAmong(tcp.endsHash(&fixed_key, local, remote), n)); // the same ends, the same one
            got[@intCast(pick)] += 1;
        }
        // Each within 15% of its share.
        const share = ENDS / n;
        for (got[0..@intCast(n)]) |count| {
            try expect(count * 100 >= share * 85 and count * 100 <= share * 115);
        }
    }
    // Another key spreads the same ends otherwise (the key matters), and
    // another port or address is another connection.
    const other: [16]u8 = "another key 1234".*;
    const remote: tcp.Endpoint = .{ .addr = 0x0A00_0001, .port = 40000 };
    var differ: u32 = 0;
    for (0..64) |i| {
        const r: tcp.Endpoint = .{ .addr = remote.addr, .port = remote.port + @as(u16, @intCast(i)) };
        differ += @intFromBool(tcp.endsHash(&fixed_key, local, r) != tcp.endsHash(&other, local, r));
    }
    try expectEqual(@as(u32, 64), differ);
    try expect(tcp.endsHash(&fixed_key, local, remote) != tcp.endsHash(&fixed_key, .{ .addr = local.addr, .port = 8081 }, remote));
    try expect(tcp.endsHash(&fixed_key, local, remote) != tcp.endsHash(&fixed_key, local, .{ .addr = 0x0A00_0002, .port = 40000 }));
}

test "two window updates that say nothing else, come the wrong way round: the larger window stays" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(4096, &a, &b, &bufs);
    defer free(&bufs);
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    // Nobody reads: the window closes.
    var data: [12_000]u8 = undefined;
    for (&data, 0..) |*d, i| d.* = @truncate(i *% 17);
    var sent: usize = a.send(&data);
    for (0..2000) |_| {
        sent += a.send(data[sent..]);
        if (b.readable() == 4096 and a.snd_wnd == 0) break;
        _ = try n.step();
    }
    try expectEqual(@as(u32, 0), a.snd_wnd);
    // The reader read: "open again", with the numbers "closed" had. Then
    // "closed" once more, which was sent before it and comes after it (two
    // CPUs taking in the segments of one connection over loopback do
    // that): it is the older one, and is not taken.
    const update: tcp.Segment = .{
        .src_port = B.port,
        .dst_port = A.port,
        .seq = a.rcv_nxt,
        .ack = a.snd_una,
        .flags = .{ .ack = true },
        .window = @intCast(@as(u32, 4096) >> a.snd_wscale),
    };
    a.receive(n.now, update);
    try expectEqual(@as(u32, 4096), a.snd_wnd);
    var closed = update;
    closed.window = 0;
    a.receive(n.now, closed);
    try expectEqual(@as(u32, 4096), a.snd_wnd);
    // One that acknowledges more is newer whatever its window says.
    if (a.snd_nxt != a.snd_una) {
        var newer = closed;
        newer.ack = a.snd_una +% 1;
        a.receive(n.now, newer);
        try expectEqual(@as(u32, 0), a.snd_wnd);
    }
}

test "a connection its program let go of does not wait for the peer's end for ever; one still held does" {
    var a: Connection = undefined;
    var b: Connection = undefined;
    var bufs: [4][]u8 = undefined;
    try pair(8192, &a, &b, &bufs);
    defer free(&bufs);
    a.config.fin_timeout = 3000;
    var n: Net = .{ .a = &a, .b = &b };
    try handshake(&n, 1, 2);
    // Closed and let go of: our FIN is acknowledged, and the peer, which
    // never closes, sends none of its own.
    a.close();
    try n.until(.fin_wait_2, .close_wait);
    try expectEqual(@as(?u64, null), a.fin_wait_deadline);
    a.letGo(n.now);
    const let_go_at = n.now;
    try expectEqual(@as(?u64, let_go_at + 3000), a.nextDeadline());
    // Given up when the time is over, and not before; without an error
    // and without a word to the peer.
    try n.until(.closed, .close_wait);
    try expect(n.now >= let_go_at + 3000 and n.now < let_go_at + 3000 + 500);
    try expectEqual(@as(?tcp.Error, null), a.err);

    // Let go of before the FIN is acknowledged: the time runs from when
    // it is.
    var c: Connection = undefined;
    var d: Connection = undefined;
    var more: [4][]u8 = undefined;
    try pair(8192, &c, &d, &more);
    defer free(&more);
    c.config.fin_timeout = 3000;
    var m: Net = .{ .a = &c, .b = &d };
    try handshake(&m, 3, 4);
    c.close();
    c.letGo(m.now);
    try expectEqual(@as(?u64, null), c.fin_wait_deadline);
    try m.until(.fin_wait_2, .close_wait);
    try expect(c.fin_wait_deadline != null);
    // The peer ends its side in time: TIME-WAIT as ever, the limit gone.
    d.close();
    try m.until(.time_wait, .closed);
    try expectEqual(@as(?u64, null), c.fin_wait_deadline);
    try m.until(.closed, .closed);

    // Closed for writing but still held (a program that reads on after
    // `shutdown`): it waits for the peer as long as the peer likes.
    var e: Connection = undefined;
    var f: Connection = undefined;
    var last: [4][]u8 = undefined;
    try pair(8192, &e, &f, &last);
    defer free(&last);
    e.config.fin_timeout = 3000;
    var k: Net = .{ .a = &e, .b = &f };
    try handshake(&k, 5, 6);
    e.close();
    try k.until(.fin_wait_2, .close_wait);
    try expectEqual(@as(?u64, null), e.nextDeadline());
    try expectEqual(@as(usize, 4), f.send("late"));
    try k.until(.fin_wait_2, .close_wait);
    var buf: [8]u8 = undefined;
    try expectEqual(@as(usize, 4), e.recv(&buf));
}

// ---- Local ports chosen for `connect`, `bind` and `listen` (NET-21) ----

/// A set of ports, for `taken`: those refused.
const PortSet = struct {
    bits: std.StaticBitSet(65536) = .empty,

    fn taken(self: *const PortSet, port: u16) bool {
        return self.bits.isSet(port);
    }
};
const no_ports: PortSet = .{};

fn testPorts() tcp.LocalPorts {
    var lp: tcp.LocalPorts = .{};
    for (&lp.key, 0..) |*b, i| b.* = @intCast(i * 7 + 3);
    return lp;
}

const PEER: tcp.Endpoint = .{ .addr = net.ip(10, 0, 2, 2), .port = 80 };
const HERE = net.ip(10, 0, 2, 15);

test "connections to one peer: no port again before the range has gone round" {
    const lp = try testing.allocator.create(tcp.LocalPorts);
    defer testing.allocator.destroy(lp);
    lp.* = testPorts();
    var rng = std.Random.DefaultPrng.init(1);
    // When each port was last given, and how far the walk had gone.
    var last: [65536]?u32 = @splat(null);
    var walked: u64 = 0;
    var prev: ?u16 = null;
    for (0..10_000) |n| {
        const port = lp.connectPort(HERE, PEER, &no_ports, PortSet.taken, rng.random().int(u32)).?;
        try expect(port >= tcp.PORT_FIRST and port <= tcp.PORT_LAST);
        try expect(port % 2 == 0); // connections take even ports
        if (prev) |p| {
            // On from the last one, by 2 to 16.
            const step = (@as(u32, port) + tcp.PORT_COUNT - p) % tcp.PORT_COUNT;
            try expect(step >= 2 and step <= 16 and step % 2 == 0);
            walked += step;
        }
        if (last[port]) |w| try expect(walked - w >= tcp.PORT_COUNT);
        // (A random port each time, as before, comes again within some
        // 200 connections: one of 14116 even ones, as birthdays go.)
        last[port] = @intCast(walked);
        prev = port;
        _ = n;
    }
    try expect(walked > tcp.PORT_COUNT); // the range went round
}

test "connections to one peer: at the least, two ports on each time" {
    var lp = testPorts();
    const first = lp.connectPort(HERE, PEER, &no_ports, PortSet.taken, 0).?;
    for (1..20_000) |i| {
        const port = lp.connectPort(HERE, PEER, &no_ports, PortSet.taken, 0).?;
        try expectEqual(@as(u32, @intCast((first - tcp.PORT_FIRST + 2 * i) % tcp.PORT_COUNT + tcp.PORT_FIRST)), port);
    }
    // The most at random: sixteen.
    var at = lp.connectPort(HERE, PEER, &no_ports, PortSet.taken, 7).?;
    for (0..100) |_| {
        const port = lp.connectPort(HERE, PEER, &no_ports, PortSet.taken, 7).?;
        try expectEqual((at - tcp.PORT_FIRST + 16) % tcp.PORT_COUNT + tcp.PORT_FIRST, port);
        at = port;
    }
}

test "two peers: ports that tell nothing of each other" {
    var lp = testPorts();
    // A peer whose counter is another one.
    var other: tcp.Endpoint = .{ .addr = PEER.addr, .port = 443 };
    while (lp.peerHash(HERE, other) % tcp.LocalPorts.SLOTS == lp.peerHash(HERE, PEER) % tcp.LocalPorts.SLOTS) other.port += 1;
    const a0 = lp.connectPort(HERE, PEER, &no_ports, PortSet.taken, 0).?;
    const b0 = lp.connectPort(HERE, other, &no_ports, PortSet.taken, 0).?;
    try expect(a0 != b0);
    // A thousand to the other peer move the first one's walk not at all:
    // its next port is the one after its last.
    for (0..1000) |_| _ = lp.connectPort(HERE, other, &no_ports, PortSet.taken, 0).?;
    try expectEqual(a0 + 2, lp.connectPort(HERE, PEER, &no_ports, PortSet.taken, 0).?);
    // Another key (another boot): somewhere else for the same peer.
    var lp2 = testPorts();
    lp2.key[0] ^= 1;
    var fresh = testPorts();
    try expect(lp2.connectPort(HERE, PEER, &no_ports, PortSet.taken, 0).? != fresh.connectPort(HERE, PEER, &no_ports, PortSet.taken, 0).?);
    // Another address of ours, or another port of the peer: another start.
    var lp3 = testPorts();
    var lp4 = testPorts();
    try expect(lp3.connectPort(net.ip(127, 0, 0, 1), PEER, &no_ports, PortSet.taken, 0).? != lp4.connectPort(HERE, PEER, &no_ports, PortSet.taken, 0).?);
}

test "a port whose four ends are taken (TIME-WAIT too) is passed over" {
    var lp = testPorts();
    var probe = lp; // where the walk would go
    const next = probe.connectPort(HERE, PEER, &no_ports, PortSet.taken, 0).?;
    var set: PortSet = .{};
    set.bits.set(next); // a connection of those ends sits out TIME-WAIT
    set.bits.set(next + 2);
    const got = lp.connectPort(HERE, PEER, &set, PortSet.taken, 0).?;
    try expectEqual(next + 4, got);
    // And the walk goes on after it, not back to the ones passed over.
    try expectEqual(next + 6, lp.connectPort(HERE, PEER, &no_ports, PortSet.taken, 0).?);
}

test "the range's ends; odd ports when the even ones are gone; none: null (EADDRNOTAVAIL)" {
    var lp = testPorts();
    const set = try testing.allocator.create(PortSet);
    defer testing.allocator.destroy(set);
    set.* = .{};
    // Every even port taken: an odd one.
    var p: u32 = tcp.PORT_FIRST;
    while (p <= tcp.PORT_LAST) : (p += 2) set.bits.set(p);
    try expect(lp.connectPort(HERE, PEER, set, PortSet.taken, 0).? % 2 == 1);
    // Everything but the last port: the last.
    p = tcp.PORT_FIRST;
    while (p <= tcp.PORT_LAST) : (p += 1) set.bits.set(p);
    set.bits.unset(tcp.PORT_LAST);
    try expectEqual(tcp.PORT_LAST, lp.connectPort(HERE, PEER, set, PortSet.taken, 3).?);
    try expectEqual(tcp.PORT_LAST, tcp.listenPort(set, PortSet.taken, 12345).?);
    try expectEqual(tcp.PORT_LAST, tcp.anyPort(set, PortSet.taken, 999).?);
    // Everything but the first.
    set.bits.set(tcp.PORT_LAST);
    set.bits.unset(tcp.PORT_FIRST);
    try expectEqual(tcp.PORT_FIRST, lp.connectPort(HERE, PEER, set, PortSet.taken, 3).?);
    try expectEqual(tcp.PORT_FIRST, tcp.listenPort(set, PortSet.taken, 12345).?);
    try expectEqual(tcp.PORT_FIRST, tcp.anyPort(set, PortSet.taken, 999).?);
    // Nothing: none, and nothing outside the range was offered.
    set.bits.set(tcp.PORT_FIRST);
    try expectEqual(@as(?u16, null), lp.connectPort(HERE, PEER, set, PortSet.taken, 3));
    try expectEqual(@as(?u16, null), tcp.listenPort(set, PortSet.taken, 12345));
    try expectEqual(@as(?u16, null), tcp.anyPort(set, PortSet.taken, 999));
    try expectEqual(@as(u32, 28232), tcp.PORT_COUNT); // Linux's 32768-60999
}

test "a connection to one of our own ports is never given that port: it would open onto itself" {
    const lp = try testing.allocator.create(tcp.LocalPorts);
    defer testing.allocator.destroy(lp);
    const set = try testing.allocator.create(PortSet);
    defer testing.allocator.destroy(set);
    const loopback = net.ip(127, 0, 0, 1);
    // Every even port taken: the walk is among the odd ones, where a
    // listener's port (`listenPort`, closed now) is. Every odd port but
    // that one taken too: none is left (EADDRNOTAVAIL), not that one.
    for ([_]u16{ tcp.PORT_FIRST + 1, 40_001, tcp.PORT_LAST }) |closed| {
        lp.* = testPorts();
        set.* = .{};
        var p: u32 = tcp.PORT_FIRST;
        while (p <= tcp.PORT_LAST) : (p += 1) {
            if (p != closed) set.bits.set(p);
        }
        const self: tcp.Endpoint = .{ .addr = loopback, .port = closed };
        try expectEqual(@as(?u16, null), lp.connectPort(loopback, self, set, PortSet.taken, 0));
        // The same port of another machine: that one is ours to take.
        try expectEqual(@as(?u16, closed), lp.connectPort(loopback, .{ .addr = net.ip(10, 0, 2, 2), .port = closed }, set, PortSet.taken, 0));
        // Odd ports free: one of them, never the peer's.
        set.* = .{};
        p = tcp.PORT_FIRST;
        while (p <= tcp.PORT_LAST) : (p += 2) set.bits.set(p);
        for (0..tcp.PORT_COUNT) |_| try expect(lp.connectPort(loopback, self, set, PortSet.taken, 0).? != closed);
    }
}

test "bind and listen to port 0: odd ports at random, even ones once those are gone" {
    var seen: std.StaticBitSet(65536) = .empty;
    var rng = std.Random.DefaultPrng.init(7);
    var distinct: usize = 0;
    for (0..1000) |_| {
        const port = tcp.listenPort(&no_ports, PortSet.taken, rng.random().int(u32)).?;
        try expect(port % 2 == 1 and port >= tcp.PORT_FIRST and port <= tcp.PORT_LAST);
        if (!seen.isSet(port)) distinct += 1;
        seen.set(port);
    }
    try expect(distinct > 900); // at random, not in order
    const set = try testing.allocator.create(PortSet);
    defer testing.allocator.destroy(set);
    set.* = .{};
    var p: u32 = tcp.PORT_FIRST + 1;
    while (p <= tcp.PORT_LAST) : (p += 2) set.bits.set(p);
    try expect(tcp.listenPort(set, PortSet.taken, 5).? % 2 == 0);
    // UDP: anywhere in the range.
    const u = tcp.anyPort(&no_ports, PortSet.taken, 0).?;
    try expectEqual(tcp.PORT_FIRST, u);
}
