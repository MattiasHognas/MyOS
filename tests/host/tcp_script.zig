//! Scripts in packetdrill's language played against the TCP core
//! (`src/kernel/net/tcp.zig`) on the host: segments that come (`<`),
//! segments the core must send (`>`), the socket calls a program makes,
//! each at its time, and checks of the connection's state (`%{ assert }%`).
//! The runner is the stack around the core, as small as it can be: one
//! peer, descriptors for sockets, a listener's queue, the connections'
//! timers run on a simulated clock. A script fails at the first line the
//! core does not do as written, with that line, what came instead, and
//! when (`Runner.failure`).
//!
//! The language, as packetdrill has it (its scripts and Linux's
//! `tools/testing/selftests/net/packetdrill` are the model; none are copied
//! here, the scripts in `tests/tcp-scripts/` are written for MyOS):
//!
//! - Times: `0.100` (seconds from the start), `+0.1` (after the line
//!   before), `*` (any time, for a segment sent), `0.1~0.3` (a segment sent
//!   in that span), `0.1...0.3` (a call that returns at the second time:
//!   see below). A segment sent is on time within `--tolerance_usecs`
//!   (packetdrill's default, 4000).
//! - Segments: `< S. 0:0(0) ack 1 win 65535 <mss 1460,sackOK,TS val 100
//!   ecr 0,nop,wscale 7>`: flags (`S F R P . U E W`, `.` is ACK), the first
//!   and last sequence number and the length of the data, `ack`, `win`,
//!   and the options (`mss`, `wscale`, `sackOK`, `TS val ecr`, `sack l:r
//!   ...`, `nop`, `eol`, `...` for any). Numbers are relative to each
//!   side's first: what comes to the peer's, what is sent to ours, as in
//!   packetdrill. A timestamp echoed (`ecr`) in what comes is in the
//!   script's terms of ours, mapped to the core's clock by the first
//!   timestamp it sent.
//! - Calls: `socket`, `setsockopt`, `getsockopt` (`SO_ERROR`, and the
//!   options it sets), `fcntl` (`O_NONBLOCK`), `bind`, `listen`, `accept`,
//!   `connect`, `write`, `send`, `read`, `recv`, `shutdown` (`SHUT_WR`),
//!   `close`; arguments that do not matter are `...`; the result `= 3`,
//!   `= -1 EAGAIN (Resource temporarily unavailable)`.
//! - `%{ assert tcpi_snd_cwnd == 10 }%`: Python in packetdrill; here
//!   assertions only, `assert name op number`, one a line or split by `;`,
//!   of the names in `fieldValue` (Linux's `tcp_info` where there is one,
//!   in its units: segments, microseconds; `myos_` names for the core's
//!   own).
//! - Options: `--tolerance_usecs=N`, and MyOS's own
//!   `--myos_local_isn=N`, `--myos_remote_isn=N` (the first numbers of
//!   each side, so a script can make them wrap), `--myos_rcvbuf=N` and
//!   `--myos_sndbuf=N` (buffers of new connections, 64 KiB as the stack's).
//!
//! What differs from packetdrill, and why (`docs/testing.md` lists it):
//!
//! - No kernel, no tun device, no Python, no shell: a line in backquotes
//!   is refused, except one that runs `defaults.sh` (Linux's defaults,
//!   which MyOS's are taken to be), and so is Python other than asserts.
//! - A blocking call does not block: one that would must say when it
//!   returns (`start...end`) and is made then. A blocking `connect` that
//!   returns 0 is checked when the connection opens (or fails).
//! - Options are compared by what they say, not by their bytes: MyOS
//!   writes them in its own order with its own padding (`nop`, `eol` are
//!   passed over), and what comes is written by the core's own writer.
//!   A segment sent with no option list in the script is not checked for
//!   options (packetdrill checks that it has none).
//! - Linux's numbers are not MyOS's: windows (a 64 KiB buffer, told in
//!   whole segments), the window scale (the buffer's), the timestamps'
//!   clock (milliseconds, from 0 at the script's start). Timers are the
//!   RFCs' as MyOS has them (`tcp.Config`: Linux's defaults), so Linux's
//!   scripts mostly keep their times.
//! - One peer (192.0.2.1) and one machine (192.168.0.1); a listener is on
//!   port 8080, and the peer connects from port 40000; a connection made
//!   goes from port 45000 to the peer's 8080.

const std = @import("std");
const net = @import("net_packet");
const tcp = net.tcp;

pub const LOCAL_ADDR = net.ip(192, 168, 0, 1);
pub const REMOTE_ADDR = net.ip(192, 0, 2, 1);
const LISTEN_PORT: u16 = 8080;
const REMOTE_PORT: u16 = 40000;
const LOCAL_PORT: u16 = 45000;
/// The stack's buffers (`stack.zig`'s `BUFFER`).
pub const DEFAULT_BUFFER = 64 * 1024;
const MAX_FDS = 32;

pub const Error = error{ ScriptFailed, OutOfMemory };

const Conn = struct {
    c: tcp.Connection,
    rx: []u8,
    tx: []u8,
    /// The descriptor that holds it (none: a listener's still, or let go).
    fd: ?u32 = null,
    /// The listener whose queue it is in, until accepted.
    listener: ?u32 = null,
};

const Sock = struct {
    used: bool = false,
    nonblock: bool = false,
    bound: bool = false,
    listening: bool = false,
    conn: ?*Conn = null,
    nodelay: bool = false,
    keepalive: bool = false,
    keep_idle: u64 = 7200,
    keep_intvl: u64 = 75,
    keep_cnt: u64 = 9,
    linger0: bool = false,
    rcvbuf: usize = 0,
    sndbuf: usize = 0,
    /// A blocking `connect` that is to return 0: the line, checked when
    /// the connection opens.
    connect_line: ?usize = null,
    /// `SO_ERROR` taken.
    err_taken: bool = false,
};

const Sent = struct { at_us: u64, len: usize, bytes: [1600]u8 };

/// Options as a segment's list says them.
const OptionList = struct {
    any: bool = false,
    mss: ?u16 = null,
    wscale: ?u8 = null,
    sack_ok: bool = false,
    ts: ?tcp.Timestamps = null,
    sack: [tcp.MAX_SACK_BLOCKS]tcp.SackBlock = undefined,
    sack_count: u8 = 0,
};

/// A segment as a script line says it.
const ScriptSegment = struct {
    flags: tcp.Flags,
    start: u32,
    len: u32,
    ack: ?u32 = null,
    win: ?u16 = null,
    options: ?OptionList = null,
};

