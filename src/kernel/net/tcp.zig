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
//! retransmission, the end of TIME-WAIT, a keepalive).
//!
//! What it does: the three-way handshake from either side, data both
//! ways with the receiver's window, retransmission with the timeout of
//! RFC 6298 and exponential backoff, NewReno congestion control with fast
//! retransmit and fast recovery (RFC 5681, 6582), window scaling and
//! timestamps with PAWS (RFC 7323), probes of a closed window, keepalive,
//! the closing handshakes with a real TIME-WAIT, and resets checked as
//! RFC 5961 says. What it does not do yet is in `docs/todo.md` (12.2):
//! segments out of order are dropped and asked for again (no reassembly
//! queue, no SACK), every segment is acknowledged at once (no delayed
//! acknowledgments), and small writes are not gathered (no Nagle).

const std = @import("std");
const packet = @import("packet.zig");

const Ip = packet.Ip;

pub const HEADER = 20;
/// The most options this writes: MSS, window scale and timestamps in a SYN.
pub const MAX_OPTIONS = 20;
/// What fits in an Ethernet frame after the IPv4 and TCP headers.
pub const DEFAULT_MSS: u16 = 1460;
/// What a peer that names no MSS is taken to accept (RFC 9293, 3.7.1).
const PEER_DEFAULT_MSS: u16 = 536;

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

pub const Timestamps = struct { val: u32, ecr: u32 };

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
pub fn write(buf: []u8, s: Segment, src: Ip, dst: Ip) usize {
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
    if (s.ts) |t| {
        buf[at] = 1;
        buf[at + 1] = 1;
        buf[at + 2] = 8;
        buf[at + 3] = 10;
        put32(buf, at + 4, t.val);
        put32(buf, at + 8, t.ecr);
        at += 12;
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
    // (The payload may lie in `buf` itself, after where it goes: a
    // connection reads its data to the place after the longest header.)
    std.mem.copyForwards(u8, buf[at..][0..s.payload.len], s.payload);
    const len = at + s.payload.len;
    put16(buf, 16, packet.checksum(buf[0..len], packet.pseudoSum(src, dst, packet.PROTO_TCP, @intCast(len))));
    return len;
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
    return write(buf, answer, dst, src);
}

// Sequence numbers wrap: compared by their difference.
fn seqLt(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}
fn seqLe(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) <= 0;
}

