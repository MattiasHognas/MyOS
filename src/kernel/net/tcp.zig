//! TCP (RFC 9293), MyOS's own: segments read and written, and one
//! connection's state machine. No kernel dependencies and no allocation:
//! the stack (`stack.zig`) owns the connections, their buffers, the
//! tables and the timers; this is the protocol, tested on the host with
//! scripted exchanges, a lossy wire between two connections, and a fuzzer
//! on received segments (`tests/host/tcp_test.zig`). smoltcp's state
//! machine was the reference for its shape (`docs/design-beyond-linux.md`,
//! decision 2).
//!
//! How it is driven: the owner gives it what came (`receive`), what the
//! program wants (`send`, `recv`, `close`, `abort`), and asks it what to
//! put on the wire (`transmit`, one segment per call until it says none).
//! Time is a number of milliseconds the owner passes in; `nextDeadline`
//! says when `transmit` must be asked again though nothing happened (a
//! retransmission, the end of TIME-WAIT, a keepalive, an acknowledgment
//! that waited long enough).
//!
//! What it does: the three-way handshake from either side, data both
//! ways with the receiver's window, retransmission with the timeout of
//! RFC 6298 and exponential backoff, NewReno congestion control with fast
//! retransmit and fast recovery (RFC 5681, 6582), window scaling and
//! timestamps with PAWS (RFC 7323), probes of a closed window, keepalive,
//! the closing handshakes with a real TIME-WAIT, and resets checked as
//! RFC 5961 says. Segments that arrive out of order are kept in the
//! receive buffer at their place (a fixed list of the ranges held) and
//! told to the sender with SACK (RFC 2018); what the peer says it holds
//! is not sent again.
//!
//! With SACK agreed, loss is found by RACK (RFC 8985) and repaired by
//! the scoreboard of RFC 6675 (the ranges the peer holds). When each part
//! of what is on the wire was sent is kept (`SentRuns`); a segment is lost
//! when something sent after it has been acknowledged or SACKed and a
//! round trip and the reordering window have gone by since it was sent
//! (a timer waits out the rest). The window is a quarter of the least
//! round trip (more after D-SACKs), and nothing while no reordering has
//! been seen and three segments are SACKed, which is all that is left of
//! RFC 6675's count of three. So a segment that is only late is not sent
//! again, and a copy sent again that is lost is found too. Recovery starts
//! when anything is lost; while it lasts what goes is what `pipe` (what is
//! taken to be on the wire) leaves of the congestion window, chosen by
//! `nextSeg` (what is lost, then new data), and the window falls to half
//! of what was out by Proportional Rate Reduction (RFC 6937): a segment
//! for every two delivered while the pipe is above that, and after further
//! losses back up to it no faster than what is delivered and a segment
//! (its Slow Start Reduction Bound); no pause at the start, no burst at
//! the end. At the tail, where nothing
//! sent after a loss comes back to tell of it, a probe (TLP, RFC 8985
//! section 7) goes two round trips after the last acknowledgment, before
//! the retransmission timeout: new data, or the last segment again, and
//! its SACK finds the loss. Before recovery, while repeated
//! acknowledgments come, new data goes as `pipe` allows (Limited
//! Transmit), so that a small window finds its loss without a timeout. A
//! timeout takes everything the peer does not hold to be lost: it is sent
//! again from `snd_una` as the window grows, what the peer holds skipped
//! (still counted as on the wire), and no recovery starts before what was
//! sent until then is acknowledged. Without SACK it is NewReno, as above.
//! Pure acknowledgments carry the highest sequence number sent (as BSD),
//! so that one never looks old to a peer after a timeout here.
//!
//! D-SACK (RFC 2883): data that comes a second time (all old, the old
//! start of a segment, or what is held already) is told once, in the
//! first SACK block, before the range that holds it. A sender's D-SACK is
//! recognised (below the acknowledgment, or inside the second block) and
//! taken for nothing held; when it says every segment sent again in a
//! recovery came twice, the recovery was not needed (the first copies
//! were late) and its window cut is undone, as Linux does (RFC 3708's
//! rule; up to eight segments sent again are remembered, a D-SACK counts
//! once for each and never for a copy the network made of a segment not
//! sent again; a timeout is not undone). A FIN that comes beyond a gap is
//! kept where it is and taken when the gap is filled; nothing beyond it
//! is taken.
//!
//! Acknowledgments of data are delayed (RFC 1122 4.2.3.2, RFC 5681 4.2):
//! one waits up to 40 ms for data of ours to ride on, and goes at once
//! when more than a full segment is unacknowledged (every second one),
//! for data out of order, data that fills a gap, data that was here
//! already, a FIN, a window that opens by enough to matter, and for the
//! first segments of a connection (quick acknowledgments, as Linux:
//! sixteen at the most, ended as soon as the connection is seen to answer
//! what comes, which then carries them). Small writes are gathered by
//! Nagle's rule with Minshall's change, as Linux has it: a segment
//! smaller than the MSS waits while another such is unacknowledged,
//! unless `nodelay` (`TCP_NODELAY`) is set or it carries the FIN. Both
//! at once cost a program that writes twice and then waits for an
//! answer the delay of one acknowledgment (the host tests show it), as
//! on every system that has them: such programs set `TCP_NODELAY`.
//!
//! The silly window syndrome is avoided on both sides (RFC 1122,
//! 4.2.3.3 and 4.2.3.4). The window told is the room in whole segments
//! (or halves of the buffer, if those are less), its right edge never
//! moved back: no small window is offered. New data less than a segment,
//! with more waiting, goes only if it is half the largest window the peer
//! has told, or, with nothing on the wire to bring an acknowledgment,
//! after an override timer (at most a second); with SACK that holds for
//! the congestion window too, which counts bytes. What is all there is,
//! Nagle's rule decides; a closed window is still probed a byte at a
//! time.
//!
//! A listener that cannot keep another half-open connection answers
//! with a SYN cookie (`cookie`) and keeps nothing; the ACK that brings it
//! back makes the connection (`acceptCookie`), with its window scale and
//! SACK if the peer has timestamps to carry them.
//!
//! Scripts in packetdrill's language play exchanges against it on the
//! host (`tests/tcp-scripts/`, `tests/host/tcp_script.zig`).

const std = @import("std");
const packet = @import("packet.zig");

const Ip = packet.Ip;

pub const HEADER = 20;
/// The most options this writes, and all a header has room for:
/// timestamps and three SACK blocks (12 + 28), or four blocks without
/// timestamps (36); a SYN's MSS, window scale, SACK-permitted and
/// timestamps take 24.
pub const MAX_OPTIONS = 40;
/// The most SACK blocks an option holds (RFC 2018: 2 + 8 each in 40 bytes).
pub const MAX_SACK_BLOCKS = 4;
/// What fits in an Ethernet frame after the IPv4 and TCP headers.
pub const DEFAULT_MSS: u16 = 1460;
/// What a peer that names no MSS is taken to accept (RFC 9293, 3.7.1).
const PEER_DEFAULT_MSS: u16 = 536;

/// A segment's control bits.
pub const Flags = packed struct(u8) {
    fin: bool = false,
    syn: bool = false,
    rst: bool = false,
    psh: bool = false,
    ack: bool = false,
    urg: bool = false,
    ece: bool = false,
    cwr: bool = false,
};

/// The timestamps option (RFC 7323): our clock, and the peer's echoed.
pub const Timestamps = struct { val: u32, ecr: u32 };

/// Sequence numbers `left` up to (not including) `right` that a receiver
/// holds beyond what it has acknowledged (RFC 2018). As read from the
/// wire it is only what a peer said: checked before it is used.
pub const SackBlock = struct { left: u32, right: u32 };

/// A segment as read from the wire, or as it is to be written.
pub const Segment = struct {
    src_port: u16,
    dst_port: u16,
    seq: u32,
    ack: u32 = 0,
    flags: Flags,
    window: u16,
    mss: ?u16 = null,
    wscale: ?u8 = null,
    ts: ?Timestamps = null,
    sack_permitted: bool = false,
    /// The SACK blocks, the first `sack_count` of them.
    sack: [MAX_SACK_BLOCKS]SackBlock = @splat(.{ .left = 0, .right = 0 }),
    sack_count: u8 = 0,
    payload: []const u8 = &.{},

    /// The sequence numbers it takes: its data, and one each for SYN and FIN.
    pub fn seqLen(self: *const Segment) u32 {
        return @as(u32, @intCast(self.payload.len)) + @intFromBool(self.flags.syn) + @intFromBool(self.flags.fin);
    }
};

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

/// Read a segment that came from `src` to `dst` (for the checksum). Null
/// if it is short, its header length is wrong, an option runs past the
/// header, or the checksum fails.
pub fn parse(p: []const u8, src: Ip, dst: Ip) ?Segment {
    if (p.len < HEADER or p.len > 0xFFFF) return null;
    const header = @as(usize, p[12] >> 4) * 4;
    if (header < HEADER or header > p.len) return null;
    if (packet.checksum(p, packet.pseudoSum(src, dst, packet.PROTO_TCP, @intCast(p.len))) != 0) return null;
    var s: Segment = .{
        .src_port = get16(p, 0),
        .dst_port = get16(p, 2),
        .seq = get32(p, 4),
        .ack = get32(p, 8),
        .flags = @bitCast(p[13]),
        .window = get16(p, 14),
        .payload = p[header..],
    };
    var at: usize = HEADER;
    while (at < header) {
        const kind = p[at];
        if (kind == 0) break; // end of the options
        if (kind == 1) { // padding
            at += 1;
            continue;
        }
        if (at + 2 > header) return null;
        const len: usize = p[at + 1];
        if (len < 2 or at + len > header) return null;
        switch (kind) {
            2 => if (len == 4) {
                s.mss = get16(p, at + 2);
            } else return null,
            3 => if (len == 3) {
                s.wscale = @min(p[at + 2], 14); // more than 14 is taken as 14 (RFC 7323, 2.3)
            } else return null,
            4 => if (len == 2) {
                s.sack_permitted = true;
            } else return null,
            // SACK: two bytes and eight for each block, one at the least
            // (four at the most fit in a header). The blocks are not
            // checked here: only the connection knows what makes sense.
            5 => if (len >= 10 and (len - 2) % 8 == 0) {
                const count = @min((len - 2) / 8, MAX_SACK_BLOCKS);
                for (0..count) |i| s.sack[i] = .{ .left = get32(p, at + 2 + 8 * i), .right = get32(p, at + 6 + 8 * i) };
                s.sack_count = @intCast(count);
            } else return null,
            8 => if (len == 10) {
                s.ts = .{ .val = get32(p, at + 2), .ecr = get32(p, at + 6) };
            } else return null,
            else => {}, // unknown: skipped by its length
        }
        at += len;
    }
    return s;
}

/// Write `s` with its options and payload into `buf` as a segment from
/// `src` to `dst`; its length. `buf` holds at least `HEADER + MAX_OPTIONS`
/// and the payload.
pub fn write(buf: []u8, s: *const Segment, src: Ip, dst: Ip) usize {
    // (The header in a function of its own, which has returned when the
    // checksum is summed: in a Debug build its frame is large, a slot for
    // each value of each statement.)
    const at = writeHeader(buf, s);
    // (The payload may lie in `buf` itself, after where it goes: a
    // connection reads its data to the place after the longest header.)
    std.mem.copyForwards(u8, buf[at..][0..s.payload.len], s.payload);
    const len = at + s.payload.len;
    put16(buf, 16, packet.checksum(buf[0..len], packet.pseudoSum(src, dst, packet.PROTO_TCP, @intCast(len))));
    return len;
}

/// `write`'s header and options, with the checksum 0; their length.
fn writeHeader(buf: []u8, s: *const Segment) usize {
    var at: usize = HEADER;
    if (s.mss) |m| {
        buf[at] = 2;
        buf[at + 1] = 4;
        put16(buf, at + 2, m);
        at += 4;
    }
    if (s.wscale) |w| {
        buf[at] = 1;
        buf[at + 1] = 3;
        buf[at + 2] = 3;
        buf[at + 3] = w;
        at += 4;
    }
    if (s.sack_permitted) {
        buf[at] = 1;
        buf[at + 1] = 1;
        buf[at + 2] = 4;
        buf[at + 3] = 2;
        at += 4;
    }
    if (s.ts) |t| {
        buf[at] = 1;
        buf[at + 1] = 1;
        buf[at + 2] = 8;
        buf[at + 3] = 10;
        put32(buf, at + 4, t.val);
        put32(buf, at + 8, t.ecr);
        at += 12;
    }
    // As many blocks as there is room for in the header after the rest.
    const blocks: usize = @min(@min(s.sack_count, MAX_SACK_BLOCKS), (HEADER + MAX_OPTIONS - at -| 4) / 8);
    if (blocks != 0) {
        buf[at] = 1;
        buf[at + 1] = 1;
        buf[at + 2] = 5;
        buf[at + 3] = @intCast(2 + 8 * blocks);
        for (s.sack[0..blocks], 0..) |b, i| {
            put32(buf, at + 4 + 8 * i, b.left);
            put32(buf, at + 8 + 8 * i, b.right);
        }
        at += 4 + 8 * blocks;
    }
    put16(buf, 0, s.src_port);
    put16(buf, 2, s.dst_port);
    put32(buf, 4, s.seq);
    put32(buf, 8, s.ack);
    buf[12] = @intCast((at / 4) << 4);
    buf[13] = @bitCast(s.flags);
    put16(buf, 14, s.window);
    put16(buf, 16, 0);
    put16(buf, 18, 0);
    return at;
}

/// The reset that answers `s`, which came from `src` to `dst` for no
/// connection there is (RFC 9293, 3.10.7.1), written into `buf`; null if
/// `s` is a reset itself (never answered).
pub fn writeReset(buf: []u8, s: Segment, src: Ip, dst: Ip) ?usize {
    if (s.flags.rst) return null;
    const answer: Segment = if (s.flags.ack)
        .{ .src_port = s.dst_port, .dst_port = s.src_port, .seq = s.ack, .flags = .{ .rst = true }, .window = 0 }
    else
        .{ .src_port = s.dst_port, .dst_port = s.src_port, .seq = 0, .ack = s.seq +% s.seqLen(), .flags = .{ .rst = true, .ack = true }, .window = 0 };
    return write(buf, &answer, dst, src);
}

// Sequence numbers wrap: compared by their difference.
fn seqLt(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}
fn seqLe(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) <= 0;
}

/// One end of a connection: an address and a port.
pub const Endpoint = struct { addr: Ip = 0, port: u16 = 0 };

/// A hash of a connection's two ends under `key`: nobody who does not
/// know the key can pick ends that hash alike. The stack finds its
/// connections by it, and spreads those to listeners that share a port
/// (`pickAmong`). Here, with the key given, so that it can be tested with
/// a key that is always the same: what it does to ends that are always
/// the same is then the same in every run.
pub fn endsHash(key: *const [16]u8, local: Endpoint, remote: Endpoint) u64 {
    var ends: [12]u8 = undefined;
    std.mem.writeInt(u32, ends[0..4], local.addr, .little);
    std.mem.writeInt(u32, ends[4..8], remote.addr, .little);
    std.mem.writeInt(u16, ends[8..10], local.port, .little);
    std.mem.writeInt(u16, ends[10..12], remote.port, .little);
    return std.hash.SipHash64(1, 3).toInt(&ends, key);
}

/// Which of `n` listeners that share a port a connection with the hash
/// `hash` goes to (Linux's `reuseport_select_sock`): always the same for
/// the same ends, and all of them alike for many.
pub fn pickAmong(hash: u64, n: u64) u64 {
    return hash % n;
}

/// The first and last of the ports given when nobody asked for one
/// (Linux's `ip_local_port_range`, 32768-60999), to a connection, a
/// listener and a UDP socket alike.
pub const PORT_FIRST: u16 = 32768;
pub const PORT_LAST: u16 = 60999;
/// How many: 28232, an even number (the walks below go by two).
pub const PORT_COUNT: u32 = PORT_LAST - PORT_FIRST + 1;

comptime {
    std.debug.assert(PORT_COUNT % 2 == 0 and PORT_FIRST % 2 == 0);
}

