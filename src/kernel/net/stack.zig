//! The network stack's kernel half: one device (`netdev.zig`), one IPv4
//! address, and what comes in handled on the device's thread.
//!
//! The address is asked for with DHCP (`configure`, and the lease kept
//! with `maintainLease`), or set by hand (`setAddress`); until then there
//! is none (0), and only the loopback addresses work. ARP requests for
//! the address are answered and every ARP reply for it is kept
//! (`packet.ArpCache`); ICMP echo requests are answered; an IPv4
//! datagram is sent to its next hop (on the subnet, or the gateway) once
//! ARP has said where that is; a TCP connection looks at its next hop
//! again before its segments go (`route`), without waiting, so it follows
//! new ARP answers and a changed gateway. UDP datagrams go to whoever has taken
//! their port (`udpBind`, the DHCP client's) or to sockets. `ping` is
//! the kernel's own use, and the tests'.
//!
//! One lock (rank `net_stack`, after the card's receive queue's and before
//! its transmit queue's) covers the cache, the waiters and the one
//! buffer frames are written in (a frame on the stack of whatever was
//! interrupted would take 1.5 KiB of it).

const std = @import("std");

const packet = @import("packet.zig");
const netdev = @import("netdev.zig");
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const WaitQueue = @import("../sync/wait_queue.zig").WaitQueue;
const timer = @import("../timer.zig");
const clock = @import("../clock.zig");
const heap = @import("../heap.zig");
const random = @import("../random.zig");
const thread = @import("../thread.zig");
const cpu = @import("../../arch/x86_64/cpu.zig");

pub const Ip = packet.Ip;

/// The machine's address on the card's network, its netmask and the
/// gateway: none (0) until DHCP or `setAddress` gives them.
pub var address: Ip = 0;
pub var netmask: Ip = 0;
pub var gateway: Ip = 0;
/// The name server DHCP named (0: none); for `/etc/resolv.conf`.
pub var dns: Ip = 0;
/// Seconds the address is ours, as DHCP said (0: not from DHCP).
pub var lease_seconds: u32 = 0;

var lock: SpinLock = .{ .rank = .net_stack };
var device: ?*const netdev.Device = null;
var arp: packet.ArpCache = .{};
/// Threads waiting for an ARP reply or an echo reply.
var waiters: WaitQueue = .{};
/// (Longer than a frame: TCP writes a segment's data after room for its
/// longest header, then moves it up.)
var out: [1600]u8 = undefined;
var ip_id: u16 = 1;
/// The echo reply looked for (`ping`), and whether it came.
var echo_wanted: ?struct { from: Ip, id: u16, seq: u16 } = null;
var echo_seen: bool = false;

/// What takes the datagrams for a UDP port. Called on the device's
/// thread with the stack's lock held: it notes what came and wakes
/// whoever waits, and calls nothing of the stack's.
pub const UdpHandler = *const fn (src: Ip, src_port: u16, data: []const u8) void;
var udp_ports: [8]?struct { port: u16, handler: UdpHandler } = @splat(null);

/// Frames and datagrams counted, for tests and `/proc` later.
pub var stats: struct { received: u64 = 0, dropped: u64 = 0, sent: u64 = 0, unreachable_sent: u64 = 0, reassembled: u64 = 0, arp_asked: u64 = 0 } = .{};

/// Datagrams that come in fragments are put back together here (from the
/// wire: over loopback nothing is fragmented). Four at a time, each in a
/// static buffer of its own for the largest there is: 270 KiB in all,
/// never more (Linux lets fragments take up to 4 MiB). The bytes held are
/// limited by the buffers, so the table's own limit is set to them.
const REASSEMBLY_SLOTS = 4;
var reassembly_slots: [REASSEMBLY_SLOTS]packet.reassembly.Slot = @splat(.{});
var fragments: packet.reassembly.Table = .{ .slots = &reassembly_slots, .max_bytes = REASSEMBLY_SLOTS * packet.reassembly.MAX_DATA };

/// Take `dev` as the stack's device: what it receives comes here.
pub fn init(dev: *const netdev.Device) void {
    device = dev;
    netdev.receiver = receive;
}

/// Start the stack itself, card or no card: the loopback address works
/// without one. Once, at boot, before `init`.
pub fn start() void {
    tcpInit();
}

/// A frame came in on `dev` (in its interrupt).
pub fn receive(dev: *const netdev.Device, frame: []const u8) void {
    const held = lock.acquire();
    defer unlock(held);
    stats.received += 1;
    const eth = packet.parseEthernet(frame) orelse return drop();
    switch (eth.ethertype) {
        packet.ETHERTYPE_ARP => arpIn(dev, packet.parseArp(eth.payload) orelse return drop()),
        packet.ETHERTYPE_IPV4 => {
            const piece = packet.parseIpv4(eth.payload) orelse return drop();
            // Nothing from the wire is for the loopback addresses (RFC 1122).
            if (isLoopback(piece.dst) or isLoopback(piece.src)) return drop();
            // To us, or to everyone; and while there is no address yet
            // (DHCP is asking for one), whatever the card took in: the
            // server may answer to the address it is about to give.
            const ours = piece.dst == address and address != 0;
            if (!ours and address != 0 and !isBroadcast(piece.dst)) return drop();
            // Whoever sends to us is where it says it is: no ARP needed
            // to answer.
            if (ours and sameSubnet(piece.src)) arp.insert(piece.src, eth.src);
            // A fragment waits for the rest; the last one to come brings
            // the datagram, handled as if it had come whole.
            const p = packet.reassemble(&fragments, nowMs(), piece) orelse return;
            if (piece.isFragment()) stats.reassembled += 1;
            switch (p.proto) {
                packet.PROTO_ICMP => if (ours) icmpIn(p, eth.src) else drop(),
                packet.PROTO_UDP => udpIn(p, eth.src, eth.dst[0] & 1 != 0),
                packet.PROTO_TCP => if (ours) tcpIn(p, eth.src) else drop(),
                else => drop(),
            }
        },
        else => drop(),
    }
}

// ---------------------------------------------------------------------------
// Loopback: what this machine sends to itself (127.0.0.0/8, or its own
// address) never reaches a card. The datagram waits in a small queue and
// is taken in by TCP's thread, as if it had come from the wire: not at
// once, in the middle of whatever sent it, with the stack's lock held and
// its one frame buffer in use.

const LOOP_SLOTS = 64;
const LOOP_MAX = 1536;
var loop_packets: [LOOP_SLOTS][LOOP_MAX]u8 = undefined;
var loop_lens: [LOOP_SLOTS]u16 = @splat(0);
var loop_head: usize = 0;
var loop_count: usize = 0;
/// A UDP datagram longer than a slot goes over loopback whole, as on
/// Linux (whose loopback takes 64 KiB at once: nothing is fragmented
/// there), in a buffer from the heap that its slot points to, freed when
/// it is taken in. At most `LOOP_BIG_BYTES` of them wait at once; more
/// are dropped, as a full queue drops.
const LOOP_BIG_BYTES = 256 * 1024;
var loop_big: [LOOP_SLOTS]?[]u8 = @splat(null);
var loop_big_bytes: usize = 0;

pub fn isLoopback(a: Ip) bool {
    return a >> 24 == 127;
}

/// Whether what is sent to `a` comes back here.
fn isLocal(a: Ip) bool {
    return isLoopback(a) or (address != 0 and a == address);
}

/// Queue the IPv4 datagram `datagram` for ourselves. Dropped if the queue
/// is full, as a wire drops what it cannot carry (TCP sends it again).
fn loopSend(datagram: []const u8) void {
    if (loop_count == LOOP_SLOTS or datagram.len > LOOP_MAX) return drop();
    const slot = (loop_head + loop_count) % LOOP_SLOTS;
    @memcpy(loop_packets[slot][0..datagram.len], datagram);
    loop_lens[slot] = @intCast(datagram.len);
    loop_count += 1;
    stats.sent += 1;
}

/// Queue a UDP datagram for ourselves that is longer than a slot: written
/// whole into a buffer of its own (`loop_big`). With the lock held.
fn loopSendUdp(src: Ip, dst: Ip, src_port: u16, dst_port: u16, data: []const u8) void {
    const len = packet.IP_HEADER + packet.UDP_HEADER + data.len;
    if (loop_count == LOOP_SLOTS or loop_big_bytes + len > LOOP_BIG_BYTES) return drop();
    const buf = heap.allocator.alloc(u8, len) catch return drop();
    const udp_len = packet.writeUdp(buf[packet.IP_HEADER..], src, dst, src_port, dst_port, data);
    packet.writeIpv4(buf, src, dst, packet.PROTO_UDP, nextId(), udp_len);
    const slot = (loop_head + loop_count) % LOOP_SLOTS;
    loop_big[slot] = buf;
    loop_lens[slot] = @intCast(len);
    loop_big_bytes += len;
    loop_count += 1;
    stats.sent += 1;
}

/// Let go of the stack's lock, after taking in what the caller's work
/// put in the loopback queue: a segment to ourselves is there when the
/// call that sent it returns, with no thread in between. A few rounds of
/// it; what an exchange between two of our own connections still has to
/// say after that goes to TCP's thread, so that no call holds the lock
/// for a whole conversation.
fn unlock(held: SpinLock.Held) void {
    if (loop_count != 0) {
        loopDeliver(32);
        if (loop_count != 0) {
            tcp_due.store(true, .release);
            if (tcp_thread) |t| thread.wake(t);
        }
    }
    lock.release(held);
}

/// Take in what waits in the loopback queue. With the lock held.
fn loopDeliver(most: usize) void {
    // (What is taken in may queue answers: they go behind, in slots of
    // their own, and are taken in the same round.)
    var budget: usize = most;
    while (loop_count != 0 and budget != 0) : (budget -= 1) {
        const slot = loop_head;
        stats.received += 1;
        const bytes = loop_big[slot] orelse loop_packets[slot][0..loop_lens[slot]];
        defer if (loop_big[slot]) |b| {
            loop_big_bytes -= b.len;
            loop_big[slot] = null;
            heap.allocator.free(b);
        };
        const piece = packet.parseIpv4(bytes);
        if (if (piece) |one| packet.reassemble(&fragments, nowMs(), one) else null) |p| {
            switch (p.proto) {
                packet.PROTO_TCP => tcpIn(p, null),
                packet.PROTO_UDP => udpIn(p, null, false),
                packet.PROTO_ICMP => icmpIn(p, null),
                else => drop(),
            }
        } else drop();
        loop_head = (loop_head + 1) % LOOP_SLOTS;
        loop_count -= 1;
    }
}

fn drop() void {
    stats.dropped += 1;
}

fn sameSubnet(a: Ip) bool {
    return a & netmask == address & netmask;
}

/// Where a datagram to `dst` goes first: `dst` itself on the subnet,
/// else the gateway. Null when there is no way: no address, or no
/// gateway for what is not on the subnet (Linux's `ENETUNREACH`).
fn nextHop(dst: Ip) ?Ip {
    if (address == 0) return null;
    if (sameSubnet(dst)) return dst;
    return if (gateway != 0) gateway else null;
}

/// Everyone on this network: the limited broadcast, or the subnet's.
fn isBroadcast(a: Ip) bool {
    return a == packet.IP_BROADCAST or (address != 0 and a == (address | ~netmask));
}

