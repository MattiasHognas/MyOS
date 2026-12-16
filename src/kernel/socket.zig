//! Sockets: what a program holds of the network stack (`net/stack.zig`).
//!
//! A socket is behind a file descriptor like a pipe or an eventfd
//! (`open_file.zig`, kind `socket`); the system calls are in `syscall.zig`,
//! which copies to and from the program's memory and calls what is here.
//! A socket of the Unix domain (`AF_UNIX`) is `unix.zig`'s, wrapped here
//! so that a descriptor is on one kind of thing; the calls below hand it
//! over, and its addresses (paths and abstract names) are `syscall.zig`'s
//! to read.
//!
//! For the network: IPv4, TCP (`SOCK_STREAM`) and UDP (`SOCK_DGRAM`). A TCP
//! socket is fresh, then listens (and gives out connections with
//! `accept`) or connects; what it may be asked depends on which. A UDP
//! socket sends and receives datagrams from the start; `connect` only
//! gives it a peer.
//!
//! Waiting: a call that would wait returns `EAGAIN` on a descriptor with
//! `O_NONBLOCK`, and otherwise waits in the stack, where a signal ends
//! the wait (`EINTR`). `poll` and `epoll` learn of changes through the
//! socket's readiness source, which the stack moves whenever anything
//! about the connection or the listener may have changed.
//!
//! Several threads may use one socket. What it is (its state, its
//! connection) changes only forward and is set before the state says so.
//! A thread that makes a fresh socket connect or listen claims it first
//! (`claimed`, by an atomic exchange): another one that tries the same at
//! that moment is told `EALREADY` (`connect`) or `EINVAL` (`listen`), and
//! never makes a second connection or listener for it.