/// Local ports for connections nobody gave one, chosen as Linux chooses
/// them (RFC 6056's fourth algorithm, `__inet_hash_connect`): a keyed
/// hash of our address and the peer's address and port picks a counter
/// of `moved` and where in the range to start from; the walk goes on from
/// where the last connection to such a peer stopped. So ports to one peer
/// come round again only after the whole range, and a four-tuple whose
/// old connection may still sit out TIME-WAIT at either end is not taken
/// again soon; and the ports to one peer tell nothing of those to another
/// (another counter, another start, both behind the key).
///
/// Connections take even ports first, `bind` and `listen` odd ones
/// (`listenPort`; Linux's `inet_csk_find_open_port`), so that the two
/// seldom meet. Each counter moves on by at least two and by up to 16 at
/// random (Linux's `get_random_u32_below(8) * 2`), so that a peer who
/// sees its own ports cannot tell how many connections went elsewhere
/// through the same counter.
///
/// Cost: `SLOTS` counters of two bytes, 32 KiB (Linux keeps 65536 of four
/// bytes, 256 KiB: `INET_TABLE_PERTURB_SIZE`), and the key.
pub const LocalPorts = struct {
    pub const SLOTS = 1 << 14;
    /// Kept secret: anybody who knows it can tell every peer's ports.
    key: [16]u8 = @splat(0),
    /// How far each counter has moved, within the range (`PORT_COUNT`).
    moved: [SLOTS]u16 = @splat(0),

    /// The keyed hash of the ends a connection's port is chosen for (our
    /// port is not in it: that is what is chosen).
    pub fn peerHash(self: *const LocalPorts, local_addr: u32, remote: Endpoint) u64 {
        var ends: [10]u8 = undefined;
        std.mem.writeInt(u32, ends[0..4], local_addr, .little);
        std.mem.writeInt(u32, ends[4..8], remote.addr, .little);
        std.mem.writeInt(u16, ends[8..10], remote.port, .little);
        return std.hash.SipHash64(2, 4).toInt(&ends, &self.key);
    }

    /// A port of ours for a connection from `local_addr` to `remote`:
    /// the first, from where the walk stopped last time, that `taken`
    /// (called as `taken(ctx, port)`) does not refuse (a connection of
    /// those four ends is there, TIME-WAIT too; somebody listens or is
    /// bound there); even ports first, then odd ones. Null if every port
    /// of the range is refused (`EADDRNOTAVAIL`). `rand` is any random
    /// number.
    pub fn connectPort(self: *LocalPorts, local_addr: u32, remote: Endpoint, ctx: anytype, comptime taken: fn (@TypeOf(ctx), u16) bool, rand: u32) ?u16 {
        const hash = self.peerHash(local_addr, remote);
        const slot: usize = @intCast(hash & (SLOTS - 1));
        var offset: u32 = @intCast((@as(u64, self.moved[slot]) + (hash >> 32)) % PORT_COUNT);
        offset &= ~@as(u32, 1);
        for (0..2) |_| {
            var i: u32 = 0;
            while (i < PORT_COUNT) : (i += 2) {
                const port: u16 = @intCast(PORT_FIRST + (offset + i) % PORT_COUNT);
                // Never the peer's own end: a connection to one of our
                // ports from that same port takes its own SYN and opens
                // onto itself (both ends "opened at once"). Linux can do
                // that once the even ports are gone; this cannot.
                if (port == remote.port and local_addr == remote.addr) continue;
                if (taken(ctx, port)) continue;
                const step = @max(i, (rand % 8) * 2) + 2;
                self.moved[slot] = @intCast((@as(u32, self.moved[slot]) + step) % PORT_COUNT);
                return port;
            }
            offset += 1; // the odd ones
        }
        return null;
    }
};

/// A port for `bind` or `listen` to port 0 (Linux's
/// `inet_csk_find_open_port`): from a random place in the range, odd
/// ports first (connections take even ones first: `LocalPorts`), then
/// even ones; null if `taken(ctx, port)` refuses them all.
pub fn listenPort(ctx: anytype, comptime taken: fn (@TypeOf(ctx), u16) bool, rand: u32) ?u16 {
    var offset: u32 = (rand % PORT_COUNT) | 1;
    for (0..2) |_| {
        var i: u32 = 0;
        while (i < PORT_COUNT) : (i += 2) {
            const port: u16 = @intCast(PORT_FIRST + (offset + i) % PORT_COUNT);
            if (!taken(ctx, port)) return port;
        }
        offset -= 1; // the even ones
    }
    return null;
}

/// A port for a UDP socket nobody bound (Linux's `udp_lib_get_port`):
/// from a random place in the range, every port in turn; null if
/// `taken(ctx, port)` refuses them all.
pub fn anyPort(ctx: anytype, comptime taken: fn (@TypeOf(ctx), u16) bool, rand: u32) ?u16 {
    const start = rand % PORT_COUNT;
    var i: u32 = 0;
    while (i < PORT_COUNT) : (i += 1) {
        const port: u16 = @intCast(PORT_FIRST + (start + i) % PORT_COUNT);
        if (!taken(ctx, port)) return port;
    }
    return null;
}

/// The connection's state, as RFC 9293 names them.
pub const State = enum {
    closed,
    syn_sent,
    syn_received,
    established,
    /// We have closed and wait for our FIN to be acknowledged.
    fin_wait_1,
    /// Our FIN is acknowledged; the peer may still send.
    fin_wait_2,
    /// The peer has closed; we may still send.
    close_wait,
    /// Both closed at once: our FIN is not acknowledged yet.
    closing,
    /// The peer closed, then we: our FIN is not acknowledged yet.
    last_ack,
    /// Both closed; the last acknowledgment may have been lost, so the
    /// connection stays to answer a FIN sent again.
    time_wait,
};

/// Why a connection ended other than by both sides closing it.
pub const Error = enum { reset, refused, timed_out };

/// The times and limits, in milliseconds; Linux's defaults, and tests
/// set shorter ones.
pub const Config = struct {
    rto_initial: u64 = 1000,
    rto_min: u64 = 200,
    rto_max: u64 = 120_000,
    /// Retransmissions of a SYN, and of data, before giving up.
    syn_retries: u8 = 6,
    retries: u8 = 15,
    /// TIME-WAIT: twice the longest a segment lives.
    time_wait: u64 = 60_000,
    /// How long a connection its program has let go of waits in
    /// FIN-WAIT-2 for the peer's end before it is given up (Linux's
    /// `tcp_fin_timeout`). The standard has no limit there: a peer that
    /// never ends its side would keep the connection for ever.
    fin_timeout: u64 = 60_000,
    /// Keepalive, when turned on (`Connection.keepalive`): idle time
    /// before the first probe, time between probes, probes unanswered
    /// before the peer is given up.
    keep_idle: u64 = 7_200_000,
    keep_interval: u64 = 75_000,
    keep_count: u8 = 9,
    /// The longest an acknowledgment of data may wait for something to
    /// ride on (RFC 1122, 4.2.3.2: less than half a second; Linux's
    /// least, which it starts with). 0: every segment acknowledged at once.
    delack: u64 = 40,
};

/// The most acknowledgments sent at once at the start of a connection,
/// before they are delayed (Linux's `TCP_MAX_QUICKACKS`).
pub const QUICK_ACKS = 16;

/// The most segments sent again in one recovery that are remembered for
/// undoing it (`Connection.undo_marker`): beyond them it is not undone.
pub const UNDO_RANGES = 8;

/// The shift that lets a receive buffer of `len` bytes be told in the
/// 16 bits of a window (RFC 7323, at most 14).
pub fn windowShift(len: usize) u4 {
    var shift: u4 = 0;
    while (shift < 14 and (len >> shift) > 0xFFFF) shift += 1;
    return shift;
}

/// A ring of bytes in a buffer the owner gave.
const Ring = struct {
    buf: []u8,
    start: usize = 0,
    len: usize = 0,

    fn free(self: *const Ring) usize {
        return self.buf.len - self.len;
    }

    /// Append what fits of `data`; how much.
    fn push(self: *Ring, data: []const u8) usize {
        const n = @min(data.len, self.free());
        var at = (self.start + self.len) % @max(self.buf.len, 1);
        const first = @min(n, self.buf.len - at);
        @memcpy(self.buf[at..][0..first], data[0..first]);
        at = 0;
        @memcpy(self.buf[0 .. n - first], data[first..n]);
        self.len += n;
        return n;
    }

    /// Copy `out.len` bytes starting `offset` bytes in (they must be there).
    fn peek(self: *const Ring, offset: usize, out: []u8) void {
        const at = (self.start + offset) % self.buf.len;
        const first = @min(out.len, self.buf.len - at);
        @memcpy(out[0..first], self.buf[at..][0..first]);
        @memcpy(out[first..], self.buf[0 .. out.len - first]);
    }

    /// Drop `n` bytes from the front.
    fn drop(self: *Ring, n: usize) void {
        self.start = (self.start + n) % @max(self.buf.len, 1);
        self.len -= n;
    }

    /// Write `data` in the free part, `offset` bytes from the front, not
    /// counted as there yet (`grow` does): what came out of order, put
    /// where it belongs. `offset + data.len` is at most the buffer's size.
    fn put(self: *Ring, offset: usize, data: []const u8) void {
        if (data.len == 0) return;
        const at = (self.start + offset) % self.buf.len;
        const first = @min(data.len, self.buf.len - at);
        @memcpy(self.buf[at..][0..first], data[0..first]);
        @memcpy(self.buf[0 .. data.len - first], data[first..]);
    }

    /// Count `n` more bytes as there, put in their place before.
    fn grow(self: *Ring, n: usize) void {
        self.len += n;
    }
};

/// Ranges of sequence numbers above a base that moves on, in order and
/// apart (none touches the next), at most `N` of them: on the receiving
/// side what came out of order and is held, on the sending side what the
/// peer said it holds (SACK). Each remembers when it last changed, for
/// the order in which SACK blocks are told. Its user keeps every range
/// above the base it passes (removing those the base has reached).
const Ranges = struct {
    pub const N = 8;
    /// One range held beyond the acknowledgement, and when it last changed.
    pub const Range = struct { left: u32, right: u32, changed: u64 };

    items: [N]Range = undefined,
    count: u8 = 0,
    /// Counts changes: the range changed last has the highest `changed`.
    clock: u64 = 0,

    /// The ranges there are.
    pub fn slice(self: *const Ranges) []const Range {
        return self.items[0..self.count];
    }

    /// Add `left` up to `right` (both above `base`, `left` before `right`),
    /// merged with every range it overlaps or touches. False if it touches
    /// none and the list is full: then nothing changes.
    fn add(self: *Ranges, base: u32, left: u32, right: u32) bool {
        // Compared as distances from `base`, which do not wrap.
        var lo = left -% base;
        var hi = right -% base;
        var i: usize = 0;
        while (i < self.count and self.items[i].right -% base < lo) i += 1;
        var j = i;
        while (j < self.count and self.items[j].left -% base <= hi) : (j += 1) {
            lo = @min(lo, self.items[j].left -% base);
            hi = @max(hi, self.items[j].right -% base);
        }
        if (i == j) {
            if (self.count == N) return false;
            std.mem.copyBackwards(Range, self.items[i + 1 .. self.count + 1], self.items[i..self.count]);
            self.count += 1;
        } else if (j - i > 1) {
            // Several became one: those after them move down.
            std.mem.copyForwards(Range, self.items[i + 1 ..][0 .. self.count - j], self.items[j..self.count]);
            self.count -= @intCast(j - i - 1);
        }
        self.clock += 1;
        self.items[i] = .{ .left = base +% lo, .right = base +% hi, .changed = self.clock };
        return true;
    }

    fn removeFirst(self: *Ranges) void {
        std.mem.copyForwards(Range, self.items[0 .. self.count - 1], self.items[1..self.count]);
        self.count -= 1;
    }

    fn clear(self: *Ranges) void {
        self.count = 0;
    }

    /// Up to `out.len` of the ranges into `out`, the one changed last
    /// first; how many.
    fn newest(self: *const Ranges, out: []SackBlock) usize {
        var taken: u32 = 0; // a bit for each range already in `out`
        var n: usize = 0;
        while (n < out.len and n < self.count) : (n += 1) {
            var best: usize = 0;
            var best_changed: u64 = 0;
            for (self.slice(), 0..) |r, i| {
                if (taken & (@as(u32, 1) << @intCast(i)) == 0 and r.changed >= best_changed) {
                    best = i;
                    best_changed = r.changed;
                }
            }
            taken |= @as(u32, 1) << @intCast(best);
            out[n] = .{ .left = self.items[best].left, .right = self.items[best].right };
        }
        return n;
    }
};

/// When each part of what is on the wire was last sent, and what RACK
/// (RFC 8985) knows of it: runs of sequence numbers in order from `start`
/// (`snd_una`) to the end of the last (`snd_max`), each sent at one time
/// (milliseconds) with the same marks. Every sending has a number of its
/// own, in the order they went (`first` to `last` in a run): the clock's
/// millisecond is too coarse to tell which of two went first, and a copy
/// sent again goes after originals of higher numbers (RACK's tie-break by
/// sequence number holds only inside a run, which went in order). Segments
/// that follow each other in one millisecond with the same marks are one
/// run, so a burst is one; a segment sent again is cut out of its run.
/// At most `N`: beyond that the two runs closest in time (alike in their
/// marks, if any are) become one with the later time and the marks that
/// send less, so a loss is found later, never sooner. (Linux keeps the
/// same per segment, in each packet buffer, with microseconds.)
pub const SentRuns = struct {
    pub const N = 16;
    /// One run of bytes sent at once, up to `end`.
    pub const Run = struct {
        end: u32 = 0,
        /// When it was sent, in microseconds (`Connection.micros`).
        at: u64 = 0,
        /// The numbers of its first and last sending.
        first: u64 = 0,
        last: u64 = 0,
        /// Taken to be lost (by RACK or a timeout), until acknowledged; it
        /// stays so when sent again (Linux's TCPCB_LOST).
        lost: bool = false,
        /// Sent again, and that copy is not known to be lost (Linux's
        /// TCPCB_SACKED_RETRANS): it is on the wire.
        retrans: bool = false,
        /// Ever sent again: what acknowledges it may be the first copy's
        /// answer (RACK's Segment.retransmitted).
        ever: bool = false,

        /// `b`, after `a` in sequence, may be one with it: sent after it,
        /// in the same millisecond, with the same marks.
        fn follows(a: Run, b: Run) bool {
            return a.last < b.first and a.at == b.at and a.lost == b.lost and a.retrans == b.retrans and a.ever == b.ever;
        }
    };

    items: [N]Run = undefined,
    count: u8 = 0,
    start: u32 = 0,
    /// The number the next sending takes.
    next: u64 = 1,

    /// The runs there are, the oldest first.
    pub fn slice(self: *const SentRuns) []const Run {
        return self.items[0..self.count];
    }

    /// Where run `i` starts.
    pub fn runStart(self: *const SentRuns, i: usize) u32 {
        return if (i == 0) self.start else self.items[i - 1].end;
    }

    fn end(self: *const SentRuns) u32 {
        return if (self.count == 0) self.start else self.items[self.count - 1].end;
    }

    fn reset(self: *SentRuns, at: u32) void {
        self.count = 0;
        self.start = at;
    }

    /// What is below `una` is acknowledged: forgotten.
    fn ackTo(self: *SentRuns, una: u32) void {
        var drop: usize = 0;
        while (drop < self.count and seqLe(self.items[drop].end, una)) drop += 1;
        if (drop != 0) {
            std.mem.copyForwards(Run, self.items[0 .. self.count - drop], self.items[drop..self.count]);
            self.count -= @intCast(drop);
        }
        if (self.count == 0 or seqLt(self.start, una)) self.start = una;
    }

    /// `from` up to `to` was sent at `mark.at`, with `mark`'s marks, as the
    /// next sending: what was there for those numbers is replaced. `from`
    /// is at or after `start`, and at or before the end (new data starts
    /// there).
    pub fn paint(self: *SentRuns, from_in: u32, to: u32, mark_in: Run) void {
        var mark = mark_in;
        mark.first = self.next;
        mark.last = self.next;
        self.next += 1;
        if (self.count == 0) self.start = from_in;
        const from = if (seqLt(from_in, self.start)) self.start else from_in;
        if (!seqLt(from, to)) return;
        var tmp: [N + 2]Run = undefined;
        var n: usize = 0;
        // What lies before `from`, cut there.
        for (self.slice(), 0..) |r, i| {
            const rs = self.runStart(i);
            if (seqLe(r.end, from)) {
                tmp[n] = r;
                n += 1;
                continue;
            }
            if (seqLt(rs, from)) {
                tmp[n] = r;
                tmp[n].end = from;
                n += 1;
            }
            break;
        }
        tmp[n] = mark;
        tmp[n].end = to;
        n += 1;
        // What lies after `to` (its start is now `to` where it was before).
        for (self.slice()) |r| {
            if (seqLe(r.end, to)) continue;
            tmp[n] = r;
            n += 1;
        }
        // A run that went right after its neighbour, alike, is one with it.
        var m: usize = 0;
        for (tmp[0..n]) |r| {
            if (m != 0 and tmp[m - 1].follows(r)) {
                tmp[m - 1].end = r.end;
                tmp[m - 1].last = r.last;
            } else {
                tmp[m] = r;
                m += 1;
            }
        }
        while (m > N) m = mergeClosest(tmp[0..m]);
        @memcpy(self.items[0..m], tmp[0..m]);
        self.count = @intCast(m);
    }

    /// Two neighbours of `runs` made one: the pair closest in time, alike
    /// in their marks if any pair is. The later time, the marks that send
    /// less (not lost unless both are; sent again if either was). How
    /// many runs are left.
    fn mergeClosest(runs: []Run) usize {
        var best: usize = 0;
        var best_cost: u128 = std.math.maxInt(u128);
        for (0..runs.len - 1) |i| {
            const a = runs[i];
            const b = runs[i + 1];
            const gap: u128 = if (a.at > b.at) a.at - b.at else b.at - a.at;
            const unlike: u128 = if (a.lost == b.lost and a.retrans == b.retrans and a.ever == b.ever) 0 else 1;
            const cost = (unlike << 64) | gap;
            if (cost < best_cost) {
                best = i;
                best_cost = cost;
            }
        }
        const a = runs[best];
        const b = runs[best + 1];
        runs[best] = .{
            .end = b.end,
            .at = @max(a.at, b.at),
            .first = @min(a.first, b.first),
            .last = @max(a.last, b.last),
            .lost = a.lost and b.lost,
            .retrans = a.retrans or b.retrans,
            .ever = a.ever or b.ever,
        };
        std.mem.copyForwards(Run, runs[best + 1 .. runs.len - 1], runs[best + 2 ..]);
        return runs.len - 1;
    }

    /// Run `i` cut in two at `at` (inside it); false if there is no room.
    fn split(self: *SentRuns, i: usize, at: u32) bool {
        if (self.count == N) return false;
        std.mem.copyBackwards(Run, self.items[i + 1 .. self.count + 1], self.items[i..self.count]);
        self.items[i].end = at;
        self.count += 1;
        return true;
    }
};