pub const Endpoint = struct { addr: Ip = 0, port: u16 = 0 };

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
    /// Keepalive, when turned on (`Connection.keepalive`): idle time
    /// before the first probe, time between probes, probes unanswered
    /// before the peer is given up.
    keep_idle: u64 = 7_200_000,
    keep_interval: u64 = 75_000,
    keep_count: u8 = 9,
};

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
};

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
    snd_wl1: u32 = 0,
    snd_wl2: u32 = 0,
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

    // Window scaling and timestamps, agreed in the handshake.
    snd_wscale: u4 = 0,
    rcv_wscale: u4 = 0,
    ts_ok: bool = false,
    ts_recent: u32 = 0,
    /// We opened (sent the first SYN): the options are offered, not echoed.
    active: bool = false,

    // Congestion control (NewReno), in bytes.
    cwnd: u32 = 0,
    ssthresh: u32 = 0xFFFF_FFFF,
    dup_acks: u8 = 0,
    /// In fast recovery, until `recover` is acknowledged.
    in_recovery: bool = false,
    recover: u32 = 0,
    /// Send the first unacknowledged segment again, now.
    fast_retransmit: bool = false,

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
    keepalive: bool = false,
    keep_deadline: ?u64 = null,
    keep_sent: u8 = 0,

    /// An acknowledgment is owed (data came, or something to be told off).
    ack_pending: bool = false,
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

    fn open(self: *Connection, now: u64, local: Endpoint, remote: Endpoint, iss: u32) void {
        const rx = self.rx.buf;
        const tx = self.tx.buf;
        const config = self.config;
        self.* = init(rx, tx);
        self.config = config;
        self.local = local;
        self.remote = remote;
        self.iss = iss;
        self.snd_una = iss;
        self.snd_nxt = iss;
        self.snd_max = iss;
        self.rto = config.rto_initial;
        // The shift that lets the whole receive buffer be told in 16 bits.
        var shift: u4 = 0;
        while (shift < 14 and (rx.len >> shift) > 0xFFFF) shift += 1;
        self.rcv_wscale = shift;
        _ = now;
    }

    /// What the peer's SYN says: where its numbers start and its options.
    fn takeSyn(self: *Connection, syn: Segment) void {
        self.irs = syn.seq;
        self.rcv_nxt = syn.seq +% 1;
        self.rcv_adv = self.rcv_nxt;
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
        // A SYN's window is never scaled.
        self.snd_wnd = syn.window;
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
        // Tell the peer when the window it knows has grown by a segment
        // or half the buffer (not for every byte read: RFC 9293, 3.8.6.2.2).
        const edge = self.rcv_nxt +% self.window();
        const grown = edge -% self.rcv_adv;
        if (grown >= @min(@as(u32, self.mss), @as(u32, @intCast(self.rx.buf.len / 2)))) self.ack_pending = true;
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
        self.keep_deadline = null;
        self.fast_retransmit = false;
        self.ack_pending = false;
        self.tx.len = 0;
    }

    // -----------------------------------------------------------------
    // What comes from the wire

    /// The window to tell the peer: the room in `rx`, never less than
    /// what was told before (the right edge does not move back).
    fn window(self: *const Connection) u32 {
        const room: u32 = @intCast(@min(self.rx.free(), @as(usize, 0xFFFF) << self.rcv_wscale));
        const told = self.rcv_adv -% self.rcv_nxt;
        return if (@as(i32, @bitCast(told)) > 0) @max(room, told) else room;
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

    /// A segment for this connection came (its addresses and ports
    /// matched, its checksum was right).
    pub fn receive(self: *Connection, now: u64, s: Segment) void {
        switch (self.state) {
            .closed => return,
            .syn_sent => return self.receiveSynSent(now, s),
            else => {},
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

        // Its data, if it starts where we are (what overlaps what we have
        // is skipped); out of order, it is dropped and asked for again.
        var took_all = true;
        if (s.payload.len != 0) {
            switch (self.state) {
                .established, .fin_wait_1, .fin_wait_2 => {
                    const skip = self.rcv_nxt -% s.seq;
                    if (seqLe(s.seq, self.rcv_nxt) and skip < s.payload.len) {
                        const data = s.payload[skip..];
                        const n = self.rx.push(data);
                        self.rcv_nxt +%= @intCast(n);
                        took_all = n == data.len;
                    } else took_all = seqLe(s.seq, self.rcv_nxt); // all of it old, or a gap before it
                    self.ack_pending = true;
                },
                else => {}, // the peer has closed: it has nothing to send
            }
        }

        // Its FIN, once everything before it is here.
        if (s.flags.fin and took_all and s.seq +% @as(u32, @intCast(s.payload.len)) == self.rcv_nxt) {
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
                if (took < 0x7FFF_FFFF) self.rttMeasured(took);
            } else if (self.timing) self.rttMeasured(now - self.timed_at);
            self.timing = false;
            if (self.keepalive) self.keep_deadline = now + self.config.keep_idle;
        } else {
            // Both sides opened at once: our SYN again, with its answer.
            self.state = .syn_received;
            self.snd_nxt = self.iss;
        }
        self.ack_pending = true;
    }

    /// One round trip took `r` milliseconds (RFC 6298).
    fn rttMeasured(self: *Connection, r: u64) void {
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
        const flight = self.snd_max -% self.snd_una;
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

            // How long the round trip took: by the timestamp echoed, or
            // by the one segment being timed (never one sent twice).
            if (self.ts_ok and s.ts != null) {
                const echoed = s.ts.?.ecr;
                const took = @as(u32, @truncate(now)) -% echoed;
                if (took < 0x7FFF_FFFF) self.rttMeasured(took);
            } else if (self.timing and seqLt(self.timed_seq, s.ack)) {
                self.rttMeasured(now - self.timed_at);
            }
            if (self.timing and seqLt(self.timed_seq, s.ack)) self.timing = false;

            // The congestion window.
            const mss: u32 = self.mss;
            if (self.in_recovery) {
                if (seqLe(self.recover, s.ack)) {
                    // Everything sent before the loss is through.
                    self.cwnd = @max(self.ssthresh, mss);
                    self.in_recovery = false;
                } else {
                    // Only part: the next hole is sent at once (NewReno).
                    self.fast_retransmit = true;
                    self.cwnd = (self.cwnd -| total) + mss;
                }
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

            self.rto_deadline = if (self.snd_una == self.snd_max) null else now + self.rto;

            if (fin_acked) switch (self.state) {
                .fin_wait_1 => self.state = .fin_wait_2,
                .closing => self.enterTimeWait(now),
                .last_ack => {
                    self.finish(null);
                    return true;
                },
                else => {},
            };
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

        // The peer's window, from the newest segment (RFC 9293, 3.10.7.4).
        if (seqLt(self.snd_wl1, s.seq) or (self.snd_wl1 == s.seq and seqLe(self.snd_wl2, s.ack))) {
            const was = self.snd_wnd;
            self.snd_wnd = @as(u32, s.window) << self.snd_wscale;
            self.snd_wl1 = s.seq;
            self.snd_wl2 = s.ack;
            // A closed window opens: the byte that probed it was not
            // taken, so sending starts at it again, and the timer, which
            // the probes had slowed down, at its ordinary time.
            if (was == 0 and self.snd_wnd != 0 and self.syn_acked and self.snd_nxt != self.snd_una) {
                self.snd_nxt = self.snd_una;
                self.rto = if (self.have_rtt) std.math.clamp(self.srtt + @max(4 * self.rttvar, 1), self.config.rto_min, self.config.rto_max) else self.config.rto_initial;
                self.rto_deadline = null;
            }
        }
        return true;
    }

    fn enterTimeWait(self: *Connection, now: u64) void {
        self.state = .time_wait;
        self.time_wait_deadline = now + self.config.time_wait;
        self.rto_deadline = null;
        self.keep_deadline = null;
    }

    // -----------------------------------------------------------------
    // What goes to the wire

    /// When `transmit` must be asked again though nothing came and the
    /// program did nothing; null if never.
    pub fn nextDeadline(self: *const Connection) ?u64 {
        var d: ?u64 = self.rto_deadline;
        for ([_]?u64{ self.time_wait_deadline, self.keep_deadline }) |other| {
            if (other) |o| d = if (d) |have| @min(have, o) else o;
        }
        return d;
    }

    /// What has run out by `now`.
    fn expire(self: *Connection, now: u64) void {
        if (self.time_wait_deadline) |d| {
            if (now >= d) return self.finish(null);
        }
        if (self.rto_deadline) |d| {
            if (now >= d) {
                // The peer's window is closed and this was the probe of
                // it: asked again for as long as the peer answers at all
                // (it does: with the window, still closed).
                const probing = self.snd_wnd == 0 and self.syn_acked;
                if (!probing) {
                    self.retries += 1;
                    const limit = if (self.syn_acked) self.config.retries else self.config.syn_retries;
                    if (self.retries > limit) return self.finish(.timed_out);
                    // A loss by timeout: back to one segment (RFC 5681).
                    const flight = self.snd_max -% self.snd_una;
                    self.ssthresh = @max(flight / 2, 2 * @as(u32, self.mss));
                    self.cwnd = self.mss;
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
        } else {
            const wnd = self.window();
            s.window = @intCast(@min(wnd >> self.rcv_wscale, 0xFFFF));
            if (self.ts_ok) s.ts = .{ .val = @truncate(now), .ecr = self.ts_recent };
        }
        if (flags.ack) {
            s.ack = self.rcv_nxt;
            const edge = self.rcv_nxt +% (@as(u32, s.window) << if (flags.syn) 0 else self.rcv_wscale);
            if (seqLt(self.rcv_adv, edge)) self.rcv_adv = edge;
            self.ack_pending = false;
        }
        return s;
    }

    /// The next segment to put on the wire, written into `buf` (at least
    /// `HEADER + MAX_OPTIONS` and a segment of data: 1500 bytes is
    /// enough); its length, or null if there is nothing to send now.
    /// Called until it says null, after every `receive`, after what the
    /// program did, and when `nextDeadline` has come.
    pub fn transmit(self: *Connection, now: u64, buf: []u8) ?usize {
        if (self.reset_pending) |r| {
            self.reset_pending = null;
            const s: Segment = .{
                .src_port = self.local.port,
                .dst_port = self.remote.port,
                .seq = r.seq,
                .ack = r.ack orelse 0,
                .flags = .{ .rst = true, .ack = r.ack != null },
                .window = 0,
            };
            return write(buf, s, self.local.addr, self.remote.addr);
        }
        self.expire(now);
        switch (self.state) {
            .closed => return null,
            .syn_sent, .syn_received => {
                if (self.snd_nxt != self.iss) return null; // sent, and not timed out
                const s = self.header(now, self.iss, .{ .syn = true, .ack = self.state == .syn_received });
                self.snd_nxt = self.iss +% 1;
                self.sent(now, self.iss);
                return write(buf, s, self.local.addr, self.remote.addr);
            },
            else => {},
        }

        // The first unacknowledged segment again, whatever the windows say.
        if (self.fast_retransmit) {
            self.fast_retransmit = false;
            const n: usize = @min(self.tx.len, self.mss);
            if (n != 0 or (self.finSent() and !self.fin_acked)) {
                var s = self.header(now, self.snd_una, .{ .ack = true });
                const data = buf[HEADER + MAX_OPTIONS ..][0..n];
                self.tx.peek(0, data);
                s.payload = data;
                if (n == self.tx.len and self.finSent() and !self.fin_acked) s.flags.fin = true;
                self.timing = false;
                if (self.rto_deadline == null) self.rto_deadline = now + self.rto;
                return write(buf, s, self.local.addr, self.remote.addr);
            }
        }

        // New data, as far as the peer's window and the congestion window
        // allow. A closed window with nothing on the wire is probed with
        // one byte, sent again by the retransmission timer.
        const sent_data = self.sentData();
        const unsent: u32 = @as(u32, @intCast(self.tx.len)) - sent_data;
        const flight = self.snd_nxt -% self.snd_una;
        var allowed = @min(self.snd_wnd, self.cwnd) -| flight;
        if (self.snd_wnd == 0 and flight == 0) allowed = 1;
        const n: usize = @min(@min(unsent, allowed), self.mss);
        const fin_now = self.fin_queued and !self.finSent() and n == unsent;
        if (n != 0 or fin_now) {
            const seq = self.snd_nxt;
            var s = self.header(now, seq, .{ .ack = true, .fin = fin_now });
            const data = buf[HEADER + MAX_OPTIONS ..][0..n];
            self.tx.peek(sent_data, data);
            s.payload = data;
            if (n != 0 and n == unsent) s.flags.psh = true; // the last of what the program wrote
            self.snd_nxt +%= @as(u32, @intCast(n)) + @intFromBool(fin_now);
            self.sent(now, seq);
            return write(buf, s, self.local.addr, self.remote.addr);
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
                const s = self.header(now, self.snd_una -% 1, .{ .ack = true });
                return write(buf, s, self.local.addr, self.remote.addr);
            }
        }

        if (self.ack_pending) {
            const s = self.header(now, self.snd_nxt, .{ .ack = true });
            return write(buf, s, self.local.addr, self.remote.addr);
        }
        return null;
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
