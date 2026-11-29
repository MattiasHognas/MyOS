//! Sockets: what a program holds of the network stack (`net/stack.zig`).
//!
//! A socket is behind a file descriptor like a pipe or an eventfd
//! (`open_file.zig`, kind `socket`); the system calls are in `syscall.zig`,
//! which copies to and from the program's memory and calls what is here.
//! For now: IPv4 TCP (`AF_INET`, `SOCK_STREAM`). A socket is fresh, then
//! listens (and gives out connections with `accept`) or connects; what it
//! may be asked depends on which.
//!
//! Waiting: a call that would wait returns `EAGAIN` on a descriptor with
//! `O_NONBLOCK`, and otherwise waits in the stack, where a signal ends
//! the wait (`EINTR`). `poll` and `epoll` learn of changes through the
//! socket's readiness source, which the stack moves whenever anything
//! about the connection or the listener may have changed.
//!
//! Several threads may use one socket. What it is (its state, its
//! connection) changes only forward and is set before the state says so;
//! two threads that connect or listen on the same fresh socket at the
//! same moment are not kept apart yet (the second may find it changed
//! under it and fail).

const std = @import("std");
const abi = @import("abi");
const heap = @import("heap.zig");
const readiness = @import("readiness.zig");
const stack = @import("net/stack.zig");
const packet = @import("net/packet.zig");

const E = abi.E;
const Ip = packet.Ip;

pub const State = enum(u8) {
    /// Made, perhaps bound; neither listening nor connected.
    fresh,
    listening,
    /// A connection is being made (`connect` without waiting, or one a
    /// signal interrupted).
    connecting,
    connected,
};

pub const Socket = struct {
    /// What `poll` and `epoll` wait on; it outlives the socket while
    /// someone still waits (`readiness.Source.retire`).
    source: readiness.Source = .{},
    /// Counts the changes, for edge-triggered `epoll`.
    version: std.atomic.Value(u64) = .init(0),
    state: std.atomic.Value(State) = .init(.fresh),
    /// The address and port `bind` gave (0: none yet, or any).
    addr: Ip = 0,
    port: u16 = 0,
    bound: bool = false,
    conn: ?*stack.Conn = null,
    listener: ?*stack.Listener = null,
    /// Why the last `connect` failed, for `SO_ERROR` to report once.
    pending_error: std.atomic.Value(u16) = .init(0),
    /// `shutdown(SHUT_RD)`: reads find the end.
    shut_read: bool = false,
    /// Options that are kept and told back.
    keepalive: bool = false,
    nodelay: bool = false,
    reuse_addr: bool = false,
    reuse_port: bool = false,
};

pub fn create() error{OutOfMemory}!*Socket {
    const s = try heap.allocator.create(Socket);
    s.* = .{};
    return s;
}

/// The last descriptor on it is closed: its connection is closed in
/// order (the stack sees it through), its listener ends.
pub fn destroy(s: *Socket) void {
    if (s.conn) |cn| stack.tcpClose(cn); // also: no more calls to `changed`
    if (s.listener) |l| stack.tcpUnlisten(l);
    s.conn = null;
    s.listener = null;
    s.source.retire(free);
}

fn free(source: *readiness.Source) void {
    const s: *Socket = @fieldParentPtr("source", source);
    heap.allocator.destroy(s);
}

/// The stack says something about the socket's connection or listener
/// may have changed (with its lock held).
fn changed(ctx: usize) void {
    const s: *Socket = @ptrFromInt(ctx);
    _ = s.version.fetchAdd(1, .monotonic);
    s.source.changed();
}