pub const Runner = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    tolerance_us: u64 = 4000,
    local_isn: u32 = 0x1000_0000,
    remote_isn: u32 = 0x2000_0000,
    rcvbuf: usize = DEFAULT_BUFFER,
    sndbuf: usize = DEFAULT_BUFFER,
    socks: [MAX_FDS]Sock = @splat(.{}),
    conns: std.ArrayList(*Conn) = .empty,
    /// The connection asserts look at: the one made or accepted last.
    current: ?*Conn = null,
    now_us: u64 = 0,
    /// The time of the line before (what `+` is after).
    last_us: u64 = 0,
    sent: std.ArrayList(Sent) = .empty,
    /// Ours in the script's timestamps is the core's less this.
    ts_offset: ?u32 = null,
    line_no: usize = 0,
    line: []const u8 = "",
    /// Why the script failed: the line, what was wanted, what came.
    msg: [4096]u8 = undefined,
    msg_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) Runner {
        return .{ .allocator = allocator, .name = name };
    }

    pub fn deinit(self: *Runner) void {
        for (self.conns.items) |cn| self.freeConn(cn);
        self.conns.deinit(self.allocator);
        self.sent.deinit(self.allocator);
    }

    pub fn failure(self: *const Runner) []const u8 {
        return self.msg[0..self.msg_len];
    }

    fn fail(self: *Runner, comptime fmt: []const u8, args: anytype) Error {
        var w: std.Io.Writer = .fixed(&self.msg);
        w.print("{s}:{d}: ", .{ self.name, self.line_no }) catch {};
        w.print(fmt, args) catch {};
        w.print("\n  line:   {s}\n  time:   {d}.{d:0>6} s\n", .{ self.line, self.now_us / 1_000_000, self.now_us % 1_000_000 }) catch {};
        self.msg_len = w.end;
        return error.ScriptFailed;
    }

    fn nowMs(self: *const Runner) u64 {
        return self.now_us / 1000;
    }

    // -----------------------------------------------------------------
    // The script

    /// Play `text`. On `error.ScriptFailed`, `failure` says why.
    pub fn run(self: *Runner, text: []const u8) Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var no: usize = 0;
        while (lines.next()) |raw| {
            no += 1;
            self.line_no = no;
            var l = stripComment(raw);
            l = std.mem.trim(u8, l, " \t\r");
            if (l.len == 0) continue;
            self.line = l;
            if (std.mem.startsWith(u8, l, "--")) {
                try self.option(l[2..]);
                continue;
            }
            if (l[0] == '`') {
                if (std.mem.indexOf(u8, l, "defaults.sh") != null) continue;
                return self.fail("shell commands are not run (Linux's sysctls have no meaning here)", .{});
            }
            // An event: its time, then what it is. `%{ ... }%` may go on
            // over lines.
            var full = l;
            var owned: ?[]u8 = null;
            defer if (owned) |o| self.allocator.free(o);
            if (std.mem.indexOf(u8, l, "%{") != null and std.mem.indexOf(u8, l, "}%") == null) {
                var acc: std.ArrayList(u8) = .empty;
                errdefer acc.deinit(self.allocator);
                try acc.appendSlice(self.allocator, l);
                while (lines.next()) |more| {
                    no += 1;
                    try acc.append(self.allocator, ';');
                    try acc.appendSlice(self.allocator, stripComment(more));
                    if (std.mem.indexOf(u8, more, "}%") != null) break;
                }
                owned = try acc.toOwnedSlice(self.allocator);
                full = owned.?;
            }
            try self.event(full);
        }
        // Whatever was sent by the last line's time should have been in
        // the script.
        if (self.sent.items.len != 0) return self.unexpected();
        for (self.socks, 0..) |s, fd| {
            if (s.connect_line) |cl| {
                self.line_no = cl;
                _ = fd;
                return self.fail("connect was to return 0, and the connection never opened", .{});
            }
        }
    }

    fn option(self: *Runner, o: []const u8) Error!void {
        const eq = std.mem.indexOfScalar(u8, o, '=') orelse return self.fail("an option without a value", .{});
        const name = o[0..eq];
        const known = [_][]const u8{ "tolerance_usecs", "myos_local_isn", "myos_remote_isn", "myos_rcvbuf", "myos_sndbuf" };
        for (known) |k| {
            if (std.mem.eql(u8, name, k)) break;
        } else return self.fail("an option this runner does not know", .{});
        const v = std.fmt.parseInt(u64, o[eq + 1 ..], 0) catch return self.fail("not a number", .{});
        if (std.mem.eql(u8, name, "tolerance_usecs")) {
            self.tolerance_us = v;
        } else if (std.mem.eql(u8, name, "myos_local_isn")) {
            self.local_isn = @truncate(v);
        } else if (std.mem.eql(u8, name, "myos_remote_isn")) {
            self.remote_isn = @truncate(v);
        } else if (std.mem.eql(u8, name, "myos_rcvbuf")) {
            self.rcvbuf = v;
        } else if (std.mem.eql(u8, name, "myos_sndbuf")) {
            self.sndbuf = v;
        } else return self.fail("an option this runner does not know", .{});
    }

    const Time = struct { start: u64, end: u64, any: bool = false };

    fn parseSeconds(s: []const u8) ?u64 {
        // Seconds with up to six decimals, into microseconds.
        var whole: u64 = 0;
        var frac: u64 = 0;
        var digits: u32 = 0;
        var dot = false;
        if (s.len == 0) return null;
        for (s) |ch| {
            if (ch == '.') {
                if (dot) return null;
                dot = true;
            } else if (ch >= '0' and ch <= '9') {
                if (dot) {
                    if (digits < 6) {
                        frac = frac * 10 + (ch - '0');
                        digits += 1;
                    }
                } else whole = whole * 10 + (ch - '0');
            } else return null;
        }
        while (digits < 6) : (digits += 1) frac *= 10;
        return whole * 1_000_000 + frac;
    }

    /// One time of a line: `+x` after `base`, or `x` from the start.
    fn oneTime(self: *Runner, s: []const u8, base: u64) Error!u64 {
        if (s.len != 0 and s[0] == '+') {
            const d = parseSeconds(s[1..]) orelse return self.fail("not a time", .{});
            return base + d;
        }
        return parseSeconds(s) orelse self.fail("not a time", .{});
    }

    fn parseTime(self: *Runner, s: []const u8) Error!Time {
        if (std.mem.eql(u8, s, "*")) return .{ .start = self.last_us, .end = self.last_us, .any = true };
        if (std.mem.indexOf(u8, s, "...")) |i| {
            const a = try self.oneTime(s[0..i], self.last_us);
            const b = try self.oneTime(s[i + 3 ..], a);
            if (b < a) return self.fail("a call that returns before it is made", .{});
            return .{ .start = a, .end = b };
        }
        if (std.mem.indexOfScalar(u8, s, '~')) |i| {
            const a = try self.oneTime(s[0..i], self.last_us);
            const b = try self.oneTime(s[i + 1 ..], a);
            if (b < a) return self.fail("a span that ends before it starts", .{});
            return .{ .start = a, .end = b };
        }
        const t = try self.oneTime(s, self.last_us);
        return .{ .start = t, .end = t };
    }

    fn event(self: *Runner, l: []const u8) Error!void {
        const sp = std.mem.indexOfAny(u8, l, " \t") orelse return self.fail("a time and nothing after it", .{});
        const time = try self.parseTime(l[0..sp]);
        const body = std.mem.trim(u8, l[sp..], " \t");
        if (body.len == 0) return self.fail("a time and nothing after it", .{});
        if (body[0] == '>') {
            try self.expectSent(time, body[1..]);
            self.last_us = if (time.any) self.now_us else time.end;
            return;
        }
        // Everything else happens at its time: first what the timers did
        // until then, all of which the script must have said.
        if (time.any) return self.fail("`*` is only for segments sent", .{});
        try self.advance(time.end);
        if (self.sent.items.len != 0) return self.unexpected();
        self.last_us = time.end;
        if (body[0] == '<') {
            try self.inject(body[1..]);
        } else if (std.mem.startsWith(u8, body, "%{")) {
            try self.asserts(body);
        } else {
            try self.call(body);
        }
        try self.checkConnects();
        try self.pumpAll();
    }

    // -----------------------------------------------------------------
    // Time and the core's timers

    /// Run the connections' timers up to `t` (microseconds).
    fn advance(self: *Runner, t: u64) Error!void {
        var guard: usize = 0;
        while (self.nextDeadlineUs()) |d| {
            if (d > t) break;
            guard += 1;
            if (guard > 1_000_000) return self.fail("the timers never settle", .{});
            if (d > self.now_us) self.now_us = d;
            try self.pumpAll();
            if (self.sent.items.len != 0) return;
        }
        if (t > self.now_us) self.now_us = t;
    }

    fn nextDeadlineUs(self: *const Runner) ?u64 {
        var best: ?u64 = null;
        for (self.conns.items) |cn| {
            if (cn.c.nextDeadline()) |d| {
                // A deadline that has passed is now.
                const us = @max(d * 1000, self.now_us);
                best = if (best) |b| @min(b, us) else us;
            }
        }
        return best;
    }

    /// Everything each connection has to send now, onto the list of what
    /// was sent; connections that are done go.
    fn pumpAll(self: *Runner) Error!void {
        var i: usize = 0;
        while (i < self.conns.items.len) {
            const cn = self.conns.items[i];
            var guard: usize = 0;
            while (true) {
                var out: Sent = .{ .at_us = self.now_us, .len = 0, .bytes = undefined };
                out.len = cn.c.transmit(self.nowMs(), &out.bytes) orelse break;
                try self.sent.append(self.allocator, out);
                guard += 1;
                if (guard > 10_000) return self.fail("the core sends without end", .{});
            }
            if (cn.c.state == .closed and cn.fd == null and cn.listener == null) {
                if (self.current == cn) self.current = null;
                self.freeConn(cn);
                _ = self.conns.orderedRemove(i);
                continue;
            }
            i += 1;
        }
    }

    fn freeConn(self: *Runner, cn: *Conn) void {
        self.allocator.free(cn.rx);
        self.allocator.free(cn.tx);
        self.allocator.destroy(cn);
    }

    fn newConn(self: *Runner, rcvbuf: usize, sndbuf: usize) Error!*Conn {
        const cn = try self.allocator.create(Conn);
        errdefer self.allocator.destroy(cn);
        const rx = try self.allocator.alloc(u8, rcvbuf);
        errdefer self.allocator.free(rx);
        const tx = try self.allocator.alloc(u8, sndbuf);
        cn.* = .{ .c = tcp.Connection.init(rx, tx), .rx = rx, .tx = tx };
        try self.conns.append(self.allocator, cn);
        return cn;
    }

    fn checkConnects(self: *Runner) Error!void {
        for (&self.socks) |*s| {
            const cl = s.connect_line orelse continue;
            const cn = s.conn orelse continue;
            if (cn.c.err) |e| {
                self.line_no = cl;
                return self.fail("connect was to return 0, and returned -1 {s}", .{errnoName(connError(e))});
            }
            if (cn.c.state != .syn_sent and cn.c.state != .syn_received) s.connect_line = null;
        }
    }

    // -----------------------------------------------------------------
    // Segments sent

    fn unexpected(self: *Runner) Error {
        const p = self.sent.items[0];
        var text: [512]u8 = undefined;
        const got = self.describe(p.bytes[0..p.len], &text);
        self.now_us = p.at_us;
        return self.fail("a segment the script does not have was sent:\n  sent:   > {s}", .{got});
    }

    fn expectSent(self: *Runner, time: Time, body: []const u8) Error!void {
        const want = try self.parseSegment(body);
        const lo = if (time.any) 0 else time.start -| self.tolerance_us;
        const hi = if (time.any) std.math.maxInt(u64) else time.end + self.tolerance_us;
        // Until something is sent, or it is too late.
        while (self.sent.items.len == 0) {
            const d = self.nextDeadlineUs() orelse break;
            if (d > hi) break;
            if (d > self.now_us) self.now_us = d;
            try self.pumpAll();
        }
        if (self.sent.items.len == 0) {
            if (!time.any) self.now_us = @max(self.now_us, hi);
            return self.fail("nothing was sent, by the time it was to be", .{});
        }
        const p = self.sent.orderedRemove(0);
        var text: [512]u8 = undefined;
        if (p.at_us < lo or p.at_us > hi) {
            self.now_us = p.at_us;
            return self.fail("sent at {d}.{d:0>6} s, not when the script says:\n  sent:   > {s}", .{ p.at_us / 1_000_000, p.at_us % 1_000_000, self.describe(p.bytes[0..p.len], &text) });
        }
        const s = tcp.parse(p.bytes[0..p.len], LOCAL_ADDR, REMOTE_ADDR) orelse return self.fail("the core wrote a segment that does not parse", .{});
        if (self.mismatch(want, s)) |what| {
            return self.fail("{s} differs:\n  sent:   > {s}", .{ what, self.describe(p.bytes[0..p.len], &text) });
        }
    }

    /// What of `s` is not as the script wants it; null if nothing.
    fn mismatch(self: *Runner, want: ScriptSegment, s: tcp.Segment) ?[]const u8 {
        if (@as(u8, @bitCast(want.flags)) != @as(u8, @bitCast(s.flags))) return "the flags";
        if (s.seq -% self.local_isn != want.start) return "the sequence number";
        if (s.payload.len != want.len) return "the length";
        if (want.ack) |a| {
            if (s.ack -% self.remote_isn != a) return "the acknowledgment";
        }
        if (want.win) |w| {
            if (s.window != w) return "the window";
        }
        const o = want.options orelse return null;
        if (o.any) return null;
        if (o.mss != s.mss) return "the MSS option";
        if (o.wscale != s.wscale) return "the window scale option";
        if (o.sack_ok != s.sack_permitted) return "SACK-permitted";
        if ((o.ts == null) != (s.ts == null)) return "the timestamps option";
        if (o.ts) |t| {
            const real = s.ts.?;
            if (self.ts_offset == null) self.ts_offset = real.val -% t.val;
            if (real.ecr != t.ecr) return "the timestamp echoed";
        }
        if (o.sack_count != s.sack_count) return "the number of SACK blocks";
        for (o.sack[0..o.sack_count], s.sack[0..s.sack_count]) |a, b| {
            if (a.left != b.left -% self.remote_isn or a.right != b.right -% self.remote_isn) return "a SACK block";
        }
        return null;
    }

    /// A segment sent, in the script's terms.
    fn describe(self: *const Runner, bytes: []const u8, out: []u8) []const u8 {
        const s = tcp.parse(bytes, LOCAL_ADDR, REMOTE_ADDR) orelse return "(a segment that does not parse)";
        var w: std.Io.Writer = .fixed(out);
        writeSegment(&w, s, self.local_isn, self.remote_isn, if (self.ts_offset) |o| o else 0) catch {};
        return out[0..w.end];
    }

    // -----------------------------------------------------------------
    // Segments that come

    fn inject(self: *Runner, body: []const u8) Error!void {
        const want = try self.parseSegment(body);
        // To the connection there is, or the listener.
        var local: tcp.Endpoint = .{ .addr = LOCAL_ADDR, .port = LISTEN_PORT };
        var remote: tcp.Endpoint = .{ .addr = REMOTE_ADDR, .port = REMOTE_PORT };
        if (self.current) |cn| {
            local = cn.c.local;
            remote = cn.c.remote;
        } else if (self.activeConn()) |cn| {
            local = cn.c.local;
            remote = cn.c.remote;
        }
        var data: [1600]u8 = undefined;
        if (want.len > data.len - tcp.HEADER - tcp.MAX_OPTIONS) return self.fail("more data than a segment here can carry", .{});
        for (data[0..want.len], 0..) |*b, i| b.* = @truncate(want.start +% @as(u32, @intCast(i)));
        var seg: tcp.Segment = .{
            .src_port = remote.port,
            .dst_port = local.port,
            .seq = self.remote_isn +% want.start,
            .ack = if (want.ack) |a| self.local_isn +% a else 0,
            .flags = want.flags,
            .window = want.win orelse return self.fail("a segment that comes needs its window (`win`)", .{}),
            .payload = data[0..want.len],
        };
        if (want.ack != null and !want.flags.ack) return self.fail("`ack` without the flag `.`", .{});
        if (want.options) |o| {
            if (o.any) return self.fail("`<...>` is only for segments sent", .{});
            seg.mss = o.mss;
            seg.wscale = o.wscale;
            seg.sack_permitted = o.sack_ok;
            if (o.ts) |t| seg.ts = .{ .val = t.val, .ecr = if (self.ts_offset) |off| t.ecr +% off else t.ecr };
            seg.sack_count = o.sack_count;
            for (o.sack[0..o.sack_count], 0..) |b, i| seg.sack[i] = .{ .left = self.local_isn +% b.left, .right = self.local_isn +% b.right };
        }
        // Through the core's writer and reader, as from the wire.
        var buf: [1600]u8 = undefined;
        const len = tcp.write(&buf, &seg, REMOTE_ADDR, LOCAL_ADDR);
        const s = tcp.parse(buf[0..len], REMOTE_ADDR, LOCAL_ADDR) orelse return self.fail("the segment does not read back", .{});
        try self.deliver(s, local, remote);
    }

    /// The connection a segment from the peer is for; as `stack.zig`
    /// finds one.
    fn findConn(self: *Runner, local: tcp.Endpoint, remote: tcp.Endpoint) ?*Conn {
        for (self.conns.items) |cn| {
            if (cn.c.state == .closed) continue;
            if (cn.c.local.port == local.port and cn.c.remote.port == remote.port and cn.c.remote.addr == remote.addr) return cn;
        }
        return null;
    }

    fn activeConn(self: *Runner) ?*Conn {
        var last: ?*Conn = null;
        for (self.conns.items) |cn| {
            if (cn.c.state != .closed) last = cn;
        }
        return last;
    }

    fn deliver(self: *Runner, s: tcp.Segment, local: tcp.Endpoint, remote: tcp.Endpoint) Error!void {
        if (self.findConn(local, remote)) |cn| {
            if (cn.c.takesNewSyn(s)) {
                cn.c.endTimeWait();
            } else {
                cn.c.receive(self.nowMs(), s);
                return;
            }
        }
        // A listener on the port?
        for (&self.socks, 0..) |*l, fd| {
            if (!l.used or !l.listening) continue;
            if (s.flags.syn and !s.flags.ack and !s.flags.rst) {
                const cn = try self.newConn(if (l.rcvbuf != 0) l.rcvbuf else self.rcvbuf, if (l.sndbuf != 0) l.sndbuf else self.sndbuf);
                cn.c.config = .{};
                cn.c.setNodelay(l.nodelay);
                cn.c.accept(self.nowMs(), local, remote, s, self.local_isn);
                self.applyKeepalive(l, cn);
                cn.listener = @intCast(fd);
                self.current = cn;
                return;
            }
            break;
        }
        // Nobody: a reset (RFC 9293, 3.10.7.1).
        var out: Sent = .{ .at_us = self.now_us, .len = 0, .bytes = undefined };
        out.len = tcp.writeReset(&out.bytes, s, REMOTE_ADDR, LOCAL_ADDR) orelse return;
        try self.sent.append(self.allocator, out);
    }

    fn applyKeepalive(self: *Runner, s: *const Sock, cn: *Conn) void {
        cn.c.config.keep_idle = s.keep_idle * 1000;
        cn.c.config.keep_interval = s.keep_intvl * 1000;
        cn.c.config.keep_count = @intCast(@min(s.keep_cnt, 255));
        if (s.keepalive) cn.c.setKeepalive(self.nowMs(), true);
    }

    // -----------------------------------------------------------------
    // The script's segments

    fn parseSegment(self: *Runner, body_in: []const u8) Error!ScriptSegment {
        var body = std.mem.trim(u8, body_in, " \t");
        var options: ?OptionList = null;
        if (std.mem.indexOfScalar(u8, body, '<')) |lt| {
            const gt = std.mem.lastIndexOfScalar(u8, body, '>') orelse return self.fail("options without their `>`", .{});
            if (gt < lt) return self.fail("options without their `>`", .{});
            options = try self.parseOptions(body[lt + 1 .. gt]);
            body = std.mem.trim(u8, body[0..lt], " \t");
        }
        var it = std.mem.tokenizeAny(u8, body, " \t");
        var tok = it.next() orelse return self.fail("a segment without flags", .{});
        // `[ecn]`, `[noecn]` and such: the IP header's, passed over.
        while (tok[0] == '[') tok = it.next() orelse return self.fail("a segment without flags", .{});
        var flags: tcp.Flags = .{};
        for (tok) |ch| switch (ch) {
            'S' => flags.syn = true,
            'F' => flags.fin = true,
            'R' => flags.rst = true,
            'P' => flags.psh = true,
            '.' => flags.ack = true,
            'U' => flags.urg = true,
            'E' => flags.ece = true,
            'W' => flags.cwr = true,
            else => return self.fail("not a flag: `{c}`", .{ch}),
        };
        const range = it.next() orelse return self.fail("a segment without its sequence numbers", .{});
        const colon = std.mem.indexOfScalar(u8, range, ':') orelse return self.fail("sequence numbers are `start:end(length)`", .{});
        const paren = std.mem.indexOfScalar(u8, range, '(') orelse return self.fail("sequence numbers are `start:end(length)`", .{});
        if (range[range.len - 1] != ')' or paren < colon) return self.fail("sequence numbers are `start:end(length)`", .{});
        const start = self.int(u32, range[0..colon]) catch return self.fail("not a sequence number", .{});
        const end = self.int(u32, range[colon + 1 .. paren]) catch return self.fail("not a sequence number", .{});
        const len = self.int(u32, range[paren + 1 .. range.len - 1]) catch return self.fail("not a length", .{});
        if (end -% start != len) return self.fail("the length is not the end less the start", .{});
        var seg: ScriptSegment = .{ .flags = flags, .start = start, .len = len, .options = options };
        while (it.next()) |word| {
            const arg = it.next() orelse return self.fail("`{s}` without a value", .{word});
            if (std.mem.eql(u8, word, "ack")) {
                seg.ack = self.int(u32, arg) catch return self.fail("not an acknowledgment number", .{});
            } else if (std.mem.eql(u8, word, "win")) {
                seg.win = self.int(u16, arg) catch return self.fail("not a window", .{});
            } else return self.fail("`{s}` in a segment is not known here", .{word});
        }
        return seg;
    }

    fn int(_: *Runner, comptime T: type, s: []const u8) !T {
        return std.fmt.parseInt(T, std.mem.trim(u8, s, " \t"), 10);
    }

    fn parseOptions(self: *Runner, text: []const u8) Error!OptionList {
        var o: OptionList = .{};
        var parts = std.mem.splitScalar(u8, text, ',');
        while (parts.next()) |part_raw| {
            const part = std.mem.trim(u8, part_raw, " \t");
            if (part.len == 0) continue;
            var words = std.mem.tokenizeAny(u8, part, " \t");
            const kind = words.next().?;
            if (std.mem.eql(u8, kind, "nop") or std.mem.eql(u8, kind, "eol")) continue;
            if (std.mem.eql(u8, kind, "...")) {
                o.any = true;
            } else if (std.mem.eql(u8, kind, "mss")) {
                o.mss = self.int(u16, words.next() orelse "") catch return self.fail("`mss` wants a number", .{});
            } else if (std.mem.eql(u8, kind, "wscale")) {
                o.wscale = self.int(u8, words.next() orelse "") catch return self.fail("`wscale` wants a number", .{});
            } else if (std.mem.eql(u8, kind, "sackOK")) {
                o.sack_ok = true;
            } else if (std.mem.eql(u8, kind, "TS")) {
                var t: tcp.Timestamps = .{ .val = 0, .ecr = 0 };
                for (0..2) |_| {
                    const which = words.next() orelse return self.fail("`TS val N ecr N`", .{});
                    const v = self.int(u32, words.next() orelse "") catch return self.fail("`TS val N ecr N`", .{});
                    if (std.mem.eql(u8, which, "val")) t.val = v else if (std.mem.eql(u8, which, "ecr")) t.ecr = v else return self.fail("`TS val N ecr N`", .{});
                }
                o.ts = t;
            } else if (std.mem.eql(u8, kind, "sack")) {
                while (words.next()) |b| {
                    const c = std.mem.indexOfScalar(u8, b, ':') orelse return self.fail("a SACK block is `left:right`", .{});
                    if (o.sack_count == tcp.MAX_SACK_BLOCKS) return self.fail("more SACK blocks than fit", .{});
                    o.sack[o.sack_count] = .{
                        .left = self.int(u32, b[0..c]) catch return self.fail("a SACK block is `left:right`", .{}),
                        .right = self.int(u32, b[c + 1 ..]) catch return self.fail("a SACK block is `left:right`", .{}),
                    };
                    o.sack_count += 1;
                }
            } else return self.fail("the option `{s}` is not known here", .{kind});
        }
        return o;
    }

    // -----------------------------------------------------------------
    // Calls

    const Result = struct { value: i64, errno: ?[]const u8 = null };

    fn call(self: *Runner, body: []const u8) Error!void {
        const open = std.mem.indexOfScalar(u8, body, '(') orelse return self.fail("not a call", .{});
        const name = std.mem.trim(u8, body[0..open], " \t");
        // The arguments end at the parenthesis that closes the first.
        var depth: usize = 0;
        var close: ?usize = null;
        for (body[open..], open..) |ch, i| {
            if (ch == '(') depth += 1;
            if (ch == ')') {
                depth -= 1;
                if (depth == 0) {
                    close = i;
                    break;
                }
            }
        }
        const cl = close orelse return self.fail("a call without its `)`", .{});
        var args: [8][]const u8 = undefined;
        const nargs = splitArgs(body[open + 1 .. cl], &args) orelse return self.fail("too many arguments", .{});
        const rest = std.mem.trim(u8, body[cl + 1 ..], " \t");
        if (rest.len == 0 or rest[0] != '=') return self.fail("a call without `= result`", .{});
        var words = std.mem.tokenizeAny(u8, rest[1..], " \t");
        const value_text = words.next() orelse return self.fail("a call without `= result`", .{});
        const want: Result = .{
            .value = std.fmt.parseInt(i64, value_text, 0) catch return self.fail("not a result", .{}),
            .errno = words.next(),
        };
        const got = try self.doCall(name, args[0..nargs]);
        if (got.value != want.value or !std.mem.eql(u8, got.errno orelse "", want.errno orelse "")) {
            return self.fail("returned {d} {s}, not {d} {s}", .{ got.value, got.errno orelse "", want.value, want.errno orelse "" });
        }
    }

    fn splitArgs(text: []const u8, out: *[8][]const u8) ?usize {
        var n: usize = 0;
        var depth: usize = 0;
        var from: usize = 0;
        for (text, 0..) |ch, i| {
            switch (ch) {
                '[', '{', '(' => depth += 1,
                ']', '}', ')' => depth -|= 1,
                ',' => if (depth == 0) {
                    if (n == out.len) return null;
                    out[n] = std.mem.trim(u8, text[from..i], " \t");
                    n += 1;
                    from = i + 1;
                },
                else => {},
            }
        }
        const last = std.mem.trim(u8, text[from..], " \t");
        if (last.len != 0 or n != 0) {
            if (n == out.len) return null;
            out[n] = last;
            n += 1;
        }
        return n;
    }

    fn fdArg(self: *Runner, s: []const u8) Error!u32 {
        const fd = std.fmt.parseInt(u32, s, 10) catch return self.fail("not a descriptor: `{s}`", .{s});
        if (fd >= MAX_FDS) return self.fail("a descriptor too high", .{});
        return fd;
    }

    /// A number, a constant's name, or names joined by `|`; `[x]` too.
    fn value(self: *Runner, s_in: []const u8) Error!i64 {
        var s = std.mem.trim(u8, s_in, " \t");
        if (s.len >= 2 and s[0] == '[' and s[s.len - 1] == ']') s = s[1 .. s.len - 1];
        var total: i64 = 0;
        var parts = std.mem.splitScalar(u8, s, '|');
        while (parts.next()) |p_raw| {
            const p = std.mem.trim(u8, p_raw, " \t");
            const v = std.fmt.parseInt(i64, p, 0) catch constant(p) orelse return self.fail("not a value here: `{s}`", .{p});
            total |= v;
        }
        return total;
    }

    fn sock(self: *Runner, fd: u32) ?*Sock {
        if (!self.socks[fd].used) return null;
        return &self.socks[fd];
    }

    fn newFd(self: *Runner) ?u32 {
        for (3..MAX_FDS) |fd| {
            if (!self.socks[fd].used) return @intCast(fd);
        }
        return null;
    }

    fn doCall(self: *Runner, name: []const u8, args: []const []const u8) Error!Result {
        const now = self.nowMs();
        if (std.mem.eql(u8, name, "socket")) {
            if (args.len != 3) return self.fail("socket takes three", .{});
            if (try self.value(args[1]) != SOCK_STREAM) return self.fail("only TCP sockets here", .{});
            const fd = self.newFd() orelse return .{ .value = -1, .errno = "EMFILE" };
            self.socks[fd] = .{ .used = true };
            return .{ .value = fd };
        }
        if (args.len == 0) return self.fail("a call without its descriptor", .{});
        const fd = try self.fdArg(args[0]);
        const s = self.sock(fd) orelse return .{ .value = -1, .errno = "EBADF" };
        if (std.mem.eql(u8, name, "bind")) {
            s.bound = true;
            return .{ .value = 0 };
        } else if (std.mem.eql(u8, name, "listen")) {
            s.listening = true;
            return .{ .value = 0 };
        } else if (std.mem.eql(u8, name, "fcntl")) {
            if (args.len < 2) return self.fail("fcntl takes two or three", .{});
            const cmd = try self.value(args[1]);
            if (cmd == F_GETFL) return .{ .value = @as(i64, O_RDWR) | @as(i64, if (s.nonblock) O_NONBLOCK else 0) };
            if (cmd != F_SETFL or args.len != 3) return self.fail("only F_GETFL and F_SETFL", .{});
            s.nonblock = (try self.value(args[2])) & O_NONBLOCK != 0;
            return .{ .value = 0 };
        } else if (std.mem.eql(u8, name, "setsockopt")) {
            if (args.len != 5) return self.fail("setsockopt takes five", .{});
            return self.setsockopt(s, try self.value(args[1]), try self.value(args[2]), args[3]);
        } else if (std.mem.eql(u8, name, "getsockopt")) {
            if (args.len != 5) return self.fail("getsockopt takes five", .{});
            const opt = try self.value(args[2]);
            const got: i64 = if (try self.value(args[1]) == SOL_SOCKET and opt == SO_ERROR) blk: {
                const cn = s.conn orelse break :blk 0;
                const e = cn.c.err orelse break :blk 0;
                if (s.err_taken) break :blk 0;
                s.err_taken = true;
                break :blk errnoValue(connError(e));
            } else if (opt == TCP_NODELAY) @intFromBool(s.nodelay) else if (opt == SO_KEEPALIVE) @intFromBool(s.keepalive) else return self.fail("getsockopt of that is not known here", .{});
            const want = try self.value(args[3]);
            if (got != want) return self.fail("getsockopt gave [{d}], not {s}", .{ got, args[3] });
            return .{ .value = 0 };
        } else if (std.mem.eql(u8, name, "connect")) {
            if (s.conn != null) return .{ .value = -1, .errno = "EISCONN" };
            const cn = try self.newConn(if (s.rcvbuf != 0) s.rcvbuf else self.rcvbuf, if (s.sndbuf != 0) s.sndbuf else self.sndbuf);
            cn.c.config = .{};
            cn.c.setNodelay(s.nodelay);
            cn.c.connect(now, .{ .addr = LOCAL_ADDR, .port = LOCAL_PORT }, .{ .addr = REMOTE_ADDR, .port = LISTEN_PORT }, self.local_isn);
            self.applyKeepalive(s, cn);
            cn.fd = fd;
            s.conn = cn;
            self.current = cn;
            if (s.nonblock) return .{ .value = -1, .errno = "EINPROGRESS" };
            s.connect_line = self.line_no;
            return .{ .value = 0 };
        } else if (std.mem.eql(u8, name, "accept")) {
            if (!s.listening) return .{ .value = -1, .errno = "EINVAL" };
            for (self.conns.items) |cn| {
                if (cn.listener != fd) continue;
                if (cn.c.state == .syn_received or cn.c.state == .closed) continue;
                const nfd = self.newFd() orelse return .{ .value = -1, .errno = "EMFILE" };
                cn.listener = null;
                cn.fd = nfd;
                self.socks[nfd] = .{ .used = true, .conn = cn, .nodelay = s.nodelay, .keepalive = s.keepalive, .keep_idle = s.keep_idle, .keep_intvl = s.keep_intvl, .keep_cnt = s.keep_cnt };
                self.current = cn;
                return .{ .value = nfd };
            }
            if (s.nonblock) return .{ .value = -1, .errno = "EAGAIN" };
            return self.fail("accept would wait here: say when it returns (`start...end`)", .{});
        } else if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "send")) {
            if (args.len < 3) return self.fail("{s} takes three or four", .{name});
            const cn = s.conn orelse return .{ .value = -1, .errno = "ENOTCONN" };
            const n: usize = @intCast(try self.value(args[2]));
            if (cn.c.err) |e| return .{ .value = -1, .errno = errnoName(if (e == .reset) .EPIPE else connError(e)) };
            if (!cn.c.canSend()) {
                if (cn.c.state == .syn_sent or cn.c.state == .syn_received) {
                    if (s.nonblock) return .{ .value = -1, .errno = "EAGAIN" };
                    return self.fail("write would wait for the connection to open", .{});
                }
                return .{ .value = -1, .errno = "EPIPE" };
            }
            var chunk: [4096]u8 = undefined;
            var done: usize = 0;
            while (done < n) {
                const k = @min(chunk.len, n - done);
                for (chunk[0..k], 0..) |*b, i| b.* = @truncate(done + i);
                const took = cn.c.send(chunk[0..k]);
                done += took;
                if (took < k) break;
            }
            if (done == 0 and n != 0) {
                if (s.nonblock) return .{ .value = -1, .errno = "EAGAIN" };
                return self.fail("write would wait for room", .{});
            }
            return .{ .value = @intCast(done) };
        } else if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "recv")) {
            if (args.len < 3) return self.fail("{s} takes three or four", .{name});
            const cn = s.conn orelse return .{ .value = -1, .errno = "ENOTCONN" };
            const n: usize = @intCast(try self.value(args[2]));
            var chunk: [4096]u8 = undefined;
            var done: usize = 0;
            while (done < n) {
                const got = cn.c.recv(chunk[0..@min(chunk.len, n - done)]);
                if (got == 0) break;
                done += got;
            }
            if (done != 0) return .{ .value = @intCast(done) };
            if (cn.c.err) |e| return .{ .value = -1, .errno = errnoName(connError(e)) };
            if (cn.c.peerClosed()) return .{ .value = 0 };
            if (s.nonblock) return .{ .value = -1, .errno = "EAGAIN" };
            return self.fail("read would wait for data: say when it returns (`start...end`)", .{});
        } else if (std.mem.eql(u8, name, "shutdown")) {
            if (args.len != 2) return self.fail("shutdown takes two", .{});
            const how = try self.value(args[1]);
            if (how != SHUT_WR) return self.fail("only SHUT_WR here (the core has no half-closed reading side)", .{});
            const cn = s.conn orelse return .{ .value = -1, .errno = "ENOTCONN" };
            cn.c.close();
            return .{ .value = 0 };
        } else if (std.mem.eql(u8, name, "close")) {
            if (s.conn) |cn| {
                // As `stack.zig`: unread data, or a linger of nothing,
                // resets; else the FIN after what is queued.
                if (s.linger0 or cn.c.readable() != 0) cn.c.abort() else cn.c.close();
                cn.fd = null;
            }
            if (s.listening) {
                // Its queue goes, reset as on Linux.
                for (self.conns.items) |cn| {
                    if (cn.listener == fd) {
                        cn.c.abort();
                        cn.listener = null;
                    }
                }
            }
            s.* = .{};
            return .{ .value = 0 };
        }
        return self.fail("the call `{s}` is not known here", .{name});
    }

    fn setsockopt(self: *Runner, s: *Sock, level: i64, opt: i64, arg: []const u8) Error!Result {
        const now = self.nowMs();
        if (level == SOL_SOCKET and opt == SO_LINGER) {
            s.linger0 = std.mem.indexOf(u8, arg, "l_onoff=1") != null and std.mem.indexOf(u8, arg, "l_linger=0") != null;
            return .{ .value = 0 };
        }
        const v = try self.value(arg);
        if (level == SOL_SOCKET) {
            switch (opt) {
                SO_REUSEADDR, SO_REUSEPORT => {},
                SO_KEEPALIVE => {
                    s.keepalive = v != 0;
                    if (s.conn) |cn| cn.c.setKeepalive(now, v != 0);
                },
                // Linux doubles what is asked, for its bookkeeping; the
                // core's buffers are what they hold.
                SO_RCVBUF => s.rcvbuf = @intCast(v),
                SO_SNDBUF => s.sndbuf = @intCast(v),
                else => return self.fail("that socket option is not known here", .{}),
            }
            return .{ .value = 0 };
        }
        if (level != SOL_TCP) return self.fail("that level is not known here", .{});
        switch (opt) {
            TCP_NODELAY => {
                s.nodelay = v != 0;
                if (s.conn) |cn| cn.c.setNodelay(v != 0);
            },
            TCP_QUICKACK => if (s.conn) |cn| cn.c.setQuickack(v != 0),
            TCP_KEEPIDLE, TCP_KEEPINTVL, TCP_KEEPCNT => {
                if (v < 1) return .{ .value = -1, .errno = "EINVAL" };
                switch (opt) {
                    TCP_KEEPIDLE => s.keep_idle = @intCast(v),
                    TCP_KEEPINTVL => s.keep_intvl = @intCast(v),
                    else => s.keep_cnt = @intCast(v),
                }
                if (s.conn) |cn| {
                    self.applyKeepalive(s, cn);
                }
            },
            else => return self.fail("that TCP option is not known here", .{}),
        }
        return .{ .value = 0 };
    }

    // -----------------------------------------------------------------
    // Assertions on the connection's state

    fn asserts(self: *Runner, body: []const u8) Error!void {
        const a = std.mem.indexOf(u8, body, "%{").? + 2;
        const b = std.mem.lastIndexOf(u8, body, "}%") orelse return self.fail("`%{{` without `}}%`", .{});
        if (b < a) return self.fail("`%{{` without `}}%`", .{});
        const cn = self.current orelse return self.fail("no connection to look at", .{});
        var stmts = std.mem.tokenizeAny(u8, body[a..b], ";\n");
        while (stmts.next()) |raw| {
            var st = std.mem.trim(u8, raw, " \t\r");
            if (st.len == 0) continue;
            if (!std.mem.startsWith(u8, st, "assert ")) return self.fail("only `assert` here (no Python)", .{});
            st = std.mem.trim(u8, st["assert ".len..], " \t");
            // `, message` after the condition: passed over.
            if (std.mem.indexOfScalar(u8, st, ',')) |c| st = std.mem.trim(u8, st[0..c], " \t");
            const ops = [_][]const u8{ "==", "!=", "<=", ">=", "<", ">" };
            var op_at: ?usize = null;
            var op: []const u8 = "";
            for (ops) |o| {
                if (std.mem.indexOf(u8, st, o)) |i| {
                    op_at = i;
                    op = o;
                    break;
                }
            }
            const at = op_at orelse return self.fail("an assertion is `name op number`", .{});
            const name = std.mem.trim(u8, st[0..at], " \t");
            const want = std.fmt.parseInt(i64, std.mem.trim(u8, st[at + op.len ..], " \t"), 0) catch return self.fail("an assertion is `name op number`", .{});
            const got = fieldValue(&cn.c, name, self.nowMs()) orelse return self.fail("`{s}` is not known here", .{name});
            const ok = if (std.mem.eql(u8, op, "==")) got == want else if (std.mem.eql(u8, op, "!=")) got != want else if (std.mem.eql(u8, op, "<=")) got <= want else if (std.mem.eql(u8, op, ">=")) got >= want else if (std.mem.eql(u8, op, "<")) got < want else got > want;
            if (!ok) return self.fail("`{s}` is {d}: not {s} {d}", .{ name, got, op, want });
        }
    }
};