/// A UDP datagram came, from the card at `from` (null: from ourselves);
/// in a frame to everyone on the wire if `link_broadcast`.
fn udpIn(p: packet.Ipv4, from: ?packet.Mac, link_broadcast: bool) void {
    const u = packet.parseUdp(p.payload, p.src, p.dst) orelse return drop();
    for (udp_ports) |slot| {
        const s = slot orelse continue;
        if (s.port == u.dst_port) return s.handler(p.src, u.src_port, u.data);
    }
    // A socket's: into its queue, if it is bound to where this came to
    // and (once connected) it came from its peer.
    for (&udp_socks) |*sock| {
        if (!sock.used or sock.echo or sock.port != u.dst_port) continue;
        if (sock.addr != 0 and sock.addr != p.dst and !isBroadcast(p.dst)) continue;
        if (sock.peer_port != 0 and (sock.peer_addr != p.src or sock.peer_port != u.src_port)) continue;
        sock.push(p.src, u.src_port, u.data);
        if (sock.on_change) |f| f(sock.ctx);
        _ = sock.waiting.wakeAll();
        return;
    }
    drop(); // nobody has the port: its sender is told so
    portUnreachable(p, from, link_broadcast);
}

/// ICMP errors sent to the wire: at most `ICMP_ERRORS_BURST` at once and
/// one a second after that (Linux's limit for one destination; this one
/// is for all of them together).
const ICMP_ERRORS_BURST = 6;
const ICMP_ERRORS_PER_SECOND = 1;
var icmp_errors: packet.TokenBucket = .{ .per_second = ICMP_ERRORS_PER_SECOND, .burst = ICMP_ERRORS_BURST };

/// Tell the sender of `p` that nobody has the port it went to (ICMP
/// "port unreachable", RFC 1122 4.1.3.1): how a program learns that its
/// peer is gone. Never for what RFC 1122 says must not be answered
/// (`packet.icmpErrorAllowed`); from the wire only for what came to our
/// own address, and within the limit. Over loopback there is no limit,
/// as on Linux. With the lock held.
fn portUnreachable(p: packet.Ipv4, from: ?packet.Mac, link_broadcast: bool) void {
    if (!packet.icmpErrorAllowed(p, link_broadcast, if (address != 0) address | ~netmask else 0)) return;
    if (from != null) {
        if (address == 0 or p.dst != address) return;
        if (!icmp_errors.take(nowMs())) return;
    }
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    const len = packet.writeIcmpUnreachable(out[at..], packet.ICMP_PORT_UNREACHABLE, p);
    ipSend(from, p.dst, p.src, packet.PROTO_ICMP, len);
    stats.unreachable_sent += 1;
}

/// An ICMP "port unreachable" came for a datagram of ours: a connected
/// socket that sent it (from its port, to its peer) hears of it, as
/// `ECONNREFUSED` from its next call. Linux tells only connected ones:
/// an unconnected socket could not tell which of its peers is meant.
fn udpRefused(u: packet.Unreachable) void {
    for (&udp_socks) |*sock| {
        if (!sock.used or sock.echo or sock.port != u.src_port or sock.peer_port == 0) continue;
        if (sock.peer_addr != u.dst or sock.peer_port != u.dst_port) continue;
        if (sock.addr != 0 and sock.addr != u.src) continue;
        sock.refused = true;
        if (sock.on_change) |f| f(sock.ctx);
        _ = sock.waiting.wakeAll();
    }
}

// ---------------------------------------------------------------------------
// UDP for sockets: an endpoint with a port and a queue of the datagrams
// that came for it, each with where it came from. A full queue drops what
// comes, as UDP may.

const UDP_SOCKETS = 32;
/// A socket's queue: room for the longest datagram and then some (Linux's
/// is about 208 KiB, counted with what it spends on each datagram).
const UDP_QUEUE = 128 * 1024;
/// The most data in one datagram: what fits in the longest IPv4 datagram
/// with its headers. Longer than a frame, it goes in fragments.
pub const UDP_MAX = 65507;

pub const Udp = struct {
    used: bool = false,
    /// What it is bound to (port 0: not yet; address 0: any of ours).
    addr: Ip = 0,
    port: u16 = 0,
    /// Its peer, once connected (port 0: none): where `send` goes, and
    /// the only one it hears.
    peer_addr: Ip = 0,
    peer_port: u16 = 0,
    /// The queue: records of a length (2 bytes), the sender's address (4)
    /// and port (2), then the data.
    queue: []u8 = &.{},
    head: usize = 0,
    len: usize = 0,
    on_change: ?*const fn (ctx: usize) void = null,
    ctx: usize = 0,
    /// Threads waiting for a datagram of it.
    waiting: WaitQueue = .{},
    /// Its peer's machine said nobody has the port (ICMP): the next `send`
    /// or `recv` fails with that, once.
    refused: bool = false,
    /// A socket for ICMP echo (`ping`), not for UDP: its "port" is the
    /// identifier its requests carry, by which their replies find it.
    echo: bool = false,

    const RECORD = 8;

    fn put(self: *Udp, at: usize, bytes: []const u8) void {
        for (bytes, 0..) |b, i| self.queue[(at + i) % self.queue.len] = b;
    }

    fn get(self: *const Udp, at: usize, bytes: []u8) void {
        for (bytes, 0..) |*b, i| b.* = self.queue[(at + i) % self.queue.len];
    }

    fn push(self: *Udp, src: Ip, src_port: u16, data: []const u8) void {
        if (self.len + RECORD + data.len > self.queue.len) return drop();
        var record: [RECORD]u8 = undefined;
        std.mem.writeInt(u16, record[0..2], @intCast(data.len), .little);
        std.mem.writeInt(u32, record[2..6], src, .little);
        std.mem.writeInt(u16, record[6..8], src_port, .little);
        const tail = (self.head + self.len) % self.queue.len;
        self.put(tail, &record);
        self.put(tail + RECORD, data);
        self.len += RECORD + data.len;
    }

    /// Take the first datagram: as much of it as `buf` holds (the rest is
    /// lost, as with any datagram read into too small a buffer).
    fn pop(self: *Udp, buf: []u8, keep: bool) ?Datagram {
        if (self.len == 0) return null;
        var record: [RECORD]u8 = undefined;
        self.get(self.head, &record);
        const size: usize = std.mem.readInt(u16, record[0..2], .little);
        const n = @min(size, buf.len);
        self.get(self.head + RECORD, buf[0..n]);
        if (!keep) {
            self.head = (self.head + RECORD + size) % self.queue.len;
            self.len -= RECORD + size;
        }
        return .{ .len = n, .full_len = size, .addr = std.mem.readInt(u32, record[2..6], .little), .port = std.mem.readInt(u16, record[6..8], .little) };
    }
};

pub const Datagram = struct { len: usize, full_len: usize, addr: Ip, port: u16 };

var udp_socks: [UDP_SOCKETS]Udp = @splat(.{});

fn udpPortUsed(port: u16) bool {
    for (udp_ports) |slot| if (slot) |s| if (s.port == port) return true;
    for (&udp_socks) |*sock| if (sock.used and sock.port == port) return true;
    return false;
}

/// A new endpoint, not bound yet.
pub fn udpOpen() UdpError!*Udp {
    const queue = heap.allocator.alloc(u8, UDP_QUEUE) catch return error.OutOfMemory;
    const held = lock.acquire();
    defer unlock(held);
    for (&udp_socks) |*sock| {
        if (sock.used) continue;
        sock.* = .{ .used = true, .queue = queue };
        return sock;
    }
    heap.allocator.free(queue);
    return error.NoPorts;
}

/// A new endpoint for ICMP echo (Linux's "ping socket": a program sends
/// echo requests and gets their replies without being let at every
/// packet). It gets an identifier of its own at once.
pub fn echoOpen() UdpError!*Udp {
    const u = try udpOpen();
    const held = lock.acquire();
    defer unlock(held);
    u.echo = true;
    udpBindLocked(u, 0, 0) catch |e| {
        const queue = u.queue;
        u.* = .{};
        // (Freed with the lock held: as `allocConn` allocates.)
        heap.allocator.free(queue);
        return e;
    };
    return u;
}

/// The most data an echo request from a program carries: one frame's.
pub const ECHO_MAX = packet.FRAGMENT_ROOM - packet.ICMP_HEADER;

/// Send an echo request from `u` to `dst` with the sequence number `seq`
/// and `data`; its identifier is `u`'s. From a thread (ARP may be asked).
pub fn echoSend(u: *Udp, dst: Ip, seq: u16, data: []const u8) UdpError!void {
    const held = lock.acquire();
    defer unlock(held);
    if (data.len > ECHO_MAX) return error.TooLong;
    const icmp_at = packet.ETH_HEADER + packet.IP_HEADER;
    if (isLocal(dst)) {
        const src = if (isLoopback(dst)) packet.ip(127, 0, 0, 1) else address;
        const len = packet.writeIcmpEcho(out[icmp_at..], packet.ICMP_ECHO_REQUEST, u.port, seq, data);
        return ipSend(null, src, dst, packet.PROTO_ICMP, len);
    }
    const dev = device orelse return error.NoDevice;
    const mac = resolveLocked(dev, nextHop(dst) orelse return error.NoRoute, 1000) orelse return error.NoRoute;
    // (After the wait for ARP: `out` is anybody's while the lock is let go.)
    const len = packet.writeIcmpEcho(out[icmp_at..], packet.ICMP_ECHO_REQUEST, u.port, seq, data);
    return ipSend(mac, address, dst, packet.PROTO_ICMP, len);
}

pub fn udpClose(u: *Udp) void {
    const queue = blk: {
        const held = lock.acquire();
        defer unlock(held);
        const q = u.queue;
        _ = u.waiting.wakeAll();
        u.* = .{};
        break :blk q;
    };
    heap.allocator.free(queue);
}

/// Bind `u` to `port` (0: one nobody has) at `addr` (0: any). With the
/// lock held.
fn udpBindLocked(u: *Udp, addr: Ip, port: u16) UdpError!void {
    var chosen = port;
    if (port == 0) {
        var tries: usize = 0;
        while (true) : (tries += 1) {
            chosen = @intCast(49152 + (random.below(16384) + tries) % 16384);
            if (!udpPortUsed(chosen)) break;
            if (tries >= 16384) return error.NoPorts;
        }
    } else if (udpPortUsed(port)) return error.PortTaken;
    u.addr = addr;
    u.port = chosen;
}

pub fn udpBindSocket(u: *Udp, addr: Ip, port: u16) UdpError!void {
    const held = lock.acquire();
    defer unlock(held);
    return udpBindLocked(u, addr, port);
}

/// Give `u` a peer (`connect` on a datagram socket); port 0: none again.
pub fn udpConnect(u: *Udp, addr: Ip, port: u16) UdpError!void {
    const held = lock.acquire();
    defer unlock(held);
    if (u.port == 0) try udpBindLocked(u, 0, 0);
    u.peer_addr = addr;
    u.peer_port = port;
}

/// Send `data` from `u` to `dst`:`port`; a port is chosen for `u` if it
/// has none. From a thread (ARP may be asked).
pub fn udpSendFrom(u: *Udp, dst: Ip, port: u16, data: []const u8) UdpError!void {
    const held = lock.acquire();
    defer unlock(held);
    if (data.len > UDP_MAX) return error.TooLong;
    if (u.refused) {
        u.refused = false;
        return error.Refused;
    }
    if (u.port == 0) try udpBindLocked(u, 0, 0);
    return udpSendLocked(dst, u.port, port, data);
}

/// The next datagram that came for `u`, without waiting; null if none.
/// An error the peer's machine sent comes first (as on Linux), once.
pub fn udpRecv(u: *Udp, buf: []u8, peek: bool) UdpError!?Datagram {
    const held = lock.acquire();
    defer unlock(held);
    if (u.refused) {
        u.refused = false;
        return error.Refused;
    }
    return u.pop(buf, peek);
}

/// The length of the next datagram for `u` (`FIONREAD`); 0 if none.
pub fn udpPending(u: *Udp) usize {
    const held = lock.acquire();
    defer unlock(held);
    const d = u.pop(&.{}, true) orelse return 0;
    return d.full_len;
}