/// SYN cookies: a listener that cannot keep another connection that is
/// not open yet answers a SYN all the same and keeps nothing. Its
/// SYN+ACK's sequence number is the cookie, which says what the
/// connection needs, and the ACK that answers it brings it back (one
/// more): checked, the connection is made then (`Connection.acceptCookie`).
/// The shape of Linux's: a keyed hash (SipHash) of the two ends and the
/// peer's first number, plus a counter of minutes in the top 8 bits and
/// a second keyed hash (of the ends and the counter) plus the index of
/// the peer's MSS in a table of four in the low 24. (Linux adds the
/// peer's number instead of hashing it, so a number one off passes with
/// another MSS.) Nobody without the key can make one that passes but by
/// chance (four values in 2^24); one is good for two minutes at most.
/// The key is the owner's, random from boot.
///
/// What a cookie cannot carry is the peer's window scale and whether it
/// can SACK: they are put in the low 6 bits of our timestamp, as Linux
/// does, which the peer echoes in its ACK. A peer without timestamps
/// gets a SYN+ACK without those options, and a connection without them.
pub const cookie = struct {
    /// The MSS a cookie can say (Linux's table): the peer's is taken
    /// down to the nearest.
    pub const MSS_TABLE = [_]u16{ 536, 1300, 1440, 1460 };
    /// Milliseconds a step of the counter.
    pub const PERIOD: u64 = 60_000;
    /// Steps a cookie is good for: made in this one or the one before.
    pub const MAX_AGE = 2;
    /// How long after a cookie was sent an ACK may still bring it.
    pub const LIFETIME: u64 = MAX_AGE * PERIOD;
    const BITS = 24;
    const MASK: u32 = (1 << BITS) - 1;
    /// The bits of the timestamp that carry options.
    const TS_BITS: u32 = 0x3F;
    const TS_NO_WSCALE: u32 = 0xF;
    const TS_SACK: u32 = 0x10;

    pub const Key = [16]u8;

    fn hash(key: *const Key, local: Endpoint, remote: Endpoint, count: u32, which: u8) u32 {
        var m: [17]u8 = undefined;
        std.mem.writeInt(u32, m[0..4], local.addr, .big);
        std.mem.writeInt(u32, m[4..8], remote.addr, .big);
        std.mem.writeInt(u16, m[8..10], local.port, .big);
        std.mem.writeInt(u16, m[10..12], remote.port, .big);
        std.mem.writeInt(u32, m[12..16], count, .big);
        m[16] = which;
        return @truncate(std.hash.SipHash64(2, 4).toInt(&m, key));
    }

    fn counter(now: u64) u32 {
        return @truncate(now / PERIOD);
    }

    /// The cookie for a SYN from `remote` to `local` whose sequence
    /// number is `peer_isn` and MSS `peer_mss` (536 if it names none),
    /// at `now` (milliseconds).
    pub fn make(key: *const Key, local: Endpoint, remote: Endpoint, peer_isn: u32, peer_mss: u16, now: u64) u32 {
        const count = counter(now);
        var index: u32 = 0;
        for (MSS_TABLE, 0..) |m, i| {
            if (peer_mss >= m) index = @intCast(i);
        }
        return hash(key, local, remote, peer_isn, 1) +% (count << BITS) +%
            ((hash(key, local, remote, count, 2) +% index) & MASK);
    }

    /// The MSS `value` says, if it is a cookie made for these ends and
    /// that first number of the peer's, and not too old; null if not.
    pub fn check(key: *const Key, local: Endpoint, remote: Endpoint, peer_isn: u32, value: u32, now: u64) ?u16 {
        const count = counter(now);
        const v = value -% hash(key, local, remote, peer_isn, 1);
        const age = (count -% (v >> BITS)) & 0xFF;
        if (age >= MAX_AGE) return null;
        const index = ((v & MASK) -% hash(key, local, remote, count -% age, 2)) & MASK;
        if (index >= MSS_TABLE.len) return null;
        return MSS_TABLE[index];
    }

    /// Our timestamp in a SYN+ACK with a cookie, `now` with the peer's
    /// window scale and SACK in its low bits: never later than `now`
    /// (taken back a step if it would be).
    pub fn timestamp(now: u64, wscale: ?u8, sack: bool) u32 {
        var bits: u32 = if (wscale) |w| @min(w, 14) else TS_NO_WSCALE;
        if (sack) bits |= TS_SACK;
        const t: u32 = @truncate(now);
        var ts = (t & ~TS_BITS) | bits;
        if (seqLt(t, ts)) ts -%= TS_BITS + 1;
        return ts;
    }

    /// The options a SYN cookie keeps: window scale and SACK permitted.
    pub const Options = struct { wscale: ?u8 = null, sack: bool = false };

    /// What `timestamp` put in `ecr`, as the peer echoes it.
    pub fn options(ecr: u32) Options {
        const w = ecr & 0xF;
        return .{ .wscale = if (w <= 14) @intCast(w) else null, .sack = ecr & TS_SACK != 0 };
    }

    /// The SYN+ACK that answers `syn` (from `remote` to `local`) with
    /// the cookie `iss`, for a connection whose receive buffer will be
    /// `rx_size`, written into `buf` as `Connection` would write it.
    pub fn writeSynAck(buf: []u8, syn: Segment, local: Endpoint, remote: Endpoint, iss: u32, rx_size: usize, now: u64) usize {
        var s: Segment = .{
            .src_port = local.port,
            .dst_port = remote.port,
            .seq = iss,
            .ack = syn.seq +% 1,
            .flags = .{ .syn = true, .ack = true },
            .window = @intCast(@min(rx_size, 0xFFFF)),
            .mss = DEFAULT_MSS,
        };
        if (syn.ts) |t| {
            s.ts = .{ .val = timestamp(now, syn.wscale, syn.sack_permitted), .ecr = t.val };
            if (syn.wscale != null) s.wscale = windowShift(rx_size);
            s.sack_permitted = syn.sack_permitted;
        }
        return write(buf, &s, local.addr, remote.addr);
    }
};

