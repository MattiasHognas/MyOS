//! The network stack's kernel half: one device (`netdev.zig`), one IPv4
//! address, and what comes in handled on the device's thread.
//!
//! The address is asked for with DHCP (`configure`); until a server has
//! answered it is what is set here: 10.0.2.15/24 with the gateway
//! 10.0.2.2, which is what QEMU's user networking gives. ARP requests
//! for the address are answered and every ARP reply for it is kept
//! (`packet.ArpCache`); ICMP echo requests are answered; an IPv4
//! datagram is sent to its next hop (on the subnet, or the gateway) once
//! ARP has said where that is. UDP datagrams go to whoever has taken
//! their port (`udpBind`): the DHCP client for now, sockets next.
//! `ping` is the kernel's own use, and the tests'.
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

pub const Ip = packet.Ip;

pub var address: Ip = packet.ip(10, 0, 2, 15);
pub var netmask: Ip = packet.ip(255, 255, 255, 0);
pub var gateway: Ip = packet.ip(10, 0, 2, 2);
/// The name server DHCP named (0: none); for `/etc/resolv.conf`.
pub var dns: Ip = 0;
/// Seconds the address is ours, as DHCP said (0: not from DHCP).
pub var lease_seconds: u32 = 0;

var lock: SpinLock = .{ .rank = .net_stack };
var device: ?*const netdev.Device = null;
var arp: packet.ArpCache = .{};
/// Threads waiting for an ARP reply or an echo reply.
var waiters: WaitQueue = .{};
var out: [1514]u8 = undefined;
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
pub var stats: struct { received: u64 = 0, dropped: u64 = 0, sent: u64 = 0 } = .{};

/// Take `dev` as the stack's device: what it receives comes here.
pub fn init(dev: *const netdev.Device) void {
    device = dev;
    netdev.receiver = receive;
}

/// A frame came in on `dev` (in its interrupt).
pub fn receive(dev: *const netdev.Device, frame: []const u8) void {
    const held = lock.acquire();
    defer lock.release(held);
    stats.received += 1;
    const eth = packet.parseEthernet(frame) orelse return drop();
    switch (eth.ethertype) {
        packet.ETHERTYPE_ARP => arpIn(dev, packet.parseArp(eth.payload) orelse return drop()),
        packet.ETHERTYPE_IPV4 => {
            const p = packet.parseIpv4(eth.payload) orelse return drop();
            // To us, or to everyone; and while there is no address yet
            // (DHCP is asking for one), whatever the card took in: the
            // server may answer to the address it is about to give.
            const ours = p.dst == address and address != 0;
            if (!ours and address != 0 and !isBroadcast(p.dst)) return drop();
            // Whoever sends to us is where it says it is: no ARP needed
            // to answer.
            if (ours and sameSubnet(p.src)) arp.insert(p.src, eth.src);
            switch (p.proto) {
                packet.PROTO_ICMP => if (ours) icmpIn(p, eth.src) else drop(),
                packet.PROTO_UDP => udpIn(p),
                else => drop(),
            }
        },
        else => drop(),
    }
}

fn drop() void {
    stats.dropped += 1;
}

fn sameSubnet(a: Ip) bool {
    return a & netmask == address & netmask;
}

/// Everyone on this network: the limited broadcast, or the subnet's.
fn isBroadcast(a: Ip) bool {
    return a == packet.IP_BROADCAST or (address != 0 and a == (address | ~netmask));
}

fn udpIn(p: packet.Ipv4) void {
    const u = packet.parseUdp(p.payload, p.src, p.dst) orelse return drop();
    for (udp_ports) |slot| {
        const s = slot orelse continue;
        if (s.port == u.dst_port) return s.handler(p.src, u.src_port, u.data);
    }
    drop(); // nobody has the port (an ICMP "port unreachable" comes with sockets)
}

pub const UdpError = error{ PortTaken, NoPorts, NoDevice, TooLong, NoRoute };

/// Have `handler` take the datagrams that come for `port`.
pub fn udpBind(port: u16, handler: UdpHandler) UdpError!void {
    const held = lock.acquire();
    defer lock.release(held);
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
    defer lock.release(held);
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
    defer lock.release(held);
    return udpSendLocked(dst, src_port, dst_port, data);
}

fn udpSendLocked(dst: Ip, src_port: u16, dst_port: u16, data: []const u8) UdpError!void {
    const dev = device orelse return error.NoDevice;
    const udp_at = packet.ETH_HEADER + packet.IP_HEADER;
    if (data.len > out.len - udp_at - packet.UDP_HEADER) return error.TooLong;
    const mac = if (isBroadcast(dst))
        packet.BROADCAST
    else
        resolveLocked(dev, if (sameSubnet(dst)) dst else gateway, 1000) orelse return error.NoRoute;
    packet.writeEthernet(&out, mac, dev.mac, packet.ETHERTYPE_IPV4);
    const len = packet.writeUdp(out[udp_at..], address, dst, src_port, dst_port, data);
    packet.writeIpv4(out[packet.ETH_HEADER..], address, dst, packet.PROTO_UDP, nextId(), len);
    sendFrame(dev, out[0..@max(udp_at + len, packet.ETH_MIN_FRAME)]);
}

// ---------------------------------------------------------------------------
// DHCP: asking for the address

const dhcp = packet.dhcp;

/// The exchange going on (`configure`): its number, and the server's last
/// answer in it.
var dhcp_xid: u32 = 0;
var dhcp_reply: ?dhcp.Reply = null;