pub fn udpReadable(u: *Udp) bool {
    const held = lock.acquire();
    defer unlock(held);
    return u.len != 0;
}

/// Whether an error waits to be told (`poll`'s `POLLERR`); with `take`,
/// it is told now (`SO_ERROR`) and not again.
pub fn udpPendingError(u: *Udp, take: bool) bool {
    const held = lock.acquire();
    defer unlock(held);
    const was = u.refused;
    if (take) u.refused = false;
    return was;
}

/// Wait until a datagram is there for `u`. A signal ends the wait.
pub fn udpAwait(u: *Udp) TcpError!void {
    const held = lock.acquire();
    defer unlock(held);
    while (u.used and u.len == 0 and !u.refused) _ = try tcpWait(&u.waiting, FOREVER);
}

pub fn udpNotify(u: *Udp, f: ?*const fn (usize) void, ctx: usize) void {
    const held = lock.acquire();
    defer unlock(held);
    u.on_change = f;
    u.ctx = ctx;
}

/// What `u` is bound to, and its peer.
pub fn udpNames(u: *Udp) struct { addr: Ip, port: u16, peer_addr: Ip, peer_port: u16 } {
    const held = lock.acquire();
    defer unlock(held);
    return .{ .addr = u.addr, .port = u.port, .peer_addr = u.peer_addr, .peer_port = u.peer_port };
}

pub const UdpError = error{
    PortTaken,
    NoPorts,
    NoDevice,
    TooLong,
    NoRoute,
    OutOfMemory,
    /// The peer's machine said nobody has the port (ICMP).
    Refused,
};

/// Have `handler` take the datagrams that come for `port`.
pub fn udpBind(port: u16, handler: UdpHandler) UdpError!void {
    const held = lock.acquire();
    defer unlock(held);
    var free: ?usize = null;
    for (&udp_ports, 0..) |*slot, i| {
        if (slot.*) |s| {
            if (s.port == port) return error.PortTaken;
        } else if (free == null) free = i;
    }
    udp_ports[free orelse return error.NoPorts] = .{ .port = port, .handler = handler };
}

pub fn udpUnbind(port: u16) void {
    const held = lock.acquire();
    defer unlock(held);
    for (&udp_ports) |*slot| {
        if (slot.*) |s| if (s.port == port) {
            slot.* = null;
        };
    }
}

/// Send `data` as a UDP datagram from `src_port` to `dst`:`dst_port`,
/// waiting up to a second for ARP to say where the next hop is. To the
/// broadcast address it goes to everyone on the wire, from whatever
/// address there is (none yet, for DHCP). From a thread.
pub fn udpSend(dst: Ip, src_port: u16, dst_port: u16, data: []const u8) UdpError!void {
    const held = lock.acquire();
    defer unlock(held);
    return udpSendLocked(dst, src_port, dst_port, data);
}

fn udpSendLocked(dst: Ip, src_port: u16, dst_port: u16, data: []const u8) UdpError!void {
    const udp_at = packet.ETH_HEADER + packet.IP_HEADER;
    if (data.len > UDP_MAX) return error.TooLong;
    // To ourselves: through the loopback queue, card or no card.
    if (isLocal(dst)) {
        const src = if (isLoopback(dst)) packet.ip(127, 0, 0, 1) else address;
        if (data.len > LOOP_MAX - packet.IP_HEADER - packet.UDP_HEADER) return loopSendUdp(src, dst, src_port, dst_port, data);
        const len = packet.writeUdp(out[udp_at..], src, dst, src_port, dst_port, data);
        return ipSend(null, src, dst, packet.PROTO_UDP, len);
    }
    const dev = device orelse return error.NoDevice;
    const mac = if (isBroadcast(dst))
        packet.BROADCAST
    else
        resolveLocked(dev, nextHop(dst) orelse return error.NoRoute, 1000) orelse return error.NoRoute;
    if (packet.UDP_HEADER + data.len <= packet.FRAGMENT_ROOM) {
        const len = packet.writeUdp(out[udp_at..], address, dst, src_port, dst_port, data);
        return ipSend(mac, address, dst, packet.PROTO_UDP, len);
    }
    // Longer than a frame: in fragments of 1480 bytes, one frame each,
    // all with one identification. (If the card's queue is full on the
    // way, the rest is lost, and with it the datagram: UDP may lose it.)
    var header: [packet.UDP_HEADER]u8 = undefined;
    packet.writeUdpHeader(&header, address, dst, src_port, dst_port, data);
    const id = nextId();
    var pieces: packet.Fragments = .{ .len = packet.UDP_HEADER + data.len };
    while (pieces.next()) |piece| {
        const len = packet.writeFragment(out[packet.ETH_HEADER..], address, dst, packet.PROTO_UDP, id, piece, &header, data);
        packet.writeEthernet(&out, mac, dev.mac, packet.ETHERTYPE_IPV4);
        sendFrame(dev, out[0..@max(packet.ETH_HEADER + len, packet.ETH_MIN_FRAME)]);
    }
}

// ---------------------------------------------------------------------------
// DHCP: asking for the address

const dhcp = packet.dhcp;

/// The exchange going on (`configure`): its number, and the server's last
/// answer in it.
var dhcp_xid: u32 = 0;
var dhcp_reply: ?dhcp.Reply = null;

fn dhcpIn(_: Ip, src_port: u16, data: []const u8) void {
    if (src_port != dhcp.SERVER_PORT or dhcp_deaf) return;
    const dev = device orelse return;
    dhcp_reply = dhcp.parseReply(data, dhcp_xid, dev.mac) orelse return;
    _ = waiters.wakeAll();
}

/// Send `message` to the DHCP server at `to` (the broadcast address:
/// every server) and wait for an answer of kind `want`, sending again
/// each second, for `ms` in all. With the lock held; released while
/// waiting.
fn dhcpExchange(to: Ip, message: []const u8, want: dhcp.Kind, ms: u64) ?dhcp.Reply {
    const until = clock.nanos() + ms * std.time.ns_per_ms;
    var again: u64 = 0;
    dhcp_reply = null;
    while (clock.nanos() < until) {
        if (dhcp_reply) |r| {
            if (r.kind == want or r.kind == .nak) return r;
            dhcp_reply = null; // an answer to an earlier message
        }
        if (clock.nanos() >= again) {
            udpSendLocked(to, dhcp.CLIENT_PORT, dhcp.SERVER_PORT, message) catch return null;
            again = clock.nanos() + std.time.ns_per_s;
        }
        _ = waiters.waitTimeoutKillable(&lock, timer.msToTicks(20));
    }
    return null;
}

/// A number for an exchange nobody else on the wire is likely to use.
fn newXid(dev: *const netdev.Device) u32 {
    return @truncate(clock.nanos() ^ std.mem.readInt(u32, dev.mac[2..6], .big));
}

/// The lease the address came with (null: none, or the address was not
/// from DHCP), and when to ask again for it if the last ask got no answer.
pub var lease: ?dhcp.Lease = null;
var lease_retry_ms: u64 = 0;
/// The least time between two asks while renewing (RFC 2131 4.4.5: 60
/// seconds); tests shorten it.
pub var lease_min_retry_ms: u64 = 60_000;
/// For tests: what DHCP servers say is not heard, as if none answered
/// (QEMU's server cannot be stopped).
pub var dhcp_deaf: bool = false;

/// Take what an ACK said: the address and what goes with it, and the
/// lease's times from `now_ms`. With the lock held.
fn takeLease(r: dhcp.Reply, now_ms: u64) void {
    if (address != r.address) arp = .{}; // another network, maybe: nothing known of it yet
    address = r.address;
    // A server that names no netmask: the address's old class would be
    // the rule; a /24 is what such servers mean in practice.
    netmask = if (r.netmask != 0) r.netmask else packet.ip(255, 255, 255, 0);
    gateway = r.router;
    dns = r.dns;
    lease_seconds = r.lease;
    lease = dhcp.Lease.fromReply(r, now_ms);
    lease_retry_ms = 0;
    routeChanged(); // (a renewal may name another gateway)
}

/// Set the address by hand: `addr` with `mask`, and `gw` as the gateway
/// (0: none, only the subnet is reached). What DHCP gave is forgotten,
/// its lease with it (nothing renews it any more). From the kernel; the
/// calls a program sets it with are 12.3's.
pub fn setAddress(addr: Ip, mask: Ip, gw: Ip) void {
    const held = lock.acquire();
    defer unlock(held);
    dropAddressLocked();
    address = addr;
    netmask = mask;
    gateway = gw;
    routeChanged();
}

/// No address: only the loopback addresses work.
pub fn clearAddress() void {
    const held = lock.acquire();
    defer unlock(held);
    dropAddressLocked();
}

/// No address any more (a lease run out or refused, one given back).
/// With the lock held.
fn dropAddressLocked() void {
    address = 0;
    netmask = 0;
    gateway = 0;
    dns = 0;
    lease_seconds = 0;
    lease = null;
    arp = .{};
    routeChanged();
}

/// Ask for an address with DHCP and take what a server gives: the
/// address, its netmask, the gateway, the name server. Up to `ms` for
/// each of the two exchanges (DISCOVER and OFFER, REQUEST and ACK). False
/// if no server gave one: then everything is as it was. From a thread.
///
/// While it asks there is no address (the datagrams are from 0.0.0.0, as
/// the protocol wants), so nothing else can be sent or answered.
pub fn configure(ms: u64) bool {
    udpBind(dhcp.CLIENT_PORT, dhcpIn) catch return false;
    defer udpUnbind(dhcp.CLIENT_PORT);
    const held = lock.acquire();
    defer unlock(held);
    const dev = device orelse return false;
    const before = .{ address, netmask, gateway };
    address = 0;
    dhcp_xid = newXid(dev);
    defer dhcp_xid = 0;
    var message: [dhcp.MIN_LEN]u8 = undefined;
    const got: ?dhcp.Reply = blk: {
        var len = dhcp.writeDiscover(&message, dhcp_xid, dev.mac);
        const offer = dhcpExchange(packet.IP_BROADCAST, message[0..len], .offer, ms) orelse break :blk null;
        if (offer.kind != .offer or offer.address == 0) break :blk null;
        len = dhcp.writeRequest(&message, dhcp_xid, dev.mac, offer.address, offer.server);
        const ack = dhcpExchange(packet.IP_BROADCAST, message[0..len], .ack, ms) orelse break :blk null;
        if (ack.kind != .ack or ack.address != offer.address) break :blk null;
        break :blk ack;
    };
    const r = got orelse {
        address, netmask, gateway = before;
        routeChanged();
        return false;
    };
    arp = .{}; // another network, maybe: nothing known of it yet
    takeLease(r, nowMs());
    return true;
}

/// What `maintainLease` did.
pub const LeaseEvent = enum {
    /// Nothing was due (or there is no lease).
    nothing,
    /// The server (renewing) or a server (rebinding) gave the lease again.
    renewed,
    /// Asked, and no answer: asked again later (`leaseNextMs`); the
    /// address stays meanwhile.
    no_answer,
    /// A server said no (NAK), or gave another address: the address was
    /// given up and asked for again from scratch.
    refused,
    /// The lease ran out with no answer: the address was given up and
    /// asked for again from scratch.
    expired,
};

/// Keep the lease (RFC 2131 4.4.5): from T1 a REQUEST to the server that
/// gave it, from T2 to everyone, each waiting up to `ms` for the answer
/// and sent again later if none came (`dhcp.Lease.nextAt`); at the end
/// of the lease the address is given up and asked for again
/// (`configure`). While it asks, the address stays: everything else goes
/// on. One step, for whatever is due now; from a thread (it waits).
pub fn maintainLease(ms: u64) LeaseEvent {
    const event = leaseStep(ms);
    if (event == .refused or event == .expired) _ = configure(ms);
    return event;
}