/// One TCP connection: its state machine, sequence numbers, timers,
/// retransmission and congestion control, and its send and receive rings
/// (over memory `stack.zig` gives it).
pub const Connection = struct {
    state: State = .closed,
    config: Config = .{},
    local: Endpoint = .{},
    remote: Endpoint = .{},
    /// Why it ended, if not by both sides closing.
    err: ?Error = null,

    // What we send. `tx` holds what the program has written and the peer
    // has not acknowledged: its first byte is sequence number `snd_una`.
    tx: Ring,
    iss: u32 = 0,
    snd_una: u32 = 0,
    /// The next sequence number to send (back at `snd_una` after a timeout).
    snd_nxt: u32 = 0,
    /// The highest sequence number ever sent.
    snd_max: u32 = 0,
    /// The peer's window, and the segment that last set it.
    snd_wnd: u32 = 0,
    /// The largest window the peer has told (RFC 1122's Max(SND.WND)):
    /// half of it is worth sending though it is less than a segment.
    max_sndwnd: u32 = 0,
    /// Less than a segment of new data waits for the window to open
    /// (avoiding the silly window syndrome), with nothing on the wire to
    /// bring an acknowledgment: when it goes anyway (RFC 1122, 4.2.3.4,
    /// the override timeout).
    sws_deadline: ?u64 = null,
    snd_wl1: u32 = 0,
    snd_wl2: u32 = 0,
    /// The peer's window has been closed for a retransmission timeout
    /// with nothing on the wire: a byte goes to probe it (RFC 1122,
    /// 4.2.2.17), not before.
    probe_due: bool = false,
    /// Our SYN has been acknowledged (it takes a sequence number until then).
    syn_acked: bool = false,
    /// The program has closed: a FIN follows the last byte of `tx`.
    fin_queued: bool = false,
    /// The peer has acknowledged that FIN.
    fin_acked: bool = false,
    /// The most data in one segment to this peer.
    mss: u16 = PEER_DEFAULT_MSS,

    // What we receive. `rx` holds what came in order and the program has
    // not read; the next byte expected is `rcv_nxt`.
    rx: Ring,
    irs: u32 = 0,
    rcv_nxt: u32 = 0,
    /// The right edge of the window last told to the peer (never moved back).
    rcv_adv: u32 = 0,
    fin_received: bool = false,
    /// What came beyond a gap, held in `rx`'s free part at its place: a
    /// byte numbered `q` is `rx.len + (q - rcv_nxt)` bytes in. Every range
    /// starts after `rcv_nxt` and ends within `rx`'s free part, so holding
    /// it moves no window edge, and closing the gap only counts it in.
    held: Ranges = .{},
    /// The sequence number of the peer's FIN, when it came beyond a gap:
    /// taken when what is before it has come (`rcv_nxt` reaches it), and
    /// nothing beyond it is (a peer sends nothing after its FIN). Every
    /// range held ends at it at the most.
    fin_seq: ?u32 = null,
    /// Data that came a second time, to be told in the first SACK block
    /// of the next acknowledgment (D-SACK, RFC 2883), once.
    dsack: ?SackBlock = null,

    // Window scaling, timestamps and SACK, agreed in the handshake.
    snd_wscale: u4 = 0,
    rcv_wscale: u4 = 0,
    ts_ok: bool = false,
    sack_ok: bool = false,
    /// What the peer said it holds beyond `snd_una` (its SACK blocks,
    /// checked): not sent again. Every range starts after `snd_una` and
    /// ends at the most at the end of `tx`'s data (never on the FIN).
    sacked: Ranges = .{},
    ts_recent: u32 = 0,
    /// We opened (sent the first SYN): the options are offered, not echoed.
    active: bool = false,

    // Congestion control, in bytes: NewReno, or with SACK the scoreboard
    // of RFC 6675 (`sacked`, `pipe`) with what is lost found by RACK.
    cwnd: u32 = 0,
    ssthresh: u32 = 0xFFFF_FFFF,
    dup_acks: u8 = 0,
    /// In fast recovery, until `recover` is acknowledged.
    in_recovery: bool = false,
    /// NewReno: what must be acknowledged for recovery to end. With SACK
    /// RFC 6675's RecoveryPoint, also after recovery: no recovery starts
    /// again before it is acknowledged (after a timeout it is what had
    /// been sent then, RFC 6675 5.1).
    recover: u32 = 0,
    /// Send the first unacknowledged segment again, now (with SACK: the
    /// first that is lost), whatever the window says.
    fast_retransmit: bool = false,

    // RACK-TLP (RFC 8985), with SACK: loss told from reordering by time,
    // and a loss at the tail found by a probe rather than the timer.
    /// When what is on the wire was sent, and what is lost.
    xmit: SentRuns = .{},
    /// RACK.xmit_ts and RACK.end_seq: the most recently sent of what has
    /// been acknowledged or SACKed, by its sending's number (`SentRuns`;
    /// null: nothing yet), and where it ends.
    rack_order: ?u64 = null,
    rack_end: u32 = 0,
    /// RACK.rtt: how long that took, in microseconds.
    rack_rtt: u64 = 0,
    /// The microsecond of the call being made, given by a caller that has
    /// such a clock just before the call (the kernel's stack); taken for
    /// `now`'s only while it lies within that millisecond (`micros`). A
    /// caller that never gives one (the tests' clocks count
    /// milliseconds) has RACK's times in whole milliseconds, as before.
    clock_us: u64 = 0,
    /// A microsecond was ever given: RACK's times are true microseconds,
    /// and its round trips are measured by them (`fineRtt`).
    fine: bool = false,
    /// The least and the smoothed round trip in microseconds, measured
    /// from when segments were sent (never one sent twice), for RACK's
    /// reordering window where the clock is `fine`: over loopback or a
    /// LAN a round trip is some hundred microseconds, which in
    /// milliseconds reads 0 or 1, so the window stayed at its floor of a
    /// millisecond however D-SACKs grew it (Linux counts microseconds).
    min_rtt_us: ?u64 = null,
    min_rtt_us_at: u64 = 0,
    srtt_us: ?u64 = null,
    /// RACK.fack: the highest sequence number acknowledged or SACKed.
    rack_fack: u32 = 0,
    /// RACK.reordering_seen: something that was never sent again was
    /// acknowledged below what had been already (it came late).
    reordering_seen: bool = false,
    /// RACK.reo_wnd_mult and RACK.reo_wnd_persist: the reordering window
    /// in quarters of the least round trip, grown by a round with a
    /// D-SACK, back to one after sixteen recoveries without one.
    reo_wnd_mult: u8 = 1,
    reo_wnd_persist: u8 = 0,
    /// RACK.dsack_round: a D-SACK grows the window once a round trip.
    dsack_round: ?u32 = null,
    /// The least round trip seen (RACK.min_RTT), and when; forgotten
    /// after `MIN_RTT_WINDOW`.
    min_rtt: ?u64 = null,
    min_rtt_at: u64 = 0,
    /// RACK's reordering timer: when what is waiting out the reordering
    /// window is lost.
    rack_deadline: ?u64 = null,
    /// After a timeout, until what was sent before it is acknowledged
    /// (Linux's Loss state): no probes, no reordering window.
    rto_recovery: bool = false,
    /// TLP's probe timeout (PTO), before the retransmission timeout.
    tlp_deadline: ?u64 = null,
    /// It ran out: a probe goes at the next `transmit`.
    tlp_due: bool = false,
    /// TLP.end_seq: a probe is out, up to here (null: none), and
    /// TLP.is_retrans: it sent something again (not new data).
    tlp_end: ?u32 = null,
    tlp_retrans: bool = false,
    /// Where what the probe sent again starts (for a D-SACK of it).
    tlp_start: u32 = 0,

    // Undoing a recovery that was not needed (with SACK, by D-SACK, RFC
    // 2883 and 3708, as Linux undoes it): if the peer says every segment
    // sent again in it came twice, nothing was lost (it came late), and
    // the window is put back as it was.
    /// Where the recovery that may be undone began (`snd_una` then);
    /// null: none may be (a timeout came, or too much was sent again).
    undo_marker: ?u32 = null,
    /// Segments sent again since then that the peer has not said came twice.
    undo_retrans: u8 = 0,
    /// What was sent again (at most `UNDO_RANGES`): a D-SACK counts for
    /// one of them only, not for a copy the network made of a segment.
    undo_ranges: [UNDO_RANGES]SackBlock = undefined,
    undo_count: u8 = 0,
    /// Which of them the peer has said came twice (a bit each).
    undo_told: u8 = 0,
    /// The window and threshold before the recovery.
    prior_cwnd: u32 = 0,
    prior_ssthresh: u32 = 0,
    /// The recovery going on was undone: when it ends the window stays.
    undone: bool = false,

    // Proportional Rate Reduction (RFC 6937), in SACK's recovery: what
    // was out when it began (RecoverFS), what the peer has had of it
    // since (prr_delivered), and what was sent since (prr_out).
    recover_fs: u32 = 0,
    prr_delivered: u32 = 0,
    prr_out: u32 = 0,

    // The retransmission timer (RFC 6298).
    srtt: u64 = 0,
    rttvar: u64 = 0,
    rto: u64 = 0,
    have_rtt: bool = false,
    /// Without timestamps: the segment whose acknowledgment is timed.
    timing: bool = false,
    timed_seq: u32 = 0,
    timed_at: u64 = 0,
    retries: u8 = 0,
    rto_deadline: ?u64 = null,

    time_wait_deadline: ?u64 = null,
    /// Its program has let go of it (`letGo`): nobody will read what the
    /// peer sends or wait for its end.
    let_go: bool = false,
    /// When such a one in FIN-WAIT-2 is given up (`Config.fin_timeout`).
    fin_wait_deadline: ?u64 = null,
    keepalive: bool = false,
    keep_deadline: ?u64 = null,
    keep_sent: u8 = 0,

    /// An acknowledgment is owed now (data came that cannot wait, or
    /// something to be told off).
    ack_pending: bool = false,
    /// An acknowledgment of data is owed, and waits until then for data
    /// of ours to ride on, or a second segment (`receive`).
    delack_deadline: ?u64 = null,
    /// `rcv_nxt` as the last acknowledgment told it: what came after is
    /// not acknowledged yet.
    rcv_acked: u32 = 0,
    /// The longest segment of data the peer has sent (at most the MSS we
    /// told it): what a full segment from it is.
    rcv_mss: u16 = PEER_DEFAULT_MSS,
    /// Segments of data still acknowledged at once, at the start (while
    /// the peer is in slow start) or after `TCP_QUICKACK`.
    quick_acks: u8 = 0,
    /// The connection is seen to be interactive: we send data soon after
    /// data came, so acknowledgments ride on the answers, and none is
    /// sent at once for being among the first (Linux's "pingpong").
    pingpong: bool = false,
    /// When data last came in order.
    last_data_at: ?u64 = null,
    /// `TCP_NODELAY`: small segments go out as they come (no Nagle).
    nodelay: bool = false,
    /// The end of the last segment of new data smaller than the MSS that
    /// was sent (Minshall's addition to Nagle's rule, as Linux has it).
    snd_sml: u32 = 0,
    /// A reset to send (`abort`, or an answer to a segment that cannot be).
    reset_pending: ?struct { seq: u32, ack: ?u32 } = null,

    /// A connection that will use `rx` for what comes and `tx` for what
    /// goes: theirs for as long as it lives. Their sizes are the windows.
    pub fn init(rx: []u8, tx: []u8) Connection {
        return .{ .rx = .{ .buf = rx }, .tx = .{ .buf = tx } };
    }

    // -----------------------------------------------------------------
    // What the program does

    /// Open to `remote` from `local`, starting at sequence number `iss`
    /// (chosen by the owner so that nobody can guess it, RFC 6528).
    pub fn connect(self: *Connection, now: u64, local: Endpoint, remote: Endpoint, iss: u32) void {
        self.open(now, local, remote, iss);
        self.active = true;
        self.state = .syn_sent;
    }

    /// Open in answer to `syn`, which came to a listener at `local` from
    /// `remote`.
    pub fn accept(self: *Connection, now: u64, local: Endpoint, remote: Endpoint, syn: Segment, iss: u32) void {
        self.open(now, local, remote, iss);
        self.takeSyn(syn);
        self.state = .syn_received;
    }

    /// Open in answer to `ack`, which came to a listener at `local` from
    /// `remote` and brought back the cookie `iss` (`cookie.check` said it
    /// is one, for a peer of MSS `peer_mss`): the connection is as if the
    /// SYN had been kept and our SYN+ACK (`cookie.writeSynAck`) sent, and
    /// then `ack` taken in. The peer's SYN is what the cookie and the
    /// timestamp it echoes say it was; its window, the ACK's.
    pub fn acceptCookie(self: *Connection, now: u64, local: Endpoint, remote: Endpoint, ack: Segment, iss: u32, peer_mss: u16) void {
        var syn: Segment = .{
            .src_port = ack.src_port,
            .dst_port = ack.dst_port,
            .seq = ack.seq -% 1,
            .flags = .{ .syn = true },
            .window = ack.window,
            .mss = peer_mss,
        };
        if (ack.ts) |t| {
            const o = cookie.options(t.ecr);
            syn.ts = .{ .val = t.val, .ecr = 0 };
            syn.wscale = o.wscale;
            syn.sack_permitted = o.sack;
        }
        self.accept(now, local, remote, syn, iss);
        self.snd_nxt = iss +% 1;
        self.snd_max = iss +% 1;
        self.rcv_adv = self.rcv_nxt +% @as(u32, @intCast(@min(self.rx.buf.len, 0xFFFF)));
        self.receive(now, ack);
    }

    fn open(self: *Connection, now: u64, local: Endpoint, remote: Endpoint, iss: u32) void {
        const rx = self.rx.buf;
        const tx = self.tx.buf;
        const config = self.config;
        const nodelay = self.nodelay;
        self.* = init(rx, tx);
        self.config = config;
        self.nodelay = nodelay;
        self.local = local;
        self.remote = remote;
        self.iss = iss;
        self.snd_una = iss;
        self.snd_nxt = iss;
        self.snd_max = iss;
        self.snd_sml = iss;
        self.recover = iss;
        self.xmit.reset(iss);
        self.rack_fack = iss;
        self.rto = config.rto_initial;
        // The shift that lets the whole receive buffer be told in 16 bits.
        self.rcv_wscale = windowShift(rx.len);
        _ = now;
    }

    /// What the peer's SYN says: where its numbers start and its options.
    fn takeSyn(self: *Connection, syn: Segment) void {
        self.irs = syn.seq;
        self.rcv_nxt = syn.seq +% 1;
        self.rcv_adv = self.rcv_nxt;
        self.rcv_acked = self.rcv_nxt;
        // As Linux: the first segments are acknowledged at once, so a
        // peer in slow start is not held back, as many as half the
        // buffer in small segments.
        self.quick_acks = @intCast(@min(QUICK_ACKS, self.rx.buf.len / (2 * @as(usize, PEER_DEFAULT_MSS))));
        const peer_mss = syn.mss orelse PEER_DEFAULT_MSS;
        self.mss = @max(@min(peer_mss, DEFAULT_MSS), 64);
        if (syn.wscale) |w| {
            self.snd_wscale = @intCast(w);
        } else {
            self.snd_wscale = 0;
            self.rcv_wscale = 0; // both or neither
        }
        if (syn.ts) |t| {
            self.ts_ok = true;
            self.ts_recent = t.val;
            self.mss -= 12; // each segment carries the option
        }
        // Offered when we open, and so agreed if the answer has it too;
        // when we answer, echoed if offered.
        self.sack_ok = syn.sack_permitted;
        // A SYN's window is never scaled.
        self.snd_wnd = syn.window;
        self.max_sndwnd = self.snd_wnd;
        self.snd_wl1 = syn.seq;
        // The first window (RFC 6928): ten segments.
        self.cwnd = 10 * @as(u32, self.mss);
    }

    /// Queue what fits of `data` to be sent; how much. Nothing once the
    /// program has closed or the connection is not open.
    pub fn send(self: *Connection, data: []const u8) usize {
        if (self.fin_queued) return 0;
        return switch (self.state) {
            .established, .close_wait => self.tx.push(data),
            else => 0,
        };
    }

    /// Whether `send` would be accepted in this state (room or not).
    pub fn canSend(self: *const Connection) bool {
        return !self.fin_queued and (self.state == .established or self.state == .close_wait);
    }

    /// Room in the send buffer.
    pub fn sendRoom(self: *const Connection) usize {
        return self.tx.free();
    }

    /// Take up to `out.len` bytes of what came; how many (0: nothing
    /// there now; see `readable` and `peerClosed`).
    pub fn recv(self: *Connection, out: []u8) usize {
        const n = @min(out.len, self.rx.len);
        if (n == 0) return 0;
        self.rx.peek(0, out[0..n]);
        self.rx.drop(n);
        // Tell the peer at once when it matters: the window it knows has
        // shrunk to half the buffer or less, and what it is now is twice
        // that and more by a segment or half the buffer (not for every
        // byte read: RFC 9293, 3.8.6.2.2; Linux's rule). Otherwise the
        // next acknowledgment tells it, delayed or not.
        const wnd = self.advertised();
        const grown = (self.rcv_nxt +% wnd) -% self.rcv_adv;
        const told = self.rcv_adv -% self.rcv_nxt;
        const known: u32 = if (@as(i32, @bitCast(told)) > 0) told else 0;
        const half: u32 = @intCast(self.rx.buf.len / 2);
        if (@as(i32, @bitCast(grown)) > 0 and grown >= self.windowStep() and known <= half and wnd >= 2 * known) {
            self.ack_pending = true;
        }
        return n;
    }

    /// Copy up to `out.len` bytes of what came without taking them
    /// (`MSG_PEEK`); how many.
    pub fn peek(self: *const Connection, out: []u8) usize {
        const n = @min(out.len, self.rx.len);
        if (n != 0) self.rx.peek(0, out[0..n]);
        return n;
    }

    /// Bytes that came and wait to be read.
    pub fn readable(self: *const Connection) usize {
        return self.rx.len;
    }

    /// The peer has closed its side: after what is `readable`, nothing more.
    pub fn peerClosed(self: *const Connection) bool {
        return self.fin_received;
    }

    /// Close our side: what is queued is still sent, then a FIN. The
    /// peer may go on sending.
    pub fn close(self: *Connection) void {
        switch (self.state) {
            .syn_sent => self.state = .closed,
            // Not open yet: the FIN waits for the handshake to end.
            .syn_received => self.fin_queued = true,
            .established => {
                self.fin_queued = true;
                self.state = .fin_wait_1;
            },
            .close_wait => {
                self.fin_queued = true;
                self.state = .last_ack;
            },
            else => {},
        }
    }

    /// The program has let go of the connection (its descriptor closed):
    /// from FIN-WAIT-2 on, the peer's end is waited for only
    /// `Config.fin_timeout` long, then the connection is over without
    /// another word (as Linux's orphans: a peer that acknowledged our FIN
    /// and never sends its own, a machine gone or a middlebox that drops
    /// it, kept such a connection for ever).
    pub fn letGo(self: *Connection, now: u64) void {
        self.let_go = true;
        if (self.state == .fin_wait_2 and self.fin_wait_deadline == null) self.fin_wait_deadline = now + self.config.fin_timeout;
    }

    /// Whether the segment `s` brings data this connection has not had,
    /// after its own side was closed (FIN-WAIT-1, FIN-WAIT-2). For a
    /// connection its program has let go of there is nobody to read it:
    /// the caller answers with a reset (`abort`), as Linux does
    /// (`tcp_rcv_state_process`), so that the peer's next `write` fails
    /// instead of filling a buffer nobody empties.
    pub fn newDataAfterClose(self: *const Connection, s: Segment) bool {
        if (self.state != .fin_wait_1 and self.state != .fin_wait_2) return false;
        if (s.flags.rst or s.payload.len == 0) return false;
        return seqLt(self.rcv_nxt, s.seq +% @as(u32, @intCast(s.payload.len)));
    }

    /// End it now: a reset to the peer, everything queued dropped.
    pub fn abort(self: *Connection) void {
        switch (self.state) {
            .closed, .syn_sent, .time_wait => {},
            else => self.reset_pending = .{ .seq = self.snd_nxt, .ack = null },
        }
        self.finish(null);
    }

    fn finish(self: *Connection, why: ?Error) void {
        self.state = .closed;
        if (self.err == null) self.err = why;
        self.rto_deadline = null;
        self.time_wait_deadline = null;
        self.fin_wait_deadline = null;
        self.keep_deadline = null;
        self.fast_retransmit = false;
        self.ack_pending = false;
        self.delack_deadline = null;
        self.tx.len = 0;
        self.held.clear();
        self.sacked.clear();
        self.fin_seq = null;
        self.dsack = null;
        self.sws_deadline = null;
        self.stopRecoveryTimers();
    }

    /// RACK's and TLP's timers, with nothing left on the wire for them.
    fn stopRecoveryTimers(self: *Connection) void {
        self.rack_deadline = null;
        self.tlp_deadline = null;
        self.tlp_due = false;
        self.tlp_end = null;
        self.xmit.reset(self.snd_una);
    }

    // -----------------------------------------------------------------
    // What comes from the wire

    /// The window segments are taken in: the room in `rx`, never less
    /// than what was told before (the right edge does not move back).
    fn window(self: *const Connection) u32 {
        const room: u32 = @intCast(@min(self.rx.free(), @as(usize, 0xFFFF) << self.rcv_wscale));
        const told = self.rcv_adv -% self.rcv_nxt;
        return if (@as(i32, @bitCast(told)) > 0) @max(room, told) else room;
    }

    /// The least a told window's right edge moves by (RFC 1122, 4.2.3.3):
    /// a segment, or half the buffer if that is less.
    fn windowStep(self: *const Connection) u32 {
        return @max(@min(@as(u32, self.mss), @as(u32, @intCast(self.rx.buf.len / 2))), 1);
    }

    /// The window to tell the peer, avoiding the silly window syndrome on
    /// the receiver's side (RFC 1122, 4.2.3.3): the room in `rx` in whole
    /// `windowStep`s, never less than what was told (its right edge does
    /// not move back). So no small window is offered: less room than a
    /// step tells what is left of the last, down to nothing, and a reader
    /// that frees a few bytes at a time does not draw the sender into
    /// sending as few. Steps of the room, as Linux, rather than RFC 1122's
    /// right edge held until it can move a step: with that the window told
    /// shrinks with each segment that comes and grows back, and a repeated
    /// acknowledgment whose window changed is not one (RFC 5681), so
    /// NewReno missed its fast retransmits (three times as slow at 25 %
    /// loss on the tests' wire). (Segments are taken as far as `window`:
    /// there is room for them.)
    fn advertised(self: *const Connection) u32 {
        const room: u32 = @intCast(@min(self.rx.free(), @as(usize, 0xFFFF) << self.rcv_wscale));
        const told_raw = self.rcv_adv -% self.rcv_nxt;
        const told: u32 = if (@as(i32, @bitCast(told_raw)) > 0) told_raw else 0;
        return @max(room - room % self.windowStep(), told);
    }

    /// The bytes of `tx` that are on the wire: sent and not acknowledged.
    fn sentData(self: *const Connection) u32 {
        var flight = self.snd_nxt -% self.snd_una;
        if (!self.syn_acked and flight > 0) flight -= 1; // the SYN
        return @min(flight, @as(u32, @intCast(self.tx.len)));
    }

    /// Our FIN is on the wire, or has been acknowledged.
    fn finSent(self: *const Connection) bool {
        if (self.fin_acked) return true;
        return self.fin_queued and self.syn_acked and self.snd_nxt -% self.snd_una == self.tx.len + 1;
    }

    /// Whether the SYN `s`, which came for this connection while it sits
    /// out TIME-WAIT, starts a new connection of the same two ends, which
    /// may end the wait early (RFC 1122 4.2.2.13, RFC 6191): it must start
    /// above everything the old one received, or carry a timestamp newer
    /// than its last (as Linux's `tcp_timewait_state_process` decides). A
    /// SYN from before, sent again, does neither.
    pub fn takesNewSyn(self: *const Connection, s: Segment) bool {
        if (self.state != .time_wait or !s.flags.syn or s.flags.ack or s.flags.rst) return false;
        if (self.ts_ok) {
            if (s.ts) |t| {
                if (seqLt(t.val, self.ts_recent)) return false; // older: from before (PAWS)
                if (seqLt(self.ts_recent, t.val)) return true;
            }
        }
        return seqLt(self.rcv_nxt, s.seq);
    }

    /// TIME-WAIT ends now (a new connection of the same two ends takes
    /// its place: `takesNewSyn`): closed, with no error.
    pub fn endTimeWait(self: *Connection) void {
        if (self.state == .time_wait) self.finish(null);
    }

    /// A segment for this connection came (its addresses and ports
    /// matched, its checksum was right).
    pub fn receive(self: *Connection, now: u64, seg: Segment) void {
        switch (self.state) {
            .closed => return,
            .syn_sent => return self.receiveSynSent(now, seg),
            else => {},
        }
        var s = seg;
        // Both sides opened at once (RFC 9293, figure 7): the peer's
        // SYN+ACK repeats its SYN, which we have. Its SYN is old and
        // trimmed off (3.10.7.4: only the new part of a segment is
        // processed), and what is left, at `rcv_nxt`, acknowledges ours
        // and opens the connection (as BSD trims it; Linux lets this one
        // through its RFC 5961 check). Taken whole it was unacceptable,
        // and both sides dropped the other's SYN+ACK until they gave up.
        if (self.state == .syn_received and s.flags.syn and s.flags.ack and s.seq +% 1 == self.rcv_nxt) {
            s.flags.syn = false;
            s.seq +%= 1;
            // A SYN's window is never scaled (RFC 7323, 2.2): put in the
            // terms of the others, rounded down.
            s.window >>= self.snd_wscale;
        }
        if (self.keepalive) {
            self.keep_deadline = now + self.config.keep_idle;
            self.keep_sent = 0;
        }

        // Older than what was last seen (RFC 7323, PAWS): a stray from
        // before the numbers wrapped. Acknowledged and dropped.
        if (self.ts_ok and !s.flags.rst) {
            if (s.ts) |t| {
                if (seqLt(t.val, self.ts_recent)) {
                    self.ack_pending = true;
                    return;
                }
            }
        }

        // Is any of it in the window?
        const wnd = self.window();
        const len = s.seqLen();
        const acceptable = if (len == 0)
            (if (wnd == 0) s.seq == self.rcv_nxt else seqLe(self.rcv_nxt, s.seq) and seqLt(s.seq, self.rcv_nxt +% wnd))
        else
            wnd != 0 and ((seqLe(self.rcv_nxt, s.seq) and seqLt(s.seq, self.rcv_nxt +% wnd)) or
                (seqLe(self.rcv_nxt, s.seq +% len -% 1) and seqLt(s.seq +% len -% 1, self.rcv_nxt +% wnd)) or
                // Starts before and ends after: the window is inside it.
                (seqLt(s.seq, self.rcv_nxt) and seqLe(self.rcv_nxt +% wnd, s.seq +% len)));
        if (!acceptable) {
            // A FIN sent again finds us in TIME-WAIT: answered, and the
            // wait starts over. Anything else out of the window: told so.
            if (!s.flags.rst) self.ack_pending = true;
            // Data that was all here already (our acknowledgment of it was
            // lost, it was sent again too soon, or the network made a
            // copy): told in a D-SACK block.
            const plen: u32 = @intCast(s.payload.len);
            if (self.sack_ok and !s.flags.rst and !s.flags.syn and plen != 0 and seqLe(s.seq +% plen, self.rcv_nxt)) {
                self.dsack = .{ .left = s.seq, .right = s.seq +% plen };
            }
            if (self.state == .time_wait and s.flags.fin) self.time_wait_deadline = now + self.config.time_wait;
            return;
        }

        // A reset must be exactly the next number expected (RFC 5961):
        // one that is merely in the window is asked about, not obeyed.
        if (s.flags.rst) {
            if (s.seq != self.rcv_nxt) {
                self.ack_pending = true;
                return;
            }
            return self.finish(if (self.state == .syn_received and self.active) .refused else .reset);
        }
        // A SYN on a connection that is open: asked about too.
        if (s.flags.syn) {
            self.ack_pending = true;
            return;
        }
        if (!s.flags.ack) return;

        if (self.state == .syn_received) {
            if (!(seqLt(self.snd_una, s.ack) and seqLe(s.ack, self.snd_max))) {
                self.reset_pending = .{ .seq = s.ack, .ack = null };
                return;
            }
            self.state = if (self.fin_queued) .fin_wait_1 else .established;
            self.snd_wnd = @as(u32, s.window) << self.snd_wscale;
            self.max_sndwnd = @max(self.max_sndwnd, self.snd_wnd);
            self.snd_wl1 = s.seq;
            self.snd_wl2 = s.ack;
        }

        if (!self.acknowledged(now, s)) return;
        if (self.state == .closed) return;

        // The newest timestamp of a segment that reaches what was last
        // acknowledged is the one to echo.
        if (self.ts_ok) {
            if (s.ts) |t| {
                if (seqLe(s.seq, self.rcv_nxt)) self.ts_recent = t.val;
            }
        }

        // Its data: if it starts where we are, taken (what overlaps what
        // we have is skipped); if beyond, held until the gap before it is
        // filled.
        // What came is acknowledged at once when the sender needs to know
        // now (RFC 5681, 4.2): data out of order (a repeated
        // acknowledgment with SACK blocks, for fast retransmit), data that
        // fills all or part of a gap, data that was all here already (our
        // acknowledgment was lost), data the buffer had no room for (the
        // window is closed). Otherwise it may wait (`acknowledgeLater`).
        var took_all = true;
        var held_all = true;
        const receiving = switch (self.state) {
            .established, .fin_wait_1, .fin_wait_2 => true,
            else => false, // the peer has closed: it has nothing to send
        };
        const end = s.seq +% @as(u32, @intCast(s.payload.len));
        if (s.payload.len != 0 and receiving) {
            const gap = self.held.count != 0;
            var now_ack = gap;
            if (seqLe(s.seq, self.rcv_nxt)) {
                const skip = self.rcv_nxt -% s.seq;
                // Its start was here already: told (D-SACK).
                if (skip != 0 and self.sack_ok) self.dsack = .{ .left = s.seq, .right = if (skip < s.payload.len) self.rcv_nxt else end };
                if (skip < s.payload.len) {
                    var data = s.payload[skip..];
                    // Nothing after the FIN where it is known to be.
                    if (self.fin_seq) |f| data = data[0..@min(data.len, f -% self.rcv_nxt)];
                    const dup = self.heldOverlap(self.rcv_nxt, self.rcv_nxt +% @as(u32, @intCast(data.len)));
                    if (dup != null and self.sack_ok and skip == 0) self.dsack = dup;
                    const n = self.rx.push(data);
                    self.rcv_nxt +%= @intCast(n);
                    took_all = n == s.payload.len - skip;
                    if (!took_all) now_ack = true;
                    self.last_data_at = now;
                } else now_ack = true; // all of it old
            } else {
                held_all = self.hold(s.seq, s.payload, wnd);
                took_all = false; // a gap before it
                now_ack = true;
            }
            if (now_ack) self.ack_pending = true else self.acknowledgeLater(now, s.payload.len);
        }

        // Its FIN, once everything before it is here. Anything held is
        // beyond the peer's last byte, which a peer cannot send: dropped.
        // Otherwise what is held after the data just taken is counted in.
        // A FIN beyond a gap (with all its data held) is remembered where
        // it is, and taken when the gap is filled.
        const fin_now = s.flags.fin and took_all and end == self.rcv_nxt;
        if (s.flags.fin and !fin_now and held_all and receiving and !self.fin_received and seqLt(self.rcv_nxt, end)) {
            self.holdFin(end, wnd);
            self.ack_pending = true;
        }
        if (fin_now) self.held.clear() else self.deliverHeld();
        const fin_reached = if (self.fin_seq) |f| f == self.rcv_nxt and receiving else false;
        if (fin_now or fin_reached) {
            self.fin_seq = null;
            switch (self.state) {
                .established => self.state = .close_wait,
                .fin_wait_1 => self.state = .closing,
                .fin_wait_2 => self.enterTimeWait(now),
                else => {},
            }
            if (!self.fin_received) {
                self.fin_received = true;
                self.rcv_nxt +%= 1;
            }
            self.ack_pending = true;
        }
    }

    /// `len` bytes of data came in order, with nothing that makes their
    /// acknowledgment urgent (RFC 1122, 4.2.3.2; RFC 5681, 4.2): it goes
    /// at once if more than a full segment is unacknowledged now (so
    /// every second full segment is acknowledged), or while the first
    /// segments of the connection are (`quick_acks`, not once it is seen
    /// to be interactive); else it waits up to `config.delack` for data
    /// of ours to ride on. A push (PSH) changes nothing.
    fn acknowledgeLater(self: *Connection, now: u64, len: usize) void {
        self.rcv_mss = @intCast(@max(self.rcv_mss, @min(len, DEFAULT_MSS)));
        if (self.config.delack == 0) {
            self.ack_pending = true;
            return;
        }
        if (self.quick_acks != 0 and !self.pingpong) {
            self.quick_acks -= 1;
            self.ack_pending = true;
            return;
        }
        if (self.rcv_nxt -% self.rcv_acked > self.rcv_mss) {
            self.ack_pending = true;
            return;
        }
        if (self.delack_deadline == null) self.delack_deadline = now + self.config.delack;
    }

    /// `TCP_QUICKACK`: on, the next segments are acknowledged at once
    /// (and one that waits goes now); off, they may wait. Not for good,
    /// as on Linux: what the connection does next decides again.
    pub fn setQuickack(self: *Connection, on: bool) void {
        if (on) {
            self.pingpong = false;
            self.quick_acks = @intCast(@min(QUICK_ACKS, self.rx.buf.len / (2 * @as(usize, @max(self.rcv_mss, 1)))));
            if (self.delack_deadline != null) {
                self.delack_deadline = null;
                self.ack_pending = true;
            }
        } else self.pingpong = true;
    }

    /// What `TCP_QUICKACK` reads back: whether acknowledgments go at once.
    pub fn quickack(self: *const Connection) bool {
        return !self.pingpong;
    }

    /// Data that starts beyond `rcv_nxt`: put at its place in `rx`, past
    /// what came in order, as far as the window `wnd` and the room there
    /// reach (what is beyond is dropped, as it would be in order), and
    /// never past the FIN where it is known to be. Dropped whole if the
    /// list of ranges held is full and it touches none. Whether all of it
    /// was taken.
    fn hold(self: *Connection, seq: u32, data: []const u8, wnd: u32) bool {
        const off = seq -% self.rcv_nxt;
        var limit: u32 = @intCast(@min(wnd, self.rx.free()));
        if (self.fin_seq) |f| limit = @min(limit, f -% self.rcv_nxt);
        if (off == 0 or off >= limit) return false;
        const n: u32 = @min(@as(u32, @intCast(data.len)), limit - off);
        // Some of it is held already: the first such part is told (D-SACK).
        if (self.sack_ok) {
            if (self.heldOverlap(seq, seq +% n)) |dup| self.dsack = dup;
        }
        if (!self.held.add(self.rcv_nxt, seq, seq +% n)) return false;
        // (Bytes already held are written again, with what should be the
        // same: a sequence number has one place, whatever brought it.)
        self.rx.put(self.rx.len + off, data[0..n]);
        return n == data.len;
    }

    /// The first part of `from` up to `to` that is held already.
    fn heldOverlap(self: *const Connection, from: u32, to: u32) ?SackBlock {
        for (self.held.slice()) |r| {
            const lo = if (seqLt(r.left, from)) from else r.left;
            const hi = if (seqLt(to, r.right)) to else r.right;
            if (seqLt(lo, hi)) return .{ .left = lo, .right = hi };
        }
        return null;
    }

    /// The peer's FIN came beyond a gap, at `at`: remembered, if it is
    /// inside the window (`wnd`) and the buffer, nothing held lies beyond
    /// it, and no other place was told before (a peer's stream has one
    /// end: the first is kept).
    fn holdFin(self: *Connection, at: u32, wnd: u32) void {
        if (self.fin_seq != null) return;
        const off = at -% self.rcv_nxt;
        if (off == 0 or off > @min(wnd, self.rx.free())) return;
        for (self.held.slice()) |r| {
            if (seqLt(at, r.right)) return;
        }
        self.fin_seq = at;
    }

    /// What is held from `rcv_nxt` on, now that the gap before it is
    /// filled: counted into `rx`, where it already is, in order.
    fn deliverHeld(self: *Connection) void {
        while (self.held.count != 0 and seqLe(self.held.items[0].left, self.rcv_nxt)) {
            const right = self.held.items[0].right;
            self.held.removeFirst();
            if (seqLt(self.rcv_nxt, right)) {
                const n = right -% self.rcv_nxt;
                // Never so (a range ends within the free part), but not
                // believed blindly: what does not fit is not counted.
                if (n > self.rx.free()) {
                    self.held.clear();
                    return;
                }
                self.rx.grow(n);
                self.rcv_nxt = right;
            }
        }
    }

    /// In SYN-SENT (RFC 9293, 3.10.7.3).
    fn receiveSynSent(self: *Connection, now: u64, s: Segment) void {
        if (s.flags.ack) {
            // An acknowledgment of something we did not send.
            if (seqLe(s.ack, self.iss) or seqLt(self.snd_max, s.ack)) {
                if (!s.flags.rst) self.reset_pending = .{ .seq = s.ack, .ack = null };
                return;
            }
        }
        if (s.flags.rst) {
            if (s.flags.ack) self.finish(.refused);
            return;
        }
        if (!s.flags.syn) return;
        self.takeSyn(s);
        if (s.flags.ack) {
            self.snd_una = s.ack;
            if (seqLt(self.snd_nxt, self.snd_una)) self.snd_nxt = self.snd_una;
            self.syn_acked = true;
            self.snd_wl2 = s.ack;
            self.state = .established;
            self.retries = 0;
            self.rto_deadline = null;
            if (s.ts) |t| {
                const took = @as(u32, @truncate(now)) -% t.ecr;
                if (took < 0x7FFF_FFFF) self.rttMeasured(now, took);
            } else if (self.timing) self.rttMeasured(now, now - self.timed_at);
            self.timing = false;
            if (self.keepalive) self.keep_deadline = now + self.config.keep_idle;
        } else {
            // Both sides opened at once: our SYN again, with its answer.
            self.state = .syn_received;
            self.snd_nxt = self.iss;
        }
        self.ack_pending = true;
    }

    /// One round trip took `r` milliseconds (RFC 6298), measured at `now`.
    /// The least of them is RACK's (RFC 8985, 6.2 step 1), kept for
    /// `MIN_RTT_WINDOW` (Linux's tcp_min_rtt_wlen).
    fn rttMeasured(self: *Connection, now: u64, r: u64) void {
        if (self.min_rtt == null or r <= self.min_rtt.? or now -| self.min_rtt_at > MIN_RTT_WINDOW) {
            self.min_rtt = r;
            self.min_rtt_at = now;
        }
        if (!self.have_rtt) {
            self.srtt = r;
            self.rttvar = r / 2;
            self.have_rtt = true;
        } else {
            const diff = if (self.srtt > r) self.srtt - r else r - self.srtt;
            self.rttvar = (3 * self.rttvar + diff) / 4;
            self.srtt = (7 * self.srtt + r) / 8;
        }
        self.rto = std.math.clamp(self.srtt + @max(4 * self.rttvar, 1), self.config.rto_min, self.config.rto_max);
    }

    /// The acknowledgment and window of `s`. False if `s` is to be
    /// dropped (it acknowledges what was never sent).
    fn acknowledged(self: *Connection, now: u64, s: Segment) bool {
        if (seqLt(self.snd_max, s.ack)) {
            self.ack_pending = true;
            return false;
        }
        // Older than anything the peer can have had on its way (RFC 5961,
        // 5.2: below SND.UNA - MAX.SND.WND): not believed either, and the
        // segment, data and all, is dropped with an acknowledgment, so that
        // data put in blind needs the acknowledgment right as well as the
        // sequence number (as Linux drops it).
        if (self.syn_acked and seqLt(s.ack, self.snd_una -% self.max_sndwnd)) {
            self.ack_pending = true;
            return false;
        }
        const flight = self.snd_max -% self.snd_una;
        // What was acknowledged or SACKed before this one (for what it
        // newly tells, RACK's).
        const old_una = self.snd_una;
        const old_sacked = self.sacked;
        var old_sacked_bytes: i64 = 0;
        for (old_sacked.slice()) |r| old_sacked_bytes += r.right -% r.left;
        var dup = false;
        if (seqLt(self.snd_una, s.ack)) {
            var acked = s.ack -% self.snd_una;
            const total = acked;
            if (!self.syn_acked) {
                self.syn_acked = true;
                acked -= 1;
            }
            const data: u32 = @min(acked, @as(u32, @intCast(self.tx.len)));
            const fin_acked = self.fin_queued and acked > data;
            if (fin_acked) self.fin_acked = true;
            self.tx.drop(data);
            self.snd_una = s.ack;
            if (seqLt(self.snd_nxt, self.snd_una)) self.snd_nxt = self.snd_una;
            self.retries = 0;
            // (Kept from falling behind, where it would look ahead once
            // the numbers wrap.)
            if (seqLe(self.snd_sml, self.snd_una)) self.snd_sml = self.snd_una;

            // How long the round trip took: by the timestamp echoed, or
            // by the one segment being timed (never one sent twice).
            if (self.ts_ok and s.ts != null) {
                const echoed = s.ts.?.ecr;
                const took = @as(u32, @truncate(now)) -% echoed;
                if (took < 0x7FFF_FFFF) self.rttMeasured(now, took);
            } else if (self.timing and seqLt(self.timed_seq, s.ack)) {
                self.rttMeasured(now, now - self.timed_at);
            }
            if (self.timing and seqLt(self.timed_seq, s.ack)) self.timing = false;

            // The congestion window.
            const mss: u32 = self.mss;
            if (self.in_recovery) {
                if (seqLe(self.recover, s.ack)) {
                    // Everything sent before the loss is through.
                    self.cwnd = if (self.undone) self.cwnd else @max(self.ssthresh, mss);
                    self.undone = false;
                    self.in_recovery = false;
                    self.recoveryEnded();
                } else if (!self.sack_ok) {
                    // Only part: the next hole is sent at once (NewReno).
                    self.fast_retransmit = true;
                    self.cwnd = (self.cwnd -| total) + mss;
                }
                // (With SACK the window stays, and what goes next is the
                // scoreboard's to say: `transmit`.)
            } else if (self.cwnd < self.ssthresh) {
                // Slow start: by what was acknowledged, however many
                // segments one acknowledgment covers (as Linux counts;
                // RFC 5681's one segment per acknowledgment is slow when
                // a receiver acknowledges several at once).
                self.cwnd +|= total;
            } else {
                self.cwnd +|= @max(mss * mss / @max(self.cwnd, 1), 1); // one segment a round trip
            }
            self.dup_acks = 0;
            // What a timeout had sent is through.
            if (self.rto_recovery and seqLe(self.recover, s.ack)) {
                self.rto_recovery = false;
                self.recoveryEnded();
            }

            self.rto_deadline = if (self.snd_una == self.snd_max) null else now + self.rto;

            if (fin_acked) switch (self.state) {
                .fin_wait_1 => {
                    self.state = .fin_wait_2;
                    if (self.let_go) self.fin_wait_deadline = now + self.config.fin_timeout;
                },
                .closing => self.enterTimeWait(now),
                .last_ack => {
                    self.finish(null);
                    return true;
                },
                else => {},
            };
        } else if (self.sack_ok) {
            // With SACK a repeated acknowledgment is one that tells of
            // more data held (RFC 6675, 2), with data of its own or not:
            // counted below, once its blocks are taken.
            dup = s.ack == self.snd_una and flight != 0 and self.syn_acked;
        } else if (s.ack == self.snd_una and s.payload.len == 0 and !s.flags.fin and flight != 0 and
            self.snd_wnd != 0 and (@as(u32, s.window) << self.snd_wscale) == self.snd_wnd)
        {
            // The same acknowledgment again, with nothing new: something
            // after it arrived, so something before that is missing.
            // (Not while the peer's window is closed: those answer probes.)
            self.dup_acks +|= 1;
            const mss: u32 = self.mss;
            if (self.dup_acks == 3 and !self.in_recovery) {
                self.ssthresh = @max(flight / 2, 2 * mss);
                self.recover = self.snd_max;
                self.in_recovery = true;
                self.fast_retransmit = true;
                self.cwnd = self.ssthresh + 3 * mss;
            } else if (self.in_recovery) {
                self.cwnd +|= mss; // each one means a segment has left the wire
            }
        }

        // What the peer says it holds beyond what it acknowledged.
        while (self.sacked.count != 0 and seqLe(self.sacked.items[0].left, self.snd_una)) self.sacked.removeFirst();
        if (self.sack_ok and self.syn_acked) {
            const before = self.sackedBytes();
            self.takeSack(s);
            if (dup and self.sackedBytes() != before) self.dup_acks +|= 1;
            // RACK (RFC 8985, 6.2): what this tells, then what is lost by
            // it; a probe's end (7.4); recovery if anything is lost.
            self.rackUpdate(now, s, old_una, &old_sacked);
            self.xmit.ackTo(self.snd_una);
            self.rackReoWndUpdate(s);
            _ = self.rackDetectLoss(now);
            self.tlpAck(s, old_una);
            self.sackLoss();
            // PRR (RFC 6937): the window for what this one delivered.
            if (self.in_recovery and !self.undone) {
                const now_sacked: i64 = self.sackedBytes();
                const delivered = @as(i64, self.snd_una -% old_una) + now_sacked - old_sacked_bytes;
                self.prrAck(@intCast(@max(delivered, 0)));
            }
            // The probe timer: started again by what acknowledges new data
            // (7.2), and not while anything is SACKed or recovery goes on.
            if (seqLt(old_una, self.snd_una)) self.tlpArm(now) else if (self.sacked.count != 0 or self.in_recovery) self.tlp_deadline = null;
        }

        // The peer's window, from the newest segment (RFC 9293, 3.10.7.4):
        // one with a later sequence number, or the same and a later
        // acknowledgment. One with both the same as the last is newer
        // only if its window is the larger (Linux's
        // `tcp_may_update_window`): a receiver does not take its window
        // back without acknowledging more, so of two such segments the
        // smaller window is the older one, come late. Taken as RFC 9293
        // has it (whichever came last), a "window closed" that came after
        // the "open again" that followed it left the sender waiting for
        // its probe timer, a second and more: seen over loopback, where
        // two CPUs take in segments of one connection (2026-11-30, a
        // megabyte that took up to 15 s).
        const new_wnd = @as(u32, s.window) << self.snd_wscale;
        const later = seqLt(self.snd_wl1, s.seq) or (self.snd_wl1 == s.seq and seqLt(self.snd_wl2, s.ack));
        const same = self.snd_wl1 == s.seq and self.snd_wl2 == s.ack;
        if (later or (same and new_wnd > self.snd_wnd)) {
            const was = self.snd_wnd;
            self.snd_wnd = new_wnd;
            self.max_sndwnd = @max(self.max_sndwnd, self.snd_wnd);
            self.snd_wl1 = s.seq;
            self.snd_wl2 = s.ack;
            if (self.snd_wnd != 0) self.probe_due = false;
            // A closed window opens: the byte that probed it was not
            // taken, so sending starts at it again, and the timer, which
            // the probes had slowed down, at its ordinary time.
            if (was == 0 and self.snd_wnd != 0 and self.syn_acked and self.snd_nxt != self.snd_una) {
                self.snd_nxt = self.snd_una;
                // (Going back like this, SACK's recovery, which sends
                // only from the scoreboard, ends.)
                if (self.sack_ok) self.in_recovery = false;
                self.rto = if (self.have_rtt) std.math.clamp(self.srtt + @max(4 * self.rttvar, 1), self.config.rto_min, self.config.rto_max) else self.config.rto_initial;
                self.rto_deadline = null;
            }
        }
        return true;
    }

    /// The SACK blocks of `s`, as far as they make sense: each must be of
    /// data sent and not acknowledged, and the first unacknowledged byte
    /// is missing whatever a block says (the acknowledgment says so).
    /// Older blocks (D-SACK, RFC 2883), reversed or empty ones, ones
    /// beyond what was sent, and ones that find the list full are passed
    /// over: forgetting what the peer holds only costs sending it again.
    fn takeSack(self: *Connection, s: Segment) void {
        const data_end = self.snd_una +% @as(u32, @intCast(self.tx.len));
        var blocks = s.sack[0..@min(s.sack_count, MAX_SACK_BLOCKS)];
        if (isDsack(s)) {
            self.dsackSeen(blocks[0]);
            blocks = blocks[1..]; // nothing new held
        }
        // (Measured from `snd_una`: comparing the edges with each other
        // two by two lets through a block wider than half the numbers,
        // which wraps around past what was sent.)
        const out = self.snd_max -% self.snd_una;
        for (blocks) |b| {
            const lo = b.left -% self.snd_una;
            const hi = b.right -% self.snd_una;
            if (!(lo != 0 and lo < hi and hi <= out)) continue;
            // Not the FIN: it is sent again until it is acknowledged.
            const right = if (seqLt(data_end, b.right)) data_end else b.right;
            if (!seqLt(b.left, right)) continue;
            _ = self.sacked.add(self.snd_una, b.left, right);
        }
    }

    /// Whether the first SACK block of `s` is a D-SACK (RFC 2883, 4): one
    /// that tells of data that came twice, below the acknowledgment or
    /// inside the second block, rather than of data held.
    pub fn isDsack(s: Segment) bool {
        if (s.sack_count == 0) return false;
        const b = s.sack[0];
        if (!seqLt(b.left, b.right)) return false;
        if (seqLe(b.right, s.ack)) return true;
        if (s.sack_count < 2) return false;
        const c = s.sack[1];
        return seqLe(c.left, b.left) and seqLe(b.right, c.right);
    }

    /// The peer says `b` came twice. If it is one of the segments sent
    /// again in the recovery that may be undone, one fewer is left that
    /// may have been needed; when none is left, nothing was lost (what
    /// was sent again went for nothing: the first copies came late), and
    /// the window is put back as it was before (`undo`). A D-SACK of a
    /// segment the network itself copied counts for nothing. (A
    /// retransmission the network copied while the first was lost would
    /// count, wrongly; for that to fool it every one sent again must be
    /// so, as Linux, RFC 3708, takes.)
    fn dsackSeen(self: *Connection, b: SackBlock) void {
        const marker = self.undo_marker orelse return;
        if (!(seqLe(marker, b.left) and seqLe(b.right, self.snd_max))) return;
        for (self.undo_ranges[0..self.undo_count], 0..) |r, i| {
            if (seqLe(r.left, b.left) and seqLe(b.right, r.right)) {
                // Once for each: a copy the network made and the one sent
                // again may both be told of, and an acknowledgment that
                // tells of one may come twice.
                const bit = @as(u8, 1) << @intCast(i);
                if (self.undo_told & bit != 0) return;
                self.undo_told |= bit;
                self.undo_retrans -|= 1;
                if (self.undo_retrans == 0) self.undo();
                return;
            }
        }
    }

    /// Put the window back as it was before the recovery that was not
    /// needed (as Linux's `tcp_undo_cwnd_reduction`). In it still, it
    /// goes on (gaps may be lost yet), and the window stays when it ends.
    fn undo(self: *Connection) void {
        self.cwnd = @max(self.cwnd, self.prior_cwnd);
        self.ssthresh = @max(self.ssthresh, self.prior_ssthresh);
        self.undo_marker = null;
        self.undone = self.in_recovery;
    }

    /// Something of `r` is sent again in a recovery that may be undone:
    /// remembered, or, if there is no more room, no undo.
    fn undoNote(self: *Connection, r: Range) void {
        if (self.undo_marker == null or !self.sack_ok) return;
        if (r.len == 0 or self.undo_count == UNDO_RANGES) {
            // (A FIN sent again is never told of by a D-SACK.)
            self.undo_marker = null;
            return;
        }
        self.undo_ranges[self.undo_count] = .{ .left = r.seq, .right = r.seq +% r.len };
        self.undo_count += 1;
        self.undo_retrans += 1;
    }

    // -----------------------------------------------------------------
    // Loss recovery with SACK: RFC 6675's scoreboard (`sacked`, what the
    // peer holds above `snd_una`; `pipe`, what is taken to be on the
    // wire; `nextSeg`, what goes again next), with what is lost found by
    // RACK (RFC 8985) instead of by RFC 6675's count of what is held
    // above it. A segment is lost when something sent after it has been
    // acknowledged or SACKed and, since it was sent, a round trip and the
    // reordering window have gone by (`rackDetectLoss`); the window is a
    // quarter of the least round trip (more after D-SACKs), and nothing
    // when no reordering has been seen and DupThresh segments are SACKed,
    // which is all that is left of the count of three (as RFC 8985 keeps
    // it). Recovery starts when anything is lost (`sackLoss`) and lasts
    // until what had been sent then is acknowledged. At the tail, where
    // nothing sent after a loss comes back to tell of it, a probe (TLP,
    // RFC 8985 section 7) goes before the retransmission timeout, and the
    // SACK that answers it finds the loss.

    /// RFC 6675's DupThresh: this many segments SACKed with no reordering
    /// seen and RACK's reordering window is nothing.
    pub const DUP_THRESH = 3;
    /// How long the least round trip is kept (Linux's tcp_min_rtt_wlen;
    /// RFC 8985 leaves it to the implementation).
    pub const MIN_RTT_WINDOW: u64 = 300_000;
    /// RFC 8985's WCDelAckT: the longest a peer is taken to delay an
    /// acknowledgment, added to the probe timeout when one segment is out.
    pub const WC_DEL_ACK: u64 = 200;
    /// The least probe timeout. RFC 8985 says two smoothed round trips,
    /// which on a path faster than this clock's millisecond is nothing;
    /// Linux holds it to 10 ms too.
    pub const PTO_MIN: u64 = 10;

    /// Bytes the peer holds above `snd_una`, by its SACK blocks.
    fn sackedBytes(self: *const Connection) u32 {
        var n: u32 = 0;
        for (self.sacked.slice()) |r| n +%= r.right -% r.left;
        return n;
    }

    /// RACK.segs_sacked >= DupThresh (RFC 8985, 6.2 step 4), counted as
    /// RFC 6675 counts what is held: more than DupThresh - 1 segments'
    /// worth, or DupThresh ranges (segments here are not kept apart).
    fn dupThreshSacked(self: *const Connection) bool {
        return self.sacked.count >= DUP_THRESH or self.sackedBytes() > (DUP_THRESH - 1) * @as(u32, self.mss);
    }

    /// Bytes from `from` up to `to` that the peer does not hold.
    fn unsacked(self: *const Connection, from: u32, to: u32) u32 {
        if (!seqLt(from, to)) return 0;
        var n = to -% from;
        for (self.sacked.slice()) |r| {
            const lo = if (seqLt(r.left, from)) from else r.left;
            const hi = if (seqLt(to, r.right)) to else r.right;
            if (seqLt(lo, hi)) n -= hi -% lo;
        }
        return n;
    }

    /// Whether the byte `seq`, sent and not acknowledged, is lost: the
    /// peer does not hold it, and RACK or a timeout took it to be lost
    /// (sent again since or not).
    pub fn isLost(self: *const Connection, seq: u32) bool {
        if (!(seqLe(self.snd_una, seq) and seqLt(seq, self.snd_max))) return false;
        for (self.sacked.slice()) |r| {
            if (seqLe(r.left, seq) and seqLt(seq, r.right)) return false;
        }
        for (self.xmit.slice(), 0..) |r, i| {
            if (seqLe(self.xmit.runStart(i), seq) and seqLt(seq, r.end)) return r.lost;
        }
        return false;
    }

    /// Whether anything is lost and not sent again since.
    fn anyLost(self: *const Connection) bool {
        for (self.xmit.slice(), 0..) |r, i| {
            if (r.lost and !r.retrans and self.unsacked(self.xmit.runStart(i), r.end) != 0) return true;
        }
        return false;
    }

    /// What is taken to be on the wire (RFC 6675's SetPipe with RACK's
    /// marks, as Linux counts its packets in flight), in bytes: each byte
    /// sent and neither acknowledged nor held counts once unless it is
    /// lost, and once more while a copy sent again is out. So a lost byte
    /// sent again counts once, one sent again that was not lost (a probe,
    /// or going back after a timeout) twice, and what is held never.
    pub fn pipe(self: *const Connection) u32 {
        var n: u32 = 0;
        for (self.xmit.slice(), 0..) |r, i| {
            const k: u32 = @as(u32, @intFromBool(!r.lost)) + @intFromBool(r.retrans);
            if (k != 0) n +%= k * self.unsacked(self.xmit.runStart(i), r.end);
        }
        return n;
    }

    /// Bytes to send again (`len` from `seq`), and the FIN after them if
    /// `fin`.
    pub const Range = struct { seq: u32, len: u32, fin: bool = false };

    /// What goes again next in recovery (RFC 6675's NextSeg, its rule 1):
    /// the first part of what is lost and not sent again since, a segment
    /// at most, never into what the peer holds, with the FIN if it reaches
    /// it. New data comes after it (rule 2, the caller's). Not RFC 6675's
    /// rules 3 and 4 (gaps not known to be lost, and the rescue): what
    /// RACK has not taken for lost may only be late, and a loss at the
    /// tail is the probe's to find (Linux sends neither either).
    pub fn nextSeg(self: *const Connection) ?Range {
        const fin_out = self.finSent() and !self.fin_acked;
        const data_end = self.snd_max -% @intFromBool(fin_out);
        for (self.xmit.slice(), 0..) |r, i| {
            if (!r.lost or r.retrans) continue;
            var at = self.xmit.runStart(i);
            if (seqLt(at, self.snd_una)) at = self.snd_una;
            var limit = r.end;
            for (self.sacked.slice()) |h| {
                if (seqLe(h.right, at)) continue;
                if (seqLe(h.left, at)) {
                    at = h.right; // inside what the peer holds: past it
                    continue;
                }
                if (seqLt(h.left, limit)) limit = h.left;
                break;
            }
            if (!seqLt(at, limit)) continue;
            const top = if (seqLt(data_end, limit)) data_end else limit;
            var len: u32 = 0;
            if (seqLt(at, top)) len = @min(top -% at, self.mss);
            const fin = fin_out and at +% len == data_end and seqLt(data_end, limit);
            if (len == 0 and !fin) continue;
            return .{ .seq = at, .len = len, .fin = fin };
        }
        return null;
    }

    /// RACK_sent_after (RFC 8985, 6.2), by sendings' numbers: whether the
    /// sending `o1` ending at `e1` went after `o2` ending at `e2` (in one
    /// run, which went in order: the higher numbers went after).
    fn sentAfter(o1: u64, e1: u32, o2: u64, e2: u32) bool {
        return o1 > o2 or (o1 == o2 and seqLt(e2, e1));
    }

    /// The highest end of a part of `lo` up to `hi` that was not
    /// acknowledged (below `una`) or SACKed (`held`) before; null if all of
    /// it was.
    fn newlyUpTo(lo: u32, hi: u32, una: u32, held: *const Ranges) ?u32 {
        var x = hi;
        outer: while (seqLt(lo, x) and seqLt(una, x)) {
            for (held.slice()) |r| {
                if (seqLt(r.left, x) and seqLe(x, r.right)) {
                    x = r.left;
                    continue :outer;
                }
            }
            return x;
        }
        return null;
    }

    /// RACK's steps 2 and 3 (RFC 8985, 6.2), for what `s` newly
    /// acknowledges or SACKs (beyond `old_una` and `old_sacked`): the most
    /// recently sent of it sets RACK.xmit_ts, RACK.end_seq and RACK.rtt,
    /// unless it was sent again and the answer may be the first copy's
    /// (the timestamp echoed is older than the copy, or it came back
    /// quicker than any round trip); and anything of it never sent again
    /// that lies below what had been acknowledged or SACKed before came
    /// late, not lost: reordering.
    /// (The sending of a part of a run is taken to be its run's first: so
    /// a run's own parts compare by their numbers, and nothing is taken
    /// to be later than it was.)
    fn rackUpdate(self: *Connection, now_ms: u64, s: Segment, old_una: u32, old_sacked: *const Ranges) void {
        const now = self.micros(now_ms);
        var best_order: ?u64 = null;
        var best_at: u64 = 0;
        var best_end: u32 = 0;
        var best_ever = false;
        var top: ?u32 = null;
        for (self.xmit.slice(), 0..) |r, i| {
            const rs = self.xmit.runStart(i);
            var end: ?u32 = null;
            if (seqLt(rs, self.snd_una)) {
                end = newlyUpTo(rs, if (seqLt(self.snd_una, r.end)) self.snd_una else r.end, old_una, old_sacked);
            }
            for (self.sacked.slice()) |h| {
                const lo = if (seqLt(h.left, rs)) rs else h.left;
                const hi = if (seqLt(r.end, h.right)) r.end else h.right;
                if (!seqLt(lo, hi)) continue;
                if (newlyUpTo(lo, hi, old_una, old_sacked)) |e| {
                    if (end == null or seqLt(end.?, e)) end = e;
                }
            }
            const e = end orelse continue;
            if (top == null or seqLt(top.?, e)) top = e;
            if (!r.ever and seqLt(e, self.rack_fack)) self.reordering_seen = true;
            if (r.ever) {
                if (self.ts_ok and s.ts != null and seqLt(s.ts.?.ecr, @as(u32, @truncate(r.at / 1000)))) continue;
                if (self.leastRttUs()) |m| {
                    if (now -| r.at < m) continue;
                }
            }
            if (best_order == null or sentAfter(r.first, e, best_order.?, best_end)) {
                best_order = r.first;
                best_at = r.at;
                best_end = e;
                best_ever = r.ever;
            }
        }
        if (top) |t| {
            if (seqLt(self.rack_fack, t)) self.rack_fack = t;
        }
        const order = best_order orelse return;
        self.rack_rtt = now -| best_at;
        // A round trip by the microsecond, of a segment sent once.
        if (self.fine and !best_ever) self.fineRtt(now, self.rack_rtt);
        if (self.rack_order == null or sentAfter(order, best_end, self.rack_order.?, self.rack_end)) {
            self.rack_order = order;
            self.rack_end = best_end;
        }
    }

    /// RACK's step 4 (RFC 8985, 6.2), for each acknowledgment: a D-SACK
    /// says a segment taken for lost was only late, so the reordering
    /// window grows by a quarter of the least round trip, once a round
    /// trip, and stays grown for sixteen recoveries (`recoveryEnded`).
    fn rackReoWndUpdate(self: *Connection, s: Segment) void {
        if (self.dsack_round) |r| {
            if (seqLe(r, self.snd_una)) self.dsack_round = null;
        }
        if (self.dsack_round == null and isDsack(s)) {
            self.dsack_round = self.snd_max;
            self.reo_wnd_mult +|= 1;
            self.reo_wnd_persist = 16;
        }
    }

    /// A recovery, fast or after a timeout, is over (RFC 8985, 6.2 step
    /// 4): the reordering window goes back after sixteen with no D-SACK.
    fn recoveryEnded(self: *Connection) void {
        self.reo_wnd_persist -|= 1;
        if (self.reo_wnd_persist == 0) self.reo_wnd_mult = 1;
    }

    /// The microsecond of `now` (milliseconds): the one the caller gave
    /// for this call (`clock_us`), if it lies in that millisecond; else
    /// the millisecond's first.
    fn micros(self: *Connection, now: u64) u64 {
        if (self.clock_us / 1000 == now) {
            self.fine = true;
            return self.clock_us;
        }
        return now * 1000;
    }

    /// `micros`, for the tests.
    pub fn microsForTest(self: *Connection, now: u64) u64 {
        return self.micros(now);
    }

    /// One round trip took `r` microseconds, measured at `now`
    /// (microseconds) from when a segment sent once went out: the least
    /// (kept for `MIN_RTT_WINDOW`) and the smoothed one, for `reoWndUs`.
    fn fineRtt(self: *Connection, now: u64, r: u64) void {
        if (self.min_rtt_us == null or r <= self.min_rtt_us.? or now -| self.min_rtt_us_at > MIN_RTT_WINDOW * 1000) {
            self.min_rtt_us = r;
            self.min_rtt_us_at = now;
        }
        self.srtt_us = if (self.srtt_us) |sm| (7 * sm + r) / 8 else r;
    }

    /// The least round trip in microseconds: measured so where the clock
    /// is fine, else the milliseconds'.
    fn leastRttUs(self: *const Connection) ?u64 {
        if (self.fine) {
            if (self.min_rtt_us) |m| return m;
        }
        return if (self.min_rtt) |m| m * 1000 else null;
    }

    /// RACK.reo_wnd in microseconds, for `rackDetectLoss`: `reoWnd`'s,
    /// where the clock counts milliseconds; with a fine clock, the same
    /// rule on the round trips measured in microseconds (`fineRtt`), with
    /// no floor of a millisecond: a quarter of the least round trip for
    /// each step of the multiplier, at most the smoothed one.
    fn reoWndUs(self: *const Connection) u64 {
        if (!self.fine or self.min_rtt_us == null or self.srtt_us == null) return self.reoWnd() * 1000;
        if (!self.reordering_seen) {
            if (self.in_recovery or self.rto_recovery) return 0;
            if (self.dupThreshSacked()) return 0;
        }
        return @max(@min(@as(u64, self.reo_wnd_mult) * self.min_rtt_us.? / 4, self.srtt_us.?), 1);
    }

    /// RACK.reo_wnd (RFC 8985, 6.2 step 4), in milliseconds: with no
    /// reordering seen, nothing in recovery or with DupThresh segments
    /// SACKed; else a quarter of the least round trip for each step of
    /// the multiplier, at most the smoothed round trip. At least one
    /// millisecond, the clock's step (Linux counts microseconds; a path
    /// whose round trip is under four would have none at all).
    pub fn reoWnd(self: *const Connection) u64 {
        if (!self.reordering_seen) {
            if (self.in_recovery or self.rto_recovery) return 0;
            if (self.dupThreshSacked()) return 0;
        }
        const w = @min(@as(u64, self.reo_wnd_mult) * (self.min_rtt orelse 0) / 4, self.srtt);
        return @max(w, 1);
    }

    /// RACK's step 5 (RFC 8985, 6.2): what was sent before the most
    /// recently sent of what has come back, and is not SACKed, is lost
    /// once a round trip (RACK.rtt) and the reordering window have gone
    /// by since it was sent; for what has not waited that long, the
    /// reordering timer is set (to the latest of them, as the RFC says).
    /// A copy sent again that is lost so is to go again. Whether anything
    /// was newly taken to be lost.
    fn rackDetectLoss(self: *Connection, now_ms: u64) bool {
        self.rack_deadline = null;
        const order = self.rack_order orelse return false;
        // (In microseconds from here: the sendings' times, RACK's round
        // trip and the window.)
        const now = self.micros(now_ms);
        const reo = self.reoWndUs();
        var wait: u64 = 0;
        var newly = false;
        var i: usize = 0;
        while (i < self.xmit.count) : (i += 1) {
            const rs = self.xmit.runStart(i);
            if (self.xmit.items[i].lost and !self.xmit.items[i].retrans) continue;
            if (self.unsacked(rs, self.xmit.items[i].end) == 0) continue;
            const r = self.xmit.items[i];
            // Sent before RACK's segment: a run all of whose sendings came
            // before it; or one that went on around it (in order), as far as
            // below its end, cut there.
            if (r.first > order) continue;
            if (r.last >= order) {
                if (!seqLt(rs, self.rack_end)) continue;
                if (seqLt(self.rack_end, r.end)) {
                    if (!self.xmit.split(i, self.rack_end)) continue;
                    if (self.unsacked(rs, self.rack_end) == 0) continue;
                }
            }
            const due = r.at + self.rack_rtt + reo;
            if (due <= now) {
                self.xmit.items[i].lost = true;
                self.xmit.items[i].retrans = false;
                newly = true;
            } else wait = @max(wait, due - now);
        }
        // (The timer counts milliseconds: the first at or after it.)
        if (wait != 0) self.rack_deadline = now_ms + (wait + 999) / 1000;
        return newly;
    }

    /// After an acknowledgment or RACK's timer: recovery starts if
    /// anything is lost, unless one is going on, what a timeout sent is
    /// not all acknowledged yet, or what was sent is being gone over
    /// again. The threshold is half of what was out; the window falls to
    /// it by Proportional Rate Reduction (`prrAck`), without NewReno's
    /// inflation: `pipe` counts what has left the wire.
    fn sackLoss(self: *Connection) void {
        // An old recovery is no longer undone once the numbers have gone
        // far past what was sent again in it (a D-SACK of them then would
        // be of the same numbers in a later turn).
        if (self.undo_marker != null and self.undo_count != 0 and
            seqLt(self.undo_ranges[self.undo_count - 1].right +% 0x4000_0000, self.snd_una)) self.undo_marker = null;
        if (self.in_recovery) return;
        // (Kept from falling behind, where it would look ahead once the
        // numbers wrap.)
        if (seqLt(self.recover, self.snd_una)) self.recover = self.snd_una;
        if (self.recover != self.snd_una) return; // a timeout's point not reached
        if (self.snd_nxt != self.snd_max or self.snd_una == self.snd_max) return;
        if (!self.anyLost()) return;
        // (What it is undone to, if it was not needed: `dsackSeen`.)
        self.prior_cwnd = self.cwnd;
        self.prior_ssthresh = self.ssthresh;
        self.undo_marker = self.snd_una;
        self.undo_retrans = 0;
        self.undo_count = 0;
        self.undo_told = 0;
        self.undone = false;
        const mss: u32 = self.mss;
        self.ssthresh = @max((self.snd_max -% self.snd_una) / 2, 2 * mss);
        // Proportional Rate Reduction (RFC 6937) takes the window down
        // to the threshold as what was out is delivered (`prrAck`).
        self.recover_fs = self.snd_max -% self.snd_una;
        self.prr_delivered = 0;
        self.prr_out = 0;
        self.recover = self.snd_max;
        self.in_recovery = true;
        self.fast_retransmit = true; // the first lost, whatever the window says
        // A probe out is part of this recovery now (its loss is this one).
        self.tlp_end = null;
        self.tlp_deadline = null;
        self.tlp_due = false;
    }

    /// Set the probe timer (RFC 8985, 7.2) if a probe may go: SACK, data
    /// out, nothing SACKed, no recovery (fast, or after a timeout), no
    /// probe out, an open window. Two smoothed round trips (and the
    /// longest delayed acknowledgment when no more than a segment is out;
    /// a second before any round trip is measured), at least `PTO_MIN`,
    /// and no later than the retransmission timer, which it then stands
    /// in for (as on Linux).
    fn tlpArm(self: *Connection, now: u64) void {
        self.tlp_deadline = null;
        if (!self.sack_ok or !self.syn_acked or self.tlp_end != null or self.tlp_due) return;
        if (self.snd_una == self.snd_max or self.sacked.count != 0) return;
        if (self.in_recovery or self.rto_recovery or self.snd_wnd == 0) return;
        switch (self.state) {
            .established, .close_wait, .fin_wait_1, .closing, .last_ack => {},
            else => return,
        }
        var pto: u64 = if (self.have_rtt) 2 * self.srtt else 1000;
        if (self.have_rtt and self.snd_max -% self.snd_una <= self.mss) pto += WC_DEL_ACK;
        pto = @max(pto, PTO_MIN);
        var d = now + pto;
        if (self.rto_deadline) |r| d = @min(d, r);
        self.tlp_deadline = d;
    }

    /// The probe (RFC 8985, 7.3): a segment of new data if there is some
    /// and the peer's window has room (the congestion window is not
    /// asked), else the last segment sent, again. Null if nothing can go.
    fn tlpProbe(self: *Connection, now: u64, buf: []u8) ?usize {
        if (!self.sack_ok or self.snd_una == self.snd_max) return null;
        if (self.in_recovery or self.rto_recovery or self.snd_nxt != self.snd_max) return null;
        const sent_data = self.sentData();
        const unsent: u32 = @as(u32, @intCast(self.tx.len)) - sent_data;
        const flight = self.snd_nxt -% self.snd_una;
        if (unsent != 0 and self.snd_wnd > flight) {
            const n: u32 = @min(@min(unsent, self.snd_wnd - flight), self.mss);
            const fin = self.fin_queued and !self.finSent() and n == unsent;
            self.tlp_retrans = false;
            const len = self.sendNew(now, buf, n, fin, unsent, sent_data);
            self.tlp_end = self.snd_max;
            return len;
        }
        const fin_out = self.finSent() and !self.fin_acked;
        const len = @min(sent_data, self.mss);
        if (len == 0 and !fin_out) return null;
        const end = self.snd_una +% sent_data;
        const r: Range = .{ .seq = end -% len, .len = len, .fin = fin_out };
        self.tlp_retrans = true;
        self.tlp_start = r.seq;
        self.tlp_end = self.snd_max;
        self.noteSent(now, r, .{ .retrans = true, .ever = true });
        return self.resend(now, buf, r);
    }

    /// TLP_process_ack (RFC 8985, 7.4): a probe that sent something again
    /// is answered. If the answer reaches past it with no D-SACK of it,
    /// the probe repaired a loss, and the window is cut as for one (as
    /// Linux does: half the window, as its CWR state ends); a D-SACK of it
    /// says nothing was lost; a repeated acknowledgment with no SACK at
    /// all ends it, unknown.
    fn tlpAck(self: *Connection, s: Segment, old_una: u32) void {
        const e = self.tlp_end orelse return;
        if (!seqLe(e, s.ack)) return;
        if (!self.tlp_retrans) {
            self.tlp_end = null;
            return;
        }
        if (isDsack(s) and seqLt(s.sack[0].left, e) and seqLt(self.tlp_start, s.sack[0].right)) {
            self.tlp_end = null;
            return;
        }
        if (seqLt(e, s.ack)) {
            self.tlp_end = null;
            const mss: u32 = self.mss;
            self.ssthresh = @max(self.cwnd / 2, 2 * mss);
            self.cwnd = self.ssthresh;
            return;
        }
        if (s.ack == old_una and s.sack_count == 0 and s.payload.len == 0) self.tlp_end = null;
    }

    /// `r` went out at `now` with `mark`'s marks (with SACK only: the
    /// runs are RACK's), and counts as sent in a recovery (PRR's prr_out).
    fn noteSent(self: *Connection, now: u64, r: Range, mark: SentRuns.Run) void {
        if (!self.sack_ok) return;
        var m = mark;
        m.at = self.micros(now);
        self.xmit.paint(r.seq, r.seq +% r.len +% @intFromBool(r.fin), m);
        if (self.in_recovery) self.prr_out +%= r.len;
    }

    /// Proportional Rate Reduction (RFC 6937, section 3), for an
    /// acknowledgment in recovery that delivered `delivered` bytes (what
    /// it acknowledged and newly SACKed): the window is what is on the
    /// wire and what may go now. While more is out than the threshold,
    /// what goes keeps pace with what is delivered, the threshold's share
    /// of it (half: one segment for every two), so the window falls to the
    /// threshold by the end of the round trip, smoothly, rather than at
    /// once with a pause until the pipe has drained (RFC 6675 as it was).
    /// Below the threshold (further losses took more off the pipe) it
    /// grows back towards it, by what is delivered and a segment more at
    /// the most (the Slow Start Reduction Bound, the RFC's choice and
    /// Linux's). A window that would be below the pipe is the pipe:
    /// nothing goes.
    fn prrAck(self: *Connection, delivered: u32) void {
        self.prr_delivered +%= delivered;
        const pipe_now = self.pipe();
        const out: i64 = self.prr_out;
        var sndcnt: i64 = undefined;
        if (pipe_now > self.ssthresh) {
            const fs: u64 = @max(self.recover_fs, 1);
            const share: u64 = (@as(u64, self.prr_delivered) * self.ssthresh + fs - 1) / fs;
            sndcnt = @as(i64, @intCast(share)) - out;
        } else {
            const limit = @max(@as(i64, self.prr_delivered) - out, @as(i64, delivered)) + self.mss;
            sndcnt = @min(@as(i64, self.ssthresh) - pipe_now, limit);
        }
        self.cwnd = pipe_now + @as(u32, @intCast(@max(sndcnt, 0)));
    }

    /// The SACK blocks an acknowledgment carries now: the ranges held,
    /// the one changed last first (RFC 2018, 4), three with timestamps
    /// and four without (what fits in the header). A duplicate that came
    /// is told first (D-SACK, RFC 2883, 4): if it was of data held, the
    /// range that holds it, changed by it last, comes next.
    fn sackBlocks(self: *const Connection, out: *[MAX_SACK_BLOCKS]SackBlock) u8 {
        if (!self.sack_ok) return 0;
        const most: usize = if (self.ts_ok) 3 else 4;
        var n: usize = 0;
        if (self.dsack) |d| {
            out[0] = d;
            n = 1;
        }
        return @intCast(n + self.held.newest(out[n..most]));
    }

    /// `s` goes on the wire, written into `buf`. A D-SACK block it
    /// carries is not told again (one that did not fit waits for the
    /// next acknowledgment).
    fn emit(self: *Connection, buf: []u8, s: *const Segment) usize {
        if (self.dsack != null and s.flags.ack and !s.flags.syn and s.sack_count != 0) self.dsack = null;
        return write(buf, s, self.local.addr, self.remote.addr);
    }

    /// `data` into `s`, and as many of its SACK blocks as still fit: the
    /// options beyond the timestamps and the data together are at most
    /// the MSS, or the packet would not fit the path. Data comes first: a
    /// full segment carries no blocks, and the acknowledgments without
    /// data (which a receiver of out-of-order data mostly sends) all of
    /// them. (Taking the blocks' room off the data instead, as Linux
    /// does, cuts every segment sent again into a big one and a small
    /// one: a third more segments on the tests' lossy wire.)
    fn withData(self: *const Connection, s: *Segment, data: []const u8) void {
        s.payload = data;
        const room = @as(usize, self.mss) -| data.len;
        s.sack_count = @intCast(@min(s.sack_count, (room -| 4) / 8));
    }

    fn enterTimeWait(self: *Connection, now: u64) void {
        self.state = .time_wait;
        self.time_wait_deadline = now + self.config.time_wait;
        self.fin_wait_deadline = null;
        self.rto_deadline = null;
        self.keep_deadline = null;
        self.delack_deadline = null; // (the FIN that brought us here is acknowledged at once)
        // Nothing more is taken in (and the owner may free `rx` now).
        self.held.clear();
        self.sacked.clear();
        self.fin_seq = null;
        self.stopRecoveryTimers();
    }

    // -----------------------------------------------------------------
    // What goes to the wire

    /// When `transmit` must be asked again though nothing came and the
    /// program did nothing; null if never.
    pub fn nextDeadline(self: *const Connection) ?u64 {
        var d: ?u64 = self.rto_deadline;
        for ([_]?u64{ self.time_wait_deadline, self.fin_wait_deadline, self.keep_deadline, self.delack_deadline, self.sws_deadline, self.rack_deadline, self.tlp_deadline }) |other| {
            if (other) |o| d = if (d) |have| @min(have, o) else o;
        }
        return d;
    }

    /// The link came back after it was down (`stack.linkChanged`): what
    /// waits to be sent again goes at the next `transmit`, not when the
    /// backed-off timer says (which may be two minutes on). The count of
    /// tries and the backoff stay: a peer that is gone is still given up
    /// after as many as before.
    pub fn linkUp(self: *Connection, now: u64) void {
        if (self.rto_deadline) |d| {
            if (d > now) self.rto_deadline = now;
        }
    }

    /// What has run out by `now`.
    fn expire(self: *Connection, now: u64) void {
        if (self.time_wait_deadline) |d| {
            if (now >= d) return self.finish(null);
        }
        // Let go of, and the peer's end never came (`letGo`).
        if (self.fin_wait_deadline) |d| {
            if (now >= d) return self.finish(null);
        }
        if (self.delack_deadline) |d| {
            if (now >= d) {
                // Nothing came to ride on: it goes alone. A connection
                // that does not answer in that time is not interactive
                // after all (as Linux leaves "pingpong" here).
                self.delack_deadline = null;
                self.ack_pending = true;
                self.pingpong = false;
            }
        }
        // RACK's reordering timer (RFC 8985, 6.3): what waited out the
        // window is lost now, and recovery may start.
        if (self.rack_deadline) |d| {
            if (now >= d) {
                if (self.rackDetectLoss(now)) {
                    self.sackLoss();
                    // (PRR with a segment taken as delivered, as Linux's
                    // tcp_rack_reo_timeout has it: nothing came, but what
                    // the timer found lost has left the wire, and it is not
                    // to wait for an acknowledgment that may not come.)
                    if (self.in_recovery and !self.undone) self.prrAck(self.mss);
                }
            }
        }
        // The probe timer (RFC 8985, 7.3): a probe goes at once, and the
        // retransmission timer runs from it.
        if (self.tlp_deadline) |d| {
            if (now >= d) {
                self.tlp_deadline = null;
                self.tlp_due = true;
                self.rto_deadline = now + self.rto;
            }
        }
        if (self.rto_deadline) |d| {
            if (now >= d) {
                // The peer's window is closed and this was the probe of
                // it: asked again for as long as the peer answers at all
                // (it does: with the window, still closed).
                const probing = self.snd_wnd == 0 and self.syn_acked;
                if (probing) self.probe_due = true;
                if (!probing) {
                    self.retries += 1;
                    const limit = if (self.syn_acked) self.config.retries else self.config.syn_retries;
                    if (self.retries > limit) return self.finish(.timed_out);
                    // A loss by timeout: back to one segment (RFC 5681).
                    const flight = self.snd_max -% self.snd_una;
                    self.ssthresh = @max(flight / 2, 2 * @as(u32, self.mss));
                    self.cwnd = self.mss;
                    // What the peer said it holds is skipped when going
                    // back, the first time. A peer may drop what it held
                    // (RFC 2018, 8): after a second timeout in a row
                    // everything is sent again.
                    if (self.retries > 1) self.sacked.clear();
                    // With SACK (RFC 6675, 5.1): everything the peer does
                    // not hold is lost, and goes again from `snd_una` as
                    // the window grows; no recovery starts before what
                    // was sent until now is acknowledged.
                    if (self.sack_ok) {
                        self.recover = self.snd_max;
                        self.undo_marker = null; // (a timeout is not undone)
                        self.undone = false;
                        // RFC 8985, 6.3: all of it is lost, also what was
                        // sent again; no probes until it is through.
                        for (self.xmit.items[0..self.xmit.count]) |*r| {
                            r.lost = true;
                            r.retrans = false;
                        }
                        self.rto_recovery = true;
                        self.rack_deadline = null;
                        self.tlp_deadline = null;
                        self.tlp_due = false;
                        self.tlp_end = null;
                    }
                }
                self.in_recovery = false;
                self.fast_retransmit = false;
                self.dup_acks = 0;
                self.timing = false; // what is sent twice is not timed
                self.snd_nxt = self.snd_una; // from the first unacknowledged byte again
                self.rto = @min(self.rto * 2, self.config.rto_max);
                self.rto_deadline = null; // set again by what is sent
            }
        }
    }

    /// The header every segment of this connection starts from.
    fn header(self: *Connection, now: u64, seq: u32, flags: Flags) Segment {
        var s: Segment = .{
            .src_port = self.local.port,
            .dst_port = self.remote.port,
            .seq = seq,
            .flags = flags,
            .window = 0,
        };
        if (flags.syn) {
            s.window = @intCast(@min(self.rx.free(), 0xFFFF));
            s.mss = DEFAULT_MSS;
            // Offered when we open; echoed only if the peer offered.
            if (self.active or self.ts_ok) s.ts = .{ .val = @truncate(now), .ecr = if (flags.ack) self.ts_recent else 0 };
            if (self.active or self.rcv_wscale != 0 or self.snd_wscale != 0) s.wscale = self.rcv_wscale;
            s.sack_permitted = if (flags.ack) self.sack_ok else self.active;
        } else {
            const wnd = self.advertised();
            s.window = @intCast(@min(wnd >> self.rcv_wscale, 0xFFFF));
            if (self.ts_ok) s.ts = .{ .val = @truncate(now), .ecr = self.ts_recent };
            if (flags.ack) s.sack_count = self.sackBlocks(&s.sack);
        }
        if (flags.ack) {
            s.ack = self.rcv_nxt;
            const edge = self.rcv_nxt +% (@as(u32, s.window) << if (flags.syn) 0 else self.rcv_wscale);
            if (seqLt(self.rcv_adv, edge)) self.rcv_adv = edge;
            // Whatever carries it, the acknowledgment owed has gone.
            self.ack_pending = false;
            self.delack_deadline = null;
            self.rcv_acked = self.rcv_nxt;
        }
        return s;
    }

    /// The next segment to put on the wire, written into `buf` (at least
    /// `HEADER + MAX_OPTIONS` and a segment of data: 1600 bytes is
    /// enough); its length, or null if there is nothing to send now.
    /// Called until it says null, after every `receive`, after what the
    /// program did, and when `nextDeadline` has come.
    ///
    /// (Each segment is made in a function of its own: a `Segment` in this
    /// frame for each kind would be on the stack under all of them.)
    pub fn transmit(self: *Connection, now: u64, buf: []u8) ?usize {
        if (self.reset_pending != null) return self.sendReset(buf);
        self.expire(now);
        switch (self.state) {
            .closed => return null,
            .syn_sent, .syn_received => {
                if (self.snd_nxt != self.iss) return null; // sent, and not timed out
                return self.sendSyn(now, buf);
            },
            else => {},
        }

        // The first unacknowledged segment again (with SACK the first that
        // is lost), whatever the windows say; as far as the first range
        // the peer says it holds.
        if (self.fast_retransmit) {
            self.fast_retransmit = false;
            if (self.sack_ok and self.in_recovery) {
                if (self.nextSeg()) |r| return self.resendLost(now, buf, r);
            } else {
                var n: usize = @min(self.tx.len, self.mss);
                if (self.sacked.count != 0) n = @min(n, self.sacked.items[0].left -% self.snd_una);
                if (n != 0 or (self.finSent() and !self.fin_acked)) {
                    const fin = n == self.tx.len and self.finSent() and !self.fin_acked;
                    return self.resend(now, buf, .{ .seq = self.snd_una, .len = @intCast(n), .fin = fin });
                }
            }
        }

        // The tail loss probe, when its timer ran out.
        if (self.tlp_due) {
            self.tlp_due = false;
            if (self.tlpProbe(now, buf)) |len| return len;
        }

        // In recovery with SACK, everything goes as `pipe` allows: while
        // the congestion window is a segment above it, what is lost
        // (`nextSeg`), then new data. Before that, while repeated
        // acknowledgments come and nothing is lost yet (RFC 6675, 5 (2):
        // Limited Transmit by the pipe), new data as far as `pipe` allows:
        // what the peer holds has left the wire, and what is sent now
        // brings the acknowledgments that find a loss in a window too
        // small for it.
        const sack_recovery = self.sack_ok and self.in_recovery and self.syn_acked;
        const limited = self.sack_ok and !self.in_recovery and self.syn_acked and self.dup_acks != 0 and self.snd_nxt == self.snd_max;
        var pipe_room: u32 = 0;
        if (sack_recovery or limited) {
            pipe_room = self.cwnd -| self.pipe();
            if (pipe_room < self.mss) pipe_room = 0;
        }
        if (sack_recovery and pipe_room != 0) {
            if (self.nextSeg()) |r| return self.resendLost(now, buf, r);
        }

        // New data, as far as the peer's window and the congestion window
        // allow. A closed window with nothing on the wire is probed with
        // one byte, sent again by the retransmission timer. Going back
        // over what was sent after a timeout, what the peer holds is
        // skipped. (It still counts as on the wire for the congestion
        // window, as it did when it was sent again: not counting it, as
        // RFC 6675's pipe would not, sent more into the tests' lossy wire
        // and lost more. A timeout takes everything the peer does not hold
        // to be lost, and the window is one segment then.)
        for (self.sacked.slice()) |r| {
            if (seqLe(r.left, self.snd_nxt) and seqLt(self.snd_nxt, r.right)) self.snd_nxt = r.right;
        }
        const sent_data = self.sentData();
        const unsent: u32 = @as(u32, @intCast(self.tx.len)) - sent_data;
        const flight = self.snd_nxt -% self.snd_una;
        var allowed = if (sack_recovery)
            @min(self.snd_wnd -| flight, pipe_room)
        else if (limited)
            @min(self.snd_wnd -| flight, @max(self.cwnd -| flight, pipe_room))
        else
            @min(self.snd_wnd, self.cwnd) -| flight;
        // A closed window with nothing on the wire: probed with a byte once
        // it has been closed for a retransmission timeout (RFC 1122,
        // 4.2.2.17; the timer is the persist timer then, and `expire`
        // says when it ran out), and again as it backs off.
        if (self.snd_wnd == 0 and flight == 0) {
            if (self.probe_due) {
                allowed = 1;
            } else if (unsent != 0 and self.syn_acked and self.rto_deadline == null) {
                self.rto_deadline = now + self.rto;
            }
        }
        var n: usize = @min(@min(unsent, allowed), self.mss);
        // Up to the next range the peer holds.
        for (self.sacked.slice()) |r| {
            if (seqLt(self.snd_nxt, r.left)) {
                n = @min(n, r.left -% self.snd_nxt);
                break;
            }
        }
        const fin_now = self.fin_queued and !self.finSent() and n == unsent;
        if (n != 0 and !fin_now and self.nagleHolds(n, unsent)) n = 0;
        // The sender's side of the silly window syndrome (RFC 1122,
        // 4.2.3.4): new data less than a segment, with more waiting (what
        // is all there is, Nagle's rule decides), goes only if it is at
        // least half the largest window the peer has told; else it waits
        // for acknowledgments to open the window, or, with nothing on the
        // wire to bring them, until the override timer runs out (from 0.1
        // to 1 s: the retransmission timeout, held to that). Never the
        // probe of a closed window. That is for the peer's window (RFC
        // 1122's usable window); with SACK for the congestion window too,
        // which counts bytes and so would send the fraction of a segment
        // it grew by (Linux's counts segments, and never does): 15 % fewer
        // segments on the tests' lossy wire, and faster. Not without SACK:
        // NewReno, which has no Limited Transmit here, needs those small
        // segments for the repeated acknowledgments that find a loss in a
        // window cut small (holding them made it 40 % slower at 10 % loss).
        var sws_wait = false;
        const probe = self.snd_wnd == 0 and flight == 0;
        const held_back = self.sack_ok or self.snd_wnd -| flight < @min(unsent, self.mss);
        if (n != 0 and n < self.mss and n < unsent and held_back and self.snd_nxt == self.snd_max and !probe and n < self.max_sndwnd / 2) {
            const due = if (self.sws_deadline) |d| now >= d else false;
            if (!due) {
                sws_wait = true;
                n = 0;
                if (flight == 0 and self.sws_deadline == null) self.sws_deadline = now + std.math.clamp(self.rto, 100, 1000);
            }
        }
        if (!sws_wait) self.sws_deadline = null;
        if (n != 0 or fin_now) {
            const new = self.snd_nxt == self.snd_max;
            const len = self.sendNew(now, buf, @intCast(n), fin_now, unsent, sent_data);
            // The probe timer starts again after new data (RFC 8985, 7.2).
            if (new) self.tlpArm(now);
            return len;
        }

        // Is the peer still there?
        if (self.keep_deadline) |d| {
            if (now >= d and self.state == .established) {
                if (self.keep_sent >= self.config.keep_count) {
                    self.finish(.timed_out);
                    return null;
                }
                self.keep_sent += 1;
                self.keep_deadline = now + self.config.keep_interval;
                // One number back: old to the peer, so it answers with
                // what it expects.
                return self.sendAck(now, buf, self.snd_una -% 1);
            }
        }

        if (self.ack_pending) {
            // From the highest number sent, not `snd_nxt`, as BSD: after a
            // timeout `snd_nxt` goes back, maybe behind what the peer
            // already has, and a segment numbered before what it expects
            // is refused before its acknowledgment is read. If its own
            // acknowledgments were lost too and it went back as well, the
            // two would answer each other's refusals until both gave up.
            return self.sendAck(now, buf, self.snd_max);
        }
        return null;
    }

    /// `transmit`'s reset, which is pending.
    fn sendReset(self: *Connection, buf: []u8) usize {
        const r = self.reset_pending.?;
        self.reset_pending = null;
        const s: Segment = .{
            .src_port = self.local.port,
            .dst_port = self.remote.port,
            .seq = r.seq,
            .ack = r.ack orelse 0,
            .flags = .{ .rst = true, .ack = r.ack != null },
            .window = 0,
        };
        return self.emit(buf, &s);
    }

    /// `transmit`'s SYN (with its ACK, for a passive open).
    fn sendSyn(self: *Connection, now: u64, buf: []u8) usize {
        const s = self.header(now, self.iss, .{ .syn = true, .ack = self.state == .syn_received });
        self.snd_nxt = self.iss +% 1;
        self.sent(now, self.iss);
        return self.emit(buf, &s);
    }

    /// `transmit`'s acknowledgment without data, numbered `seq`.
    fn sendAck(self: *Connection, now: u64, buf: []u8, seq: u32) usize {
        const s = self.header(now, seq, .{ .ack = true });
        return self.emit(buf, &s);
    }

    /// Send `r` again: data already sent, from `tx`, and the FIN if `r`
    /// says so. Not timed (Karn); the timer runs.
    fn resend(self: *Connection, now: u64, buf: []u8, r: Range) usize {
        if (self.in_recovery) self.undoNote(r);
        var s = self.header(now, r.seq, .{ .ack = true, .fin = r.fin });
        const data = buf[HEADER + MAX_OPTIONS ..][0..r.len];
        self.tx.peek(r.seq -% self.snd_una, data);
        self.withData(&s, data);
        self.timing = false;
        if (self.rto_deadline == null) self.rto_deadline = now + self.rto;
        return self.emit(buf, &s);
    }

    /// Send what `nextSeg` chose, which is lost, again: the copy is on
    /// the wire now, at its own time.
    fn resendLost(self: *Connection, now: u64, buf: []u8, r: Range) usize {
        self.noteSent(now, r, .{ .lost = true, .retrans = true, .ever = true });
        return self.resend(now, buf, r);
    }

    /// Send `n` bytes from `snd_nxt` on (new, or again when going back
    /// after a timeout or a window that opened), and the FIN after them
    /// if `fin`; `unsent` and `sent_data` as `transmit` found them.
    fn sendNew(self: *Connection, now: u64, buf: []u8, n: u32, fin: bool, unsent: u32, sent_data: u32) usize {
        const seq = self.snd_nxt;
        const new = seq == self.snd_max;
        if (new and n != 0) {
            // An answer to what just came: the connection is
            // interactive, and its acknowledgments ride on its data.
            if (self.last_data_at) |t| {
                if (now -| t < self.config.delack) self.pingpong = true;
            }
            if (n < self.mss) self.snd_sml = seq +% n;
        }
        var s = self.header(now, seq, .{ .ack = true, .fin = fin });
        const data = buf[HEADER + MAX_OPTIONS ..][0..n];
        self.tx.peek(sent_data, data);
        self.withData(&s, data);
        if (n != 0 and n == unsent) s.flags.psh = true; // the last of what the program wrote
        self.snd_nxt +%= n + @intFromBool(fin);
        self.probe_due = false;
        // Going back over what was sent: what is lost, sent again.
        self.noteSent(now, .{ .seq = seq, .len = n, .fin = fin }, if (new) .{} else .{ .lost = true, .retrans = true, .ever = true });
        self.sent(now, seq);
        return self.emit(buf, &s);
    }

    /// Nagle's rule (RFC 896, RFC 1122 4.2.3.4) with Minshall's change, as
    /// Linux has it: the last `n` bytes the program wrote (`unsent` in
    /// all), less than a segment and never sent before, wait while a
    /// segment smaller than the MSS is unacknowledged, for more to be
    /// written or that acknowledgment. Plain Nagle would hold them while
    /// anything is unacknowledged; then the short tail of an answer
    /// longer than a segment would wait for the acknowledgment of the
    /// segment before it, which a receiver may delay. Never with
    /// `TCP_NODELAY`, and never a FIN (the caller does not ask then).
    fn nagleHolds(self: *const Connection, n: usize, unsent: u32) bool {
        if (self.nodelay or n >= self.mss or n != unsent) return false;
        if (self.snd_nxt != self.snd_max) return false; // sent before: going again
        if (self.snd_una == self.snd_max) return false; // nothing on the wire
        return seqLt(self.snd_una, self.snd_sml) and seqLe(self.snd_sml, self.snd_max);
    }

    /// `TCP_NODELAY`.
    pub fn setNodelay(self: *Connection, on: bool) void {
        self.nodelay = on;
    }

    /// Something that takes sequence numbers went out, starting at `seq`:
    /// the retransmission timer runs, and a round trip is timed if this
    /// is the first time these numbers are sent.
    fn sent(self: *Connection, now: u64, seq: u32) void {
        if (self.rto_deadline == null) self.rto_deadline = now + self.rto;
        if (seqLt(self.snd_max, self.snd_nxt)) {
            if (!self.timing and seq == self.snd_max) {
                self.timing = true;
                self.timed_seq = seq;
                self.timed_at = now;
            }
            self.snd_max = self.snd_nxt;
        }
    }

    /// Turn keepalive probes on or off.
    pub fn setKeepalive(self: *Connection, now: u64, on: bool) void {
        self.keepalive = on;
        self.keep_sent = 0;
        self.keep_deadline = if (on and self.state != .closed) now + self.config.keep_idle else null;
    }
};
