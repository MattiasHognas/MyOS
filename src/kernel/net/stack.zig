//! The network stack's kernel half: one device (`netdev.zig`), one IPv4
//! address, and what comes in handled in the device's interrupt.
//!
//! For now the address is set, not asked for: 10.0.2.15/24 with the
//! gateway 10.0.2.2, which is what QEMU's user networking gives (DHCP is
//! the next step). ARP requests for the address are answered and every
//! ARP reply for it is kept (`packet.ArpCache`); ICMP echo requests are
//! answered; an IPv4 datagram is sent to its next hop (on the subnet, or
//! the gateway) once ARP has said where that is. `ping` is the kernel's
//! own use, and the tests'.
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
            if (p.dst != address) return drop();
            // Whoever sends to us is where it says it is: no ARP needed
            // to answer.
            if (sameSubnet(p.src)) arp.insert(p.src, eth.src);
            switch (p.proto) {
                packet.PROTO_ICMP => icmpIn(p, eth.src),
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

/// Whether ARP has said where `a` is (for tests).
pub fn knows(a: Ip) bool {
    const held = lock.acquire();
    defer lock.release(held);
    return arp.lookup(a) != null;
}