fn leaseStep(ms: u64) LeaseEvent {
    udpBind(dhcp.CLIENT_PORT, dhcpIn) catch return .nothing;
    defer udpUnbind(dhcp.CLIENT_PORT);
    const held = lock.acquire();
    defer unlock(held);
    const dev = device orelse return .nothing;
    const l = lease orelse return .nothing;
    const now = nowMs();
    const to = switch (l.phase(now)) {
        .bound => return .nothing,
        .expired => {
            dropAddressLocked();
            return .expired;
        },
        .renewing => l.server,
        .rebinding => packet.IP_BROADCAST,
    };
    if (now < lease_retry_ms) return .nothing;
    dhcp_xid = newXid(dev);
    defer dhcp_xid = 0;
    var message: [dhcp.MIN_LEN]u8 = undefined;
    const len = dhcp.writeRenew(&message, dhcp_xid, dev.mac, l.address);
    const r = dhcpExchange(to, message[0..len], .ack, ms) orelse {
        // Counted from when it asked, in the phase it asked in: at T2 the
        // next ask goes to everyone at once.
        lease_retry_ms = l.nextAt(now, lease_min_retry_ms);
        return .no_answer;
    };
    if (r.kind != .ack or r.address != l.address) {
        dropAddressLocked();
        return .refused;
    }
    // (A server that does not name itself again is still the one.)
    var given = r;
    if (given.server == 0) given.server = l.server;
    takeLease(given, nowMs());
    return .renewed;
}

/// When `maintainLease` has something to do next (milliseconds of
/// `clock.nanos`); null if there is no lease to keep.
pub fn leaseNextMs() ?u64 {
    const held = lock.acquire();
    defer unlock(held);
    const l = lease orelse return null;
    return switch (l.phase(nowMs())) {
        .bound => l.t1_ms,
        .renewing, .rebinding => @max(lease_retry_ms, l.t1_ms),
        .expired => nowMs(),
    };
}

/// For tests: the lease runs from now with these times (ms from now), as
/// if the server had given a short one.
pub fn leaseShorten(t1_ms: u64, t2_ms: u64, end_ms: u64) void {
    const held = lock.acquire();
    defer unlock(held);
    const now = nowMs();
    if (lease) |*l| {
        l.start_ms = now;
        l.t1_ms = now + t1_ms;
        l.t2_ms = now + t2_ms;
        l.end_ms = now + end_ms;
    }
    lease_retry_ms = 0;
}

/// Give the address back to the server that gave it (DHCPRELEASE, RFC
/// 2131 4.4.6) and have none. False if there was no lease to give back.
/// From a thread (the server's hardware address may have to be asked).
pub fn release() bool {
    const held = lock.acquire();
    defer unlock(held);
    const dev = device orelse return false;
    const l = lease orelse return false;
    var message: [dhcp.MIN_LEN]u8 = undefined;
    const len = dhcp.writeRelease(&message, newXid(dev), dev.mac, l.address, l.server);
    // (Nothing is answered; if it cannot be sent, the lease runs out.)
    udpSendLocked(l.server, dhcp.CLIENT_PORT, dhcp.SERVER_PORT, message[0..len]) catch {};
    dropAddressLocked();
    return true;
}

fn arpIn(dev: *const netdev.Device, a: packet.Arp) void {
    // Merged as RFC 826 says: an address already known takes the
    // hardware address of any ARP message that carries it, also one not
    // for us (a gratuitous one, announcing a new card for an address);
    // one not known is kept only from what is for us. (As Linux by
    // default. Anyone on the wire can say anything here, as with ARP
    // anywhere.)
    if (a.target_ip != address) {
        if (address != 0 and a.sender_ip != 0 and a.sender_ip != address and arp.lookup(a.sender_ip) != null) {
            arp.insert(a.sender_ip, a.sender_mac);
        }
        return;
    }
    arp.insert(a.sender_ip, a.sender_mac);
    _ = waiters.wakeAll();
    if (a.op != packet.ARP_REQUEST) return;
    @memset(out[0..packet.ETH_MIN_FRAME], 0);
    packet.writeEthernet(&out, a.sender_mac, dev.mac, packet.ETHERTYPE_ARP);
    packet.writeArp(out[packet.ETH_HEADER..], .{ .op = packet.ARP_REPLY, .sender_mac = dev.mac, .sender_ip = address, .target_mac = a.sender_mac, .target_ip = a.sender_ip });
    sendFrame(dev, out[0..packet.ETH_MIN_FRAME]);
}

/// An ICMP message came for us, from the card at `from_mac` (null: from
/// ourselves, through the loopback queue).
fn icmpIn(p: packet.Ipv4, from_mac: ?packet.Mac) void {
    const e = packet.parseIcmp(p.payload) orelse return drop();
    switch (e.type) {
        packet.ICMP_ECHO_REQUEST => {
            // The reply, with what the request carried.
            if (e.data.len > out.len - packet.ETH_HEADER - packet.IP_HEADER - packet.ICMP_HEADER) return drop();
            const icmp_at = packet.ETH_HEADER + packet.IP_HEADER;
            const len = packet.writeIcmpEcho(out[icmp_at..], packet.ICMP_ECHO_REPLY, e.id, e.seq, e.data);
            ipSend(from_mac, p.dst, p.src, packet.PROTO_ICMP, len);
        },
        packet.ICMP_DEST_UNREACHABLE => {
            const u = packet.parseIcmpUnreachable(e) orelse return drop();
            if (u.proto == packet.PROTO_UDP and u.code == packet.ICMP_PORT_UNREACHABLE) udpRefused(u);
        },
        packet.ICMP_ECHO_REPLY => {
            // To the program's socket whose identifier it carries: the
            // ICMP message whole, header first, as Linux gives it.
            for (&udp_socks) |*sock| {
                if (!sock.used or !sock.echo or sock.port != e.id) continue;
                sock.push(p.src, 0, p.payload);
                if (sock.on_change) |f| f(sock.ctx);
                _ = sock.waiting.wakeAll();
            }
            const w = echo_wanted orelse return;
            if (p.src == w.from and e.id == w.id and e.seq == w.seq) {
                echo_seen = true;
                _ = waiters.wakeAll();
            }
        },
        else => {},
    }
}

fn nextId() u16 {
    ip_id +%= 1;
    return ip_id;
}

fn sendFrame(dev: *const netdev.Device, frame: []const u8) void {
    dev.send(frame) catch return drop();
    stats.sent += 1;
}

/// Ask everyone on the wire who has `next` (ARP), in `out`; the answer
/// comes to `arpIn`. With the lock held.
fn arpRequest(dev: *const netdev.Device, next: Ip) void {
    stats.arp_asked += 1;
    @memset(out[0..packet.ETH_MIN_FRAME], 0);
    packet.writeEthernet(&out, packet.BROADCAST, dev.mac, packet.ETHERTYPE_ARP);
    packet.writeArp(out[packet.ETH_HEADER..], .{ .op = packet.ARP_REQUEST, .sender_mac = dev.mac, .sender_ip = address, .target_mac = @splat(0), .target_ip = next });
    sendFrame(dev, out[0..packet.ETH_MIN_FRAME]);
}

/// The hardware address of `next` (on the subnet), asking with ARP and
/// waiting up to `ms` for the answer. With the lock held; it is released
/// while waiting.
fn resolveLocked(dev: *const netdev.Device, next: Ip, ms: u64) ?packet.Mac {
    if (arp.lookup(next)) |m| return m;
    const until = clock.nanos() + ms * std.time.ns_per_ms;
    var asked: u64 = 0;
    while (clock.nanos() < until) {
        if (arp.lookup(next)) |m| return m;
        // Asked again every 200 ms, in case one was lost.
        if (clock.nanos() >= asked) {
            arpRequest(dev, next);
            asked = clock.nanos() + 200 * std.time.ns_per_ms;
        }
        _ = waiters.waitTimeoutKillable(&lock, timer.msToTicks(20));
    }
    return arp.lookup(next);
}

/// Send an ICMP echo request to `dst` and wait up to `ms` for its reply.
/// True if it came. From a thread (it waits).
pub fn ping(dst: Ip, id: u16, seq: u16, ms: u64) bool {
    const held = lock.acquire();
    defer unlock(held);
    const dev = device orelse return false;
    const next = nextHop(dst) orelse return false;
    const mac = resolveLocked(dev, next, ms) orelse return false;
    echo_wanted = .{ .from = dst, .id = id, .seq = seq };
    echo_seen = false;
    defer echo_wanted = null;
    packet.writeEthernet(&out, mac, dev.mac, packet.ETHERTYPE_IPV4);
    const icmp_at = packet.ETH_HEADER + packet.IP_HEADER;
    const len = packet.writeIcmpEcho(out[icmp_at..], packet.ICMP_ECHO_REQUEST, id, seq, "MyOS ping MyOS ping");
    packet.writeIpv4(out[packet.ETH_HEADER..], address, dst, packet.PROTO_ICMP, nextId(), len);
    sendFrame(dev, out[0..@max(icmp_at + len, packet.ETH_MIN_FRAME)]);
    const until = clock.nanos() + ms * std.time.ns_per_ms;
    while (!echo_seen and clock.nanos() < until) {
        _ = waiters.waitTimeoutKillable(&lock, timer.msToTicks(20));
    }
    return echo_seen;
}

fn dotted(a: Ip) [4]u8 {
    return .{ @truncate(a >> 24), @truncate(a >> 16), @truncate(a >> 8), @truncate(a) };
}

/// The configuration in words, for the log: "10.0.2.15/24, gateway
/// 10.0.2.2, name server 10.0.2.3".
pub fn describe(buf: []u8) []const u8 {
    const a = dotted(address);
    const g = dotted(gateway);
    const d = dotted(dns);
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}/{d}, gateway {d}.{d}.{d}.{d}, name server {d}.{d}.{d}.{d}", .{
        a[0], a[1], a[2], a[3], @popCount(netmask),
        g[0], g[1], g[2], g[3], d[0],
        d[1], d[2], d[3],
    }) catch "?";
}

// ---------------------------------------------------------------------------
// TCP: the connections, on top of the protocol in `tcp.zig`
//
// A connection is a slot in a table: the protocol's state, its two
// buffers, where its segments go. A program holds it (through a socket,
// 12.3; the kernel's tests hold it directly) until it closes it; the slot
// is freed when the protocol is done as well (a closed connection still
// has its last data and FIN to get through, and TIME-WAIT to sit out).
//
// What comes in is handled on the device's thread; what a timer brings
// (a retransmission, the end of TIME-WAIT, an acknowledgment that has
// waited long enough) on a thread of TCP's own, woken by one kernel
// timer set for the earliest deadline of all connections. Both, and the
// programs' calls, hold the stack's lock. A segment finds its connection
// by a hash of its two ends (`findConn`); one table and one lock for now.

const tcp = packet.tcp;

pub const TcpError = error{
    NoDevice,
    /// ARP got no answer for the next hop.
    NoRoute,
    OutOfMemory,
    /// Every slot of the table is taken.
    TooMany,
    PortTaken,
    /// Nobody listens there (a reset answered the SYN).
    Refused,
    /// The peer reset the connection.
    Reset,
    TimedOut,
    /// The connection is not open (any more) for this.
    NotConnected,
    /// A signal came for the thread while it waited.
    Interrupted,
    /// A call that does not wait had nothing to do yet.
    WouldBlock,
};