fn errno(e: stack.TcpError) E {
    return switch (e) {
        error.NoDevice, error.NoRoute => .NETUNREACH,
        error.OutOfMemory, error.TooMany => .NOMEM,
        error.PortTaken => .ADDRINUSE,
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
    return addr == 0 or stack.isLoopback(addr) or addr == stack.address;
}

/// `bind`: the address and port it will listen on or connect from.
pub fn bind(s: *Socket, addr: Ip, port: u16) ?E {
    if (s.state.load(.acquire) != .fresh or s.bound) return .INVAL;
    if (!ours(addr)) return .ADDRNOTAVAIL;
    if (port != 0 and stack.tcpListening(port)) return .ADDRINUSE;
    s.addr = addr;
    s.port = port;
    s.bound = true;
    return null;
}

/// `listen`: connections that come to its port wait to be accepted.
pub fn listen(s: *Socket) ?E {
    switch (s.state.load(.acquire)) {
        .listening => return null,
        .fresh => {},
        else => return .INVAL,
    }
    // Not bound, or to port 0: a port is chosen, as Linux does.
    var tries: usize = 0;
    const l = while (true) : (tries += 1) {
        const port = if (s.port != 0) s.port else stack.tcpFreePort();
        if (stack.tcpListen(port, s.addr)) |l| {
            s.port = port;
            break l;
        } else |e| {
            if (e == error.PortTaken and s.port == 0 and tries < 8) continue;
            return errno(e);
        }
    };
    s.listener = l;
    s.state.store(.listening, .release);
    stack.tcpListenerNotify(l, changed, @intFromPtr(s));
    return null;
}

pub const Accepted = union(enum) { socket: *Socket, err: E };

/// `accept`: the next connection that came, as a socket of its own.
pub fn accept(s: *Socket, nonblock: bool) Accepted {
    if (s.state.load(.acquire) != .listening) return .{ .err = .INVAL };
    const new = create() catch return .{ .err = .NOMEM };
    const cn = stack.tcpAccept(s.listener.?, if (nonblock) 0 else stack.FOREVER) catch |e| {
        heap.allocator.destroy(new);
        return .{ .err = errno(e) };
    };
    new.conn = cn;
    const ends = stack.tcpEnds(cn);
    new.addr = ends.local.addr;
    new.port = ends.local.port;
    new.bound = true;
    new.state.store(.connected, .release);
    stack.tcpNotify(cn, changed, @intFromPtr(new));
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
        // reason kept for `SO_ERROR`.
        if (s.state.cmpxchgStrong(.connecting, .fresh, .acq_rel, .acquire) != null) return;
        s.pending_error.store(@intFromEnum(errno(why)), .release);
        s.conn = null;
        stack.tcpClose(cn);
    } else {
        _ = s.state.cmpxchgStrong(.connecting, .connected, .acq_rel, .acquire);
    }
}

/// `connect`: open a connection to `addr`:`port`. On a descriptor that
/// does not wait it is started (`EINPROGRESS`), and `poll` says when it
/// is done.
pub fn connect(s: *Socket, addr: Ip, port: u16, nonblock: bool) ?E {
    settle(s);
    switch (s.state.load(.acquire)) {
        .fresh => {},
        .listening => return .INVAL,
        .connecting => return .ALREADY,
        .connected => return .ISCONN,
    }
    if (port == 0) return .ADDRNOTAVAIL;
    // "Any address" as a destination is this machine, as on Linux.
    const dst = if (addr == 0) packet.ip(127, 0, 0, 1) else addr;
    const cn = stack.tcpOpen(dst, port, s.port) catch |e| return errno(e);
    s.conn = cn;
    s.pending_error.store(0, .release);
    s.state.store(.connecting, .release);
    stack.tcpNotify(cn, changed, @intFromPtr(s));
    if (nonblock) {
        settle(s); // to ourselves it may be done already
        return if (s.state.load(.acquire) == .connected) null else .INPROGRESS;
    }
    stack.tcpAwaitOpen(cn, stack.FOREVER) catch |e| {
        // A signal: the connection goes on being made (`EINTR`, then
        // `EALREADY`, as on Linux). Anything else: it is not to be.
        if (e == error.Interrupted) return .INTR;
        settle(s);
        _ = s.pending_error.swap(0, .acq_rel); // told here, not by `SO_ERROR` too
        return errno(e);
    };
    settle(s);
    return null;
}