fn dhcpIn(_: Ip, src_port: u16, data: []const u8) void {
    if (src_port != dhcp.SERVER_PORT) return;
    const dev = device orelse return;
    dhcp_reply = dhcp.parseReply(data, dhcp_xid, dev.mac) orelse return;
    _ = waiters.wakeAll();
}

/// Send `message` (written by `write` into a buffer) to every DHCP server
/// and wait for an answer of kind `want`, sending again each second, for
/// `ms` in all. With the lock held; released while waiting.
fn dhcpExchange(message: []const u8, want: dhcp.Kind, ms: u64) ?dhcp.Reply {
    const until = clock.nanos() + ms * std.time.ns_per_ms;
    var again: u64 = 0;
    dhcp_reply = null;
    while (clock.nanos() < until) {
        if (dhcp_reply) |r| {
            if (r.kind == want or r.kind == .nak) return r;
            dhcp_reply = null; // an answer to an earlier message
        }
        if (clock.nanos() >= again) {
            udpSendLocked(packet.IP_BROADCAST, dhcp.CLIENT_PORT, dhcp.SERVER_PORT, message) catch return null;
            again = clock.nanos() + std.time.ns_per_s;
        }
        _ = waiters.waitTimeoutKillable(&lock, timer.msToTicks(20));
    }
    return null;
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
    defer lock.release(held);
    const dev = device orelse return false;
    const before = .{ address, netmask, gateway };
    address = 0;
    // A number for the exchange nobody else on the wire is likely to use.
    dhcp_xid = @truncate(clock.nanos() ^ std.mem.readInt(u32, dev.mac[2..6], .big));
    defer dhcp_xid = 0;
    var message: [dhcp.MIN_LEN]u8 = undefined;
    const got: ?dhcp.Reply = blk: {
        var len = dhcp.writeDiscover(&message, dhcp_xid, dev.mac);
        const offer = dhcpExchange(message[0..len], .offer, ms) orelse break :blk null;
        if (offer.kind != .offer or offer.address == 0) break :blk null;
        len = dhcp.writeRequest(&message, dhcp_xid, dev.mac, offer.address, offer.server);
        const ack = dhcpExchange(message[0..len], .ack, ms) orelse break :blk null;
        if (ack.kind != .ack or ack.address != offer.address) break :blk null;
        break :blk ack;
    };
    const r = got orelse {
        address, netmask, gateway = before;
        return false;
    };
    address = r.address;
    // A server that names no netmask: the address's old class would be
    // the rule; a /24 is what such servers mean in practice.
    netmask = if (r.netmask != 0) r.netmask else packet.ip(255, 255, 255, 0);
    gateway = r.router;
    dns = r.dns;
    lease_seconds = r.lease;
    arp = .{}; // another network, maybe: nothing known of it yet
    return true;
}

fn arpIn(dev: *const netdev.Device, a: packet.Arp) void {
    if (a.target_ip != address) return;
    arp.insert(a.sender_ip, a.sender_mac);
    _ = waiters.wakeAll();
    if (a.op != packet.ARP_REQUEST) return;
    @memset(out[0..packet.ETH_MIN_FRAME], 0);
    packet.writeEthernet(&out, a.sender_mac, dev.mac, packet.ETHERTYPE_ARP);
    packet.writeArp(out[packet.ETH_HEADER..], .{ .op = packet.ARP_REPLY, .sender_mac = dev.mac, .sender_ip = address, .target_mac = a.sender_mac, .target_ip = a.sender_ip });
    sendFrame(dev, out[0..packet.ETH_MIN_FRAME]);
}

fn icmpIn(p: packet.Ipv4, from_mac: packet.Mac) void {
    const e = packet.parseIcmp(p.payload) orelse return drop();
    switch (e.type) {
        packet.ICMP_ECHO_REQUEST => {
            // The reply, with what the request carried.
            const dev = device orelse return;
            if (e.data.len > out.len - packet.ETH_HEADER - packet.IP_HEADER - packet.ICMP_HEADER) return drop();
            packet.writeEthernet(&out, from_mac, dev.mac, packet.ETHERTYPE_IPV4);
            const icmp_at = packet.ETH_HEADER + packet.IP_HEADER;
            const len = packet.writeIcmpEcho(out[icmp_at..], packet.ICMP_ECHO_REPLY, e.id, e.seq, e.data);
            packet.writeIpv4(out[packet.ETH_HEADER..], address, p.src, packet.PROTO_ICMP, nextId(), len);
            sendFrame(dev, out[0..@max(icmp_at + len, packet.ETH_MIN_FRAME)]);
        },
        packet.ICMP_ECHO_REPLY => {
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
            @memset(out[0..packet.ETH_MIN_FRAME], 0);
            packet.writeEthernet(&out, packet.BROADCAST, dev.mac, packet.ETHERTYPE_ARP);
            packet.writeArp(out[packet.ETH_HEADER..], .{ .op = packet.ARP_REQUEST, .sender_mac = dev.mac, .sender_ip = address, .target_mac = @splat(0), .target_ip = next });
            sendFrame(dev, out[0..packet.ETH_MIN_FRAME]);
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
    defer lock.release(held);
    const dev = device orelse return false;
    const next = if (sameSubnet(dst)) dst else gateway;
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

/// Whether ARP has said where `a` is (for tests).
pub fn knows(a: Ip) bool {
    const held = lock.acquire();
    defer lock.release(held);
    return arp.lookup(a) != null;
}