const BUFFER = 64 * 1024;
/// (A closed connection keeps its slot through TIME-WAIT, a minute: a
/// server that opens and closes many needs many; when they are all
/// taken, the oldest TIME-WAIT nobody holds gives its slot up.)
const MAX_CONNECTIONS = 1024;
const MAX_LISTENERS = 8;
/// The most connections a listener's queue holds, whatever `listen` asks
/// for (Linux's limit, `somaxconn`, is 4096), and what it holds when
/// nothing was asked (`tcpListen`).
const BACKLOG = 128;
const DEFAULT_BACKLOG = 16;
/// The most connections of a listener's queue that are not open yet
/// (half-open: our SYN+ACK sent, its ACK not come): half of it, so that
/// a flood of SYNs leaves room for the connections that open, through
/// cookies (Linux keeps a SYN queue apart from the accept queue for the
/// same reason). Beyond it a SYN is answered with a cookie and nothing
/// is kept: half of what the listener's queue holds (`Listener.limit`),
/// and never more than this, which tests set lower.
pub var tcp_half_open_limit: usize = BACKLOG / 2;

pub const Conn = struct {
    c: tcp.Connection = tcp.Connection.init(&.{}, &.{}),
    used: bool = false,
    /// Nobody holds it any more: freed when the protocol is done.
    orphan: bool = false,
    /// The listener it came to, until a program accepts it.
    listener: ?*Listener = null,
    /// It has been counted in its listener's `arrived`.
    arrived: bool = false,
    /// Its segments go to ourselves (through the loopback queue).
    loopback: bool = false,
    /// Else where they go first: the peer, or the gateway (0: nowhere,
    /// for now), as the address and gateway were in `route_gen`, and the
    /// hardware address it has as the ARP cache said when a segment last
    /// went (kept while the cache is asked again; null: not known yet).
    /// Looked at again before each segment goes (`route`), without
    /// waiting, so a connection follows a new ARP reply, a gratuitous
    /// one, and a new gateway.
    hop: Ip = 0,
    route_gen: u32 = 0,
    mac: ?packet.Mac = null,
    /// When ARP was last asked about `hop` for it (milliseconds; 0: never).
    arp_asked: u64 = 0,
    /// Told when anything about it may have changed (data, room, its
    /// end): the socket on it wakes who waits for that. Called with the
    /// stack's lock held.
    on_change: ?*const fn (ctx: usize) void = null,
    ctx: usize = 0,
    /// Threads waiting for something of this connection (room, data, its
    /// opening, its end): woken when it changes, and only they.
    waiting: WaitQueue = .{},
    /// In the list of those that sit out TIME-WAIT with nobody holding
    /// them (`tw_oldest`), and its neighbours there.
    in_tw: bool = false,
    tw_prev: ?*Conn = null,
    tw_next: ?*Conn = null,
    /// In the chain of its bucket of `conn_buckets` (from when its two
    /// ends are known), and its neighbours there.
    hashed: bool = false,
    hash_prev: ?*Conn = null,
    hash_next: ?*Conn = null,
};

pub const Listener = struct {
    port: u16 = 0,
    used: bool = false,
    /// The next listener in the chain of its bucket of `listen_buckets`.
    hash_next: ?*Listener = null,
    /// Connections that came and no program has accepted yet: at most
    /// `limit` of them, which is what `listen` asked for.
    queue: [BACKLOG]?*Conn = @splat(null),
    limit: usize = DEFAULT_BACKLOG,
    /// The address it listens on (0: any of ours).
    addr: Ip = 0,
    /// How many connections have come to be there to accept, ever: what
    /// its socket counts edges by for `epoll` (`tcpArrivedLocked`).
    arrived: u64 = 0,
    /// Told when a connection may be there to accept (as `Conn.on_change`).
    on_change: ?*const fn (ctx: usize) void = null,
    ctx: usize = 0,
    /// Threads waiting in `accept`.
    waiting: WaitQueue = .{},
    /// When it last answered a SYN with a cookie (milliseconds): only
    /// for a while after that is an ACK taken to bring one back, so that
    /// nobody can guess at cookies when there was no reason for them.
    cookie_at: ?u64 = null,
};

/// The times and limits new connections get (Linux's; tests shorten them).
pub var tcp_config: tcp.Config = .{};
var conns: [MAX_CONNECTIONS]Conn = @splat(.{});
/// One past the highest slot in use: what TCP's thread looks through for
/// deadlines, and the reports.
var conns_top: usize = 0;
var listeners: [MAX_LISTENERS]Listener = @splat(.{});
/// The connections found by their two ends, as Linux's `inet_hashtables`:
/// a chain in each bucket, the bucket chosen by a keyed hash of the
/// addresses and ports (`connBucket`), so that a segment finds its
/// connection without looking at the others, and nobody on the wire can
/// pick ends that all fall in one bucket. As many buckets as the table
/// has slots: 8 KiB (Linux's table on a machine of 1 GiB has 8192
/// buckets). The listeners beside them by port, in 32 buckets (Linux's
/// `INET_LHTABLE_SIZE`).
const CONN_BUCKETS = MAX_CONNECTIONS;
const LISTEN_BUCKETS = 32;
var conn_buckets: [CONN_BUCKETS]?*Conn = @splat(null);
/// The free slots of `conns`: those given back, on a stack, and those
/// never used yet (from `fresh_slots` on), so that a new connection
/// takes one without looking.
var free_slots: [MAX_CONNECTIONS]u16 = undefined;
var free_count: usize = 0;
var fresh_slots: usize = 0;
var listen_buckets: [LISTEN_BUCKETS]?*Listener = @splat(null);
var hash_secret: [16]u8 = @splat(0);
/// What initial sequence numbers are derived with (RFC 6528): nobody who
/// does not know it can tell where a connection's numbers start.
var tcp_secret: [16]u8 = @splat(0);
/// The key of the SYN cookies (`tcp.cookie`).
var cookie_secret: tcp.cookie.Key = @splat(0);
/// Counted, for tests and `/proc` later: SYN cookies sent and taken;
/// TIME-WAITs cut short for a new connection's slot (`allocConn`) and by
/// a new SYN of the same two ends (`tcpIn`).
pub var tcp_stats: struct { cookies_sent: u64 = 0, cookies_taken: u64 = 0, time_wait_recycled: u64 = 0, time_wait_reopened: u64 = 0 } = .{};
/// The connections nobody holds that sit out TIME-WAIT, oldest first
/// (`Conn.in_tw`): when every slot of the table is taken, a new
/// connection takes the oldest one's. TIME-WAIT keeps a stray segment of
/// an old connection out of a new one of the same two ends; a full table
/// cannot keep them all, and Linux does the same past its own limit of
/// them (`tcp_max_tw_buckets`, which a table this size is far below):
/// it lets the wait go.
var tw_oldest: ?*Conn = null;
var tw_newest: ?*Conn = null;
/// For tests: what goes to this address is lost on the way (0: nothing),
/// as for a peer that is not there.
pub var tcp_lose_to: Ip = 0;
var tcp_timer: timer.Timer = .{ .callback = tcpTimerFired };
var tcp_thread: ?*thread.Thread = null;
var tcp_due: std.atomic.Value(bool) = .init(false);

fn tcpInit() void {
    random.bytes(&tcp_secret);
    random.bytes(&cookie_secret);
    random.bytes(&hash_secret);
    tcp_thread = thread.spawn(tcpWorker, null) catch null;
}

fn nowMs() u64 {
    return clock.nanos() / std.time.ns_per_ms;
}

/// Where a connection's numbers start: a keyed hash of its two ends, so
/// each pair has a sequence of its own that nobody else can predict,
/// plus a clock, so a new connection of the same pair starts above the
/// old one's numbers. The clock steps every 64 ns, as Linux's does (RFC
/// 6528 names 4 microseconds): a connection made and closed over
/// loopback takes some 20 microseconds, and the next one from the same
/// port must start above all the old one received for its SYN to end
/// the old one's TIME-WAIT (`tcp.Connection.takesNewSyn`); at 4
/// microseconds a step it would not, and that SYN waited a second to be
/// sent again.
fn initialSequence(local: tcp.Endpoint, remote: tcp.Endpoint) u32 {
    var ends: [12]u8 = undefined;
    std.mem.writeInt(u32, ends[0..4], local.addr, .big);
    std.mem.writeInt(u32, ends[4..8], remote.addr, .big);
    std.mem.writeInt(u16, ends[8..10], local.port, .big);
    std.mem.writeInt(u16, ends[10..12], remote.port, .big);
    const hash = std.hash.SipHash64(2, 4).toInt(&ends, &tcp_secret);
    return @as(u32, @truncate(hash)) +% @as(u32, @truncate(clock.nanos() / 64));
}

/// The bucket of `conn_buckets` for a connection of these two ends.
fn connBucket(local: tcp.Endpoint, remote: tcp.Endpoint) usize {
    var ends: [12]u8 = undefined;
    std.mem.writeInt(u32, ends[0..4], local.addr, .little);
    std.mem.writeInt(u32, ends[4..8], remote.addr, .little);
    std.mem.writeInt(u16, ends[8..10], local.port, .little);
    std.mem.writeInt(u16, ends[10..12], remote.port, .little);
    return @intCast(std.hash.SipHash64(1, 3).toInt(&ends, &hash_secret) % CONN_BUCKETS);
}

/// For tests: the bucket a connection of these ends is in, to make
/// connections that share one.
pub fn tcpBucket(local: tcp.Endpoint, remote: tcp.Endpoint) usize {
    return connBucket(local, remote);
}

/// `cn`'s two ends are set: it can be found by them. With the lock held.
fn hashConn(cn: *Conn) void {
    const head = &conn_buckets[connBucket(cn.c.local, cn.c.remote)];
    cn.hash_prev = null;
    cn.hash_next = head.*;
    if (head.*) |next| next.hash_prev = cn;
    head.* = cn;
    cn.hashed = true;
}

fn unhashConn(cn: *Conn) void {
    if (!cn.hashed) return;
    if (cn.hash_prev) |p| p.hash_next = cn.hash_next else conn_buckets[connBucket(cn.c.local, cn.c.remote)] = cn.hash_next;
    if (cn.hash_next) |n| n.hash_prev = cn.hash_prev;
    cn.hashed = false;
}

/// The connection of these two ends. With the lock held.
fn findConn(local: tcp.Endpoint, remote: tcp.Endpoint) ?*Conn {
    var at = conn_buckets[connBucket(local, remote)];
    while (at) |cn| : (at = cn.hash_next) {
        if (cn.c.local.port == local.port and cn.c.remote.port == remote.port and cn.c.remote.addr == remote.addr and cn.c.local.addr == local.addr) return cn;
    }
    return null;
}

fn listenBucket(port: u16) *?*Listener {
    return &listen_buckets[port % LISTEN_BUCKETS];
}

fn findListener(port: u16) ?*Listener {
    var at = listenBucket(port).*;
    while (at) |l| : (at = l.hash_next) if (l.port == port) return l;
    return null;
}

/// The listener on `port` that takes what comes to the address `to`.
fn findListenerFor(port: u16, to: Ip) ?*Listener {
    const l = findListener(port) orelse return null;
    return if (l.addr == 0 or l.addr == to) l else null;
}

/// A free slot with buffers of its own; with none free, the slot of the
/// oldest connection nobody holds in TIME-WAIT (`tw_oldest`). With the
/// lock held.
fn allocConn() TcpError!*Conn {
    if (free_count == 0 and fresh_slots == MAX_CONNECTIONS) {
        const old = tw_oldest orelse return error.TooMany;
        freeConn(old);
        tcp_stats.time_wait_recycled += 1;
    }
    const i: usize = if (free_count != 0) blk: {
        free_count -= 1;
        break :blk free_slots[free_count];
    } else blk: {
        fresh_slots += 1;
        break :blk fresh_slots - 1;
    };
    const cn = &conns[i];
    conns_top = @max(conns_top, i + 1);
    const rx = heap.allocator.alloc(u8, BUFFER) catch {
        giveSlotBack(i);
        return error.OutOfMemory;
    };
    const tx = heap.allocator.alloc(u8, BUFFER) catch {
        heap.allocator.free(rx);
        giveSlotBack(i);
        return error.OutOfMemory;
    };
    cn.* = .{ .c = tcp.Connection.init(rx, tx), .used = true };
    cn.c.config = tcp_config;
    return cn;
}