pub const Bytes = union(enum) { n: usize, err: E };

/// `send`: queue `data`. All of it, waiting for room, or with `nonblock`
/// what fits now (`EAGAIN` if nothing does). `EPIPE` once our side is
/// closed or the connection gone (the caller raises `SIGPIPE`).
pub fn send(s: *Socket, data: []const u8, nonblock: bool) Bytes {
    settle(s);
    if (s.state.load(.acquire) != .connected) return .{ .err = if (s.state.load(.acquire) == .connecting) .AGAIN else .NOTCONN };
    const cn = s.conn.?;
    var done: usize = 0;
    while (done < data.len) {
        const n = stack.tcpSend(cn, data[done..]) catch |e| {
            if (done != 0) break;
            return .{ .err = if (e == error.NotConnected) .PIPE else errno(e) };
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
/// `nonblock`. 0: the peer has closed and everything was read.
pub fn recv(s: *Socket, buf: []u8, nonblock: bool) Bytes {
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
        const n = stack.tcpRecv(cn, buf, &closed) catch |e| return .{ .err = errno(e) };
        if (n != 0 or closed or buf.len == 0) return .{ .n = n };
        if (nonblock) return .{ .err = .AGAIN };
        stack.tcpAwait(cn, .data) catch |e| return .{ .err = errno(e) };
    }
}

/// `shutdown`: no more to send (`SHUT_WR`: a FIN follows what is
/// queued), no more to read (`SHUT_RD`), or both.
pub fn shutdown(s: *Socket, how: u64) ?E {
    if (how > abi.SHUT.RDWR) return .INVAL;
    settle(s);
    if (s.state.load(.acquire) != .connected) return .NOTCONN;
    if (how != abi.SHUT.WR) s.shut_read = true;
    if (how != abi.SHUT.RD) stack.tcpShutdown(s.conn.?);
    changed(@intFromPtr(s));
    return null;
}

pub const Name = struct { addr: Ip, port: u16 };

/// The socket's own address (`getsockname`).
pub fn localName(s: *Socket) Name {
    if (s.state.load(.acquire) == .connected or s.state.load(.acquire) == .connecting) {
        if (s.conn) |cn| {
            const ends = stack.tcpEnds(cn);
            return .{ .addr = ends.local.addr, .port = ends.local.port };
        }
    }
    return .{ .addr = s.addr, .port = s.port };
}

/// The peer's address (`getpeername`); null if it is not connected.
pub fn peerName(s: *Socket) ?Name {
    settle(s);
    if (s.state.load(.acquire) != .connected) return null;
    const ends = stack.tcpEnds(s.conn.?);
    return .{ .addr = ends.remote.addr, .port = ends.remote.port };
}

/// The error a failed `connect` left (`SO_ERROR`): told once.
pub fn takeError(s: *Socket) u16 {
    settle(s);
    return s.pending_error.swap(0, .acq_rel);
}

pub fn setKeepalive(s: *Socket, on: bool) void {
    s.keepalive = on;
    if (s.conn) |cn| stack.tcpKeepalive(cn, on);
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

pub fn ready(s: *Socket) Ready {
    settle(s);
    switch (s.state.load(.acquire)) {
        .listening => return .{ .in = stack.tcpAcceptReady(s.listener.?) },
        // Not connected: writing would fail at once, and after a failed
        // `connect` there is an error to fetch (Linux says the same).
        .fresh => return .{ .out = true, .hup = true, .err = s.pending_error.load(.acquire) != 0 },
        .connecting => return .{},
        .connected => {
            const st = stack.tcpStatus(s.conn.?);
            return .{
                .in = st.readable or s.shut_read,
                .out = st.writable,
                .rdhup = st.peer_closed or s.shut_read,
                .hup = st.closed,
                .err = st.failed != null,
            };
        },
    }
}