const std = @import("std");
const abi = @import("abi");
const heap = @import("heap.zig");
const readiness = @import("readiness.zig");
const stack = @import("net/stack.zig");
const kunix = @import("unix.zig");
const knetlink = @import("netlink.zig");
const kpacket = @import("packet_socket.zig");
const netgrant = @import("netgrant.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const packet = @import("net/packet.zig");

const E = abi.E;
const Ip = packet.Ip;

/// Where a TCP socket is between being made and being connected or
/// listening.
pub const State = enum(u8) {
    /// Made, perhaps bound; neither listening nor connected.
    fresh,
    /// A thread is making it connect or listen, and nobody else may: for
    /// the moment it takes, then `connecting` or `listening`, or `fresh`
    /// again if that failed.
    claimed,
    listening,
    /// A connection is being made (`connect` without waiting, or one a
    /// signal interrupted).
    connecting,
    connected,
};

/// A socket behind a descriptor: of the stack (UDP, TCP, ICMP), or a
/// Unix-domain or netlink one (`unix`, `netlink`).
pub const Socket = struct {
    /// What `poll` and `epoll` wait on; it outlives the socket while
    /// someone still waits (`readiness.Source.retire`).
    source: readiness.Source = .{},
    /// Its edges, for edge-triggered `epoll`: for reading (data or a
    /// connection came, the end, an error) and for writing (room came,
    /// the end, an error); counted from what the stack says (`edges`).
    in_version: std.atomic.Value(u64) = .init(0),
    out_version: std.atomic.Value(u64) = .init(0),
    /// What the stack said last, under the connection's lock (`tcpChanged`).
    edges: stack.TcpEdges = .{},
    /// For a listener: `stack.Listener.arrived` when it was told last.
    accepts: u64 = 0,
    state: std.atomic.Value(State) = .init(.fresh),
    /// The address and port `bind` gave (0: none yet, or any).
    addr: Ip = 0,
    port: u16 = 0,
    bound: bool = false,
    conn: ?*stack.Conn = null,
    listener: ?*stack.Listener = null,
    /// For a datagram socket: its endpoint in the stack.
    udp: ?*stack.Udp = null,
    /// That endpoint is for ICMP echo, not UDP (`createEcho`).
    echo: bool = false,
    /// That endpoint is a raw socket's (`createRaw`), of the protocol
    /// `raw_proto`, and the address `connect` gave it (0: none).
    raw: bool = false,
    raw_proto: u8 = 0,
    raw_peer: Ip = 0,
    /// `IP_HDRINCL`: a raw socket's program writes the IP header (on
    /// from the start for protocol 255).
    hdrincl: bool = false,
    /// For a socket of the Unix domain: the socket itself (`unix.zig`).
    unix: ?*kunix.Unix = null,
    /// For a netlink socket: the socket itself (`netlink.zig`).
    netlink: ?*knetlink.Netlink = null,
    /// For a packet socket: the socket itself (`packet_socket.zig`).
    packet: ?*kpacket.Packet = null,
    /// What may still be done with it (where it may connect, send and
    /// bind), if it carries that itself (`narrowGrant`); null: what the
    /// process doing it may (`netgrant.zig`). Replaced only by a narrower
    /// one that keeps it, so read without a lock.
    grant: ?*netgrant.Grant = null,
    /// Why the last `connect` failed, for `SO_ERROR` to report once.
    pending_error: std.atomic.Value(u16) = .init(0),
    /// The last `connect` failed: shut down both ways, as Linux leaves it.
    connect_failed: std.atomic.Value(bool) = .init(false),
    /// The address and port the last `connect` chose for this end, kept
    /// when it failed: what `getsockname` goes on saying, as on Linux
    /// (there the socket keeps them until it is connected anew). A
    /// `connect` that is refused may be over before it returns (a reset
    /// from the next machine comes back in no time), and a program that
    /// asks for its own address right after was told 0.0.0.0, now and
    /// then (`/test/netlink` saw it).
    failed_addr: Ip = 0,
    failed_port: u16 = 0,
    /// The connection ended by a reset or a timeout, and a call has said
    /// so (`recv`, `send`, `SO_ERROR`): `POLLERR` no more, reads find the
    /// end and writes `EPIPE` (Linux clears `sk_err` so).
    error_told: std.atomic.Value(bool) = .init(false),
    /// `shutdown(SHUT_RD)`: reads find the end; `SHUT_WR`: nothing more
    /// to send.
    shut_read: bool = false,
    shut_write: bool = false,
    /// Options that are kept and told back.
    keepalive: bool = false,
    /// `TCP_KEEPIDLE`, `TCP_KEEPINTVL` (seconds) and `TCP_KEEPCNT`:
    /// Linux's defaults. Given to its connection with `keepalive`.
    keep_idle_s: u16 = 7200,
    keep_interval_s: u16 = 75,
    keep_count: u8 = 9,
    nodelay: bool = false,
    /// `SO_RCVTIMEO` and `SO_SNDTIMEO`: how long a call that waits to
    /// receive (or to accept), or to send, waits at the most, in
    /// milliseconds; 0: for ever. Kept here and applied by the system
    /// calls, for every kind of socket.
    recv_timeout_ms: u32 = 0,
    send_timeout_ms: u32 = 0,
    reuse_addr: bool = false,
    reuse_port: bool = false,
    /// `SO_LINGER`: on, and the time in seconds as it was set (read back
    /// as it was; a negative one is taken as Linux takes it, unsigned:
    /// as good as for ever). For every kind of socket; it does something
    /// for TCP only: with no time, the last close resets the connection;
    /// with a time, it waits for what was sent to be acknowledged
    /// (`lingerBeforeClose`).
    linger_on: bool = false,
    linger_s: i32 = 0,
    /// `IP_PKTINFO`: each datagram received says where it came to (a
    /// control message of `recvmsg`).
    pktinfo: bool = false,
    /// The last close waited (`lingerBeforeClose`): the connection is let
    /// go of as one already closed.
    lingered: bool = false,
};

/// A stream socket (TCP).
pub fn create() error{OutOfMemory}!*Socket {
    const s = try heap.allocator.create(Socket);
    s.* = .{};
    return s;
}

/// A datagram socket (UDP).
pub fn createDatagram() error{ OutOfMemory, TooMany }!*Socket {
    const s = try create();
    s.udp = stack.udpOpen() catch |e| {
        heap.allocator.destroy(s);
        return if (e == error.OutOfMemory) error.OutOfMemory else error.TooMany;
    };
    stack.udpNotify(s.udp.?, datagramChanged, @intFromPtr(s));
    return s;
}

/// A socket for ICMP echo (`socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)`):
/// what `ping` uses on Linux without any privilege. A datagram sent is
/// an echo request (the program writes the ICMP header; the kernel puts
/// in the identifier, which is the socket's, and the checksum), and what
/// is received are the replies to this socket's requests.
pub fn createEcho() error{ OutOfMemory, TooMany }!*Socket {
    const s = try create();
    s.udp = stack.echoOpen() catch |e| {
        heap.allocator.destroy(s);
        return if (e == error.OutOfMemory) error.OutOfMemory else error.TooMany;
    };
    s.echo = true;
    stack.udpNotify(s.udp.?, datagramChanged, @intFromPtr(s));
    return s;
}

/// A raw IPv4 socket of protocol `proto` (`socket(AF_INET, SOCK_RAW,
/// proto)`), as Linux has it, for 255 (`IPPROTO_RAW`) and ICMP: what it
/// sends is the payload of a datagram of its protocol, or with
/// `IP_HDRINCL` (on from the start for 255) the whole datagram, its
/// header the program's; an ICMP one is given every ICMP datagram that
/// comes, header first, one of 255 none. A DHCP client such as `udhcpc`
/// opens one of 255 only to ask for an interface's index and address by
/// `ioctl`; a `ping` run as user 0, one of ICMP.
pub fn createRaw(proto: u8) error{ OutOfMemory, TooMany }!*Socket {
    const s = try create();
    s.udp = stack.rawOpen(proto) catch |e| {
        heap.allocator.destroy(s);
        return if (e == error.OutOfMemory) error.OutOfMemory else error.TooMany;
    };
    s.raw = true;
    s.raw_proto = proto;
    s.hdrincl = proto == 255;
    stack.udpNotify(s.udp.?, datagramChanged, @intFromPtr(s));
    return s;
}

/// Whether `s` is a UDP socket.
pub fn isDatagram(s: *const Socket) bool {
    return s.udp != null;
}

/// A socket of the Unix domain around `u` (which it owns from here on).
pub fn wrapUnix(u: *kunix.Unix) error{OutOfMemory}!*Socket {
    const s = create() catch {
        kunix.destroy(u);
        return error.OutOfMemory;
    };
    s.unix = u;
    return s;
}

/// A netlink socket around `n` (which it owns from here on).
pub fn wrapNetlink(n: *knetlink.Netlink) error{OutOfMemory}!*Socket {
    const s = create() catch {
        knetlink.destroy(n);
        return error.OutOfMemory;
    };
    s.netlink = n;
    return s;
}

/// A packet socket around `p` (which it owns from here on).
pub fn wrapPacket(p: *kpacket.Packet) error{OutOfMemory}!*Socket {
    const s = create() catch {
        kpacket.destroy(p);
        return error.OutOfMemory;
    };
    s.packet = p;
    return s;
}

/// What `poll` and `epoll` wait on for `s`, and its edges so far.
pub fn sourceOf(s: *Socket) *readiness.Source {
    if (s.netlink) |n| return &n.source;
    if (s.packet) |p| return &p.source;
    return if (s.unix) |u| &u.source else &s.source;
}

/// Its edges so far, for reading and for writing (edge-triggered `epoll`).
pub fn versionOf(s: *Socket) struct { in: u64, out: u64 } {
    if (s.unix) |u| return .{ .in = u.in_version.load(.monotonic), .out = u.out_version.load(.monotonic) };
    if (s.netlink) |n| return .{ .in = n.in_version.load(.monotonic), .out = n.out_version.load(.monotonic) };
    if (s.packet) |p| return .{ .in = p.in_version.load(.monotonic), .out = p.out_version.load(.monotonic) };
    return .{ .in = s.in_version.load(.monotonic), .out = s.out_version.load(.monotonic) };
}

fn unixErrno(e: kunix.Error) E {
    return switch (e) {
        error.Invalid => .INVAL,
        error.Refused => .CONNREFUSED,
        error.Again => .AGAIN,
        error.Interrupted => .INTR,
        error.NotConnected => .NOTCONN,
        error.IsConnected => .ISCONN,
        error.Broken => .PIPE,
        error.TooLong => .MSGSIZE,
        error.Reset => .CONNRESET,
        error.OutOfMemory => .NOMEM,
    };
}

/// The error number a Unix-domain socket's error is told as.
pub fn unixError(e: kunix.Error) E {
    return unixErrno(e);
}

fn udpErrno(e: stack.UdpError) E {
    return switch (e) {
        error.PortTaken => .ADDRINUSE,
        error.NoPorts, error.OutOfMemory => .NOMEM,
        error.NoDevice, error.NoRoute => .NETUNREACH,
        error.TooLong => .MSGSIZE,
        error.Refused => .CONNREFUSED,
        error.BadSource, error.BadHeader => .INVAL,
    };
}

/// The last descriptor on it is closed: its connection is closed in
/// order (the stack sees it through), its listener ends.
pub fn destroy(s: *Socket) void {
    // (Also: no more calls to `changed`.)
    if (s.conn) |cn| stack.tcpRelease(cn, if (s.lingered) .lingered else if (s.linger_on and s.linger_s == 0) .reset else .orderly);
    if (s.listener) |l| stack.tcpUnlisten(l);
    if (s.udp) |u| stack.udpClose(u);
    s.udp = null;
    if (s.unix) |u| kunix.destroy(u);
    if (s.netlink) |n| knetlink.destroy(n);
    s.netlink = null;
    if (s.packet) |p| kpacket.destroy(p);
    s.packet = null;
    s.unix = null;
    s.conn = null;
    s.listener = null;
    s.source.retire(free);
}

/// `close` of the last descriptor of `s`, from the program (not its end:
/// as on Linux, a process that ends never lingers), before it is let go
/// of: with `SO_LINGER` on and a time, a TCP connection's side is closed
/// now and the call waits for the peer to acknowledge it, for that time
/// at the most (`stack.tcpLinger`). Also on a descriptor that does not
/// wait: Linux's `inet_release` does not look at `O_NONBLOCK`.
pub fn lingerBeforeClose(s: *Socket) void {
    if (!s.linger_on or s.linger_s == 0) return;
    if (s.unix != null or s.udp != null or s.netlink != null or s.packet != null) return;
    settle(s);
    if (s.state.load(.acquire) != .connected) return;
    const cn = s.conn orelse return;
    const seconds: u64 = @as(u32, @bitCast(s.linger_s));
    s.lingered = stack.tcpLinger(cn, seconds * 1000);
}

fn free(source: *readiness.Source) void {
    const s: *Socket = @fieldParentPtr("source", source);
    if (s.grant) |g| netgrant.release(g, heap.allocator);
    heap.allocator.destroy(s);
}

var grant_lock: SpinLock = .{};

/// Narrow what may be done with `s` to `rules` (`myos_socket_net`): from
/// what may be done with it now, which is its own grant if it carries
/// one, else `process_grant` (the caller's, held once for this call by
/// the caller; null: all of the network). From then on the socket's
/// grant decides, whoever holds the socket. `error.Wider` if the rules
/// allow anything that may not be done now, `error.Invalid` for what is
/// no rule.
pub fn narrowGrant(s: *Socket, rules: []const netgrant.Rule, process_grant: ?*netgrant.Grant) (netgrant.Error || error{OutOfMemory})!void {
    const new = try heap.allocator.create(netgrant.Grant);
    errdefer heap.allocator.destroy(new);
    const held = grant_lock.acquire();
    defer grant_lock.release(held);
    const old = s.grant orelse process_grant;
    new.* = try netgrant.narrow(old, rules);
    // The old one stays, kept by the new: a call looking at it now is
    // safe. The socket's hold on its old grant becomes the new one's;
    // the process's grant gets a hold of its own.
    new.parent = old;
    if (s.grant == null) {
        if (process_grant) |g| _ = g.refs.fetchAdd(1, .monotonic);
    }
    @atomicStore(?*netgrant.Grant, &s.grant, new, .release);
}

/// Whether `action` (`netgrant.CONNECT` or `BIND`) to `addr`:`port` may
/// be done with `s` by what it carries itself; null if it carries
/// nothing, and the process doing it is asked.
pub fn grantAllows(s: *Socket, action: u32, addr: u32, port: u16) ?bool {
    const g = @atomicLoad(?*netgrant.Grant, &s.grant, .acquire) orelse return null;
    return netgrant.allows(g, action, addr, port);
}

/// Something about the socket changed that is an edge both ways (our own
/// `shutdown`): tell who polls it.
fn changed(s: *Socket) void {
    _ = s.in_version.fetchAdd(1, .monotonic);
    _ = s.out_version.fetchAdd(1, .monotonic);
    s.source.changed();
}

/// The stack says something about the socket's connection may have
/// changed (with the connection's lock held; it says so for every
/// segment and every call). Who polls it is told; which edges it was,
/// if any, is found from what the stack says now against what it said
/// last (Linux wakes for data that came, for room after a send ran out
/// of it, and for the connection's state): new data or the state for
/// reading, more room or the state for writing. An acknowledgment that
/// changes nothing is no edge, nor is our own read.
fn tcpChanged(ctx: usize) void {
    const s: *Socket = @ptrFromInt(ctx);
    if (@atomicLoad(?*stack.Conn, &s.conn, .acquire)) |cn| {
        const now = stack.tcpEdgesLocked(cn);
        const was = s.edges;
        s.edges = now;
        const state = now.state != was.state;
        const in = state or now.received != was.received;
        const out = state or (now.writable and (!was.writable or now.room > was.room));
        if (in) _ = s.in_version.fetchAdd(1, .monotonic);
        if (out) _ = s.out_version.fetchAdd(1, .monotonic);
        // Nothing has come to be ready that was not (what is ready comes
        // with an edge; what stops being ready needs nobody woken): who
        // polls it is not told. (Each read and write tells this callback;
        // waking the pollers each time woke the ASP.NET Core server's
        // epoll thread for nothing several times a request: about 1 us a
        // request with one connection.)
        if (in or out) s.source.changed();
    } else changed(s); // (being taken apart: both, to be safe)
}

/// The same for a listener (told for every segment of a connection that
/// has come to it and was not accepted yet): only a connection that has
/// come to be there to accept is a change, and it is one edge, as Linux
/// wakes a listener's waiters once for each. So that of the instances
/// watching it with `EPOLLEXCLUSIVE` one is woken for each, not one for
/// each of its segments.
fn listenerChanged(ctx: usize) void {
    const s: *Socket = @ptrFromInt(ctx);
    const l = s.listener orelse return;
    const n = stack.tcpArrivedLocked(l);
    if (n == s.accepts) return;
    s.accepts = n;
    _ = s.in_version.fetchAdd(1, .monotonic);
    s.source.changed();
}

/// The same for a datagram socket: a datagram came, or an error (both
/// edges: an error is reported whatever is asked for).
fn datagramChanged(ctx: usize) void {
    changed(@ptrFromInt(ctx));
}

fn errno(e: stack.TcpError) E {
    return switch (e) {
        error.NoDevice, error.NoRoute => .NETUNREACH,
        error.OutOfMemory, error.TooMany => .NOMEM,
        error.PortTaken => .ADDRINUSE,
        error.NoPorts => .ADDRNOTAVAIL,
        error.Refused => .CONNREFUSED,
        error.Reset => .CONNRESET,
        error.TimedOut => .TIMEDOUT,
        error.NotConnected => .NOTCONN,
        error.Interrupted => .INTR,
        error.WouldBlock => .AGAIN,
    };
}

/// Whether `addr` is one a socket here may be bound to: any, the
/// loopback addresses, or the machine's own.
fn ours(addr: Ip) bool {
    return addr == 0 or stack.isOurs(addr);
}

/// `bind`: the address and port it will listen on or connect from.
pub fn bind(s: *Socket, addr: Ip, port: u16) ?E {
    if (s.state.load(.acquire) != .fresh or s.bound) return .INVAL;
    if (!ours(addr)) return .ADDRNOTAVAIL;
    // A raw socket: the address only (Linux's `raw_bind`).
    if (s.raw) {
        s.addr = addr;
        s.bound = true;
        return null;
    }
    if (s.udp) |u| {
        if (stack.udpNames(u).port != 0) return .INVAL; // sending gave it one already
        stack.udpBindSocket(u, addr, port) catch |e| return udpErrno(e);
        s.bound = true;
        return null;
    }
    // (With `SO_REUSEPORT`, a port others listen on with it too.)
    if (port != 0 and !stack.tcpMayListen(port, addr, s.reuse_port)) return .ADDRINUSE;
    s.addr = addr;
    s.port = port;
    s.bound = true;
    return null;
}

/// `listen`: connections that come to its port wait to be accepted.
pub fn listen(s: *Socket, backlog: u64) ?E {
    if (s.unix) |u| {
        if (u.kind != .stream) return .OPNOTSUPP;
        kunix.listen(u) catch |e| return unixErrno(e);
        return null;
    }
    if (s.udp != null) return .OPNOTSUPP;
    const wanted: usize = @intCast(@min(backlog, std.math.maxInt(u32)));
    switch (s.state.load(.acquire)) {
        // Listening already: the queue's length may be asked for anew.
        .listening => {
            stack.tcpBacklog(s.listener.?, wanted);
            return null;
        },
        .fresh => if (s.state.cmpxchgStrong(.fresh, .claimed, .acq_rel, .acquire) != null) return .INVAL,
        else => return .INVAL,
    }
    // Not bound, or to port 0: a port is chosen, as Linux does.
    var tries: usize = 0;
    const l = while (true) : (tries += 1) {
        const port = if (s.port != 0) s.port else stack.tcpFreePort();
        if (stack.tcpListenShared(port, s.addr, s.reuse_port)) |l| {
            s.port = port;
            break l;
        } else |e| {
            if (e == error.PortTaken and s.port == 0 and tries < 8) continue;
            s.state.store(.fresh, .release);
            return errno(e);
        }
    };
    stack.tcpBacklog(l, wanted);
    s.listener = l;
    s.state.store(.listening, .release);
    stack.tcpListenerNotify(l, listenerChanged, @intFromPtr(s));
    return null;
}

/// What `accept` gives: a socket, or an error number.
pub const Accepted = union(enum) { socket: *Socket, err: E };

/// `accept`: the next connection that came, as a socket of its own.
pub fn accept(s: *Socket, nonblock: bool) Accepted {
    if (s.unix) |u| {
        if (u.kind != .stream) return .{ .err = .OPNOTSUPP };
        const end = kunix.accept(u, nonblock) catch |e| return .{ .err = unixErrno(e) };
        return .{ .socket = wrapUnix(end) catch return .{ .err = .NOMEM } };
    }
    if (s.udp != null) return .{ .err = .OPNOTSUPP };
    if (s.state.load(.acquire) != .listening) return .{ .err = .INVAL };
    const new = create() catch return .{ .err = .NOMEM };
    const cn = stack.tcpAccept(s.listener.?, if (nonblock) 0 else stack.FOREVER) catch |e| {
        heap.allocator.destroy(new);
        return .{ .err = errno(e) };
    };
    new.conn = cn;
    // As on Linux, it has its listener's `TCP_NODELAY`.
    new.nodelay = s.nodelay;
    // (A connection has its listener's keepalive settings, as on Linux.)
    new.keepalive = s.keepalive;
    new.keep_idle_s = s.keep_idle_s;
    new.keep_interval_s = s.keep_interval_s;
    new.keep_count = s.keep_count;
    giveKeepalive(new, cn);
    new.recv_timeout_ms = s.recv_timeout_ms; // as Linux: a connection has its listener's
    new.send_timeout_ms = s.send_timeout_ms;
    new.linger_on = s.linger_on; // (Linux's clone of the listener has it too)
    new.linger_s = s.linger_s;
    if (new.nodelay) stack.tcpNodelay(cn, true);
    const ends = stack.tcpEnds(cn);
    new.addr = ends.local.addr;
    new.port = ends.local.port;
    new.bound = true;
    new.state.store(.connected, .release);
    stack.tcpNotify(cn, tcpChanged, @intFromPtr(new));
    return .{ .socket = new };
}

/// A connection that was being made is made, or has failed: the socket
/// says so from here on.
fn settle(s: *Socket) void {
    if (s.state.load(.acquire) != .connecting) return;
    const cn = s.conn orelse return;
    const st = stack.tcpStatus(cn);
    if (st.opening) return;
    if (st.failed) |why| {
        // Failed: the socket is as it was before `connect`, with the
        // reason kept for `SO_ERROR`, and its end's name for
        // `getsockname` (written before the state says so).
        const ends = stack.tcpEnds(cn);
        s.failed_addr = ends.local.addr;
        s.failed_port = ends.local.port;
        if (s.state.cmpxchgStrong(.connecting, .fresh, .acq_rel, .acquire) != null) return;
        s.connect_failed.store(true, .release);
        s.pending_error.store(@backingInt(errno(why)), .release);
        s.conn = null;
        stack.tcpClose(cn);
    } else {
        _ = s.state.cmpxchgStrong(.connecting, .connected, .acq_rel, .acquire);
    }
}

/// `connect`: open a connection to `addr`:`port`. On a descriptor that
/// does not wait it is started (`EINPROGRESS`), and `poll` says when it
/// is done. One that waits waits `timeout_ms` at the most (0: for ever;
/// `SO_SNDTIMEO`); then, as on Linux, the connection goes on being made
/// and the answer is `EINPROGRESS`, as if it had not waited.
pub fn connect(s: *Socket, addr: Ip, port: u16, nonblock: bool, timeout_ms: u32) ?E {
    // A raw socket: where what it sends without an address goes.
    if (s.raw) {
        s.raw_peer = addr;
        return null;
    }
    // A datagram socket: nothing is sent; it has a peer from now on.
    if (s.udp) |u| {
        stack.udpConnect(u, if (addr == 0 and port != 0) packet.ip(127, 0, 0, 1) else addr, port) catch |e| return udpErrno(e);
        return null;
    }
    settle(s);
    switch (s.state.load(.acquire)) {
        .fresh => {},
        .listening => return .INVAL,
        .claimed, .connecting => return .ALREADY,
        .connected => return .ISCONN,
    }
    if (port == 0) return .ADDRNOTAVAIL;
    // Ours to make connect, or another thread's that is doing it now.
    if (s.state.cmpxchgStrong(.fresh, .claimed, .acq_rel, .acquire)) |now| {
        return if (now == .listening) .INVAL else if (now == .connected) .ISCONN else .ALREADY;
    }
    // "Any address" as a destination is this machine, as on Linux.
    const dst = if (addr == 0) packet.ip(127, 0, 0, 1) else addr;
    const cn = stack.tcpOpen(dst, port, s.port) catch |e| {
        s.state.store(.fresh, .release);
        return errno(e);
    };
    s.conn = cn;
    if (s.nodelay) stack.tcpNodelay(cn, true);
    giveKeepalive(s, cn);
    s.pending_error.store(0, .release);
    s.connect_failed.store(false, .release);
    s.state.store(.connecting, .release);
    stack.tcpNotify(cn, tcpChanged, @intFromPtr(s));
    if (nonblock) {
        settle(s); // to ourselves it may be done already
        return if (s.state.load(.acquire) == .connected) null else .INPROGRESS;
    }
    stack.tcpAwaitOpen(cn, if (timeout_ms == 0) stack.FOREVER else timeout_ms) catch |e| {
        // A signal: the connection goes on being made (`EINTR`, then
        // `EALREADY`, as on Linux); so does one whose time is up (not
        // the connection's own timeout: it is still opening). Anything
        // else: it is not to be.
        if (e == error.Interrupted) return .INTR;
        if (e == error.TimedOut and timeout_ms != 0 and stack.tcpStatus(cn).opening) return .INPROGRESS;
        settle(s);
        _ = s.pending_error.swap(0, .acq_rel); // told here, not by `SO_ERROR` too
        return errno(e);
    };
    settle(s);
    return null;
}

/// What a send or receive gives: bytes, or an error number.
pub const Bytes = union(enum) { n: usize, err: E };

/// `send`: queue `data`. All of it, waiting for room, or with `nonblock`
/// what fits now (`EAGAIN` if nothing does). `EPIPE` once our side is
/// closed or the connection gone (the caller raises `SIGPIPE`).
pub fn send(s: *Socket, data: []const u8, nonblock: bool) Bytes {
    if (s.unix) |u| {
        const n = (if (u.kind == .stream) kunix.send(u, data, nonblock) else kunix.sendTo(u, null, data, nonblock)) catch |e| return .{ .err = unixErrno(e) };
        return .{ .n = n };
    }
    if (s.udp != null) return sendTo(s, data, null, 0);
    settle(s);
    if (s.state.load(.acquire) != .connected) return .{ .err = if (s.state.load(.acquire) == .connecting) .AGAIN else .NOTCONN };
    const cn = s.conn.?;
    var done: usize = 0;
    while (done < data.len) {
        const n = stack.tcpSend(cn, data[done..]) catch |e| {
            if (done != 0) break;
            if (e == error.NotConnected) return .{ .err = .PIPE };
            return .{ .err = tellFailure(s, e) orelse .PIPE };
        };
        done += n;
        if (done == data.len) break;
        if (nonblock) {
            if (done == 0) return .{ .err = .AGAIN };
            break;
        }
        stack.tcpAwait(cn, .room) catch |e| {
            if (done != 0) break;
            return .{ .err = errno(e) };
        };
    }
    return .{ .n = done };
}

/// `recv`: what has come, up to `buf.len`; waits for something unless
/// `nonblock`. With `peek` it is left there for the next read. 0: the peer has closed and everything was read.
pub fn recv(s: *Socket, buf: []u8, nonblock: bool, peek: bool) Bytes {
    if (s.unix) |u| {
        const n = (if (u.kind == .stream) kunix.recv(u, buf, nonblock, peek) else kunix.recvFrom(u, buf, null, nonblock, peek, null)) catch |e| return .{ .err = unixErrno(e) };
        return .{ .n = n };
    }
    if (s.udp != null) return recvFrom(s, buf, nonblock, peek, null, null);
    settle(s);
    switch (s.state.load(.acquire)) {
        .connected => {},
        .connecting => return .{ .err = .AGAIN },
        else => return .{ .err = .NOTCONN },
    }
    const cn = s.conn.?;
    while (true) {
        if (s.shut_read) return .{ .n = 0 };
        var closed = false;
        const n = stack.tcpRecvOrPeek(cn, buf, &closed, peek) catch |e| {
            return if (tellFailure(s, e)) |x| .{ .err = x } else .{ .n = 0 };
        };
        if (n != 0 or closed or buf.len == 0) return .{ .n = n };
        if (nonblock) return .{ .err = .AGAIN };
        stack.tcpAwait(cn, .data) catch |e| return .{ .err = errno(e) };
    }
}

/// The error `e` of a call on a connected socket: the connection's
/// failure (a reset, a timeout) is told once, by whichever call comes
/// first (`error_told`); null after that, where a read finds the end and
/// a write `EPIPE`, as on Linux. Other errors are told every time.
fn tellFailure(s: *Socket, e: stack.TcpError) ?E {
    switch (e) {
        error.Reset, error.TimedOut, error.Refused => {},
        else => return errno(e),
    }
    if (s.error_told.swap(true, .acq_rel)) return null;
    return errno(e);
}

/// `sendto` on a datagram socket: `data` as one datagram to `to`, or to
/// the socket's peer, from the address `src` (0: the one the route gives;
/// else one of ours, `IP_PKTINFO`). Never waits: there is nothing to wait
/// for.
pub fn sendTo(s: *Socket, data: []const u8, to: ?Name, src: Ip) Bytes {
    const u = s.udp orelse return .{ .err = .OPNOTSUPP };
    if (s.shut_write) return .{ .err = .PIPE }; // as on Linux
    if (s.raw) {
        const where = if (to) |t| t.addr else if (s.raw_peer != 0) s.raw_peer else return .{ .err = .DESTADDRREQ };
        stack.rawSend(if (where == 0) packet.ip(127, 0, 0, 1) else where, data, s.hdrincl, s.raw_proto) catch |e| return .{ .err = udpErrno(e) };
        return .{ .n = data.len };
    }
    const names = stack.udpNames(u);
    if (s.echo) {
        // An echo request: the header the program wrote says which kind
        // of message and which sequence number; the rest is its data.
        const where = to orelse return .{ .err = .DESTADDRREQ };
        if (data.len < 8) return .{ .err = .INVAL };
        if (data[0] != 8 or data[1] != 0) return .{ .err = .INVAL }; // an echo request and nothing else
        const seq = std.mem.readInt(u16, data[6..8], .big);
        stack.echoSend(u, if (where.addr == 0) packet.ip(127, 0, 0, 1) else where.addr, seq, data[8..]) catch |e| return .{ .err = udpErrno(e) };
        return .{ .n = data.len };
    }
    const dst: Name = to orelse if (names.peer_port != 0) Name{ .addr = names.peer_addr, .port = names.peer_port } else return .{ .err = .DESTADDRREQ };
    if (dst.port == 0) return .{ .err = .INVAL };
    stack.udpSendVia(u, src, if (dst.addr == 0) packet.ip(127, 0, 0, 1) else dst.addr, dst.port, data) catch |e| return .{ .err = udpErrno(e) };
    return .{ .n = data.len };
}

/// What else a datagram taken says (`recvFrom`): how long it was
/// (`MSG_TRUNC`), and the address it was sent to (`IP_PKTINFO`).
pub const Arrival = struct { full_len: usize = 0, dst: Ip = 0 };

/// `recvfrom` on a datagram socket: the next datagram, as much of it as
/// `buf` holds, who sent it (`from`) and the rest of what is known of it
/// (`arrival`), if asked for.
pub fn recvFrom(s: *Socket, buf: []u8, nonblock: bool, peek: bool, from: ?*Name, arrival: ?*Arrival) Bytes {
    const u = s.udp orelse return .{ .err = .OPNOTSUPP };
    while (true) {
        if (stack.udpRecv(u, buf, peek) catch |e| return .{ .err = udpErrno(e) }) |d| {
            if (from) |f| f.* = .{ .addr = d.addr, .port = d.port };
            if (arrival) |a| a.* = .{ .full_len = d.full_len, .dst = d.dst };
            return .{ .n = d.len };
        }
        if (s.shut_read) return .{ .n = 0 };
        if (nonblock) return .{ .err = .AGAIN };
        stack.udpAwait(u) catch |e| return .{ .err = errno(e) };
    }
}

/// `shutdown`: no more to send (`SHUT_WR`: a FIN follows what is
/// queued), no more to read (`SHUT_RD`), or both. A datagram socket
/// with no peer says `ENOTCONN` and is shut down all the same, as on
/// Linux (where it is how another thread waiting on it is woken).
pub fn shutdown(s: *Socket, how: u64) ?E {
    if (how > abi.SHUT.RDWR) return .INVAL;
    if (s.unix) |u| {
        kunix.shutdown(u, how != abi.SHUT.WR, how != abi.SHUT.RD) catch |e| return unixErrno(e);
        return null;
    }
    if (s.udp) |u| {
        if (how != abi.SHUT.WR) s.shut_read = true;
        if (how != abi.SHUT.RD) s.shut_write = true;
        changed(s);
        return if (stack.udpNames(u).peer_port == 0) .NOTCONN else null;
    }
    settle(s);
    if (s.state.load(.acquire) != .connected) return .NOTCONN;
    if (how != abi.SHUT.WR) s.shut_read = true;
    if (how != abi.SHUT.RD) {
        s.shut_write = true;
        stack.tcpShutdown(s.conn.?);
    }
    changed(s);
    return null;
}

/// An IPv4 address and port.
pub const Name = struct { addr: Ip, port: u16 };

/// The socket's own address (`getsockname`).
pub fn localName(s: *Socket) Name {
    // A raw socket's "port" is its protocol, as Linux tells it.
    if (s.raw) return .{ .addr = s.addr, .port = s.raw_proto };
    if (s.udp) |u| {
        const names = stack.udpNames(u);
        return .{ .addr = names.addr, .port = names.port };
    }
    if (s.state.load(.acquire) == .connected or s.state.load(.acquire) == .connecting) {
        if (s.conn) |cn| {
            const ends = stack.tcpEnds(cn);
            return .{ .addr = ends.local.addr, .port = ends.local.port };
        }
    }
    // After a `connect` that failed: what it chose, where `bind` chose
    // nothing.
    if (s.connect_failed.load(.acquire)) {
        return .{ .addr = if (s.addr != 0) s.addr else s.failed_addr, .port = if (s.port != 0) s.port else s.failed_port };
    }
    return .{ .addr = s.addr, .port = s.port };
}

/// The peer's address (`getpeername`); null if it is not connected.
pub fn peerName(s: *Socket) ?Name {
    if (s.udp) |u| {
        const names = stack.udpNames(u);
        return if (names.peer_port != 0) .{ .addr = names.peer_addr, .port = names.peer_port } else null;
    }
    settle(s);
    if (s.state.load(.acquire) != .connected) return null;
    const ends = stack.tcpEnds(s.conn.?);
    return .{ .addr = ends.remote.addr, .port = ends.remote.port };
}

/// The error a failed `connect` left (`SO_ERROR`), or the connection's
/// failure (a reset, a timeout; Unix: the peer closed with bytes unread):
/// told once.
pub fn takeError(s: *Socket) u16 {
    if (s.netlink != null or s.packet != null) return 0;
    if (s.unix) |u| return if (kunix.takeError(u)) @backingInt(E.CONNRESET) else 0;
    if (s.udp) |u| return if (stack.udpPendingError(u, true)) @backingInt(E.CONNREFUSED) else 0;
    settle(s);
    if (s.state.load(.acquire) == .connected) {
        if (stack.tcpStatus(s.conn.?).failed) |why| {
            return if (tellFailure(s, why)) |e| @backingInt(e) else 0;
        }
    }
    return s.pending_error.swap(0, .acq_rel);
}

/// `SO_KEEPALIVE`: kept for a socket not yet connected, applied to its
/// connection when it has one.
pub fn setKeepalive(s: *Socket, on: bool) void {
    s.keepalive = on;
    if (s.conn) |cn| stack.tcpKeepalive(cn, on);
}

/// The socket's keepalive settings to its connection `cn`: when it gets
/// one (`connect`, `accept`), and when a time is changed.
fn giveKeepalive(s: *const Socket, cn: *stack.Conn) void {
    stack.tcpKeepaliveTimes(cn, @as(u64, s.keep_idle_s) * 1000, @as(u64, s.keep_interval_s) * 1000, s.keep_count);
    if (s.keepalive) stack.tcpKeepalive(cn, true);
}

/// Which of the keep-alive times.
pub const KeepTime = enum { idle, interval, count };

/// `TCP_KEEPIDLE`, `TCP_KEEPINTVL`, `TCP_KEEPCNT`: false for a value
/// Linux does not take either (seconds from 1 to 32767, 1 to 127 probes).
pub fn setKeepTime(s: *Socket, which: KeepTime, value: u32) bool {
    switch (which) {
        .idle, .interval => {
            if (value < 1 or value > 32767) return false;
            if (which == .idle) s.keep_idle_s = @intCast(value) else s.keep_interval_s = @intCast(value);
        },
        .count => {
            if (value < 1 or value > 127) return false;
            s.keep_count = @intCast(value);
        },
    }
    if (s.conn) |cn| giveKeepalive(s, cn);
    return true;
}

/// The keep-alive time `which` (`TCP_KEEPIDLE` and the others).
pub fn keepTime(s: *const Socket, which: KeepTime) u32 {
    return switch (which) {
        .idle => s.keep_idle_s,
        .interval => s.keep_interval_s,
        .count => s.keep_count,
    };
}

/// `TCP_NODELAY`: kept, and given to its connection (now, or when it has one).
pub fn setNodelay(s: *Socket, on: bool) void {
    s.nodelay = on;
    if (s.conn) |cn| stack.tcpNodelay(cn, on);
}

/// `TCP_QUICKACK`, for its connection; without one there is nothing to do.
pub fn setQuickack(s: *Socket, on: bool) void {
    if (s.conn) |cn| stack.tcpQuickack(cn, on);
}

/// What `TCP_QUICKACK` reads back (on, without a connection, as on Linux).
pub fn quickack(s: *Socket) bool {
    return if (s.conn) |cn| stack.tcpQuickackOn(cn) else true;
}

/// What `poll` is to say of it.
pub const Ready = struct {
    in: bool = false,
    out: bool = false,
    /// The peer has closed its side (`POLLRDHUP`).
    rdhup: bool = false,
    hup: bool = false,
    err: bool = false,
};

/// The bytes that can be read from `s` now without waiting (`FIONREAD`):
/// of a stream what has come, of a datagram socket the next datagram's.
pub fn pending(s: *Socket) usize {
    if (s.netlink) |n| return knetlink.pending(n);
    if (s.packet) |p| return kpacket.pending(p);

    if (s.unix) |u| return kunix.readableBytes(u);
    if (s.udp) |u| return stack.udpPending(u);
    settle(s);
    if (s.state.load(.acquire) != .connected) return 0;
    return stack.tcpPending(s.conn.?);
}

/// What `poll` says of `s`, as Linux's `tcp_poll` and `datagram_poll` do:
/// reading shut down (our `SHUT_RD`, the peer's FIN, the connection's
/// end) is readable and `POLLRDHUP`; writing shut down (our `SHUT_WR`,
/// the end) is writable (a write fails at once); both is `POLLHUP`, and
/// so is a TCP socket that is not connected; `POLLERR` while there is an
/// error no call has told yet.
pub fn ready(s: *Socket) Ready {
    if (s.packet) |p| return .{ .in = kpacket.readable(p), .out = true };
    if (s.netlink) |n| {
        const r = knetlink.ready(n);
        return .{ .in = r.in, .out = true, .err = r.err };
    }
    if (s.unix) |u| {
        const r = kunix.ready(u);
        return .{ .in = r.in, .out = r.out, .rdhup = r.rdhup, .hup = r.hup, .err = r.err };
    }
    // A datagram can always be sent; one can be read when one is there.
    if (s.udp) |u| return .{
        .in = stack.udpReadable(u) or s.shut_read,
        .out = true,
        .rdhup = s.shut_read,
        .hup = s.shut_read and s.shut_write,
        .err = stack.udpPendingError(u, false),
    };
    settle(s);
    switch (s.state.load(.acquire)) {
        .listening => return .{ .in = stack.tcpAcceptReady(s.listener.?) },
        // Not connected: writing would fail at once. After a failed
        // `connect` it is shut down both ways too, and has an error to
        // fetch.
        .fresh => {
            const failed = s.connect_failed.load(.acquire);
            return .{ .in = failed, .out = true, .rdhup = failed, .hup = true, .err = s.pending_error.load(.acquire) != 0 };
        },
        .claimed, .connecting => return .{},
        .connected => {
            const st = stack.tcpStatus(s.conn.?);
            const ended = st.closed or st.failed != null;
            const no_more_in = s.shut_read or st.peer_closed or ended;
            const no_more_out = s.shut_write or ended;
            return .{
                .in = st.readable or no_more_in,
                .out = st.writable or no_more_out,
                .rdhup = no_more_in,
                .hup = no_more_in and no_more_out,
                .err = st.failed != null and !s.error_told.load(.acquire),
            };
        },
    }
}