/// `cn` sits out TIME-WAIT and nobody holds it: the newest of them.
fn twAdd(cn: *Conn) void {
    cn.in_tw = true;
    cn.tw_prev = tw_newest;
    cn.tw_next = null;
    if (tw_newest) |n| n.tw_next = cn else tw_oldest = cn;
    tw_newest = cn;
}

fn twRemove(cn: *Conn) void {
    if (cn.tw_prev) |p| p.tw_next = cn.tw_next else tw_oldest = cn.tw_next;
    if (cn.tw_next) |n| n.tw_prev = cn.tw_prev else tw_newest = cn.tw_prev;
    cn.in_tw = false;
}

/// The slot `i`, which `allocConn` took, is free again: nothing could be
/// allocated for it.
fn giveSlotBack(i: usize) void {
    free_slots[free_count] = @intCast(i);
    free_count += 1;
    while (conns_top != 0 and !conns[conns_top - 1].used) conns_top -= 1;
}

fn freeConn(cn: *Conn) void {
    if (cn.in_tw) twRemove(cn);
    unhashConn(cn);
    if (cn.listener) |l| {
        for (&l.queue) |*q| if (q.* == cn) {
            q.* = null;
        };
    }
    heap.allocator.free(cn.c.rx.buf);
    heap.allocator.free(cn.c.tx.buf);
    _ = cn.waiting.wakeAll(); // (nobody should be: whoever waits holds it)
    cn.* = .{};
    giveSlotBack((@intFromPtr(cn) - @intFromPtr(&conns[0])) / @sizeOf(Conn));
}

/// Bumped whenever the address, netmask or gateway change: a connection
/// whose `route_gen` is older looks for its next hop again.
var route_gen: u32 = 1;

fn routeChanged() void {
    route_gen +%= 1;
    if (route_gen == 0) route_gen = 1; // (0 is a connection's "never")
}

/// Where `cn`'s segments go now, with the lock held and never waiting
/// (`resolveLocked` waits, and must not be asked for every segment sent
/// under the lock, nor on the card's or TCP's thread). The next hop is
/// found again if the address or gateway changed (DHCP, `setAddress`);
/// its hardware address is what the ARP cache says now, so a new reply or
/// a gratuitous ARP is followed at the next segment. Gone from the cache
/// (pushed out by others, or the network changed), it is asked for again
/// without waiting, at most once a second, and the address known before
/// used meanwhile (unless the hop itself changed: then nothing goes until
/// the answer comes; TCP sends again). And when TCP's segments are not
/// getting through (two timeouts in a row, RFC 1122 3.3.1.4's negative
/// advice), ARP is asked again too, so a card replaced behind the same
/// address is found: the answer goes into the cache. (Linux confirms a
/// neighbour from TCP's forward progress and asks again when it goes
/// stale; this cache has no ages, so only the trouble is acted on.)
fn route(cn: *Conn, now: u64) union(enum) { loopback, card: packet.Mac, nowhere } {
    if (cn.loopback) return .loopback;
    if (cn.route_gen != route_gen) {
        const hop = nextHop(cn.c.remote.addr) orelse 0;
        if (hop != cn.hop) {
            cn.hop = hop;
            cn.mac = null;
            cn.arp_asked = 0;
        }
        cn.route_gen = route_gen;
    }
    const dev = device orelse return .nowhere;
    if (cn.hop != 0) {
        const known = arp.lookup(cn.hop);
        if (known) |m| cn.mac = m;
        if (known == null or cn.c.retries >= 2) {
            if (cn.arp_asked == 0 or now -| cn.arp_asked >= 1000) {
                cn.arp_asked = @max(now, 1);
                arpRequest(dev, cn.hop);
            }
        }
    }
    return if (cn.mac) |m| .{ .card = m } else .nowhere;
}

/// Everything `cn` has to say goes on the wire; then it is freed if it is
/// done and nobody holds it. With the lock held.
fn tcpPump(cn: *Conn) void {
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    const now = nowMs();
    // (Before any segment is written: an ARP request takes `out` too.)
    const to = route(cn, now);
    var sent: usize = 0;
    // (Bounded: a window's worth at a time; the rest when it is acknowledged.)
    while (sent < 64) : (sent += 1) {
        const len = cn.c.transmit(now, out[at..]) orelse break;
        if (cn.c.remote.addr == tcp_lose_to) continue;
        switch (to) {
            .loopback => ipSend(null, cn.c.local.addr, cn.c.remote.addr, packet.PROTO_TCP, len),
            .card => |m| ipSend(m, cn.c.local.addr, cn.c.remote.addr, packet.PROTO_TCP, len),
            // Nowhere to send it yet: lost on the way, as it may be on any
            // wire, and sent again.
            .nowhere => drop(),
        }
    }
    if (cn.on_change) |f| f(cn.ctx);
    _ = cn.waiting.wakeAll();
    if (cn.listener) |l| {
        if (!cn.arrived and (cn.c.state == .established or cn.c.state == .close_wait)) {
            cn.arrived = true; // one more to accept: an edge for its listener's socket
            l.arrived +%= 1;
        }
        if (l.on_change) |f| f(l.ctx);
        _ = l.waiting.wakeAll();
    }
    if (cn.c.state == .closed and (cn.orphan or cn.listener != null)) {
        freeConn(cn);
    } else if (cn.c.state == .time_wait and cn.orphan and cn.c.rx.buf.len != 0) {
        // Nobody holds it and nothing more is sent or taken in: all that
        // is left is to answer a FIN that comes again. Its buffers go
        // now, not when TIME-WAIT is over.
        heap.allocator.free(cn.c.rx.buf);
        heap.allocator.free(cn.c.tx.buf);
        cn.c.rx = .{ .buf = &.{} };
        cn.c.tx = .{ .buf = &.{} };
        twAdd(cn);
    }
    tcpRearmFor(cn, now);
}

/// What `out` holds after room for the Ethernet and IPv4 headers (`len`
/// bytes of the protocol `proto`: a TCP segment, a UDP datagram) goes
/// from `src` to `dst`: to the card at `mac`, or back to ourselves.
fn ipSend(mac: ?packet.Mac, src: Ip, dst: Ip, proto: u8, len: usize) void {
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    packet.writeIpv4(out[packet.ETH_HEADER..], src, dst, proto, nextId(), len);
    const to = mac orelse return loopSend(out[packet.ETH_HEADER .. at + len]);
    const dev = device orelse return drop();
    packet.writeEthernet(&out, to, dev.mac, packet.ETHERTYPE_IPV4);
    sendFrame(dev, out[0..@max(at + len, packet.ETH_MIN_FRAME)]);
}

/// When the one timer is set to go off (milliseconds, as `nowMs`; null:
/// it is not set). A connection whose deadline comes before that sets it
/// earlier (`tcpRearmFor`), without looking at the others; TCP's thread
/// sets it for the earliest deadline of all after each round
/// (`tcpRearmAll`). So a deadline that moved later costs at most a round
/// that finds nothing to do, and a segment never looks through the table.
var tcp_armed_at: ?u64 = null;

fn armTimer(at: u64, now: u64) void {
    _ = timer.cancel(&tcp_timer);
    tcp_armed_at = at;
    timer.add(&tcp_timer, timer.msToTicks(at -| now));
}

/// `cn`'s deadline may have changed: the timer goes off by then.
fn tcpRearmFor(cn: *const Conn, now: u64) void {
    const d = cn.c.nextDeadline() orelse return;
    if (tcp_armed_at) |a| if (a <= d) return;
    armTimer(d, now);
}

/// Set the one timer for the earliest deadline any connection has.
fn tcpRearmAll(now: u64) void {
    var earliest: ?u64 = null;
    for (conns[0..conns_top]) |*cn| {
        if (!cn.used) continue;
        const d = cn.c.nextDeadline() orelse continue;
        earliest = if (earliest) |e| @min(e, d) else d;
    }
    const at = earliest orelse {
        _ = timer.cancel(&tcp_timer);
        tcp_armed_at = null;
        return;
    };
    armTimer(at, now);
}

/// The timer's interrupt: the work is the thread's.
fn tcpTimerFired(_: *timer.Timer) void {
    tcp_due.store(true, .release);
    if (tcp_thread) |t| thread.wake(t);
}

/// TCP's thread: when the timer has fired, every connection whose
/// deadline has come says what it has to (a segment again, a probe) or
/// ends (TIME-WAIT over, given up).
fn tcpWorker() void {
    _ = cpu.saveAndDisableInterrupts(); // `block` wants them off
    while (true) {
        while (!tcp_due.swap(false, .acq_rel)) thread.block();
        cpu.restoreInterrupts(1 << 9);
        {
            const held = lock.acquire();
            defer unlock(held);
            loopDeliver(4 * LOOP_SLOTS);
            const now = nowMs();
            for (conns[0..conns_top]) |*cn| {
                if (!cn.used) continue;
                const d = cn.c.nextDeadline() orelse continue;
                if (d <= now) tcpPump(cn);
            }
            tcpRearmAll(now);
        }
        _ = cpu.saveAndDisableInterrupts();
    }
}

/// A free place in `l`'s queue.
fn freePlace(l: *Listener) ?*?*Conn {
    var free: ?*?*Conn = null;
    var used: usize = 0;
    for (&l.queue) |*q| {
        if (q.* == null) {
            if (free == null) free = q;
        } else used += 1;
    }
    return if (used < l.limit) free else null;
}

/// The most half-open connections `l` keeps (see `tcp_half_open_limit`).
pub fn halfOpenLimit(l: *const Listener) usize {
    return @min(tcp_half_open_limit, @max(1, l.limit / 2));
}

/// The connections in `l`'s queue that are not open yet.
fn halfOpen(l: *const Listener) usize {
    var n: usize = 0;
    for (l.queue) |q| {
        const cn = q orelse continue;
        n += @intFromBool(cn.c.state == .syn_received);
    }
    return n;
}

/// Where a connection from `peer` that came from the card at `from`
/// (null: from ourselves) sends: back there at first, and then where its
/// next hop is (`route`).
fn cameFrom(cn: *Conn, from: ?packet.Mac, peer: Ip) void {
    cn.loopback = from == null;
    cn.mac = from;
    cn.hop = if (from != null) nextHop(peer) orelse 0 else 0;
    cn.route_gen = route_gen;
}

/// Answer the SYN `s` that came to `l` with a cookie, keeping nothing.
fn synCookie(l: *Listener, local: tcp.Endpoint, remote: tcp.Endpoint, s: tcp.Segment, from: ?packet.Mac) void {
    const now = nowMs();
    const iss = tcp.cookie.make(&cookie_secret, local, remote, s.seq, s.mss orelse 536, now);
    l.cookie_at = now;
    tcp_stats.cookies_sent += 1;
    if (remote.addr == tcp_lose_to) return;
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    const len = tcp.cookie.writeSynAck(out[at..], s, local, remote, iss, BUFFER, now);
    ipSend(from, local.addr, remote.addr, packet.PROTO_TCP, len);
}