/// What an assertion can name: Linux's `tcp_info` fields where the core
/// has the same, in their units (segments, microseconds), and the core's
/// own in bytes and milliseconds (`myos_`).
pub fn fieldValue(c: *const tcp.Connection, name: []const u8, now: u64) ?i64 {
    const mss: i64 = @max(c.mss, 1);
    const eql = std.mem.eql;
    if (eql(u8, name, "tcpi_snd_cwnd")) return @divTrunc(@as(i64, c.cwnd), mss);
    if (eql(u8, name, "tcpi_snd_ssthresh")) return if (c.ssthresh == 0xFFFF_FFFF) 0x7FFF_FFFF else @divTrunc(@as(i64, c.ssthresh), mss);
    if (eql(u8, name, "tcpi_snd_mss")) return mss;
    if (eql(u8, name, "tcpi_rto")) return @intCast(c.rto * 1000);
    if (eql(u8, name, "tcpi_retransmits")) return c.retries;
    if (eql(u8, name, "tcpi_state")) return switch (c.state) {
        .established => 1,
        .syn_sent => 2,
        .syn_received => 3,
        .fin_wait_1 => 4,
        .fin_wait_2 => 5,
        .time_wait => 6,
        .closed => 7,
        .close_wait => 8,
        .last_ack => 9,
        .closing => 11,
    };
    // Linux's: 0 open, 3 recovery, 4 loss (after a timeout, until what
    // was sent then is acknowledged).
    if (eql(u8, name, "tcpi_ca_state")) {
        if (c.in_recovery) return 3;
        if (c.rto_recovery) return 4;
        return 0;
    }
    if (eql(u8, name, "tcpi_total_retrans")) return null; // (not counted by the core)
    if (eql(u8, name, "myos_reordering_seen")) return @intFromBool(c.reordering_seen);
    if (eql(u8, name, "myos_reo_wnd")) return @intCast(c.reoWnd());
    if (eql(u8, name, "myos_reo_wnd_mult")) return c.reo_wnd_mult;
    if (eql(u8, name, "myos_min_rtt")) return if (c.min_rtt) |m| @intCast(m) else -1;
    if (eql(u8, name, "myos_tlp_out")) return @intFromBool(c.tlp_end != null);
    if (eql(u8, name, "myos_cwnd")) return c.cwnd;
    if (eql(u8, name, "myos_ssthresh")) return c.ssthresh;
    if (eql(u8, name, "myos_pipe")) return c.pipe();
    if (eql(u8, name, "myos_in_recovery")) return @intFromBool(c.in_recovery);
    if (eql(u8, name, "myos_snd_wnd")) return c.snd_wnd;
    if (eql(u8, name, "myos_srtt")) return @intCast(c.srtt);
    if (eql(u8, name, "myos_rto")) return @intCast(c.rto);
    if (eql(u8, name, "myos_unacked")) return @intCast(c.snd_max -% c.snd_una);
    if (eql(u8, name, "myos_readable")) return @intCast(c.readable());
    _ = now;
    return null;
}