/// The acknowledgment `s` came to `l` for no connection: if it brings
/// back a cookie `l` sent lately, the connection is made now, in `l`'s
/// queue. True if it was a cookie (taken, or dropped for want of room:
/// the peer sends again, with the same cookie); false if not, and it is
/// answered as any segment for no connection.
fn cookieAck(l: *Listener, local: tcp.Endpoint, remote: tcp.Endpoint, s: tcp.Segment, from: ?packet.Mac) bool {
    const now = nowMs();
    const sent = l.cookie_at orelse return false;
    if (now -| sent >= tcp.cookie.LIFETIME) return false;
    const iss = s.ack -% 1;
    const mss = tcp.cookie.check(&cookie_secret, local, remote, s.seq -% 1, iss, now) orelse return false;
    const place = freePlace(l) orelse return true;
    const cn = allocConn() catch return true;
    cameFrom(cn, from, remote.addr);
    cn.listener = l;
    place.* = cn;
    tcp_stats.cookies_taken += 1;
    cn.c.acceptCookie(now, local, remote, s, iss, mss);
    hashConn(cn);
    // (It is open now; if the ACK was not taken after all, the connection
    // is not left half open with no timer to end it.)
    if (cn.c.state == .syn_received) cn.c.abort();
    tcpPump(cn);
    return true;
}

/// A TCP segment came in an IPv4 datagram for us, from the card at `from`
/// (null: from ourselves).
fn tcpIn(p: packet.Ipv4, from: ?packet.Mac) void {
    const s = tcp.parse(p.payload, p.src, p.dst) orelse return drop();
    const local: tcp.Endpoint = .{ .addr = p.dst, .port = s.dst_port };
    const remote: tcp.Endpoint = .{ .addr = p.src, .port = s.src_port };
    if (findConn(local, remote)) |cn| {
        // A new connection of the same two ends, to a listener, ends the
        // old one's TIME-WAIT if nobody holds it (as Linux): else the SYN
        // would be answered from TIME-WAIT, reset by the peer, and sent
        // again a second later.
        if (cn.orphan and cn.c.takesNewSyn(s) and findListenerFor(s.dst_port, p.dst) != null) {
            freeConn(cn);
            tcp_stats.time_wait_reopened += 1;
        } else {
            cn.c.receive(nowMs(), s);
            return tcpPump(cn);
        }
    }
    // A SYN for a listener: a connection of its own, if there is room in
    // the listener's queue, for another half-open one, and in the table.
    // Without room for half-open ones (or a slot in the table) it is
    // answered with a cookie and nothing is kept; with the queue full of
    // connections nobody accepted, nothing is said (as Linux), and the
    // peer's SYN comes again.
    if (s.flags.syn and !s.flags.ack and !s.flags.rst) {
        if (findListenerFor(s.dst_port, p.dst)) |l| {
            const place = freePlace(l) orelse return drop();
            if (halfOpen(l) >= halfOpenLimit(l)) return synCookie(l, local, remote, s, from);
            const cn = allocConn() catch return synCookie(l, local, remote, s, from);
            cn.c.accept(nowMs(), local, remote, s, initialSequence(local, remote));
            hashConn(cn);
            cameFrom(cn, from, remote.addr);
            cn.listener = l;
            place.* = cn;
            return tcpPump(cn);
        }
    }
    // An acknowledgment for a listener may bring a cookie back.
    if (s.flags.ack and !s.flags.syn and !s.flags.rst) {
        if (findListenerFor(s.dst_port, p.dst)) |l| {
            if (cookieAck(l, local, remote, s, from)) return;
        }
    }
    // For no connection and no listener: a reset says so.
    if (p.src == tcp_lose_to) return;
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    const len = tcp.writeReset(out[at..], s, p.src, p.dst) orelse return;
    ipSend(from, p.dst, p.src, packet.PROTO_TCP, len);
}

/// Wait on `queue` (a connection's, a listener's, a datagram socket's)
/// for something to happen to it, at most until `until` (nanoseconds of
/// the clock). False if that time has come. With the lock held; released
/// while waiting.
fn tcpWait(queue: *WaitQueue, until: u64) TcpError!bool {
    const t = clock.nanos();
    if (t >= until) return false;
    // What this thread sent to ourselves is taken in before it sleeps:
    // it may be what it is about to wait for.
    if (loop_count != 0) {
        loopDeliver(32);
        return true; // look again: something may have come of it
    }
    // (In pieces of at most a minute: `until` may be "never".)
    const ticks = @max(timer.msToTicks(@min((until - t) / std.time.ns_per_ms, 60_000)), 1);
    if (queue.waitTimeoutKillable(&lock, ticks) == .interrupted) return error.Interrupted;
    return true;
}

/// The time `ms` milliseconds from now, for `tcpWait`; never, for a wait
/// without an end (`FOREVER`).
pub const FOREVER = std.math.maxInt(u64);
fn deadline(ms: u64) u64 {
    return clock.nanos() +| (ms *| std.time.ns_per_ms);
}

fn tcpFailure(cn: *const Conn) TcpError {
    return switch (cn.c.err orelse return error.NotConnected) {
        .refused => error.Refused,
        .reset => error.Reset,
        .timed_out => error.TimedOut,
    };
}

/// Start a connection to `dst`:`port`, from `local_port` (0: a port is
/// chosen), without waiting for the peer's answer (`tcpAwaitOpen`). To
/// one of our own addresses it goes through the loopback queue;
/// elsewhere ARP is asked where the next hop is, which may take a
/// moment. From a thread. The connection is the caller's until `tcpClose`.
pub fn tcpOpen(dst: Ip, port: u16, local_port: u16) TcpError!*Conn {
    const held = lock.acquire();
    defer unlock(held);
    var mac: ?packet.Mac = null;
    var hop: Ip = 0;
    // (As the routing was before ARP was waited for: if it changed in
    // the meantime, the first segment looks again.)
    const gen = route_gen;
    const loopback = isLocal(dst);
    if (!loopback) {
        const dev = device orelse return error.NoDevice;
        hop = nextHop(dst) orelse return error.NoRoute;
        mac = resolveLocked(dev, hop, 3000) orelse return error.NoRoute;
    }
    const remote: tcp.Endpoint = .{ .addr = dst, .port = port };
    var local: tcp.Endpoint = .{ .addr = if (isLoopback(dst)) packet.ip(127, 0, 0, 1) else address, .port = local_port };
    if (local_port != 0) {
        if (findConn(local, remote) != null) return error.PortTaken;
    } else {
        // A port of ours no connection to that peer has: from the range
        // for such ports, starting somewhere nobody can tell.
        var tries: usize = 0;
        while (tries < 16384) : (tries += 1) {
            local.port = @intCast(49152 + (random.below(16384) + tries) % 16384);
            if (findConn(local, remote) == null and findListener(local.port) == null) break;
        } else return error.TooMany;
    }
    const cn = try allocConn();
    cn.loopback = loopback;
    cn.hop = hop;
    cn.route_gen = gen;
    cn.mac = mac;
    cn.c.connect(nowMs(), local, remote, initialSequence(local, remote));
    hashConn(cn);
    tcpPump(cn);
    return cn;
}

/// Wait up to `ms` for a connection `tcpOpen` started to be open; the
/// reason, if it is not to be (refused, no answer, a signal while waiting).
pub fn tcpAwaitOpen(cn: *Conn, ms: u64) TcpError!void {
    const held = lock.acquire();
    defer unlock(held);
    const until = deadline(ms);
    while (cn.c.state == .syn_sent or cn.c.state == .syn_received) {
        if (!try tcpWait(&cn.waiting, until)) return error.TimedOut;
    }
    if (cn.c.state == .closed) return tcpFailure(cn);
}

/// `tcpOpen` and `tcpAwaitOpen`: an open connection, or why not.
pub fn tcpConnect(dst: Ip, port: u16, ms: u64) TcpError!*Conn {
    const cn = try tcpOpen(dst, port, 0);
    tcpAwaitOpen(cn, ms) catch |e| {
        tcpClose(cn);
        return e;
    };
    return cn;
}

/// Take connections that come to `port` at the address `addr` (0: at any
/// of ours).
pub fn tcpListen(port: u16, addr: Ip) TcpError!*Listener {
    const held = lock.acquire();
    defer unlock(held);
    if (findListener(port) != null) return error.PortTaken;
    for (&listeners) |*l| {
        if (l.used) continue;
        const head = listenBucket(port);
        l.* = .{ .port = port, .addr = addr, .used = true, .hash_next = head.* };
        head.* = l;
        return l;
    }
    return error.TooMany;
}

/// A connection in `l`'s queue that is open (or was, and the peer has
/// closed it since). With the lock held.
fn acceptable(l: *Listener) ?*?*Conn {
    for (&l.queue) |*q| {
        const cn = q.* orelse continue;
        if (cn.c.state == .established or cn.c.state == .close_wait) return q;
    }
    return null;
}

/// The next connection that came to `l` and is open, waiting up to `ms`
/// for one (0: not at all, `error.WouldBlock`). The caller's until
/// `tcpClose`.
pub fn tcpAccept(l: *Listener, ms: u64) TcpError!*Conn {
    const held = lock.acquire();
    defer unlock(held);
    const until = deadline(ms);
    while (true) {
        if (acceptable(l)) |q| {
            const cn = q.*.?;
            q.* = null;
            cn.listener = null;
            return cn;
        }
        if (ms == 0) return error.WouldBlock;
        if (!try tcpWait(&l.waiting, until)) return error.TimedOut;
    }
}

/// Whether `tcpAccept` would find a connection now.
pub fn tcpAcceptReady(l: *Listener) bool {
    const held = lock.acquire();
    defer unlock(held);
    return acceptable(l) != null;
}

/// Stop listening: connections nobody accepted are reset.
pub fn tcpUnlisten(l: *Listener) void {
    const held = lock.acquire();
    defer unlock(held);
    l.on_change = null;
    _ = l.waiting.wakeAll();
    for (&l.queue) |*q| {
        const cn = q.* orelse continue;
        cn.c.abort();
        tcpPump(cn); // sends the reset and frees it
    }
    var at = listenBucket(l.port);
    while (at.*) |one| : (at = &one.hash_next) {
        if (one == l) {
            at.* = l.hash_next;
            break;
        }
    }
    l.* = .{};
}

/// Have `f(ctx)` called (with the stack's lock held) whenever something
/// about `cn` may have changed; null: no more.
pub fn tcpNotify(cn: *Conn, f: ?*const fn (usize) void, ctx: usize) void {
    const held = lock.acquire();
    defer unlock(held);
    cn.on_change = f;
    cn.ctx = ctx;
}

/// The same for a listener: a connection may be there to accept.
pub fn tcpListenerNotify(l: *Listener, f: ?*const fn (usize) void, ctx: usize) void {
    const held = lock.acquire();
    defer unlock(held);
    l.on_change = f;
    l.ctx = ctx;
}

/// What can be done with `cn` now, for `poll`.
pub const TcpStatus = struct {
    /// Still opening.
    opening: bool,
    /// There is something to read, or the end to be told of.
    readable: bool,
    /// There is room to write.
    writable: bool,
    /// The peer has closed its side.
    peer_closed: bool,
    /// Neither side can send any more.
    closed: bool,
    /// It ended by a reset, a refusal or a timeout.
    failed: ?TcpError,
};

pub fn tcpStatus(cn: *Conn) TcpStatus {
    const held = lock.acquire();
    defer unlock(held);
    const closed = cn.c.state == .closed or cn.c.state == .time_wait;
    return .{
        .opening = cn.c.state == .syn_sent or cn.c.state == .syn_received,
        .readable = cn.c.readable() != 0 or cn.c.peerClosed() or cn.c.state == .closed,
        .writable = cn.c.canSend() and cn.c.sendRoom() != 0,
        .peer_closed = cn.c.peerClosed(),
        .closed = closed,
        .failed = if (cn.c.err != null) tcpFailure(cn) else null,
    };
}