fn stripComment(l: []const u8) []const u8 {
    if (std.mem.indexOf(u8, l, "//")) |i| return l[0..i];
    return l;
}

/// A segment in the script's terms: numbers from each side's first.
pub fn writeSegment(w: *std.Io.Writer, s: tcp.Segment, local_isn: u32, remote_isn: u32, ts_offset: u32) !void {
    var flags: [8]u8 = undefined;
    var n: usize = 0;
    inline for (.{ .{ "fin", 'F' }, .{ "syn", 'S' }, .{ "rst", 'R' }, .{ "psh", 'P' }, .{ "ack", '.' }, .{ "urg", 'U' }, .{ "ece", 'E' }, .{ "cwr", 'W' } }) |f| {
        if (@field(s.flags, f[0])) {
            flags[n] = f[1];
            n += 1;
        }
    }
    const start = s.seq -% local_isn;
    try w.print("{s} {d}:{d}({d})", .{ flags[0..n], start, start +% @as(u32, @intCast(s.payload.len)), s.payload.len });
    if (s.flags.ack) try w.print(" ack {d}", .{s.ack -% remote_isn});
    try w.print(" win {d}", .{s.window});
    var first = true;
    const sep = struct {
        fn f(wr: *std.Io.Writer, fst: *bool) !void {
            try wr.writeAll(if (fst.*) " <" else ",");
            fst.* = false;
        }
    }.f;
    if (s.mss) |m| {
        try sep(w, &first);
        try w.print("mss {d}", .{m});
    }
    if (s.sack_permitted) {
        try sep(w, &first);
        try w.writeAll("sackOK");
    }
    if (s.ts) |t| {
        try sep(w, &first);
        try w.print("TS val {d} ecr {d}", .{ t.val -% ts_offset, t.ecr });
    }
    if (s.wscale) |ws| {
        try sep(w, &first);
        try w.print("wscale {d}", .{ws});
    }
    if (s.sack_count != 0) {
        try sep(w, &first);
        try w.writeAll("sack");
        for (s.sack[0..s.sack_count]) |b| try w.print(" {d}:{d}", .{ b.left -% remote_isn, b.right -% remote_isn });
    }
    if (!first) try w.writeAll(">");
}