/// What a socket counts its edges by, for edge-triggered `epoll`
/// (`socket.zig`): how far what came has got (the FIN too), the room to
/// send, and the connection's state.
pub const TcpEdges = struct {
    received: u32 = 0,
    room: usize = 0,
    writable: bool = false,
    /// `tcp.State`, with bits for the FIN that came and an error.
    state: u16 = 0,
};

/// `TcpEdges` of `cn`, from a `tcpNotify` callback: with the lock held.
pub fn tcpEdgesLocked(cn: *Conn) TcpEdges {
    const room = cn.c.sendRoom();
    return .{
        .received = cn.c.rcv_nxt,
        .room = room,
        .writable = cn.c.canSend() and room != 0,
        .state = @as(u16, @intFromEnum(cn.c.state)) | @as(u16, @intFromBool(cn.c.peerClosed())) << 8 | @as(u16, @intFromBool(cn.c.err != null)) << 9,
    };
}

/// `Listener.arrived` of `l`, from a `tcpListenerNotify` callback: with
/// the lock held.
pub fn tcpArrivedLocked(l: *Listener) u64 {
    return l.arrived;
}

/// The bytes of `cn` that can be read now (`FIONREAD`).
pub fn tcpPending(cn: *Conn) usize {
    const held = lock.acquire();
    defer unlock(held);
    return cn.c.readable();
}

/// The two ends of `cn`: ours and the peer's.
pub fn tcpEnds(cn: *Conn) struct { local: tcp.Endpoint, remote: tcp.Endpoint } {
    const held = lock.acquire();
    defer unlock(held);
    return .{ .local = cn.c.local, .remote = cn.c.remote };
}

/// How many connections `l`'s queue holds (`listen`'s backlog): at least
/// one, at most `BACKLOG`. Those already there stay, also above a new,
/// lower number.
pub fn tcpBacklog(l: *Listener, n: usize) void {
    const held = lock.acquire();
    defer unlock(held);
    l.limit = std.math.clamp(n, 1, BACKLOG);
}

/// The keepalive times of `cn` (`TCP_KEEPIDLE`, `TCP_KEEPINTVL`,
/// `TCP_KEEPCNT`), in milliseconds and probes: how long it is quiet
/// before it is probed, how long between probes, and how many go
/// unanswered before it is given up. They count from now if keepalive
/// is on.
pub fn tcpKeepaliveTimes(cn: *Conn, idle_ms: u64, interval_ms: u64, count: u8) void {
    const held = lock.acquire();
    defer unlock(held);
    cn.c.config.keep_idle = idle_ms;
    cn.c.config.keep_interval = interval_ms;
    cn.c.config.keep_count = count;
    if (cn.c.keepalive) cn.c.setKeepalive(nowMs(), true);
    tcpRearmFor(cn, nowMs());
}

pub fn tcpKeepalive(cn: *Conn, on: bool) void {
    const held = lock.acquire();
    defer unlock(held);
    cn.c.setKeepalive(nowMs(), on);
    tcpRearmFor(cn, nowMs());
}

/// `TCP_NODELAY`: turned on, what Nagle's rule holds goes now.
pub fn tcpNodelay(cn: *Conn, on: bool) void {
    const held = lock.acquire();
    defer unlock(held);
    cn.c.setNodelay(on);
    tcpPump(cn);
}

/// `TCP_QUICKACK`: turned on, an acknowledgment that waits goes now.
pub fn tcpQuickack(cn: *Conn, on: bool) void {
    const held = lock.acquire();
    defer unlock(held);
    cn.c.setQuickack(on);
    tcpPump(cn);
}

/// What `TCP_QUICKACK` reads back.
pub fn tcpQuickackOn(cn: *Conn) bool {
    const held = lock.acquire();
    defer unlock(held);
    return cn.c.quickack();
}

/// Queue what fits of `data` to be sent, without waiting; how much.
pub fn tcpSend(cn: *Conn, data: []const u8) TcpError!usize {
    const held = lock.acquire();
    defer unlock(held);
    if (!cn.c.canSend()) return tcpFailure(cn);
    const n = cn.c.send(data);
    if (n != 0) tcpPump(cn);
    return n;
}

/// Take what has come, without waiting; how much. 0 with `closed.*` set
/// if the peer has closed and everything was read.
pub fn tcpRecv(cn: *Conn, buf: []u8, closed: *bool) TcpError!usize {
    return tcpRecvOrPeek(cn, buf, closed, false);
}

/// `tcpRecv`, or with `peek` the same bytes left where they are.
pub fn tcpRecvOrPeek(cn: *Conn, buf: []u8, closed: *bool, peek: bool) TcpError!usize {
    const held = lock.acquire();
    defer unlock(held);
    closed.* = false;
    const n = if (peek) cn.c.peek(buf) else cn.c.recv(buf);
    if (n != 0) {
        if (!peek) tcpPump(cn); // the window has opened: the peer may be told
        return n;
    }
    if (cn.c.peerClosed()) {
        closed.* = true;
        return 0;
    }
    if (cn.c.state == .closed) {
        // Ended without the peer's FIN: by its reset, or because we gave
        // up; or we closed it ourselves, and there is simply no more.
        if (cn.c.err == null) closed.* = true;
        return if (cn.c.err == null) 0 else tcpFailure(cn);
    }
    return 0;
}

/// Send all of `data`, waiting for room up to `ms`. From a thread.
pub fn tcpWrite(cn: *Conn, data: []const u8, ms: u64) TcpError!void {
    const until = deadline(ms);
    var done: usize = 0;
    while (done < data.len) {
        done += try tcpSend(cn, data[done..]);
        if (done == data.len) break;
        const held = lock.acquire();
        defer unlock(held);
        if (cn.c.canSend() and cn.c.sendRoom() == 0 and !try tcpWait(&cn.waiting, until)) return error.TimedOut;
    }
}

/// Read at least one byte into `buf`, waiting up to `ms`; how many. 0
/// when the peer has closed and everything was read. From a thread.
pub fn tcpRead(cn: *Conn, buf: []u8, ms: u64) TcpError!usize {
    const until = deadline(ms);
    while (true) {
        var closed = false;
        const n = try tcpRecv(cn, buf, &closed);
        if (n != 0 or closed) return n;
        const held = lock.acquire();
        defer unlock(held);
        if (cn.c.readable() == 0 and !cn.c.peerClosed() and cn.c.state != .closed and !try tcpWait(&cn.waiting, until)) return error.TimedOut;
    }
}

/// Whether something listens on `port`.
pub fn tcpListening(port: u16) bool {
    const held = lock.acquire();
    defer unlock(held);
    return findListener(port) != null;
}

/// A port nothing listens on, from the range for ports nobody asked for.
pub fn tcpFreePort() u16 {
    const held = lock.acquire();
    defer unlock(held);
    var tries: usize = 0;
    while (true) : (tries += 1) {
        const port: u16 = @intCast(49152 + (random.below(16384) + tries) % 16384);
        if (findListener(port) == null or tries >= 16384) return port;
    }
}

/// Wait until `cn` has room to write (`.room`) or something to read
/// (`.data`), or can never have: its end, which the next call reports.
/// A signal ends the wait.
pub fn tcpAwait(cn: *Conn, what: enum { room, data }) TcpError!void {
    const held = lock.acquire();
    defer unlock(held);
    while (true) {
        switch (what) {
            .room => if (!cn.c.canSend() or cn.c.sendRoom() != 0) return,
            .data => if (cn.c.readable() != 0 or cn.c.peerClosed() or cn.c.state == .closed) return,
        }
        _ = try tcpWait(&cn.waiting, FOREVER);
    }
}

/// Close our side and keep the connection: what is queued is still sent,
/// then a FIN; the peer may go on sending (`shutdown(SHUT_WR)`).
pub fn tcpShutdown(cn: *Conn) void {
    const held = lock.acquire();
    defer unlock(held);
    cn.c.close();
    tcpPump(cn);
}

/// Let go of `cn`: what is queued is still sent, then our side is closed
/// in order, and the slot is freed when the protocol is done. If there
/// is data the caller never read, the peer is reset instead (it is told
/// that what it sent was not taken, as Linux does).
pub fn tcpClose(cn: *Conn) void {
    const held = lock.acquire();
    defer unlock(held);
    cn.on_change = null;
    if (cn.c.readable() != 0) cn.c.abort() else cn.c.close();
    cn.orphan = true;
    tcpPump(cn);
}

/// For tests: the segment `s` comes from `src` to `dst` as if from the
/// wire (no options beyond a SYN's, no data). Its answers go where its
/// source is: to the loopback queue, or nowhere for `tcp_lose_to`.
pub fn tcpInject(src: Ip, dst: Ip, s: tcp.Segment) void {
    const held = lock.acquire();
    defer unlock(held);
    var buf: [tcp.HEADER + tcp.MAX_OPTIONS]u8 = undefined;
    const len = tcp.write(&buf, .{
        .src_port = s.src_port,
        .dst_port = s.dst_port,
        .seq = s.seq,
        .ack = s.ack,
        .flags = s.flags,
        .window = s.window,
        .mss = s.mss,
        .wscale = s.wscale,
        .ts = s.ts,
        .sack_permitted = s.sack_permitted,
    }, src, dst);
    tcpIn(.{ .src = src, .dst = dst, .proto = packet.PROTO_TCP, .ttl = 64, .id = 0, .payload = buf[0..len] }, null);
}

/// For tests: every connection nobody holds that sits out TIME-WAIT
/// ends it now, as if the wait had run out.
pub fn tcpEndTimeWaits() void {
    const held = lock.acquire();
    defer unlock(held);
    while (tw_oldest) |cn| freeConn(cn);
}

/// Connections in the table (for tests: none are left behind).
pub fn tcpCount() usize {
    const held = lock.acquire();
    defer unlock(held);
    var n: usize = 0;
    for (conns[0..conns_top]) |*cn| n += @intFromBool(cn.used);
    return n;
}

/// One connection of the table, as a report shows it.
pub const ConnReport = struct {
    state: tcp.State,
    local: tcp.Endpoint,
    remote: tcp.Endpoint,
    /// Nobody holds it any more: it is only waiting for the protocol.
    orphan: bool,
    /// Not accepted yet.
    queued: bool,
    /// Bytes written and not acknowledged, bytes that came and were not
    /// read, and how often the oldest segment has been sent again.
    unacknowledged: usize,
    unread: usize,
    retries: u8,
};

/// The connections there are, up to `into.len` of them; how many were
/// written. For a report of what is still there when nothing should be
/// (a test's, a crash's): which one, in which state, waiting for what.
pub fn tcpReport(into: []ConnReport) usize {
    const held = lock.acquire();
    defer unlock(held);
    var n: usize = 0;
    for (conns[0..conns_top]) |*cn| {
        if (!cn.used) continue;
        if (n == into.len) break;
        into[n] = .{
            .state = cn.c.state,
            .local = cn.c.local,
            .remote = cn.c.remote,
            .orphan = cn.orphan,
            .queued = cn.listener != null,
            .unacknowledged = cn.c.tx.len,
            .unread = cn.c.rx.len,
            .retries = cn.c.retries,
        };
        n += 1;
    }
    return n;
}

/// Whether ARP has said where `a` is (for tests).
pub fn knows(a: Ip) bool {
    const held = lock.acquire();
    defer unlock(held);
    return arp.lookup(a) != null;
}

/// Where ARP has said `a` is, if it has (for tests that make frames).
pub fn macOf(a: Ip) ?packet.Mac {
    const held = lock.acquire();
    defer unlock(held);
    return arp.lookup(a);
}