// Linux's numbers for what scripts name.
const SOCK_STREAM = 1;
const SOL_SOCKET = 1;
const SOL_TCP = 6;
const SO_REUSEADDR = 2;
const SO_ERROR = 4;
const SO_SNDBUF = 7;
const SO_RCVBUF = 8;
const SO_KEEPALIVE = 9;
const SO_LINGER = 13;
const SO_REUSEPORT = 15;
const TCP_NODELAY = 1;
const TCP_KEEPIDLE = 4;
const TCP_KEEPINTVL = 5;
const TCP_KEEPCNT = 6;
const TCP_QUICKACK = 12;
const F_GETFL = 3;
const F_SETFL = 4;
const O_RDWR = 2;
const O_NONBLOCK = 0o4000;
const SHUT_RD = 0;
const SHUT_WR = 1;
const SHUT_RDWR = 2;

fn constant(name: []const u8) ?i64 {
    const table = .{
        .{ "SOCK_STREAM", SOCK_STREAM },     .{ "AF_INET", 2 },                 .{ "PF_INET", 2 },
        .{ "IPPROTO_TCP", SOL_TCP },         .{ "SOL_TCP", SOL_TCP },           .{ "SOL_SOCKET", SOL_SOCKET },
        .{ "SO_REUSEADDR", SO_REUSEADDR },   .{ "SO_REUSEPORT", SO_REUSEPORT }, .{ "SO_ERROR", SO_ERROR },
        .{ "SO_SNDBUF", SO_SNDBUF },         .{ "SO_RCVBUF", SO_RCVBUF },       .{ "SO_KEEPALIVE", SO_KEEPALIVE },
        .{ "SO_LINGER", SO_LINGER },         .{ "TCP_NODELAY", TCP_NODELAY },   .{ "TCP_KEEPIDLE", TCP_KEEPIDLE },
        .{ "TCP_KEEPINTVL", TCP_KEEPINTVL }, .{ "TCP_KEEPCNT", TCP_KEEPCNT },   .{ "TCP_QUICKACK", TCP_QUICKACK },
        .{ "F_GETFL", F_GETFL },             .{ "F_SETFL", F_SETFL },           .{ "O_RDWR", O_RDWR },
        .{ "O_NONBLOCK", O_NONBLOCK },       .{ "SHUT_RD", SHUT_RD },           .{ "SHUT_WR", SHUT_WR },
        .{ "SHUT_RDWR", SHUT_RDWR },         .{ "ECONNREFUSED", 111 },          .{ "ECONNRESET", 104 },
        .{ "ETIMEDOUT", 110 },               .{ "EPIPE", 32 },
    };
    inline for (table) |e| {
        if (std.mem.eql(u8, name, e[0])) return e[1];
    }
    return null;
}

const Errno = enum { ECONNREFUSED, ECONNRESET, ETIMEDOUT, EPIPE };

fn connError(e: tcp.Error) Errno {
    return switch (e) {
        .reset => .ECONNRESET,
        .refused => .ECONNREFUSED,
        .timed_out => .ETIMEDOUT,
    };
}

fn errnoName(e: Errno) []const u8 {
    return @tagName(e);
}

fn errnoValue(e: Errno) i64 {
    return switch (e) {
        .ECONNREFUSED => 111,
        .ECONNRESET => 104,
        .ETIMEDOUT => 110,
        .EPIPE => 32,
    };
}
