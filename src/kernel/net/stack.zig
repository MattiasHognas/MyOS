//! The network stack's kernel half: the card (`netdev.zig`) and the
//! interfaces beside it (`links.zig`), each with one IPv4 address of its
//! own (`Iface`, the card's `card`), and what comes in handled on the
//! thread that took it.
//!
//! The card's address is asked for with DHCP (`configure`, and the lease kept
//! with `maintainLease`), or set by hand (`setAddress`); until then there
//! is none (0), and only the loopback addresses work. Every interface
//! beside the card that has a link and wants DHCP (a Wi-Fi station's)
//! has its address asked for and kept the same way, by a thread of its
//! own (`linkKeeper`), its lease in its slot (`Dhcp`). ARP requests for
//! the address are answered and every ARP reply for it is kept
//! (`packet.ArpCache`); ICMP echo requests are answered; an IPv4
//! datagram is sent to its next hop (on the subnet, or the gateway) once
//! ARP has said where that is; a TCP connection looks at its next hop
//! again before its segments go (`route`), without waiting, so it follows
//! new ARP answers and a changed gateway. UDP datagrams go to whoever has taken
//! their port (`udpBind`), to the DHCP exchange of the interface they
//! came on (`dhcpIn`), or to sockets. `ping` is
//! the kernel's own use, and the tests'. While the card's link is down
//! nothing goes to it, and when it comes back TCP sends again at once and
//! the lease is renewed (`linkChanged`).
//!
//! Locks (`docs/locking.md`), outermost first; the lock order checks
//! every one of these rules where it can:
//!
//! - A TCP connection's own (`Conn.lock`, rank `net_conn`): its protocol
//!   state and buffers, where its segments go, its wait queue and its
//!   socket's callback. Taken by the calls on it, by a segment that came
//!   for it and by TCP's thread. Never two at once: a lock of a rank is
//!   never taken while one of the same rank is held.
//! - The stack's (`lock`, rank `net_stack`): the address, ARP, ICMP,
//!   UDP's ports and sockets, reassembly, DHCP, the frame buffer `out`;
//!   the table of connections (its slots, the hash of their ends, the
//!   TIME-WAIT list, their references), the listeners with their accept
//!   queues, and the one timer. Held to find, add or remove a connection,
//!   never across a connection's work; a connection's lock may take it
//!   (its next hop, its listener, its end, the timer), never the other
//!   way round.
//! - A CPU's loopback queue's (`NetCpu.lock`, rank `net_loop`): the
//!   datagrams that CPU sent to the machine itself. Innermost of the
//!   three; the card's transmit queue (a condition lock) comes after.
//!
//! What one connection of ours sends to another goes into the sending
//! CPU's loopback queue, its lock held, and is taken in once that lock
//! is let go, on that CPU before interrupts come back (`connUnlock`,
//! `unlock`): a call that sends to ourselves finds what it sent taken in,
//! and the answers, when it returns, and two connections are never locked
//! together. One taker at a time for each queue (`NetCpu.draining`), so
//! a connection's segments are taken in the order they were sent.
//!
//! A connection is found under the stack's lock, and a reference to it
//! taken (`Conn.refs`) before that lock is let go and the connection's
//! taken: whoever holds a connection's lock holds a reference to it, a
//! program's hold being one. Done (closed, and nobody holds it), it leaves
//! the tables (`markDead`); its slot is freed with the last reference
//! (`unref`), so never while anyone could take its lock.
//!
//! A connection's segments are written in a buffer of the CPU's own
//! (`NetCpu.frame`), the stack's in `out` (a frame on the stack of
//! whatever was interrupted would take 1.5 KiB of it).
//!
//! Beside the card, the interfaces of `links.zig` (a Wi-Fi station's
//! `wlan0`) carry IPv4 once DHCP gives one an address or a program does
//! through route netlink (`changeOther`, as `ip address add` does). Every interface is
//! an `Iface` alike, the card's the first: its address, netmask, its own
//! default route with a metric, and an ARP cache of its own; only the
//! way its frames go out differs (`sendOn`). A datagram goes out on the interface its
//! route names (`routeTo`: the longest prefix of the subnets, then the
//! default route of the lowest metric, the card's first), from that
//! interface's address. What such an interface sends waits in a queue of
//! frames (`TxRing`) and is handed to its driver by a thread of the
//! stack's, with no lock held: its driver takes a mutex of its own, which
//! no spinlock may be held across. While no interface beside the card has
//! an address, everything goes the way it went with the card alone.

const std = @import("std");

const packet = @import("packet.zig");
const netdev = @import("netdev.zig");
const links = @import("links.zig");
const SpinLock = @import("../sync/spinlock.zig").SpinLock;
const Mutex = @import("../sync/mutex.zig").Mutex;
const io = @import("../io.zig");
const timer = @import("../timer.zig");
const clock = @import("../clock.zig");
const heap = @import("../heap.zig");
const random = @import("../random.zig");
const thread = @import("../thread.zig");
const cpu = @import("../../arch/x86_64/cpu.zig");
const percpu = @import("../../arch/x86_64/percpu.zig");
const acpi = @import("../../firmware/acpi.zig");

pub const Ip = packet.Ip;

var lock: SpinLock = .{ .rank = .net_stack };
var device: ?*const netdev.Device = null;
/// Threads waiting for an ARP reply or an echo reply.
var waiters: io.Queue = .{};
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

/// Frames and datagrams counted, for tests and `/proc` later. Added to
/// atomically (`count`): a connection's segments are counted with only
/// its own lock held.
pub var stats: struct { received: u64 = 0, dropped: u64 = 0, sent: u64 = 0, unreachable_sent: u64 = 0, reassembled: u64 = 0, arp_asked: u64 = 0 } = .{};

/// The loopback queues, counted: system calls that waited at their end
/// for another CPU's taking-in (`settleLoopback`), the time that took in
/// all and the longest.
pub var loop_stats: struct { settled: u64 = 0, settle_ns: u64 = 0, settle_longest_ns: u64 = 0 } = .{};

fn count(field: *u64) void {
    _ = @atomicRmw(u64, field, .Add, 1, .monotonic);
}

/// Datagrams that come in fragments are put back together here (from the
/// wire: over loopback nothing is fragmented). Four at a time, each in a
/// static buffer of its own for the largest there is: 270 KiB in all,
/// never more (Linux lets fragments take up to 4 MiB). The bytes held are
/// limited by the buffers, so the table's own limit is set to them.
const REASSEMBLY_SLOTS = 4;
var reassembly_slots: [REASSEMBLY_SLOTS]packet.reassembly.Slot = @splat(.{});
var fragments: packet.reassembly.Table = .{ .slots = &reassembly_slots, .max_bytes = REASSEMBLY_SLOTS * packet.reassembly.MAX_DATA };

/// Take `dev` as the stack's device: what it receives comes here, and so
/// does what its link does.
pub fn init(dev: *const netdev.Device) void {
    card.mac = dev.mac;
    device = dev;
    carrier.store(dev.link_up(), .release);
    netdev.receiver = receive;
    netdev.link_listener = linkChanged;
}

/// Whether the device's link is up (the cable in), as it last said. While
/// it is down nothing is sent to it (`sendFrame`): what would go is lost
/// on the way, as on Linux, whose card's queue is replaced by one that
/// drops everything (`noop_qdisc`) until the link comes back.
var carrier: std.atomic.Value(bool) = .init(true);

/// Whether the card's cable is in, as it last told.
pub fn linkIsUp() bool {
    return carrier.load(.acquire);
}

/// The device's link went down or came up (from its thread, no lock held).
///
/// Down: what ARP knew is forgotten, as Linux does (`neigh_carrier_down`):
/// the cable may come back on another network. Sending goes on and is
/// lost (a datagram is reported sent, as on Linux; TCP sends again).
///
/// Up: every TCP connection waiting to send something again does so now,
/// not when its backed-off timer says (up to two minutes later; Linux
/// waits for it): what was lost while the cable was out is all that TCP
/// resends, and it goes at once. And a lease DHCP gave is renewed at once
/// (`Dhcp.verify`), as DHCP clients do when a link comes back (`dhcpcd`,
/// `systemd-networkd`; RFC 4436): the cable may be in another network
/// now, whose server says no.
pub fn linkChanged(_: *const netdev.Device, up: bool) void {
    defer tellChange();
    {
        const held = lock.acquire();
        defer unlock(held);
        if (carrier.load(.acquire) == up) return;
        carrier.store(up, .release);
        if (!up) {
            card.arp = .{};
        } else {
            linkCameLocked(0);
        }
        _ = waiters.endAll(0); // (those waiting for ARP or an echo look again)
    }
    if (up) tcpLinkUp(nowMs());
}

/// The link of the interface in slot `ifc` came up: a lease DHCP gave is
/// renewed now; with none, whoever keeps asking for one asks now
/// (`keepAddressOn`), not when its wait is over. With the lock held.
fn linkCameLocked(ifc: u8) void {
    const d = &dhcps[ifc];
    if (d.lease != null) d.verify = true else d.link_came = true;
    _ = d.waiters.endAll(0);
}

/// The link came back: each connection that waits to send something again
/// sends it now (`tcp.Connection.linkUp`). A few at a time, each with its
/// lock and a reference taken under the stack's lock, as `tcpTimers`.
fn tcpLinkUp(now: u64) void {
    const top = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        break :blk conns_top;
    };
    var i: usize = 0;
    while (i < top) {
        var batch: [16]*Conn = undefined;
        var n: usize = 0;
        {
            const held = lock.acquire();
            defer lock.release(held);
            while (i < top and n < batch.len) : (i += 1) {
                const cn = &conns[i];
                if (!cn.used or cn.dead) continue;
                ref(cn);
                batch[n] = cn;
                n += 1;
            }
        }
        for (batch[0..n]) |cn| {
            const held = connLock(cn);
            if (cn.c.linkUp(now)) cn.link_resends +%= 1;
            tcpPump(cn);
            connUnlock(cn, held);
            unref(cn);
        }
    }
}

/// Start the stack itself, card or no card: the loopback address works
/// without one. Once, at boot, before `init`, and before the other CPUs
/// come up: what each will have of the stack's own is made now, for as
/// many as the firmware names (`NetCpu`).
pub fn start() void {
    for (0..@min(@max(acpi.cpu_count, 1), percpu.MAX_CPUS)) |i| _ = makeNetCpu(i);
    tcpInit();
    links.ip_receiver = receiveOn;
    links.ip_listener = otherLinkChanged;
    links.down_listener = otherGoingDown;
}

/// A frame came in on `dev` (in its interrupt). Everything but TCP is
/// handled with the stack's lock held; a TCP segment is taken in after
/// it is let go (`tcpIn`), with its connection's.
pub fn receive(_: *const netdev.Device, frame: []const u8) void {
    var whole: ?[]u8 = null;
    const segment = blk: {
        const held = lock.acquire();
        defer unlock(held);
        break :blk receiveLocked(card, frame, &whole);
    };
    if (segment) |s| tcpIn(s.p, s.from);
    if (whole) |w| giveBytes(w);
}

/// A frame came in on the interface beside the card numbered `ifindex`
/// (`links.deliver`, from its driver's thread, no spinlock held). Taken
/// in as the card's are, if the interface has an address; else it is
/// not the stack's (the packet sockets have it).
pub fn receiveOn(ifindex: u32, frame: []const u8) void {
    if (@atomicLoad(usize, &others_used, .acquire) == 0) return;
    var whole: ?[]u8 = null;
    const segment = blk: {
        const held = lock.acquire();
        defer unlock(held);
        const ifc = otherByIndex(ifindex) orelse break :blk null;
        break :blk receiveLocked(ifaceAt(ifc).?, frame, &whole);
    };
    if (segment) |s| tcpIn(s.p, s.from);
    if (whole) |w| giveBytes(w);
}

/// Where a frame came from or goes to on the wire: a hardware address on
/// an interface (`ifc`: its slot in `ifaces`, 0 the card's).
pub const Hw = struct { mac: packet.Mac, ifc: u8 = 0 };

/// A TCP segment that came from the wire, to be taken in.
const Arrived = struct { p: packet.Ipv4, from: Hw };

/// `receive` with the stack's lock held, for what came on the interface
/// `f`: a TCP segment that is ours is given back, to be taken in without
/// it. Its bytes are the frame's; one that came in fragments is copied
/// into `whole.*` first (from the heap, the caller frees it), as the
/// table it was put together in is the lock's.
fn receiveLocked(f: *Iface, frame: []const u8, whole: *?[]u8) ?Arrived {
    count(&stats.received);
    const eth = packet.parseEthernet(frame) orelse return dropped();
    const from: Hw = .{ .mac = eth.src, .ifc = f.slot() };
    switch (eth.ethertype) {
        packet.ETHERTYPE_ARP => arpIn(f, packet.parseArp(eth.payload) orelse return dropped()),
        packet.ETHERTYPE_IPV4 => {
            const piece = packet.parseIpv4(eth.payload) orelse return dropped();
            // Nothing from the wire is for the loopback addresses (RFC 1122).
            if (isLoopback(piece.dst) or isLoopback(piece.src)) return dropped();
            // To us, or to everyone; and while there is no address yet
            // (DHCP is asking for one), whatever the card took in: the
            // server may answer to the address it is about to give.
            const ours = piece.dst == f.address and f.address != 0;
            if (!ours and f.address != 0 and !f.isBroadcast(piece.dst)) return dropped();
            // Whoever sends to us is where it says it is: no ARP needed
            // to answer.
            if (ours and f.onSubnet(piece.src)) f.arp.insert(piece.src, eth.src);
            // A fragment waits for the rest; the last one to come brings
            // the datagram, handled as if it had come whole.
            var p = packet.reassemble(&fragments, nowMs(), piece) orelse return null;
            if (piece.isFragment()) count(&stats.reassembled);
            switch (p.proto) {
                packet.PROTO_ICMP => if (ours) icmpIn(p, from) else drop(),
                packet.PROTO_UDP => udpIn(p, from, eth.dst[0] & 1 != 0),
                packet.PROTO_TCP => {
                    if (!ours) return dropped();
                    if (piece.isFragment()) {
                        const copy = dupeBytes(p.payload) orelse return dropped();
                        whole.* = copy;
                        p.payload = copy;
                    }
                    return .{ .p = p, .from = from };
                },
                else => drop(),
            }
        },
        else => drop(),
    }
    return null;
}

fn dropped() ?Arrived {
    drop();
    return null;
}

// Loopback: what this machine sends to itself (127.0.0.0/8, or its own
// address) never reaches a card. The datagram waits in a small queue of
// the CPU that sent it and is taken in as if it had come from the wire:
// not at once, in the middle of whatever sent it, with its locks held and
// its frame buffer in use, but as soon as they are let go.

const LOOP_SLOTS = 64;
const LOOP_MAX = 1536;
/// A UDP datagram longer than a slot goes over loopback whole, as on
/// Linux (whose loopback takes 64 KiB at once: nothing is fragmented
/// there), in a buffer from the heap that its slot points to, freed when
/// it is taken in. At most `LOOP_BIG_BYTES` of them wait in one queue;
/// more are dropped, as a full queue drops.
const LOOP_BIG_BYTES = 256 * 1024;
/// The longest frame written (longer than a frame: TCP writes a
/// segment's data after room for its longest header, then moves it up).
const FRAME = 1600;

/// What one CPU has of the stack's own (made by `start`, about 100 KiB;
/// Linux's per-CPU backlog of loopback takes up to 1000 packets).
const NetCpu = struct {
    /// The queue's lock (rank `net_loop`): taken to put a datagram in
    /// and to take one out, never while one is taken in.
    lock: SpinLock = .{ .rank = .net_loop },
    /// Someone is taking in what the queue holds (its own CPU, or TCP's
    /// thread): nobody else does meanwhile, so the datagrams are taken in
    /// the order they were sent, and the one being taken in stays in its
    /// slot (at `head`: a datagram put in goes behind it).
    draining: bool = false,
    /// Which CPU takes it in while `draining`, and how many takings-in
    /// have ended: what `settleLoopback` waits for.
    drainer: usize = 0,
    drains: u64 = 0,
    head: usize = 0,
    count: usize = 0,
    big_bytes: usize = 0,
    lens: [LOOP_SLOTS]u16 = @splat(0),
    big: [LOOP_SLOTS]?[]u8 = @splat(null),
    packets: [LOOP_SLOTS][LOOP_MAX]u8 = undefined,
    /// Where the connections this CPU runs for write their segments:
    /// used with a connection's lock held, so with interrupts off, and
    /// connections' locks are never held two at once.
    frame: [FRAME]u8 = undefined,
};

var net_cpus: [percpu.MAX_CPUS]?*NetCpu = @splat(null);

fn makeNetCpu(i: usize) ?*NetCpu {
    if (@atomicLoad(?*NetCpu, &net_cpus[i], .acquire)) |c| return c;
    const c = heap.allocator.create(NetCpu) catch return null;
    c.* = .{};
    @atomicStore(?*NetCpu, &net_cpus[i], c, .release);
    return c;
}

/// The running CPU's; made now if `start` did not know of the CPU (null
/// if there is no memory for it: then nothing goes to ourselves from it).
/// With interrupts off, so that it stays the running CPU's.
fn myNetCpu() ?*NetCpu {
    const i = percpu.current().id;
    if (i >= percpu.MAX_CPUS) return null;
    return @atomicLoad(?*NetCpu, &net_cpus[i], .acquire) orelse makeNetCpu(i);
}

/// Whether `a` is in 127.0.0.0/8.
pub fn isLoopback(a: Ip) bool {
    return a >> 24 == 127;
}

/// Whether what is sent to `a` comes back here.
fn isLocal(a: Ip) bool {
    if (isLoopback(a)) return true;
    if (a == 0) return false;
    for (&ifaces) |*f| if (f.ifindex != 0 and f.address == a) return true;
    return false;
}

/// Whether `a` is one of this machine's addresses: a loopback one, or an
/// interface's (what a socket may be bound to).
pub fn isOurs(a: Ip) bool {
    return isLocal(a);
}

/// The address a datagram to `dst`, one of ours, goes from: 127.0.0.1 to
/// the loopback addresses, else `dst` itself.
fn localSource(dst: Ip) Ip {
    return if (isLoopback(dst)) packet.ip(127, 0, 0, 1) else dst;
}

/// Queue the IPv4 datagram `datagram` for ourselves, in the running CPU's
/// queue. Dropped if it is full, as a wire drops what it cannot carry
/// (TCP sends it again). With interrupts off (a lock held).
fn loopSend(datagram: []const u8) void {
    const q = myNetCpu() orelse return drop();
    if (datagram.len > LOOP_MAX) return drop();
    q.lock.take();
    defer q.lock.drop();
    if (q.count == LOOP_SLOTS) return drop();
    const slot = (q.head + q.count) % LOOP_SLOTS;
    @memcpy(q.packets[slot][0..datagram.len], datagram);
    q.lens[slot] = @intCast(datagram.len);
    q.count += 1;
    count(&stats.sent);
}

/// Queue a UDP datagram for ourselves that is longer than a slot: written
/// whole into a buffer of its own (`NetCpu.big`). With the stack's lock
/// held.
fn loopSendUdp(src: Ip, dst: Ip, src_port: u16, dst_port: u16, data: []const u8) void {
    const q = myNetCpu() orelse return drop();
    const len = packet.IP_HEADER + packet.UDP_HEADER + data.len;
    const buf = takeBytes(len) orelse return drop();
    const udp_len = packet.writeUdp(buf[packet.IP_HEADER..], src, dst, src_port, dst_port, data);
    packet.writeIpv4(buf, src, dst, packet.PROTO_UDP, nextId(), udp_len);
    q.lock.take();
    defer q.lock.drop();
    if (q.count == LOOP_SLOTS or q.big_bytes + len > LOOP_BIG_BYTES) {
        giveBytes(buf);
        return drop();
    }
    const slot = (q.head + q.count) % LOOP_SLOTS;
    q.big[slot] = buf;
    q.lens[slot] = @intCast(len);
    q.big_bytes += len;
    q.count += 1;
    count(&stats.sent);
}

/// Let go of the stack's lock, then take in what the caller's work put in
/// this CPU's loopback queue (`deliverQueued`), before interrupts come
/// back.
fn unlock(held: SpinLock.Held) void {
    lock.drop();
    deliverQueued();
    cpu.restoreInterrupts(held.flags);
}

/// Take in what waits in the running CPU's loopback queue, with no lock
/// held and interrupts off (so it is the CPU that queued it, and stays
/// so): a segment to ourselves is there when the call that sent it
/// returns, with no thread in between. A few rounds of it; what an
/// exchange between two of our own connections still has to say after
/// that goes to TCP's thread, so that no call carries a whole
/// conversation. Nothing if the queue is being taken in already (further
/// up this CPU's own stack, or by TCP's thread): that one goes on. When
/// it is TCP's thread, on another CPU, the running thread's system call
/// waits for it before it returns (`settleLoopback`): else the call
/// returned before what it sent was in, and the program saw a connection
/// open on its side before its listener had it (`accept` failed right
/// after a non-blocking `connect`), or no "port unreachable" yet for a
/// datagram it had sent.
fn deliverQueued() void {
    const q = myNetCpu() orelse return;
    if (@atomicLoad(usize, &q.count, .monotonic) == 0) return;
    if (drainQueue(q, 32)) wakeTcp();
}

/// Take in up to `most` datagrams of `q`, oldest first (what they bring
/// may be queued behind, and taken in the same round). With no lock held
/// and interrupts off. True if some are left. If another CPU is taking
/// `q` in, the running thread is marked to wait for it
/// (`Thread.loopback_handed`).
fn drainQueue(q: *NetCpu, most: usize) bool {
    var held = q.lock.acquire();
    const me = percpu.current().id;
    if (q.draining or q.count == 0) {
        if (q.draining and q.drainer != me) thread.current().loopback_handed = true;
        q.lock.release(held);
        return false;
    }
    q.draining = true;
    q.drainer = me;
    var budget = most;
    while (q.count != 0 and budget != 0) : (budget -= 1) {
        // (The slot at `head` is the taker's until `head` moves on.)
        const slot = q.head;
        q.lock.release(held);
        count(&stats.received);
        takeIn(q.big[slot] orelse q.packets[slot][0..q.lens[slot]]);
        held = q.lock.acquire();
        if (q.big[slot]) |b| {
            q.big_bytes -= b.len;
            q.big[slot] = null;
            giveBytes(b);
        }
        q.head = (q.head + 1) % LOOP_SLOTS;
        q.count -= 1;
    }
    @atomicStore(bool, &q.draining, false, .release);
    @atomicStore(u64, &q.drains, q.drains + 1, .release);
    const left = q.count != 0;
    q.lock.release(held);
    return left;
}

/// At the end of a system call whose thread found its loopback queue
/// being taken in by another CPU (`drainQueue`): wait until no other CPU
/// is in the middle of taking in a queue it was taking in then, so that
/// what the call sent to ourselves, and the answers, are in when it
/// returns, as when the call takes them in itself. TCP's thread takes in
/// with interrupts off (`tcpWorker`), so this is a wait of a few
/// segments' work. With no lock held and interrupts on.
pub fn settleLoopback() void {
    const me = thread.current();
    me.loopback_handed = false;
    const began = clock.nanos();
    defer {
        const took = clock.nanos() - began;
        count(&loop_stats.settled);
        _ = @atomicRmw(u64, &loop_stats.settle_ns, .Add, took, .monotonic);
        _ = @atomicRmw(u64, &loop_stats.settle_longest_ns, .Max, took, .monotonic);
    }
    for (&net_cpus) |*slot| {
        const q = @atomicLoad(?*NetCpu, slot, .acquire) orelse continue;
        if (!@atomicLoad(bool, &q.draining, .acquire)) continue;
        const drains = @atomicLoad(u64, &q.drains, .acquire);
        while (@atomicLoad(bool, &q.draining, .acquire) and @atomicLoad(u64, &q.drains, .acquire) == drains) {
            std.atomic.spinLoopHint();
        }
    }
}

/// A datagram from the loopback queue, as one from the wire: TCP's taken
/// in with its connection's lock, the rest with the stack's. Nothing over
/// loopback is in fragments (nothing is fragmented there). With no lock
/// held.
fn takeIn(bytes: []const u8) void {
    const p = packet.parseIpv4(bytes) orelse return drop();
    if (p.isFragment()) return drop();
    if (p.proto == packet.PROTO_TCP) return tcpIn(p, null);
    const held = lock.acquire();
    defer unlock(held);
    switch (p.proto) {
        packet.PROTO_UDP => udpIn(p, null, false),
        packet.PROTO_ICMP => icmpIn(p, null),
        else => drop(),
    }
}

/// For tests: have TCP's thread look at every CPU's loopback queue now,
/// as its timer does (`tcpWorker`).
pub fn pokeTcp() void {
    wakeTcp();
}

/// TCP's thread is to look: at the loopback queues, and at the deadlines.
fn wakeTcp() void {
    tcp_due.store(true, .release);
    if (tcp_thread) |t| thread.wake(t);
}

fn drop() void {
    count(&stats.dropped);
}

fn sameSubnet(a: Ip) bool {
    return a & card.netmask == card.address & card.netmask;
}

/// Where a datagram to `dst` goes first: `dst` itself on the subnet,
/// else the gateway. Null when there is no way: no address, or no
/// gateway for what is not on the subnet (Linux's `ENETUNREACH`).
fn nextHop(dst: Ip) ?Ip {
    if (card.address == 0) return null;
    if (sameSubnet(dst)) return dst;
    return if (card.gateway != 0) card.gateway else null;
}

/// Everyone on this network: the limited broadcast, or the subnet's.
fn isBroadcast(a: Ip) bool {
    return a == packet.IP_BROADCAST or (card.address != 0 and a == (card.address | ~card.netmask));
}

/// `isBroadcast`, or the broadcast of another interface.
fn isAnyBroadcast(a: Ip) bool {
    if (isBroadcast(a)) return true;
    if (@atomicLoad(usize, &others_used, .acquire) == 0) return false;
    for (ifaces[1..]) |*o| if (o.ifindex != 0 and o.address != 0 and a == (o.address | ~o.netmask)) return true;
    return false;
}

// The interfaces.

/// The most interfaces the stack carries: the card and as many as
/// `links.zig` has.
pub const MAX_IFACES = 1 + links.MAX;

/// A network interface the stack carries IPv4 on: the card (slot 0,
/// `card`) or one of `links.zig`'s (a Wi-Fi station's), each with its
/// number, its hardware address, its address and netmask (0: none, set by
/// DHCP or a program), its default route's gateway (0: none) with that
/// route's metric, and an ARP cache of its own. A slot other than the
/// card's whose `ifindex` is 0 is free. How its frames go out is its
/// device's (`sendOn`): the card's straight to its driver, the others'
/// through the queue the stack's thread hands to theirs.
pub const Iface = struct {
    ifindex: u32 = 0,
    mac: packet.Mac = @splat(0),
    address: Ip = 0,
    netmask: Ip = 0,
    gateway: Ip = 0,
    metric: u32 = 0,
    arp: packet.ArpCache = .{},
    /// Beside the card: whether its link is up (the card's is `carrier`).
    carrier: bool = false,

    fn onSubnet(f: *const Iface, a: Ip) bool {
        return a & f.netmask == f.address & f.netmask;
    }

    fn isBroadcast(f: *const Iface, a: Ip) bool {
        return a == packet.IP_BROADCAST or (f.address != 0 and a == (f.address | ~f.netmask));
    }

    /// Its slot, as a `Hw.ifc`.
    fn slot(f: *const Iface) u8 {
        return @intCast(f - &ifaces[0]);
    }
};

var ifaces: [MAX_IFACES]Iface = blk: {
    var all: [MAX_IFACES]Iface = @splat(.{});
    all[0].ifindex = CARD_IFINDEX;
    break :blk all;
};
/// The card's interface (`eth0`): its address and netmask, the default
/// route, its ARP cache. Written with the stack's lock held.
pub const card: *Iface = &ifaces[0];
/// How many interfaces beside the card are used: while none are, nothing
/// looks at them.
var others_used: usize = 0;

/// The slot (a `Hw.ifc`) of the interface beside the card numbered
/// `ifindex`. With the lock held.
fn otherByIndex(ifindex: u32) ?u8 {
    if (ifindex == 0) return null;
    // (Not one whose interface is gone, its keeper still ending.)
    for (ifaces[1..], 1..) |*o, i| if (o.ifindex == ifindex and !dhcps[i].stop) return @intCast(i);
    return null;
}

/// The interface in slot `ifc`; null if it is not there (no card, or a
/// free slot). With the lock held.
fn ifaceAt(ifc: u8) ?*Iface {
    if (ifc == 0) return if (device != null) card else null;
    const f = &ifaces[ifc];
    return if (f.ifindex != 0) f else null;
}

/// Where a datagram to `dst` goes first, and through which interface.
const Hop = struct { ifc: u8, hop: Ip };

/// The route to `dst` (not one of ours), as Linux's main table finds it:
/// the subnet of the longest prefix that holds it; else the default
/// route of the lowest metric (the card's, whose metric is 0, first).
/// Null when there is none (`ENETUNREACH`). With the lock held.
fn routeTo(dst: Ip) ?Hop {
    var best: ?Hop = null;
    var best_len: i32 = -1;
    for (&ifaces, 0..) |*f, i| {
        if (f.ifindex == 0 or f.address == 0 or !f.onSubnet(dst)) continue;
        const len: i32 = @popCount(f.netmask);
        if (len > best_len) {
            best = .{ .ifc = @intCast(i), .hop = dst };
            best_len = len;
        }
    }
    if (best) |b| return b;
    var metric: u64 = std.math.maxInt(u64);
    for (&ifaces, 0..) |*f, i| {
        if (f.ifindex == 0 or f.address == 0 or f.gateway == 0 or f.metric >= metric) continue;
        best = .{ .ifc = @intCast(i), .hop = f.gateway };
        metric = f.metric;
    }
    return best;
}

/// Send `frame` (an Ethernet frame) through the interface `f`: to the
/// card's driver, or into the queue of what the others send.
fn sendOn(f: *const Iface, frame: []const u8) void {
    if (f == card) return sendFrame(device orelse return drop(), frame);
    txQueue(@atomicLoad(u32, &f.ifindex, .monotonic), frame);
}

/// What the interfaces beside the card send, waiting for the thread that
/// hands it to their drivers (`txWorker`): their drivers take a mutex,
/// and what sends here holds a spinlock. Its lock (rank `condition`) is
/// taken inside the stack's and a connection's. Made with the first such
/// interface given an address, never freed (50 KiB; Linux's queue of a
/// card holds 1000 frames).
const TX_SLOTS = 32;
const TX_FRAME = 1514;
const TxRing = struct {
    lock: SpinLock = .{},
    waiting: io.Queue = .{},
    head: usize = 0,
    count: usize = 0,
    ifindex: [TX_SLOTS]u32 = @splat(0),
    lens: [TX_SLOTS]u16 = @splat(0),
    frames: [TX_SLOTS][TX_FRAME]u8 = undefined,
    /// The frame the thread is handing over (its own, out of the lock),
    /// and whether it is.
    sending: [TX_FRAME]u8 = undefined,
    busy: bool = false,
};
var tx_ring: ?*TxRing = null;

/// Queue `frame` for the interface numbered `ifindex`; dropped if the
/// queue is full, as a card's full queue drops.
fn txQueue(ifindex: u32, frame: []const u8) void {
    const r = @atomicLoad(?*TxRing, &tx_ring, .acquire) orelse return drop();
    if (ifindex == 0 or frame.len > TX_FRAME) return drop();
    const held = r.lock.acquire();
    defer r.lock.release(held);
    if (r.count == TX_SLOTS) return drop();
    const slot = (r.head + r.count) % TX_SLOTS;
    @memcpy(r.frames[slot][0..frame.len], frame);
    r.lens[slot] = @intCast(frame.len);
    r.ifindex[slot] = ifindex;
    r.count += 1;
    _ = r.waiting.endAll(0);
}

/// The thread that hands the queued frames to their interfaces' drivers
/// (`links.send`), with no lock held.
fn txWorker() void {
    const r = tx_ring.?;
    while (true) {
        const ifindex, const len = blk: {
            const held = r.lock.acquire();
            defer r.lock.release(held);
            r.busy = false;
            while (r.count == 0) _ = io.waitKillable(&r.waiting, &r.lock);
            const slot = r.head;
            const n = r.lens[slot];
            @memcpy(r.sending[0..n], r.frames[slot][0..n]);
            r.head = (r.head + 1) % TX_SLOTS;
            r.count -= 1;
            r.busy = true;
            break :blk .{ r.ifindex[slot], n };
        };
        links.send(ifindex, r.sending[0..len]) catch {
            drop();
            continue;
        };
        count(&stats.sent);
    }
}

/// Wait up to `ms` for the queue to be handed over to the drivers (a
/// lease given back before its interface goes down). From a thread, no
/// lock held.
fn txFlush(ms: u64) void {
    const r = @atomicLoad(?*TxRing, &tx_ring, .acquire) orelse return;
    var waited: u64 = 0;
    while (waited < ms) : (waited += 1) {
        {
            const held = r.lock.acquire();
            defer r.lock.release(held);
            if (r.count == 0 and !r.busy) return;
        }
        timer.sleepMs(1);
    }
}

/// Make the queue and its thread, once; false without memory. From a
/// thread, no lock held.
fn txStart() bool {
    if (@atomicLoad(?*TxRing, &tx_ring, .acquire) != null) return true;
    tx_start_lock.lock();
    defer tx_start_lock.unlock();
    if (tx_ring != null) return true;
    const r = heap.allocator.create(TxRing) catch return false;
    r.* = .{};
    @atomicStore(?*TxRing, &tx_ring, r, .release);
    _ = thread.spawn(txWorker, null) catch {
        @atomicStore(?*TxRing, &tx_ring, null, .release);
        heap.allocator.destroy(r);
        return false;
    };
    return true;
}
var tx_start_lock: Mutex = .{};

/// What a program set on an interface beside the card (route netlink):
/// its address (0: none) with its netmask, and its default route.
pub const OtherConfig = struct {
    ifindex: u32 = 0,
    address: Ip = 0,
    netmask: Ip = 0,
    gateway: Ip = 0,
    metric: u32 = 0,

    fn of(o: *const Iface) OtherConfig {
        return .{ .ifindex = o.ifindex, .address = o.address, .netmask = o.netmask, .gateway = o.gateway, .metric = o.metric };
    }

    fn same(a: OtherConfig, b: OtherConfig) bool {
        return a.address == b.address and a.netmask == b.netmask and a.gateway == b.gateway and a.metric == b.metric;
    }
};

/// Set what the interface numbered `ifindex` (one of `links.zig`'s) has,
/// if it is still `old` (false: it changed meanwhile, or there is no
/// such interface, or no room; look again). An address of 0 takes it
/// off the stack's interfaces, its routes with it (unless the kernel
/// keeps its address: then its keeper asks for one again). A new
/// address forgets what ARP knew on it. A new address, or none, is one
/// set by hand: what DHCP gave is forgotten with its lease, as on the
/// card (`changeConfig`), and the keeper leaves the interface alone
/// while it has one.
pub fn changeOther(ifindex: u32, old: OtherConfig, new: OtherConfig) bool {
    const l = links.get(ifindex) orelse return false;
    if (new.address != 0 and !txStart()) return false;
    // (Route netlink is told from this small frame, not from the larger
    // one of the change: the deepest path of a route netlink request.)
    const done = changeOtherLocked(ifindex, l.mac, l.up and l.carrier, old, new);
    tellChange();
    return done;
}

noinline fn changeOtherLocked(ifindex: u32, mac: [6]u8, link_on: bool, old: OtherConfig, new: OtherConfig) bool {
    const held = lock.acquire();
    defer unlock(held);
    const now: OtherConfig = if (otherByIndex(ifindex)) |i| OtherConfig.of(&ifaces[i]) else .{ .ifindex = ifindex };
    if (!now.same(old)) return false;
    const i: u8 = otherByIndex(ifindex) orelse blk: {
        if (new.address == 0) return true;
        for (ifaces[1..], 1..) |*o, n| if (o.ifindex == 0 and dhcps[n].keeper == .none) {
            o.* = .{ .ifindex = ifindex, .mac = mac, .carrier = link_on };
            @atomicStore(usize, &others_used, others_used + 1, .release);
            break :blk @intCast(n);
        };
        return false;
    };
    const f = &ifaces[i];
    const d = &dhcps[i];
    if (new.address != f.address or new.netmask != f.netmask) {
        if (d.lease != null) dropAddressLocked(i);
        f.arp = .{};
    }
    f.address = new.address;
    f.netmask = new.netmask;
    f.gateway = if (new.address != 0) new.gateway else 0;
    f.metric = if (new.address != 0) new.metric else 0;
    if (new.address == 0) freeIfUnused(i);
    // (Its keeper looks at what is there now.)
    _ = d.waiters.endAll(0);
    routeChanged();
    return true;
}

/// An interface beside the card is gone (`present` false) or its link
/// changed (`up`: up with its carrier there). Gone, it leaves the stack's
/// interfaces with its address, its keeper told to end. Its link down,
/// what ARP knew on it is forgotten, as on the card (`linkChanged`); the
/// lease stays, renewed when the link comes back (`linkCameLocked`). Up,
/// a keeper starts for it (`startKeeper`). From `links.zig`, no lock
/// held.
fn otherLinkChanged(ifindex: u32, present: bool, up: bool) void {
    defer if (present and up) startKeeper(ifindex);
    if (@atomicLoad(usize, &others_used, .acquire) == 0) return;
    defer tellChange();
    const held = lock.acquire();
    defer unlock(held);
    const i = otherByIndex(ifindex) orelse return;
    const f = &ifaces[i];
    const d = &dhcps[i];
    if (!present) {
        f.carrier = false;
        if (d.keeper != .none) {
            // (Its slot is freed by its keeper, which ends now.)
            dropAddressLocked(i);
            @atomicStore(bool, &d.stop, true, .release);
            _ = d.waiters.endAll(0);
        } else {
            f.* = .{};
            @atomicStore(usize, &others_used, others_used - 1, .release);
            routeChanged();
        }
    } else if (f.carrier != up) {
        f.carrier = up;
        if (!up) f.arp = .{} else if (d.keeper != .none) linkCameLocked(i);
    }
    _ = waiters.endAll(0);
}

/// A UDP datagram came, from the wire at `from` (null: from ourselves);
/// in a frame to everyone on the wire if `link_broadcast`.
fn udpIn(p: packet.Ipv4, from: ?Hw, link_broadcast: bool) void {
    const u = packet.parseUdp(p.payload, p.src, p.dst) orelse return drop();
    // A DHCP server's answer to an exchange of the interface it came on.
    if (u.dst_port == dhcp.CLIENT_PORT and u.src_port == dhcp.SERVER_PORT) if (from) |hw| {
        if (dhcpIn(hw.ifc, u.data)) return;
    };
    for (udp_ports) |slot| {
        const s = slot orelse continue;
        if (s.port == u.dst_port) return s.handler(p.src, u.src_port, u.data);
    }
    // A socket's: into its queue, if it is bound to where this came to
    // and (once connected) it came from its peer.
    for (&udp_socks) |*sock| {
        if (!sock.used or sock.echo or sock.raw or sock.port != u.dst_port) continue;
        if (sock.addr != 0 and sock.addr != p.dst and !isAnyBroadcast(p.dst)) continue;
        if (sock.peer_port != 0 and (sock.peer_addr != p.src or sock.peer_port != u.src_port)) continue;
        sock.push(p.src, u.src_port, p.dst, u.data);
        if (sock.on_change) |f| f(sock.ctx);
        _ = sock.waiting.endAll(0);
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
fn portUnreachable(p: packet.Ipv4, from: ?Hw, link_broadcast: bool) void {
    // (The interface it came on; over loopback, the card's broadcast is
    // the one not answered.)
    const f: *const Iface = if (from) |h| &ifaces[h.ifc] else card;
    const here = f.address;
    if (!packet.icmpErrorAllowed(p, link_broadcast, if (here != 0) here | ~f.netmask else 0)) return;
    if (from != null) {
        if (here == 0 or p.dst != here) return;
        if (!icmp_errors.take(nowMs())) return;
    }
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    const len = packet.writeIcmpUnreachable(out[at..], packet.ICMP_PORT_UNREACHABLE, p);
    ipSend(from, p.dst, p.src, packet.PROTO_ICMP, len);
    count(&stats.unreachable_sent);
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
        _ = sock.waiting.endAll(0);
    }
}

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

/// A UDP socket's end in the stack: what it is bound and connected to,
/// and the datagrams queued for it.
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
    /// and port (2), the address it was sent to (4; for `IP_PKTINFO`),
    /// then the data.
    queue: []u8 = &.{},
    head: usize = 0,
    len: usize = 0,
    on_change: ?*const fn (ctx: usize) void = null,
    ctx: usize = 0,
    /// Threads waiting for a datagram of it.
    waiting: io.Queue = .{},
    /// Its peer's machine said nobody has the port (ICMP): the next `send`
    /// or `recv` fails with that, once.
    refused: bool = false,
    /// A socket for ICMP echo (`ping`), not for UDP: its "port" is the
    /// identifier its requests carry, by which their replies find it.
    echo: bool = false,
    /// A raw socket's, of the protocol `raw_proto`: what it sends is
    /// given an IP header of that protocol, or has the program's
    /// (`rawSend`); given a copy of every datagram of that protocol that
    /// comes to the machine, header first, as on Linux, where nothing is
    /// delivered to protocol 255 (`IPPROTO_RAW`).
    raw: bool = false,
    raw_proto: u8 = 0,

    const RECORD = 12;

    fn put(self: *Udp, at: usize, bytes: []const u8) void {
        for (bytes, 0..) |b, i| self.queue[(at + i) % self.queue.len] = b;
    }

    fn get(self: *const Udp, at: usize, bytes: []u8) void {
        for (bytes, 0..) |*b, i| b.* = self.queue[(at + i) % self.queue.len];
    }

    fn push(self: *Udp, src: Ip, src_port: u16, dst: Ip, data: []const u8) void {
        self.pushParts(src, src_port, dst, data, &.{});
    }

    /// `push` of a datagram given in two parts (a header and what
    /// follows it).
    fn pushParts(self: *Udp, src: Ip, src_port: u16, dst: Ip, data: []const u8, rest: []const u8) void {
        if (self.len + RECORD + data.len + rest.len > self.queue.len) return drop();
        var record: [RECORD]u8 = undefined;
        std.mem.writeInt(u16, record[0..2], @intCast(data.len + rest.len), .little);
        std.mem.writeInt(u32, record[2..6], src, .little);
        std.mem.writeInt(u16, record[6..8], src_port, .little);
        std.mem.writeInt(u32, record[8..12], dst, .little);
        const tail = (self.head + self.len) % self.queue.len;
        self.put(tail, &record);
        self.put(tail + RECORD, data);
        self.put(tail + RECORD + data.len, rest);
        self.len += RECORD + data.len + rest.len;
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
        return .{ .len = n, .full_len = size, .addr = std.mem.readInt(u32, record[2..6], .little), .port = std.mem.readInt(u16, record[6..8], .little), .dst = std.mem.readInt(u32, record[8..12], .little) };
    }
};

/// A datagram taken: the bytes given (`len`) of its `full_len`, who sent
/// it, and the address it was sent to (`dst`).
pub const Datagram = struct { len: usize, full_len: usize, addr: Ip, port: u16, dst: Ip = 0 };

var udp_socks: [UDP_SOCKETS]Udp = @splat(.{});

fn udpPortUsed(port: u16) bool {
    for (udp_ports) |slot| if (slot) |s| if (s.port == port) return true;
    for (&udp_socks) |*sock| if (sock.used and sock.port == port) return true;
    return false;
}

/// A new endpoint, not bound yet.
pub fn udpOpen() UdpError!*Udp {
    const queue = takeBytes(UDP_QUEUE) orelse return error.OutOfMemory;
    const held = lock.acquire();
    defer unlock(held);
    for (&udp_socks) |*sock| {
        if (sock.used) continue;
        sock.* = .{ .used = true, .queue = queue };
        return sock;
    }
    giveBytes(queue);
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
        giveBytes(queue);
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
        const len = packet.writeIcmpEcho(out[icmp_at..], packet.ICMP_ECHO_REQUEST, u.port, seq, data);
        return ipSend(null, localSource(dst), dst, packet.PROTO_ICMP, len);
    }
    const r = routeTo(dst) orelse return if (device == null and others_used == 0) error.NoDevice else error.NoRoute;
    const f = ifaceAt(r.ifc) orelse return error.NoDevice;
    if (r.ifc == 0 and !carrier.load(.acquire)) return drop(); // (as a datagram: `udpSendFromLocked`)
    const mac = resolveLocked(f, r.hop, 1000) orelse return drop(); // (the same)
    // (After the wait for ARP: `out` is anybody's while the lock is let go;
    // the address is looked at again.)
    const src = (ifaceAt(r.ifc) orelse return drop()).address;
    const len = packet.writeIcmpEcho(out[icmp_at..], packet.ICMP_ECHO_REQUEST, u.port, seq, data);
    return ipSend(.{ .mac = mac, .ifc = r.ifc }, src, dst, packet.PROTO_ICMP, len);
}

/// The most a raw socket's datagram may be: one frame's, as it is never
/// cut into fragments (Linux says `EMSGSIZE` beyond the route's MTU).
pub const RAW_MAX = packet.IP_HEADER + packet.FRAGMENT_ROOM;

/// A new endpoint for a raw socket of protocol `proto` (`IPPROTO_RAW`,
/// 255, or ICMP): it has no port; what comes of ICMP is queued on an
/// ICMP one (`icmpIn`), nothing on one of 255.
pub fn rawOpen(proto: u8) UdpError!*Udp {
    const u = try udpOpen();
    const held = lock.acquire();
    defer unlock(held);
    u.raw = true;
    u.raw_proto = proto;
    return u;
}

/// Send `datagram`, an IPv4 datagram whose header the program wrote
/// (`IP_HDRINCL`), towards `dst` (what `sendto` named, or `connect`
/// gave), as Linux's `raw_send_hdrinc`: routed by `dst`, its header as
/// written but for the total length and checksum, and the source address
/// and identification where it left them 0 (`packet.fillRawHeader`).
/// Without `header` (`IP_HDRINCL` off, as an ICMP socket starts)
/// `datagram` is the payload, and the kernel's header around it says
/// `proto`. From a thread (ARP may be asked).
pub fn rawSend(dst: Ip, datagram: []const u8, header: bool, proto: u8) UdpError!void {
    const len = if (header) datagram.len else packet.IP_HEADER + datagram.len;
    if (len > RAW_MAX) return error.TooLong;
    if (header) _ = packet.rawHeaderLen(datagram) orelse return error.BadHeader;
    const held = lock.acquire();
    defer unlock(held);
    const at = packet.ETH_HEADER;
    const d = out[at..][0..len];
    if (isLocal(dst)) {
        rawPut(d, datagram, header, proto, localSource(dst), dst);
        return loopSend(d);
    }
    const r = routeTo(dst) orelse return if (device == null and others_used == 0) error.NoDevice else error.NoRoute;
    const f = ifaceAt(r.ifc) orelse return error.NoDevice;
    if (r.ifc == 0 and !carrier.load(.acquire)) return drop(); // (as a datagram: `udpSendFromLocked`)
    const mac = if (f.isBroadcast(dst)) packet.BROADCAST else resolveLocked(f, r.hop, 1000) orelse return drop();
    // (After the wait for ARP: `out` is anybody's while the lock is let
    // go, and the interface is looked at again.)
    const g = ifaceAt(r.ifc) orelse return drop();
    rawPut(d, datagram, header, proto, g.address, dst);
    packet.writeEthernet(&out, mac, g.mac, packet.ETHERTYPE_IPV4);
    sendOn(g, out[0..@max(at + len, packet.ETH_MIN_FRAME)]);
}

/// `rawSend`'s datagram into `d`: the program's with what the kernel
/// fills in, or its payload after the kernel's header.
fn rawPut(d: []u8, datagram: []const u8, header: bool, proto: u8, src: Ip, dst: Ip) void {
    if (header) {
        @memcpy(d, datagram);
        return packet.fillRawHeader(d, src, nextId());
    }
    @memcpy(d[packet.IP_HEADER..], datagram);
    packet.writeIpv4(d, src, dst, proto, nextId(), datagram.len);
}

/// Let go of `u`: its waiters are woken and its queue freed.
pub fn udpClose(u: *Udp) void {
    const queue = blk: {
        const held = lock.acquire();
        defer unlock(held);
        const q = u.queue;
        _ = u.waiting.endAll(0);
        u.* = .{};
        break :blk q;
    };
    giveBytes(queue);
}

/// Bind `u` to `port` (0: one nobody has) at `addr` (0: any). With the
/// lock held.
fn udpBindLocked(u: *Udp, addr: Ip, port: u16) UdpError!void {
    var chosen = port;
    if (port == 0) {
        const Used = struct {
            fn used(_: void, p: u16) bool {
                return udpPortUsed(p);
            }
        };
        chosen = tcp.anyPort({}, Used.used, random.int(u32)) orelse return error.NoPorts;
    } else if (udpPortUsed(port)) return error.PortTaken;
    u.addr = addr;
    u.port = chosen;
}

/// `bind` for a UDP socket: `port` at `addr` (0 for either: any).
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
    return udpSendVia(u, 0, dst, port, data);
}

/// `udpSendFrom`, from the address `src` (0: the one the route gives):
/// one of ours, as `IP_PKTINFO` asks for it (`BadSource` for a loopback
/// address to the card).
pub fn udpSendVia(u: *Udp, src: Ip, dst: Ip, port: u16, data: []const u8) UdpError!void {
    const held = lock.acquire();
    defer unlock(held);
    if (data.len > UDP_MAX) return error.TooLong;
    if (u.refused) {
        u.refused = false;
        return error.Refused;
    }
    if (u.port == 0) try udpBindLocked(u, 0, 0);
    return udpSendFromLocked(src, dst, u.port, port, data);
}

/// Interface numbers, as a program sees them (`IP_PKTINFO`'s
/// `ipi_ifindex`): the loopback interface, and the card, as Linux numbers
/// them on a machine with one card.
pub const LOOPBACK_IFINDEX = 1;
pub const CARD_IFINDEX = 2;

/// What `IP_PKTINFO` says of a datagram that came to `dst`: the interface
/// (the loopback one for 127.0.0.0/8; the card for the machine's own
/// address, as Linux says also when it came over loopback), and the
/// address an answer goes from (`ipi_spec_dst`: `dst`, or for a broadcast
/// the machine's address).
pub fn arrivalInfo(dst: Ip) struct { ifindex: u32, spec_dst: Ip } {
    if (@atomicLoad(usize, &others_used, .acquire) != 0) {
        const held = lock.acquire();
        defer unlock(held);
        for (ifaces[1..]) |*o| {
            if (o.ifindex == 0 or o.address == 0) continue;
            if (dst == o.address) return .{ .ifindex = o.ifindex, .spec_dst = dst };
            if (dst == o.address | ~o.netmask) return .{ .ifindex = o.ifindex, .spec_dst = o.address };
        }
    }
    return .{
        .ifindex = if (isLoopback(dst)) LOOPBACK_IFINDEX else CARD_IFINDEX,
        .spec_dst = if (isBroadcast(dst)) card.address else dst,
    };
}

/// Whether there is an interface numbered `ifindex` (`IP_PKTINFO`).
pub fn hasInterface(ifindex: u32) bool {
    return ifindex == LOOPBACK_IFINDEX or (ifindex == CARD_IFINDEX and device != null) or (ifindex > CARD_IFINDEX and links.get(ifindex) != null);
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

/// Whether a socket is bound to UDP port `port` (tests wait for a server
/// to be there).
pub fn udpBound(port: u16) bool {
    const held = lock.acquire();
    defer unlock(held);
    for (&udp_socks) |*sock| {
        if (sock.used and !sock.echo and sock.port == port) return true;
    }
    return false;
}

/// The length of the next datagram for `u` (`FIONREAD`); 0 if none.
pub fn udpPending(u: *Udp) usize {
    const held = lock.acquire();
    defer unlock(held);
    const d = u.pop(&.{}, true) orelse return 0;
    return d.full_len;
}

/// Whether a datagram is waiting for `u`.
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
    while (u.used and u.len == 0 and !u.refused) _ = try tcpWait(&u.waiting, &lock, FOREVER);
}

/// Have `f(ctx)` called when `u` changes (null: no longer).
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
    /// A source address that cannot be used for that destination
    /// (`IP_PKTINFO`).
    BadSource,
    /// A raw socket's datagram whose header is shorter than one or
    /// longer than the datagram.
    BadHeader,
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

/// No handler for `port` any more (`udpBind`'s undoing).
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
    return udpSendFromLocked(0, dst, src_port, dst_port, data);
}

/// `udpSendLocked` from the address `chosen` (0: the route's; else one of
/// ours, which `IP_PKTINFO` checked).
fn udpSendFromLocked(chosen: Ip, dst: Ip, src_port: u16, dst_port: u16, data: []const u8) UdpError!void {
    const udp_at = packet.ETH_HEADER + packet.IP_HEADER;
    if (data.len > UDP_MAX) return error.TooLong;
    // To ourselves: through the loopback queue, card or no card.
    if (isLocal(dst)) {
        const src = if (chosen != 0) chosen else localSource(dst);
        if (data.len > LOOP_MAX - packet.IP_HEADER - packet.UDP_HEADER) return loopSendUdp(src, dst, src_port, dst_port, data);
        const len = packet.writeUdp(out[udp_at..], src, dst, src_port, dst_port, data);
        return ipSend(null, src, dst, packet.PROTO_UDP, len);
    }
    // (A loopback address never goes on the wire: Linux says `EINVAL`.)
    if (chosen != 0 and isLoopback(chosen)) return error.BadSource;
    // Through an interface beside the card, if the route says so.
    if (@atomicLoad(usize, &others_used, .acquire) != 0 and !isBroadcast(dst)) {
        if (routeTo(dst)) |r| if (r.ifc != 0) return udpSendOther(r, dst, src_port, dst_port, data);
    }
    if (device == null) return error.NoDevice;
    const next = if (isBroadcast(dst)) dst else nextHop(dst) orelse return error.NoRoute;
    // The link is down: the datagram is lost on the way and reported sent,
    // as Linux reports it (its card's queue drops it), without a wait for
    // ARP, which nobody would answer.
    if (!carrier.load(.acquire)) return drop();
    // The next hop does not answer ARP in time: the datagram is lost, and
    // reported sent, as Linux reports it (there it waits on the
    // neighbour's entry and is dropped when that fails; the call has
    // returned by then). `ENETUNREACH` is for no route, not for a
    // neighbour that is slow: one asked for just after the address was
    // set, on a machine whose host had stopped it for a second, made a
    // datagram beyond the gateway "unreachable".
    const mac = if (isBroadcast(dst)) packet.BROADCAST else resolveLocked(card, next, 1000) orelse return drop();
    // (The address now: ARP's wait let the lock go.)
    udpOut(card, .{ .mac = mac }, card.address, dst, src_port, dst_port, data);
}

/// `udpSendFromLocked` through the interface beside the card the route
/// `r` names, from its address.
fn udpSendOther(r: Hop, dst: Ip, src_port: u16, dst_port: u16, data: []const u8) UdpError!void {
    const f = ifaceAt(r.ifc) orelse return error.NoRoute;
    const mac = if (f.isBroadcast(dst)) packet.BROADCAST else resolveLocked(f, r.hop, 1000) orelse return drop();
    // (Looked at again: ARP's wait let the lock go.)
    const g = ifaceAt(r.ifc) orelse return drop();
    udpOut(g, .{ .mac = mac, .ifc = r.ifc }, g.address, dst, src_port, dst_port, data);
}

/// A UDP datagram from `src` to `dst` on the wire, to `to` through `f`:
/// in one frame, or in fragments. With the lock held.
fn udpOut(f: *Iface, to: Hw, src: Ip, dst: Ip, src_port: u16, dst_port: u16, data: []const u8) void {
    const udp_at = packet.ETH_HEADER + packet.IP_HEADER;
    if (packet.UDP_HEADER + data.len <= packet.FRAGMENT_ROOM) {
        const len = packet.writeUdp(out[udp_at..], src, dst, src_port, dst_port, data);
        return ipSend(to, src, dst, packet.PROTO_UDP, len);
    }
    // Longer than a frame: in fragments of 1480 bytes, one frame each,
    // all with one identification. (If the card's queue is full on the
    // way, the rest is lost, and with it the datagram: UDP may lose it.)
    var header: [packet.UDP_HEADER]u8 = undefined;
    packet.writeUdpHeader(&header, src, dst, src_port, dst_port, data);
    const id = nextId();
    var pieces: packet.Fragments = .{ .len = packet.UDP_HEADER + data.len };
    while (pieces.next()) |piece| {
        const len = packet.writeFragment(out[packet.ETH_HEADER..], src, dst, packet.PROTO_UDP, id, piece, &header, data);
        packet.writeEthernet(&out, to.mac, f.mac, packet.ETHERTYPE_IPV4);
        sendOn(f, out[0..@max(packet.ETH_HEADER + len, packet.ETH_MIN_FRAME)]);
    }
}

// DHCP: asking for the address

const dhcp = packet.dhcp;

/// The metric of the default route a lease gives an interface beside the
/// card (the card's is 0): NetworkManager's for Wi-Fi, so the card wins
/// where both have one.
pub const LINK_DHCP_METRIC: u32 = 600;

/// What DHCP keeps for one interface, the card's (`card_dhcp`) or one
/// beside it, in the slot of its `Iface` (`dhcps`, kept apart so that an
/// `Iface` made anew leaves it be). With the stack's lock held.
pub const Dhcp = struct {
    /// The exchange going on (`configureOn`, `leaseStep`): its number (0:
    /// none), and the server's last answer in it.
    xid: u32 = 0,
    reply: ?dhcp.Reply = null,
    /// The lease the address came with (null: none, or the address was
    /// not from DHCP), and when to ask again for it if the last ask got
    /// no answer.
    lease: ?dhcp.Lease = null,
    retry_ms: u64 = 0,
    /// The link came back: the lease is renewed now, whatever its phase;
    /// with no answer it stays as it was.
    verify: bool = false,
    /// The link came up while there was no lease: whoever keeps asking
    /// for one asks now (`keepAddressOn`), not when its wait is over.
    link_came: bool = false,
    /// The name server the lease named (0: none), and its seconds (0: not
    /// from DHCP).
    dns: Ip = 0,
    lease_seconds: u32 = 0,
    /// Whoever keeps the lease, woken when the link comes back, when a
    /// program sets or takes the address, and when the interface goes.
    waiters: io.Queue = .{},
    /// An interface beside the card: whether a keeper of the stack's
    /// (`linkKeeper`) has it, and whether it is to stop (the interface
    /// is gone). While one has it, the interface's slot stays its own.
    keeper: enum { none, starting, running } = .none,
    stop: bool = false,
};

var dhcps: [MAX_IFACES]Dhcp = @splat(.{});
/// The card's.
pub const card_dhcp: *Dhcp = &dhcps[0];

/// Whether the interfaces beside the card that may have DHCP
/// (`links.Link.dhcp`, a Wi-Fi station's) have their address asked for
/// and kept by the kernel once their link is up, each by a thread of its
/// own (`linkKeeper`). Set at boot (`main.zig`); the test kernel leaves it
/// to the cases and scenarios that want it.
pub var dhcp_on_links: bool = false;

/// The keepers of the interfaces beside the card that are running.
var keepers: std.atomic.Value(usize) = .init(0);

/// How many keepers of interfaces beside the card are running (tests).
pub fn keepersRunning() usize {
    return keepers.load(.acquire);
}

/// A DHCP answer that came on the interface in slot `ifc`, with the lock
/// held: taken (true) if that interface is in an exchange and it is the
/// answer to it; else the sockets may have it.
fn dhcpIn(ifc: u8, data: []const u8) bool {
    const d = &dhcps[ifc];
    if (d.xid == 0) return false;
    if (dhcp_deaf) return true;
    d.reply = dhcp.parseReply(data, d.xid, ifaces[ifc].mac) orelse return false;
    _ = waiters.endAll(0);
    return true;
}

/// Whether the link of the interface in slot `ifc` is up. With the lock
/// held.
fn linkUpAt(ifc: u8) bool {
    return if (ifc == 0) carrier.load(.acquire) else ifaces[ifc].carrier;
}

/// Send a DHCP message from the interface in slot `ifc` to `to` (the
/// broadcast address: every server on its link), from its address (none
/// while it asks). Lost while its link is down, or if the server's
/// hardware address is not found. With the lock held; ARP may let it go.
fn dhcpSend(ifc: u8, to: Ip, message: []const u8) void {
    if (!linkUpAt(ifc)) return drop();
    const f = &ifaces[ifc];
    const mac = if (to == packet.IP_BROADCAST) packet.BROADCAST else blk: {
        const hop = if (f.address != 0 and f.onSubnet(to)) to else if (f.gateway != 0) f.gateway else return drop();
        break :blk resolveLocked(f, hop, 1000) orelse return drop();
    };
    udpOut(f, .{ .mac = mac, .ifc = ifc }, f.address, to, dhcp.CLIENT_PORT, dhcp.SERVER_PORT, message);
}

/// Send `message` to the DHCP server at `to` from the interface in slot
/// `ifc` and wait for an answer of kind `want`, sending again each
/// second, for `ms` in all (less if the interface goes). With the lock
/// held; released while waiting.
fn dhcpExchange(ifc: u8, to: Ip, message: []const u8, want: dhcp.Kind, ms: u64) ?dhcp.Reply {
    const d = &dhcps[ifc];
    const until = clock.nanos() + ms * std.time.ns_per_ms;
    var again: u64 = 0;
    d.reply = null;
    while (clock.nanos() < until and !d.stop) {
        if (d.reply) |r| {
            if (r.kind == want or r.kind == .nak) return r;
            d.reply = null; // an answer to an earlier message
        }
        if (clock.nanos() >= again) {
            dhcpSend(ifc, to, message);
            again = clock.nanos() + std.time.ns_per_s;
        }
        _ = io.waitTimeoutKillable(&waiters, &lock, timer.msToTicks(20));
    }
    return null;
}

/// A number for an exchange nobody else on the wire is likely to use.
fn newXid(mac: packet.Mac) u32 {
    return @truncate(clock.nanos() ^ std.mem.readInt(u32, mac[2..6], .big));
}

/// The least time between two asks while renewing (RFC 2131 4.4.5: 60
/// seconds); tests shorten it.
pub var lease_min_retry_ms: u64 = 60_000;
/// For tests: what DHCP servers say is not heard, as if none answered
/// (QEMU's server cannot be stopped).
pub var dhcp_deaf: bool = false;

/// Take what an ACK said for the interface in slot `ifc`: the address and
/// what goes with it (its default route, of the card's metric or
/// `LINK_DHCP_METRIC`), and the lease's times from `now_ms`. With the
/// lock held.
fn takeLease(ifc: u8, r: dhcp.Reply, now_ms: u64) void {
    const f = &ifaces[ifc];
    const d = &dhcps[ifc];
    if (f.address != r.address) f.arp = .{}; // another network, maybe: nothing known of it yet
    f.address = r.address;
    // A server that names no netmask: the address's old class would be
    // the rule; a /24 is what such servers mean in practice.
    f.netmask = if (r.netmask != 0) r.netmask else packet.ip(255, 255, 255, 0);
    f.gateway = r.router;
    f.metric = if (ifc == 0) 0 else LINK_DHCP_METRIC;
    d.dns = r.dns;
    d.lease_seconds = r.lease;
    d.lease = dhcp.Lease.fromReply(r, now_ms);
    d.retry_ms = 0;
    routeChanged(); // (a renewal may name another gateway)
}

/// Set the address by hand: `addr` with `mask`, and `gw` as the gateway
/// (0: none, only the subnet is reached). What DHCP gave is forgotten,
/// its lease with it (nothing renews it any more). From the kernel and
/// its tests; a program's route netlink request goes through
/// `changeConfig`.
pub fn setAddress(addr: Ip, mask: Ip, gw: Ip) void {
    defer tellChange();
    const held = lock.acquire();
    defer unlock(held);
    dropAddressLocked(0);
    card.address = addr;
    card.netmask = mask;
    card.gateway = gw;
    routeChanged();
    _ = card_dhcp.waiters.endAll(0);
}

/// What a program is told of the network (route netlink, `netlink.zig`):
/// the card, the address and what goes with it, as they are now.
pub const Config = struct {
    card: ?struct { mac: [6]u8, link_up: bool } = null,
    address: Ip = 0,
    netmask: Ip = 0,
    gateway: Ip = 0,
    /// Seconds left of the DHCP lease (null: none, set by hand).
    lease_left_s: ?u32 = null,
    /// The interfaces beside the card with an address, in the slots they
    /// have (one with `ifindex` 0: none).
    others: [MAX_IFACES - 1]OtherConfig = @splat(.{}),
    // (What is left of their leases is asked apart, `otherLeaseLeft`:
    // every copy of this on the way to route netlink is on the stack.)
};

/// Who is told when the card's link, the address, the netmask or the
/// gateway change (route netlink, which tells the sockets that listen:
/// `netlink.zig`), with what was told last and what is there now. Called
/// with no lock held, from the thread that made the change.
var config_hook: ?*const fn (before: Config, after: Config) void = null;
/// What the hook was last told (`told_lock`).
var told: Config = .{};
var told_lock: SpinLock = .{};

/// `f` hears of every change from now on (`config_hook`).
pub fn setConfigHook(f: *const fn (before: Config, after: Config) void) void {
    const now = config();
    const held = told_lock.acquire();
    defer told_lock.release(held);
    if (config_hook == null) told = now;
    config_hook = f;
}

/// Tell the hook, if what it was told last is not what is there now.
/// After whatever may have changed it has let the stack's lock go
/// (a `defer` before the one that takes the lock); from a thread.
fn tellChange() void {
    const hook = @atomicLoad(?*const fn (before: Config, after: Config) void, &config_hook, .acquire) orelse return;
    const now = config();
    var before: Config = undefined;
    {
        const held = told_lock.acquire();
        defer told_lock.release(held);
        const same_card = if (told.card) |a| (if (now.card) |b| a.link_up == b.link_up and std.mem.eql(u8, &a.mac, &b.mac) else false) else now.card == null;
        if (same_card and told.address == now.address and told.netmask == now.netmask and told.gateway == now.gateway and std.meta.eql(told.others, now.others)) return;
        before = told;
        told = now;
    }
    hook(before, now);
}

/// Seconds left of the lease `l` at `now` (null: it never ends).
fn leaseLeft(l: dhcp.Lease, now: u64) ?u32 {
    const never = std.math.maxInt(u64);
    return if (l.end_ms == never) null else @intCast(@min((l.end_ms -| now) / 1000, std.math.maxInt(u32) - 1));
}

/// The network as it is now: the card, the address, mask and gateway,
/// and what is left of the card's DHCP lease (what route netlink answers
/// from).
pub fn config() Config {
    // (The card's link is asked before the lock: a driver's question.)
    const card_info: @FieldType(Config, "card") = if (device) |d| .{ .mac = d.mac, .link_up = d.link_up() } else null;
    const held = lock.acquire();
    defer unlock(held);
    const now = nowMs();
    var c: Config = .{ .card = card_info, .address = card.address, .netmask = card.netmask, .gateway = card.gateway };
    for (ifaces[1..], &c.others) |*f, *o| {
        // (A slot whose keeper is still asking has no address: not told.)
        o.* = if (f.ifindex != 0 and f.address != 0) OtherConfig.of(f) else .{};
    }
    if (card_dhcp.lease) |l| c.lease_left_s = leaseLeft(l, now);
    return c;
}

/// Seconds left of the DHCP lease of the interface `ifindex` beside the
/// card (null: none, its address set by hand or not there).
pub fn otherLeaseLeft(ifindex: u32) ?u32 {
    const held = lock.acquire();
    defer unlock(held);
    const i = otherByIndex(ifindex) orelse return null;
    if (ifaces[i].address == 0) return null;
    const l = dhcps[i].lease orelse return null;
    return leaseLeft(l, nowMs());
}

/// Set the address, netmask and gateway a program asked for, if they are
/// still `old`'s (false: they changed meanwhile; look again). A new
/// address (or netmask) is one set by hand: what DHCP gave is forgotten
/// with its lease, as `setAddress` does; a new gateway alone keeps the
/// lease.
pub fn changeConfig(old: Config, addr: Ip, mask: Ip, gw: Ip) bool {
    defer tellChange();
    const held = lock.acquire();
    defer unlock(held);
    if (card.address != old.address or card.netmask != old.netmask or card.gateway != old.gateway) return false;
    if (addr != card.address or mask != card.netmask) dropAddressLocked(0);
    card.address = addr;
    card.netmask = mask;
    card.gateway = gw;
    routeChanged();
    // (Its keeper looks at what is there now: an address by hand is left
    // alone, none is asked for.)
    _ = card_dhcp.waiters.endAll(0);
    return true;
}

/// No address: only the loopback addresses work.
pub fn clearAddress() void {
    defer tellChange();
    const held = lock.acquire();
    defer unlock(held);
    dropAddressLocked(0);
}

/// No address any more on the interface in slot `ifc` (a lease run out
/// or refused, one given back, one set by hand instead). With the lock
/// held.
fn dropAddressLocked(ifc: u8) void {
    const f = &ifaces[ifc];
    const d = &dhcps[ifc];
    f.address = 0;
    f.netmask = 0;
    f.gateway = 0;
    if (ifc != 0) f.metric = 0;
    d.dns = 0;
    d.lease_seconds = 0;
    d.lease = null;
    d.verify = false;
    f.arp = .{};
    routeChanged();
}

/// Ask for the card's address with DHCP (`configureOn`).
pub fn configure(ms: u64) bool {
    return configureOn(0, ms);
}

/// Ask for an address for the interface in slot `ifc` with DHCP and take
/// what a server gives: the address, its netmask, the gateway, the name
/// server. Up to `ms` for each of the two exchanges (DISCOVER and OFFER,
/// REQUEST and ACK). False if no server gave one: then everything is as
/// it was. From a thread.
///
/// While it asks the interface has no address (the datagrams are from
/// 0.0.0.0, as the protocol wants), so nothing else can be sent or
/// answered through it.
fn configureOn(ifc: u8, ms: u64) bool {
    defer tellChange();
    const held = lock.acquire();
    defer unlock(held);
    const f = ifaceAt(ifc) orelse return false;
    const d = &dhcps[ifc];
    if (d.stop) return false;
    const before = .{ f.address, f.netmask, f.gateway };
    f.address = 0;
    d.xid = newXid(f.mac);
    defer d.xid = 0;
    var message: [dhcp.MIN_LEN]u8 = undefined;
    const got: ?dhcp.Reply = blk: {
        var len = dhcp.writeDiscover(&message, d.xid, f.mac);
        const offer = dhcpExchange(ifc, packet.IP_BROADCAST, message[0..len], .offer, ms) orelse break :blk null;
        if (offer.kind != .offer or offer.address == 0) break :blk null;
        len = dhcp.writeRequest(&message, d.xid, f.mac, offer.address, offer.server);
        const ack = dhcpExchange(ifc, packet.IP_BROADCAST, message[0..len], .ack, ms) orelse break :blk null;
        if (ack.kind != .ack or ack.address != offer.address) break :blk null;
        break :blk ack;
    };
    const r = got orelse {
        // (Unless a program set one meanwhile: then that one stays.)
        if (f.address == 0) f.address, f.netmask, f.gateway = before;
        routeChanged();
        return false;
    };
    f.arp = .{}; // another network, maybe: nothing known of it yet
    takeLease(ifc, r, nowMs());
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

/// Keep the card's lease (`maintainLeaseOn`).
pub fn maintainLease(ms: u64) LeaseEvent {
    return maintainLeaseOn(0, ms);
}

/// Keep the lease of the interface in slot `ifc` (RFC 2131 4.4.5): from
/// T1 a REQUEST to the server that gave it, from T2 to everyone, each
/// waiting up to `ms` for the answer and sent again later if none came
/// (`dhcp.Lease.nextAt`); at the end of the lease the address is given
/// up and asked for again (`configureOn`). While it asks, the address
/// stays: everything else goes on. One step, for whatever is due now;
/// from a thread (it waits).
fn maintainLeaseOn(ifc: u8, ms: u64) LeaseEvent {
    defer tellChange();
    const event = leaseStep(ifc, ms);
    if (event == .refused or event == .expired) _ = configureOn(ifc, ms);
    return event;
}

fn leaseStep(ifc: u8, ms: u64) LeaseEvent {
    const held = lock.acquire();
    defer unlock(held);
    const f = ifaceAt(ifc) orelse return .nothing;
    const d = &dhcps[ifc];
    const l = d.lease orelse return .nothing;
    const now = nowMs();
    // The link came back: renewed now, from the server that gave it.
    const verify = d.verify;
    d.verify = false;
    const phase = l.phase(now);
    const to = switch (phase) {
        .bound => if (verify) l.server else return .nothing,
        .expired => {
            dropAddressLocked(ifc);
            return .expired;
        },
        .renewing => l.server,
        .rebinding => packet.IP_BROADCAST,
    };
    if (now < d.retry_ms and !verify) return .nothing;
    d.xid = newXid(f.mac);
    defer d.xid = 0;
    var message: [dhcp.MIN_LEN]u8 = undefined;
    const len = dhcp.writeRenew(&message, d.xid, f.mac, l.address);
    const r = dhcpExchange(ifc, to, message[0..len], .ack, ms) orelse {
        // Not yet due: the lease goes on as it was, renewed at T1.
        if (phase == .bound) return .no_answer;
        // Counted from when it asked, in the phase it asked in: at T2 the
        // next ask goes to everyone at once.
        if (d.lease != null) d.retry_ms = l.nextAt(now, lease_min_retry_ms);
        return .no_answer;
    };
    // (A program set an address meanwhile: the lease is no longer its.)
    if (d.lease == null) return .nothing;
    if (r.kind != .ack or r.address != l.address) {
        dropAddressLocked(ifc);
        return .refused;
    }
    // (A server that does not name itself again is still the one.)
    var given = r;
    if (given.server == 0) given.server = l.server;
    takeLease(ifc, given, nowMs());
    return .renewed;
}

/// When `maintainLease` has something to do next for the card
/// (`leaseNextMsOn`).
pub fn leaseNextMs() ?u64 {
    return leaseNextMsOn(0);
}

/// When `maintainLeaseOn` has something to do next for the interface in
/// slot `ifc` (milliseconds of `clock.nanos`); null if there is no lease
/// to keep.
fn leaseNextMsOn(ifc: u8) ?u64 {
    const held = lock.acquire();
    defer unlock(held);
    const d = &dhcps[ifc];
    const l = d.lease orelse return null;
    if (d.verify) return nowMs();
    return switch (l.phase(nowMs())) {
        .bound => l.t1_ms,
        .renewing, .rebinding => @max(d.retry_ms, l.t1_ms),
        .expired => nowMs(),
    };
}

/// Wait up to `ms` for the lease's next step on the interface in slot
/// `ifc`, or less if the link comes back meanwhile (`linkChanged`), a
/// program changes the address, or the interface goes. For the thread
/// that keeps the lease.
fn leaseWait(ifc: u8, ms: u64) void {
    const held = lock.acquire();
    defer unlock(held);
    const d = &dhcps[ifc];
    if (d.verify or d.stop) return;
    _ = io.waitTimeoutKillable(&d.waiters, &lock, timer.msToTicks(ms));
}

/// The first wait before DHCP is asked again when no server answered; it
/// doubles with each ask that goes unanswered, to sixteen times
/// (`discoverWaitMs`). Tests shorten it.
pub var discover_wait_ms: u64 = 4000;
/// How long `keepAddressOn` waits for a link that is down before it
/// looks again (the tests make it short).
pub var link_wait_ms: u64 = 60_000;

/// How long to wait before asking DHCP again from scratch, after `tries`
/// asks in a row that nobody answered: 4 s, doubling to 64 (the backoff of
/// RFC 2131 4.1, which `dhclient` keeps to, then asking for as long as it
/// runs).
pub fn discoverWaitMs(tries: u32) u64 {
    return discover_wait_ms << @intCast(@min(tries, 4));
}

/// The thread that keeps an address: how many asks in a row went
/// unanswered.
pub const Keeper = struct { unanswered: u32 = 0 };

/// What `keepAddress` did.
pub const Kept = union(enum) {
    /// It waited: for the lease's next step, for the link, or to ask
    /// again.
    waited,
    /// A step of the lease (`maintainLease`).
    lease: LeaseEvent,
    /// DHCP was asked from scratch and gave an address.
    address,
    /// DHCP was asked from scratch and nobody answered.
    no_answer,
    /// There is no such interface (no card; one beside it gone): nothing
    /// to keep, ever.
    no_card,
};

/// One step of keeping the card's address (`keepAddressOn`), for the
/// thread that does (the boot's, `main.zig`).
pub fn keepAddress(k: *Keeper, ms: u64) Kept {
    return keepAddressOn(0, k, ms);
}

/// One step of keeping the address of the interface in slot `ifc`, for
/// the thread that does: the lease's next step when there is one
/// (`maintainLeaseOn`, waiting for it first); with none, DHCP asked from
/// scratch (`configureOn`), and again and again for as long as nobody
/// answers, 4 s after the first and then at twice the time up to 64 s,
/// at once when the link comes up. With the link down nothing is asked:
/// the link is waited for. An address set by hand (`setAddress`, route
/// netlink) is left alone: nothing is asked while there is one without a
/// lease. Each call waits `ms` at most for a server's answer. From a
/// thread.
fn keepAddressOn(ifc: u8, k: *Keeper, ms: u64) Kept {
    const d = &dhcps[ifc];
    if (@atomicLoad(bool, &d.stop, .acquire)) return .no_card;
    if (leaseNextMsOn(ifc)) |next| {
        k.unanswered = 0;
        const now = nowMs();
        if (next > now) {
            leaseWait(ifc, @min(next - now, 60_000));
            return .waited;
        }
        const event = maintainLeaseOn(ifc, ms);
        // (Run out or refused: asked again already, once.)
        if ((event == .expired or event == .refused) and !hasLease(ifc)) k.unanswered = 1;
        return .{ .lease = event };
    }
    const State = enum { no_card, by_hand, down, none };
    const state: State = blk: {
        const held = lock.acquire();
        defer unlock(held);
        const f = ifaceAt(ifc) orelse break :blk .no_card;
        if (d.stop) break :blk .no_card;
        const s: State = if (f.address != 0) .by_hand else .none;
        // With the link down nothing is asked: an ask would go nowhere,
        // and its answer be waited for in vain while the link comes up
        // (a card whose driver is a process attaches after the boot has
        // started asking; a Wi-Fi station is joined later). The link
        // coming up ends the wait.
        if (s == .none and !linkUpAt(ifc) and !d.link_came) {
            _ = io.waitTimeoutKillable(&d.waiters, &lock, timer.msToTicks(link_wait_ms));
            if (!d.link_came) break :blk .down;
            k.unanswered = 0;
            d.link_came = false;
            break :blk if (f.address != 0) .by_hand else .none;
        }
        // Not at once after an ask that went unanswered, and not at all
        // while an address is there by hand (looked at again now and
        // then, and when a program changes it); the link coming up ends
        // the wait.
        const wait = if (s == .by_hand) discoverWaitMs(4) else if (k.unanswered != 0) discoverWaitMs(k.unanswered - 1) else 0;
        if (wait != 0 and !d.link_came) {
            _ = io.waitTimeoutKillable(&d.waiters, &lock, timer.msToTicks(wait));
            if (d.link_came) k.unanswered = 0;
            d.link_came = false;
            // The wait before an ask is over: it goes now, unless there
            // is an address meanwhile (then that is looked at next).
            break :blk if (s == .by_hand or f.address != 0 or d.stop) .by_hand else .none;
        }
        d.link_came = false;
        break :blk s;
    };
    switch (state) {
        .no_card => return .no_card,
        .by_hand, .down => return .waited,
        .none => {},
    }
    if (configureOn(ifc, ms)) {
        k.unanswered = 0;
        return .address;
    }
    k.unanswered +|= 1;
    return .no_answer;
}

fn hasLease(ifc: u8) bool {
    const held = lock.acquire();
    defer unlock(held);
    return dhcps[ifc].lease != null;
}

/// For tests: the card's lease runs from now with these times (ms from
/// now), as if the server had given a short one.
pub fn leaseShorten(t1_ms: u64, t2_ms: u64, end_ms: u64) void {
    const held = lock.acquire();
    defer unlock(held);
    const now = nowMs();
    if (card_dhcp.lease) |*l| {
        l.start_ms = now;
        l.t1_ms = now + t1_ms;
        l.t2_ms = now + t2_ms;
        l.end_ms = now + end_ms;
    }
    card_dhcp.retry_ms = 0;
}

/// Give the card's address back (`releaseOn`).
pub fn release() bool {
    return releaseOn(0);
}

/// Give the address of the interface in slot `ifc` back to the server
/// that gave it (DHCPRELEASE, RFC 2131 4.4.6) and have none. False if
/// there was no lease to give back. From a thread (the server's hardware
/// address may have to be asked).
fn releaseOn(ifc: u8) bool {
    defer tellChange();
    const held = lock.acquire();
    defer unlock(held);
    const f = ifaceAt(ifc) orelse return false;
    const l = dhcps[ifc].lease orelse return false;
    var message: [dhcp.MIN_LEN]u8 = undefined;
    const len = dhcp.writeRelease(&message, newXid(f.mac), f.mac, l.address, l.server);
    // (Nothing is answered; if it cannot be sent, the lease runs out.)
    dhcpSend(ifc, l.server, message[0..len]);
    dropAddressLocked(ifc);
    return true;
}

// The keepers of the interfaces beside the card.

/// The link of the interface beside the card numbered `ifindex` came up:
/// a keeper of its own asks for its address and keeps it
/// (`linkKeeper`), if it may have DHCP (`links.Link.dhcp`), the
/// interfaces beside the card have it (`dhcp_on_links`) and none has it
/// yet. Its slot is made if it has none. No lock held.
fn startKeeper(ifindex: u32) void {
    if (!@atomicLoad(bool, &dhcp_on_links, .acquire)) return;
    const l = links.get(ifindex) orelse return;
    if (!l.dhcp or !l.up or !l.carrier) return;
    if (!txStart()) return;
    const slot: u8 = blk_slot: {
        const held = lock.acquire();
        defer unlock(held);
        const i = otherByIndex(ifindex) orelse blk: {
            for (ifaces[1..], 1..) |*o, n| if (o.ifindex == 0 and dhcps[n].keeper == .none) {
                o.* = .{ .ifindex = ifindex, .mac = l.mac, .carrier = true };
                @atomicStore(usize, &others_used, others_used + 1, .release);
                break :blk @as(u8, @intCast(n));
            };
            return;
        };
        if (dhcps[i].keeper != .none) return;
        dhcps[i] = .{ .keeper = .starting };
        break :blk_slot i;
    };
    _ = keepers.fetchAdd(1, .acq_rel);
    _ = thread.spawn(linkKeeper, null) catch {
        _ = keepers.fetchSub(1, .acq_rel);
        const held = lock.acquire();
        defer unlock(held);
        dhcps[slot] = .{};
        freeIfUnused(slot);
    };
}

/// The slot `i` beside the card has no address and no keeper: it is free
/// again. With the lock held.
fn freeIfUnused(i: u8) void {
    if (ifaces[i].address != 0 or dhcps[i].keeper != .none) return;
    ifaces[i] = .{};
    @atomicStore(usize, &others_used, others_used - 1, .release);
    routeChanged();
}

/// The thread that keeps the address of an interface beside the card,
/// as `main.zig`'s keeps the card's (`keepAddressOn`), one for each such
/// interface: an exchange waits seconds for its server, and one
/// interface's must not hold up another's renewal. It takes the slot
/// `startKeeper` made it, and ends when its interface goes, its slot
/// then freed.
fn linkKeeper() void {
    const log = std.log.scoped(.net);
    const claimed: ?u8 = blk: {
        const held = lock.acquire();
        defer unlock(held);
        for (dhcps[1..], 1..) |*d, i| if (d.keeper == .starting) {
            d.keeper = .running;
            break :blk @intCast(i);
        };
        break :blk null;
    };
    const ifc = claimed orelse {
        _ = keepers.fetchSub(1, .acq_rel);
        thread.exit();
    };
    var k: Keeper = .{};
    var said_none = false;
    while (true) {
        switch (keepAddressOn(ifc, &k, 4000)) {
            .waited => {},
            .address => {
                var line: [112]u8 = undefined;
                log.info("interface {d}: {s} (from DHCP)", .{ ifaces[ifc].ifindex, describeOn(ifc, &line) });
                said_none = false;
            },
            .no_answer => {
                if (!said_none) log.info("interface {d}: no DHCP server answered; asking again now and then", .{ifaces[ifc].ifindex});
                said_none = true;
            },
            .lease => {},
            .no_card => break,
        }
    }
    {
        const held = lock.acquire();
        defer unlock(held);
        dropAddressLocked(ifc);
        dhcps[ifc] = .{};
        freeIfUnused(ifc);
    }
    tellChange();
    _ = keepers.fetchSub(1, .acq_rel);
    thread.exit();
}

/// A program brings the interface beside the card numbered `ifindex`
/// down (`links.setUp`), its link still there: the lease its keeper
/// holds is given back first (DHCPRELEASE), as `dhclient -r` does, and
/// the frame let go before the link is (`txFlush`).
fn otherGoingDown(ifindex: u32) void {
    if (@atomicLoad(usize, &others_used, .acquire) == 0) return;
    const ifc = blk: {
        const held = lock.acquire();
        defer unlock(held);
        const i = otherByIndex(ifindex) orelse return;
        if (dhcps[i].keeper == .none or dhcps[i].lease == null) return;
        break :blk i;
    };
    if (releaseOn(ifc)) txFlush(200);
}

/// The names servers the leases named, the card's first, each once, in
/// `out` (for `/etc/resolv.conf`).
pub fn nameServers(into: []Ip) []Ip {
    const held = lock.acquire();
    defer unlock(held);
    var n: usize = 0;
    for (&ifaces, &dhcps, 0..) |*f, *d, i| {
        if (n == into.len) break;
        if (d.dns == 0 or (i != 0 and (f.ifindex == 0 or f.address == 0))) continue;
        if (std.mem.indexOfScalar(Ip, into[0..n], d.dns) != null) continue;
        into[n] = d.dns;
        n += 1;
    }
    return into[0..n];
}

/// An ARP message came on the interface `f`, with its own cache.
fn arpIn(f: *Iface, a: packet.Arp) void {
    // Merged as RFC 826 says: an address already known takes the
    // hardware address of any ARP message that carries it, also one not
    // for us (a gratuitous one, announcing a new card for an address);
    // one not known is kept only from what is for us. (As Linux by
    // default. Anyone on the wire can say anything here, as with ARP
    // anywhere.)
    if (a.target_ip != f.address) {
        if (f.address != 0 and a.sender_ip != 0 and a.sender_ip != f.address and f.arp.lookup(a.sender_ip) != null) {
            f.arp.insert(a.sender_ip, a.sender_mac);
        }
        return;
    }
    f.arp.insert(a.sender_ip, a.sender_mac);
    _ = waiters.endAll(0);
    if (a.op != packet.ARP_REQUEST) return;
    @memset(out[0..packet.ETH_MIN_FRAME], 0);
    packet.writeEthernet(&out, a.sender_mac, f.mac, packet.ETHERTYPE_ARP);
    packet.writeArp(out[packet.ETH_HEADER..], .{ .op = packet.ARP_REPLY, .sender_mac = f.mac, .sender_ip = f.address, .target_mac = a.sender_mac, .target_ip = a.sender_ip });
    sendOn(f, out[0..packet.ETH_MIN_FRAME]);
}

/// An ICMP message came for us, from the wire at `from_mac` (null: from
/// ourselves, through the loopback queue).
fn icmpIn(p: packet.Ipv4, from_mac: ?Hw) void {
    // A copy to each raw ICMP socket, the header first, before the
    // kernel looks at it (Linux's `raw_v4_input`): `ping` as user 0.
    for (&udp_socks) |*sock| {
        if (!sock.used or !sock.raw or sock.raw_proto != packet.PROTO_ICMP) continue;
        sock.pushParts(p.src, 0, p.dst, p.header, p.payload);
        if (sock.on_change) |f| f(sock.ctx);
        _ = sock.waiting.endAll(0);
    }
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
                sock.push(p.src, 0, p.dst, p.payload);
                if (sock.on_change) |f| f(sock.ctx);
                _ = sock.waiting.endAll(0);
            }
            const w = echo_wanted orelse return;
            if (p.src == w.from and e.id == w.id and e.seq == w.seq) {
                echo_seen = true;
                _ = waiters.endAll(0);
            }
        },
        else => {},
    }
}

fn nextId() u16 {
    return @atomicRmw(u16, &ip_id, .Add, 1, .monotonic) +% 1;
}

/// `frame` to the card; lost (counted as dropped) while its link is down.
fn sendFrame(dev: *const netdev.Device, frame: []const u8) void {
    if (!carrier.load(.acquire)) return drop();
    dev.send(frame) catch return drop();
    count(&stats.sent);
}

/// Ask everyone on the wire who has `next` (ARP), in `out`; the answer
/// comes to `arpIn`. With the lock held.
fn arpRequest(f: *Iface, next: Ip) void {
    count(&stats.arp_asked);
    // (The card's address as it is now: `f` may be from before a wait.)
    const src = if (f.slot() == 0) card.address else f.address;
    @memset(out[0..packet.ETH_MIN_FRAME], 0);
    packet.writeEthernet(&out, packet.BROADCAST, f.mac, packet.ETHERTYPE_ARP);
    packet.writeArp(out[packet.ETH_HEADER..], .{ .op = packet.ARP_REQUEST, .sender_mac = f.mac, .sender_ip = src, .target_mac = @splat(0), .target_ip = next });
    sendOn(f, out[0..packet.ETH_MIN_FRAME]);
}

/// The hardware address of `next` (on the subnet of `f`), asking with
/// ARP and waiting up to `ms` for the answer. With the lock held; it is
/// released while waiting.
fn resolveLocked(f: *Iface, next: Ip, ms: u64) ?packet.Mac {
    if (f.arp.lookup(next)) |m| return m;
    const until = clock.nanos() + ms * std.time.ns_per_ms;
    var asked: u64 = 0;
    while (clock.nanos() < until) {
        if (f.arp.lookup(next)) |m| return m;
        // Asked again every 200 ms, in case one was lost.
        if (clock.nanos() >= asked) {
            arpRequest(f, next);
            asked = clock.nanos() + 200 * std.time.ns_per_ms;
        }
        _ = io.waitTimeoutKillable(&waiters, &lock, timer.msToTicks(20));
    }
    return f.arp.lookup(next);
}

/// Send an ICMP echo request to `dst` and wait up to `ms` for its reply.
/// True if it came. From a thread (it waits).
pub fn ping(dst: Ip, id: u16, seq: u16, ms: u64) bool {
    const held = lock.acquire();
    defer unlock(held);
    const dev = device orelse return false;
    const next = nextHop(dst) orelse return false;
    if (!carrier.load(.acquire)) return false;
    const mac = resolveLocked(card, next, ms) orelse return false;
    echo_wanted = .{ .from = dst, .id = id, .seq = seq };
    echo_seen = false;
    defer echo_wanted = null;
    packet.writeEthernet(&out, mac, dev.mac, packet.ETHERTYPE_IPV4);
    const icmp_at = packet.ETH_HEADER + packet.IP_HEADER;
    const len = packet.writeIcmpEcho(out[icmp_at..], packet.ICMP_ECHO_REQUEST, id, seq, "MyOS ping MyOS ping");
    packet.writeIpv4(out[packet.ETH_HEADER..], card.address, dst, packet.PROTO_ICMP, nextId(), len);
    sendFrame(dev, out[0..@max(icmp_at + len, packet.ETH_MIN_FRAME)]);
    const until = clock.nanos() + ms * std.time.ns_per_ms;
    while (!echo_seen and clock.nanos() < until) {
        _ = io.waitTimeoutKillable(&waiters, &lock, timer.msToTicks(20));
    }
    return echo_seen;
}

fn dotted(a: Ip) [4]u8 {
    return .{ @truncate(a >> 24), @truncate(a >> 16), @truncate(a >> 8), @truncate(a) };
}

/// The configuration in words, for the log: "10.0.2.15/24, gateway
/// 10.0.2.2, name server 10.0.2.3".
pub fn describe(buf: []u8) []const u8 {
    return describeOn(0, buf);
}

/// `describe` for the interface in slot `ifc`.
fn describeOn(ifc: u8, buf: []u8) []const u8 {
    const f = &ifaces[ifc];
    const a = dotted(f.address);
    const g = dotted(f.gateway);
    const d = dotted(dhcps[ifc].dns);
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}/{d}, gateway {d}.{d}.{d}.{d}, name server {d}.{d}.{d}.{d}", .{
        a[0], a[1], a[2], a[3], @popCount(f.netmask),
        g[0], g[1], g[2], g[3], d[0],
        d[1], d[2], d[3],
    }) catch "?";
}

// TCP: the connections, on top of the protocol in `tcp.zig`
//
// A connection is a slot in a table: the protocol's state, its two
// buffers, where its segments go. A program holds it (through a socket,
// `socket.zig`; the kernel's tests hold it directly) until it closes it; the slot
// is freed when the protocol is done as well (a closed connection still
// has its last data and FIN to get through, and TIME-WAIT to sit out).
//
// What comes in is handled on the device's thread (over loopback: on the
// CPU that sent it); what a timer brings (a retransmission, the end of
// TIME-WAIT, an acknowledgment that has waited long enough) on a thread
// of TCP's own, woken by one kernel timer set for the earliest deadline
// of all connections. A segment finds its connection by a hash of its two
// ends (`findConn`) under the stack's lock, and is taken in under the
// connection's own, as are the programs' calls on it (the locks: at the
// top of this file).

const tcp = packet.tcp;

pub const TcpError = error{
    NoDevice,
    /// ARP got no answer for the next hop.
    NoRoute,
    OutOfMemory,
    /// Every slot of the table is taken.
    TooMany,
    PortTaken,
    /// No local port for those ends: every one of the range is taken, or
    /// the one asked for already has a connection to that peer
    /// (`EADDRNOTAVAIL`, as Linux).
    NoPorts,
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

/// A connection's buffer, `BUFFER` bytes, taken from the heap as it is:
/// not filled with `undefined`'s bytes on the way in and out, as
/// `Allocator.alloc` and `free` do in a safe build. (Two such fills of
/// 64 KiB, each way and each buffer, were most of what opening and
/// closing a connection cost there; the heap poisons what is freed in
/// the test kernel, where that is wanted.)
fn allocBuffer() error{OutOfMemory}![]u8 {
    const p = heap.allocator.rawAlloc(BUFFER, .@"16", @returnAddress()) orelse return error.OutOfMemory;
    _ = held_bytes.fetchAdd(BUFFER, .monotonic);
    return p[0..BUFFER];
}

fn freeBuffer(buf: []u8) void {
    if (buf.len == 0) return;
    _ = held_bytes.fetchSub(buf.len, .monotonic);
    heap.allocator.rawFree(buf, .@"16", @returnAddress());
}

/// Bytes of the heap the stack holds for what it carries: connections'
/// buffers, UDP endpoints' queues, datagrams on their way through the
/// loopback queues, pieces put together; not each CPU's own (`NetCpu`),
/// kept for good. What a test counts, rather than the heap's bytes in
/// use, which every other user of the heap moves meanwhile.
var held_bytes: std.atomic.Value(usize) = .init(0);

pub fn heldBytes() usize {
    return held_bytes.load(.monotonic);
}

/// `len` bytes from the heap, counted as the stack's; null without memory.
fn takeBytes(len: usize) ?[]u8 {
    const b = heap.allocator.alloc(u8, len) catch return null;
    _ = held_bytes.fetchAdd(len, .monotonic);
    return b;
}

/// A copy of `data` from the heap, counted as the stack's.
fn dupeBytes(data: []const u8) ?[]u8 {
    const b = takeBytes(data.len) orelse return null;
    @memcpy(b, data);
    return b;
}

/// Give back what `takeBytes` gave.
fn giveBytes(b: []u8) void {
    _ = held_bytes.fetchSub(b.len, .monotonic);
    heap.allocator.free(b);
}
/// (A closed connection keeps its slot through TIME-WAIT, a minute: a
/// server that opens and closes many needs many; when they are all
/// taken, the oldest TIME-WAIT nobody holds gives its slot up.)
const MAX_CONNECTIONS = 1024;
const MAX_LISTENERS = 32;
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

/// A TCP connection's slot: the protocol's state (`tcp.Connection`), its
/// two buffers, where its segments go, and who holds it.
pub const Conn = struct {
    /// Its own lock (rank `net_conn`): `c`, where its segments go, its
    /// callback and its wait queue. Whoever holds it holds a reference.
    lock: SpinLock = .{ .rank = .net_conn },
    c: tcp.Connection = tcp.Connection.init(&.{}, &.{}),
    // What follows up to `waiting` is the connection's lock's.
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
    /// The interface `hop` is on (`Hw.ifc`: 0, the card).
    ifc: u8 = 0,
    /// When ARP was last asked about `hop` for it (milliseconds; 0: never).
    arp_asked: u64 = 0,
    /// How many times ARP was asked about its hop for it: what a test
    /// counts, rather than the stack's requests for every connection and
    /// ping (`stats.arp_asked`).
    arp_asks: u32 = 0,
    /// How many times the link coming back brought its timer to send
    /// again forward (`tcpLinkUp`): what a test counts, rather than how
    /// soon the data came back.
    link_resends: u32 = 0,
    /// Told when anything about it may have changed (data, room, its
    /// end): the socket on it wakes who waits for that. Called with the
    /// connection's lock held.
    on_change: ?*const fn (ctx: usize) void = null,
    ctx: usize = 0,
    /// Threads waiting for something of this connection (room, data, its
    /// opening, its end), under its lock: woken when it changes, and only
    /// they.
    waiting: io.Queue = .{},
    /// When `c` next has something to do though nothing comes (ms, as
    /// `nowMs`; `NO_DEADLINE`: never), as of its last `tcpPump`: what TCP's
    /// thread looks at, without the lock.
    due: std.atomic.Value(u64) = .init(NO_DEADLINE),

    // The stack's lock's, from here on.
    used: bool = false,
    /// References: the program's (from `tcpOpen` or `tcpAccept` to
    /// `tcpClose`), and one for each lookup in progress (a segment, TCP's
    /// thread). The slot is freed when there are none and it is `dead`.
    refs: std.atomic.Value(u32) = .init(0),
    /// Out of the tables (the hash, the TIME-WAIT list, its listener's
    /// queue): nothing finds it any more, and the last reference frees it.
    dead: bool = false,
    /// Nobody holds it any more: it leaves the tables when the protocol
    /// is done. Written with both locks held, so read with either.
    orphan: bool = false,
    /// The listener it came to, until a program accepts it. Once set
    /// (before anything can find it) it is only ever cleared, or moved to
    /// another listener of its group (`tcpUnlisten`), so a connection may
    /// look at it without the stack's lock to know whether it has to
    /// take it.
    listener: ?*Listener = null,
    /// While queued: open (or closed by the peer since), to be accepted;
    /// as its last `tcpPump` found it.
    acceptable: bool = false,
    /// It has been counted in its listener's `arrived`.
    arrived: bool = false,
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

const NO_DEADLINE = std.math.maxInt(u64);

/// A listener and its queue, under the stack's lock.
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
    /// It shares its port with others that asked to (`SO_REUSEPORT`):
    /// each new connection goes to one of them (`findListenerFor`).
    reuse_port: bool = false,
    /// Told when a connection may be there to accept (as `Conn.on_change`),
    /// with the stack's lock held.
    on_change: ?*const fn (ctx: usize) void = null,
    ctx: usize = 0,
    /// Threads waiting in `accept`, under the stack's lock.
    waiting: io.Queue = .{},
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
/// Where the local ports of connections to each peer have got to, and
/// its key (`tcp.LocalPorts`: 32 KiB).
var local_ports: tcp.LocalPorts = .{};
/// Counted, for tests and `/proc` later: SYN cookies sent and taken;
/// TIME-WAITs cut short for a new connection's slot (`allocConn`) and by
/// a new SYN of the same two ends (`tcpIn`). Added to atomically.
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

/// A connection's state as `/proc/net/tcp`'s number (Linux's `TCP_*`).
fn linuxTcpState(s: tcp.State) u8 {
    return switch (s) {
        .closed => 0x07,
        .syn_sent => 0x02,
        .syn_received => 0x03,
        .established => 0x01,
        .fin_wait_1 => 0x04,
        .fin_wait_2 => 0x05,
        .close_wait => 0x08,
        .closing => 0x0B,
        .last_ack => 0x09,
        .time_wait => 0x06,
    };
}

/// `/proc/net/tcp`: the TCP connections and listeners, in Linux's format
/// (what `netstat` reads): each a line with its two ends, the state's
/// number and the queues and times at zero. The table is copied under
/// the stack's lock, so what is told is what was, and the text is made
/// without it.
pub fn procNetTcp(allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
    const Entry = struct {
        local: Ip,
        local_port: u16,
        remote: Ip,
        remote_port: u16,
        state: u8,
        inode: u64,
    };
    const entries = try allocator.alloc(Entry, MAX_CONNECTIONS + MAX_LISTENERS);
    defer allocator.free(entries);
    var n: usize = 0;
    {
        const held = lock.acquire();
        defer unlock(held);
        // The listeners first: LISTEN, no peer.
        for (&listeners) |*l| {
            if (!l.used) continue;
            entries[n] = .{ .local = l.addr, .local_port = l.port, .remote = 0, .remote_port = 0, .state = 0x0A, .inode = 0 };
            n += 1;
        }
        for (0..conns_top) |i| {
            const cn = &conns[i];
            if (!cn.used or cn.dead) continue;
            entries[n] = .{
                .local = cn.c.local.addr,
                .local_port = cn.c.local.port,
                .remote = cn.c.remote.addr,
                .remote_port = cn.c.remote.port,
                .state = linuxTcpState(cn.c.state),
                .inode = i + 1,
            };
            n += 1;
        }
    }
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    try list.appendSlice(allocator, "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n");
    var line: [128]u8 = undefined;
    for (entries[0..n], 0..) |e, i| {
        const text = std.fmt.bufPrint(
            &line,
            \\{d: >3}: {X:0>8}:{X:0>4} {X:0>8}:{X:0>4} {X:0>2} 00000000:00000000 00:00000000 00000000 {d: >7} {d: >8} {d} 1 0000000000000000 100 0 0 10 0
            \\
        ,
            .{ i, @byteSwap(e.local), e.local_port, @byteSwap(e.remote), e.remote_port, e.state, 0, 0, e.inode },
        ) catch unreachable; // a line is some 110 bytes
        try list.appendSlice(allocator, text);
    }
    return list.toOwnedSlice(allocator);
}
var tcp_timer: timer.Timer = .{ .callback = tcpTimerFired };
var tcp_thread: ?*thread.Thread = null;
var tcp_due: std.atomic.Value(bool) = .init(false);

fn tcpInit() void {
    random.bytes(&tcp_secret);
    random.bytes(&cookie_secret);
    random.bytes(&hash_secret);
    random.bytes(&local_ports.key);
    tcp_thread = thread.spawn(tcpWorker, null) catch null;
}

fn nowMs() u64 {
    return clock.nanos() / std.time.ns_per_ms;
}

/// The time for a call into `cn`'s connection: the milliseconds it takes,
/// with the microsecond of the same reading given to it for RACK
/// (`tcp.Connection.clock_us`). With `cn`'s lock held.
fn connNow(cn: *Conn) u64 {
    const ns = clock.nanos();
    cn.c.clock_us = ns / std.time.ns_per_us;
    return ns / std.time.ns_per_ms;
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

/// A keyed hash of a connection's two ends: nobody who does not know the
/// key can pick ends that hash alike.
fn endsHash(local: tcp.Endpoint, remote: tcp.Endpoint) u64 {
    return tcp.endsHash(&hash_secret, local, remote);
}

/// For tests: the key of `endsHash` set to `key`, and the one it was
/// returned (to be put back). The connections' table is found by that
/// hash, so it is changed only while there is no connection: null, and
/// nothing changed, if there is one.
pub fn tcpSetHashKey(key: [16]u8) ?[16]u8 {
    const held = lock.acquire();
    defer lock.release(held);
    for (conns[0..conns_top]) |*cn| if (cn.used) return null;
    const was = hash_secret;
    hash_secret = key;
    return was;
}

/// For tests: the listener on `port` a connection from `remote` to the
/// address `to` would be given to now (`findListenerFor`).
pub fn tcpListenerFor(port: u16, to: Ip, remote: tcp.Endpoint) ?*Listener {
    const held = lock.acquire();
    defer lock.release(held);
    return findListenerFor(port, to, remote);
}

/// The bucket of `conn_buckets` for a connection of these two ends.
fn connBucket(local: tcp.Endpoint, remote: tcp.Endpoint) usize {
    return @intCast(endsHash(local, remote) % CONN_BUCKETS);
}

/// For tests: the bucket a connection of these ends is in, to make
/// connections that share one.
pub fn tcpBucket(local: tcp.Endpoint, remote: tcp.Endpoint) usize {
    return connBucket(local, remote);
}

/// `cn`'s two ends are set: it can be found by them. With the stack's
/// lock held.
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

/// The connection of these two ends, with a reference taken (`unref`
/// lets it go). With the stack's lock held.
fn findConn(local: tcp.Endpoint, remote: tcp.Endpoint) ?*Conn {
    var at = conn_buckets[connBucket(local, remote)];
    while (at) |cn| : (at = cn.hash_next) {
        if (cn.c.local.port == local.port and cn.c.remote.port == remote.port and cn.c.remote.addr == remote.addr and cn.c.local.addr == local.addr) {
            ref(cn);
            return cn;
        }
    }
    return null;
}

/// Whether a connection of these two ends is there. With the stack's
/// lock held.
fn connExists(local: tcp.Endpoint, remote: tcp.Endpoint) bool {
    const cn = findConn(local, remote) orelse return false;
    _ = cn.refs.fetchSub(1, .acq_rel); // (found in the table, so not dead: nothing to free)
    return true;
}

fn listenBucket(port: u16) *?*Listener {
    return &listen_buckets[port % LISTEN_BUCKETS];
}

fn findListener(port: u16) ?*Listener {
    var at = listenBucket(port).*;
    while (at) |l| : (at = l.hash_next) if (l.port == port) return l;
    return null;
}

/// The listener on `port` that takes a connection from `remote` to the
/// address `to`. Of several that share the port (`SO_REUSEPORT`), the
/// one a keyed hash of the two ends picks, as Linux's
/// `reuseport_select_sock` does: each connection to one of them, and
/// the connections spread over all of them, a SYN and the ACK that
/// brings its cookie back to the same one while they stay the same.
fn findListenerFor(port: u16, to: Ip, remote: tcp.Endpoint) ?*Listener {
    var n: u64 = 0;
    var at = listenBucket(port).*;
    while (at) |l| : (at = l.hash_next) {
        if (l.port == port and (l.addr == 0 or l.addr == to)) n += 1;
    }
    if (n == 0) return null;
    var pick = tcp.pickAmong(endsHash(.{ .addr = to, .port = port }, remote), n);
    at = listenBucket(port).*;
    while (at) |l| : (at = l.hash_next) {
        if (l.port != port or (l.addr != 0 and l.addr != to)) continue;
        if (pick == 0) return l;
        pick -= 1;
    }
    unreachable;
}

/// Where `cn`, waiting at `l`, goes when `l` closes: another listener of
/// its group (`SO_REUSEPORT`, the same port and address) with room in
/// its queue, the one its SYN would go to now if that one has room (so
/// they spread as new ones do), else the first with room; null if there
/// is none. `l` is out of its chain already. With the stack's lock held.
fn groupMate(l: *const Listener, cn: *const Conn) ?*Listener {
    if (!l.reuse_port) return null;
    if (findListenerFor(l.port, cn.c.local.addr, cn.c.remote)) |to| {
        if (to.reuse_port and to.addr == l.addr and freePlace(to) != null) return to;
    }
    var at = listenBucket(l.port).*;
    while (at) |one| : (at = one.hash_next) {
        if (one != l and one.port == l.port and one.addr == l.addr and one.reuse_port and freePlace(one) != null) return one;
    }
    return null;
}

/// Whether a socket may listen on `port` at `addr`: nothing listens there,
/// or only listeners that share it (`SO_REUSEPORT`) at the same address,
/// and the socket asks to share it too. As Linux, every one of them must
/// have asked; which programs may listen on a port at all is the
/// network grant's to say (`netgrant.zig`), where Linux also wants the
/// same user.
/// With the stack's lock held.
fn mayListen(port: u16, addr: Ip, reuse_port: bool) bool {
    var at = listenBucket(port).*;
    while (at) |l| : (at = l.hash_next) {
        if (l.port != port) continue;
        if (!reuse_port or !l.reuse_port or l.addr != addr) return false;
    }
    return true;
}

/// A free slot with buffers of its own; with none free, the slot of the
/// oldest connection nobody holds or looks at in TIME-WAIT
/// (`tw_oldest`). With the stack's lock held. No references yet.
fn allocConn() TcpError!*Conn {
    if (free_count == 0 and fresh_slots == MAX_CONNECTIONS) {
        var old = tw_oldest;
        while (old) |o| : (old = o.tw_next) if (o.refs.load(.acquire) == 0) break;
        const take = old orelse return error.TooMany;
        markDead(take); // (and freed: nobody has a reference)
        count(&tcp_stats.time_wait_recycled);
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
    const rx = allocBuffer() catch {
        giveSlotBack(i);
        return error.OutOfMemory;
    };
    const tx = allocBuffer() catch {
        freeBuffer(rx);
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

/// The slot `i`, which `allocConn` took, is free again.
fn giveSlotBack(i: usize) void {
    free_slots[free_count] = @intCast(i);
    free_count += 1;
    while (conns_top != 0 and !conns[conns_top - 1].used) conns_top -= 1;
}

/// `cn` leaves the tables: nothing finds it from now on. Freed now if
/// nobody has a reference to it (then nobody has its lock either), else
/// by the last `unref`. With the stack's lock held.
fn markDead(cn: *Conn) void {
    if (cn.dead) return;
    cn.dead = true;
    if (cn.in_tw) twRemove(cn);
    unhashConn(cn);
    if (cn.listener) |l| {
        for (&l.queue) |*q| if (q.* == cn) {
            q.* = null;
        };
        @atomicStore(?*Listener, &cn.listener, null, .release);
    }
    if (cn.refs.load(.acquire) == 0) freeConn(cn);
}

/// The slot of `cn`, dead and with no references, is free. With the
/// stack's lock held.
fn freeConn(cn: *Conn) void {
    freeBuffer(cn.c.rx.buf);
    freeBuffer(cn.c.tx.buf);
    cn.* = .{};
    giveSlotBack((@intFromPtr(cn) - @intFromPtr(&conns[0])) / @sizeOf(Conn));
}

/// One more reference to `cn`, which the caller found in the tables.
/// With the stack's lock held: references are only ever taken under it,
/// to connections that are not dead.
fn ref(cn: *Conn) void {
    _ = cn.refs.fetchAdd(1, .acq_rel);
}

/// Let go of a reference to `cn` (not holding its lock); the last one of
/// a connection that has left the tables frees it. Only the last one
/// takes the stack's lock: then whoever made "dead, and no references"
/// true frees it, under that lock, once (`markDead` frees one that has
/// none; one found here dead with none left is this one's to free, as
/// nothing takes a reference to a dead connection, and a slot freed and
/// used again meanwhile is not dead with none, for its own last
/// reference or `markDead` would have freed it).
fn unref(cn: *Conn) void {
    if (cn.refs.fetchSub(1, .acq_rel) != 1) return;
    const held = lock.acquire();
    defer lock.release(held);
    if (cn.used and cn.dead and cn.refs.load(.acquire) == 0) freeConn(cn);
}

/// Take `cn`'s lock (with a reference to it).
fn connLock(cn: *Conn) SpinLock.Held {
    return cn.lock.acquire();
}

/// Let go of `cn`'s lock, then take in what was queued for ourselves
/// meanwhile (its segments to another connection of ours, and the
/// answers), before interrupts come back: so the call returns with what
/// it sent taken in, and two connections are never locked together.
fn connUnlock(cn: *Conn, held: SpinLock.Held) void {
    cn.lock.drop();
    deliverQueued();
    cpu.restoreInterrupts(held.flags);
}

/// Bumped whenever the address, netmask or gateway change: a connection
/// whose `route_gen` is older looks for its next hop again.
var route_gen: u32 = 1;

fn routeChanged() void {
    route_gen +%= 1;
    if (route_gen == 0) route_gen = 1; // (0 is a connection's "never")
}

/// Where `cn`'s segments go now, never waiting (`resolveLocked` waits,
/// and must not be asked for every segment sent, nor on the card's or
/// TCP's thread). With `cn`'s lock held; takes the stack's for the
/// routing and the ARP cache. The next hop is found again if the address
/// or gateway changed (DHCP, `setAddress`); its hardware address is what
/// the ARP cache says now, so a new reply or a gratuitous ARP is followed
/// at the next segment. Gone from the cache (pushed out by others, or the
/// network changed), it is asked for again without waiting, at most once
/// a second, and the address known before used meanwhile (unless the hop
/// itself changed: then nothing goes until the answer comes; TCP sends
/// again). And when TCP's segments are not getting through (two timeouts
/// in a row, RFC 1122 3.3.1.4's negative advice), ARP is asked again too,
/// so a card replaced behind the same address is found: the answer goes
/// into the cache. (Linux confirms a neighbour from TCP's forward
/// progress and asks again when it goes stale; this cache has no ages,
/// so only the trouble is acted on.)
fn route(cn: *Conn, now: u64) union(enum) { loopback, card: Hw, nowhere } {
    if (cn.loopback) return .loopback;
    const held = lock.acquire();
    defer lock.release(held);
    if (cn.route_gen != route_gen) {
        const r = routeTo(cn.c.remote.addr) orelse Hop{ .ifc = cn.ifc, .hop = 0 };
        if (r.hop != cn.hop or r.ifc != cn.ifc) {
            cn.hop = r.hop;
            cn.ifc = r.ifc;
            cn.mac = null;
            cn.arp_asked = 0;
        }
        cn.route_gen = route_gen;
    }
    const f = ifaceAt(cn.ifc) orelse return .nowhere;
    if (cn.hop != 0) {
        const known = f.arp.lookup(cn.hop);
        if (known) |m| cn.mac = m;
        if (known == null or cn.c.retries >= 2) {
            if (cn.arp_asked == 0 or now -| cn.arp_asked >= 1000) {
                cn.arp_asked = @max(now, 1);
                arpRequest(f, cn.hop);
                cn.arp_asks +%= 1;
            }
        }
    }
    return if (cn.mac) |m| .{ .card = .{ .mac = m, .ifc = cn.ifc } } else .nowhere;
}

/// Everything `cn` has to say goes on the wire; whoever waits on it is
/// told; and what follows for the tables (its listener, its end, the
/// timer) is done, with the stack's lock only when there is any. With
/// `cn`'s lock held.
fn tcpPump(cn: *Conn) void {
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    const now = connNow(cn);
    // (Before any segment is written: an ARP request takes `out`.)
    const to = route(cn, now);
    // Nothing to write segments in (no memory for this CPU's buffer):
    // they wait, and go when the connection is next looked at.
    if (myNetCpu()) |me| {
        const frame = &me.frame;
        var sent: usize = 0;
        // (Bounded: a window's worth at a time; the rest when it is acknowledged.)
        while (sent < 64) : (sent += 1) {
            const len = cn.c.transmit(now, frame[at..]) orelse break;
            if (cn.c.remote.addr == tcp_lose_to) continue;
            switch (to) {
                .loopback => ipSendIn(frame, null, cn.c.local.addr, cn.c.remote.addr, packet.PROTO_TCP, len),
                .card => |m| ipSendIn(frame, m, cn.c.local.addr, cn.c.remote.addr, packet.PROTO_TCP, len),
                // Nowhere to send it yet: lost on the way, as it may be on any
                // wire, and sent again.
                .nowhere => drop(),
            }
        }
    }
    if (cn.on_change) |f| f(cn.ctx);
    _ = cn.waiting.endAll(0);
    // Nobody holds it and nothing more is sent or taken in: all that is
    // left is to answer a FIN that comes again. Its buffers go now, not
    // when TIME-WAIT is over.
    const into_tw = cn.c.state == .time_wait and cn.orphan and cn.c.rx.buf.len != 0;
    if (into_tw) {
        freeBuffer(cn.c.rx.buf);
        freeBuffer(cn.c.tx.buf);
        cn.c.rx = .{ .buf = &.{} };
        cn.c.tx = .{ .buf = &.{} };
    }
    const due = cn.c.nextDeadline() orelse NO_DEADLINE;
    cn.due.store(due, .seq_cst);
    // (`acceptable` is written with both locks held, so it is read here
    // with this one.)
    const open = cn.c.state == .established or cn.c.state == .close_wait;
    const queued = @atomicLoad(?*Listener, &cn.listener, .acquire) != null;
    const ended = cn.c.state == .closed and (cn.orphan or queued);
    const sooner = due < @atomicLoad(u64, &tcp_armed_at, .seq_cst);
    if (!(queued and open != cn.acceptable) and !ended and !into_tw and !sooner) return;
    const held = lock.acquire();
    defer lock.release(held);
    if (cn.listener) |l| {
        // Its listener hears when it comes to be there to accept, or
        // leaves (one thread in `accept` is woken for each that comes,
        // as Linux wakes one).
        if (open != cn.acceptable or cn.c.state == .closed) {
            cn.acceptable = open;
            if (open and !cn.arrived) {
                cn.arrived = true; // one more to accept: an edge for its listener's socket
                l.arrived +%= 1;
            }
            if (l.on_change) |f| f(l.ctx);
            if (open) _ = l.waiting.endFirst(0);
        }
    }
    if (cn.c.state == .closed and (cn.orphan or cn.listener != null)) {
        markDead(cn); // (freed by the caller's `unref`)
    } else if (into_tw) {
        twAdd(cn);
    }
    if (due < tcp_armed_at) armTimer(due, now);
}

/// What `out` holds after room for the Ethernet and IPv4 headers (`len`
/// bytes of the protocol `proto`: a TCP segment, a UDP datagram) goes
/// from `src` to `dst`: to the card at `mac`, or back to ourselves. With
/// the stack's lock held.
fn ipSend(mac: ?Hw, src: Ip, dst: Ip, proto: u8, len: usize) void {
    ipSendIn(&out, mac, src, dst, proto, len);
}

/// `ipSend` from `frame`: `out`, or a CPU's own buffer.
fn ipSendIn(frame: *[FRAME]u8, hw: ?Hw, src: Ip, dst: Ip, proto: u8, len: usize) void {
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    packet.writeIpv4(frame[packet.ETH_HEADER..], src, dst, proto, nextId(), len);
    const to = hw orelse return loopSend(frame[packet.ETH_HEADER .. at + len]);
    const f = &ifaces[to.ifc];
    packet.writeEthernet(frame, to.mac, f.mac, packet.ETHERTYPE_IPV4);
    sendOn(f, frame[0..@max(at + len, packet.ETH_MIN_FRAME)]);
}

/// When the one timer is set to go off (milliseconds, as `nowMs`;
/// `NO_DEADLINE`: it is not set). Written with the stack's lock held. A
/// connection whose deadline comes before that sets it earlier
/// (`tcpPump`), without looking at the others; TCP's thread sets it for
/// the earliest deadline of all after each round (`tcpTimers`). So a
/// deadline that moved later costs at most a round that finds nothing to
/// do, and a segment never looks through the table.
var tcp_armed_at: u64 = NO_DEADLINE;

fn armTimer(at: u64, now: u64) void {
    @atomicStore(u64, &tcp_armed_at, at, .seq_cst);
    timer.set(&tcp_timer, timer.msToTicks(at -| now));
}

/// The timer's interrupt: the work is the thread's.
fn tcpTimerFired(_: *timer.Timer) void {
    wakeTcp();
}

/// TCP's thread: what the CPUs' loopback queues still hold after the
/// calls that filled them took in what they could; and when the timer
/// has fired, every connection whose deadline has come says what it has
/// to (a segment again, a probe) or ends (TIME-WAIT over, given up).
fn tcpWorker() void {
    _ = cpu.saveAndDisableInterrupts(); // `block` wants them off
    while (true) {
        while (!tcp_due.swap(false, .acq_rel)) thread.block();
        cpu.restoreInterrupts(1 << 9);
        // With interrupts off, as a CPU takes in its own (`deliverQueued`),
        // in rounds of as many: never preempted in the middle of another
        // CPU's queue, whose threads may be waiting for it to be done
        // (`settleLoopback`).
        for (&net_cpus) |*slot| {
            const q = @atomicLoad(?*NetCpu, slot, .acquire) orelse continue;
            for (0..4 * LOOP_SLOTS / 32) |_| {
                const flags = cpu.saveAndDisableInterrupts();
                const left = drainQueue(q, 32);
                cpu.restoreInterrupts(flags);
                if (!left) break;
            }
        }
        tcpTimers(nowMs());
        _ = cpu.saveAndDisableInterrupts();
    }
}

/// A round of the deadlines: each connection that is due is looked at,
/// with its lock (and a reference, taken a few at a time under the
/// stack's lock); then the timer is set for the earliest of all. With no
/// lock held.
///
/// The timer is first marked as not set: a connection whose deadline
/// changes during the round then sets it itself (`tcpPump`), and one
/// whose deadline changed before is seen by the round (both sides write
/// and then read, in one order for all: `seq_cst`), so none is missed.
fn tcpTimers(now: u64) void {
    const top = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        @atomicStore(u64, &tcp_armed_at, NO_DEADLINE, .seq_cst);
        break :blk conns_top;
    };
    var i: usize = 0;
    while (i < top) {
        var batch: [16]*Conn = undefined;
        var n: usize = 0;
        {
            const held = lock.acquire();
            defer lock.release(held);
            while (i < top and n < batch.len) : (i += 1) {
                const cn = &conns[i];
                if (!cn.used or cn.dead or cn.due.load(.seq_cst) > now) continue;
                ref(cn);
                batch[n] = cn;
                n += 1;
            }
        }
        for (batch[0..n]) |cn| {
            const held = connLock(cn);
            tcpPump(cn);
            connUnlock(cn, held);
            unref(cn);
        }
    }
    var earliest: u64 = NO_DEADLINE;
    for (conns[0..top]) |*cn| earliest = @min(earliest, cn.due.load(.seq_cst));
    const held = lock.acquire();
    defer lock.release(held);
    if (earliest < tcp_armed_at) {
        armTimer(earliest, nowMs());
    } else if (tcp_armed_at == NO_DEADLINE) {
        _ = timer.cancel(&tcp_timer);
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

/// The connections in `l`'s queue that are not open yet (as their last
/// `tcpPump` found them).
fn halfOpen(l: *const Listener) usize {
    var n: usize = 0;
    for (l.queue) |q| {
        const cn = q orelse continue;
        n += @intFromBool(!cn.acceptable);
    }
    return n;
}

/// Where a connection from `peer` that came from the card at `from`
/// (null: from ourselves) sends: back there at first, and then where its
/// next hop is (`route`).
fn cameFrom(cn: *Conn, from: ?Hw, peer: Ip) void {
    cn.loopback = from == null;
    cn.route_gen = route_gen;
    const h = from orelse return;
    cn.mac = h.mac;
    cn.ifc = h.ifc;
    // (Its route's next hop if the route is through where it came from;
    // else none, and it answers where it came from until the routing
    // changes.)
    const r = routeTo(peer);
    cn.hop = if (r != null and r.?.ifc == h.ifc) r.?.hop else 0;
}

/// Answer the SYN `s` that came to `l` with a cookie, keeping nothing.
/// With the stack's lock held.
fn synCookie(l: *Listener, local: tcp.Endpoint, remote: tcp.Endpoint, s: tcp.Segment, from: ?Hw) void {
    const now = nowMs();
    const iss = tcp.cookie.make(&cookie_secret, local, remote, s.seq, s.mss orelse 536, now);
    l.cookie_at = now;
    count(&tcp_stats.cookies_sent);
    if (remote.addr == tcp_lose_to) return;
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    const len = tcp.cookie.writeSynAck(out[at..], s, local, remote, iss, BUFFER, now);
    ipSend(from, local.addr, remote.addr, packet.PROTO_TCP, len);
}

/// What `noConnection` made of a segment.
const Taken = union(enum) {
    /// Nothing more to do.
    done,
    /// A new connection, with a reference: its first `tcpPump` is the
    /// caller's, with its lock.
    made: *Conn,
};

/// The acknowledgment `s` came to `l` for no connection: if it brings
/// back a cookie `l` sent lately, the connection is made now, in `l`'s
/// queue. Null if it was not a cookie, and it is answered as any segment
/// for no connection. With the stack's lock held.
fn cookieAck(l: *Listener, local: tcp.Endpoint, remote: tcp.Endpoint, s: tcp.Segment, from: ?Hw) ?Taken {
    const now = nowMs();
    const sent = l.cookie_at orelse return null;
    if (now -| sent >= tcp.cookie.LIFETIME) return null;
    const iss = s.ack -% 1;
    const mss = tcp.cookie.check(&cookie_secret, local, remote, s.seq -% 1, iss, now) orelse return null;
    // (Dropped for want of room: the peer sends again, with the same cookie.)
    const place = freePlace(l) orelse return .done;
    const cn = allocConn() catch return .done;
    cameFrom(cn, from, remote.addr);
    cn.listener = l;
    place.* = cn;
    count(&tcp_stats.cookies_taken);
    cn.c.acceptCookie(now, local, remote, s, iss, mss);
    // (It is open now; if the ACK was not taken after all, the connection
    // is not left half open with no timer to end it.)
    if (cn.c.state == .syn_received) cn.c.abort();
    hashConn(cn);
    cn.refs.store(1, .release);
    return .{ .made = cn };
}

/// A TCP segment came in an IPv4 datagram for us, from the card at `from`
/// (null: from ourselves). With no lock held: its connection is found
/// under the stack's lock and the segment taken in under its own.
fn tcpIn(p: packet.Ipv4, from: ?Hw) void {
    const s = tcp.parse(p.payload, p.src, p.dst) orelse return drop();
    const local: tcp.Endpoint = .{ .addr = p.dst, .port = s.dst_port };
    const remote: tcp.Endpoint = .{ .addr = p.src, .port = s.src_port };
    var again = true;
    while (true) {
        const got: union(enum) { done, old: *Conn, new: *Conn } = blk: {
            const held = lock.acquire();
            if (findConn(local, remote)) |cn| {
                lock.release(held);
                break :blk .{ .old = cn };
            }
            defer unlock(held); // (what a reset queued for ourselves is taken in)
            break :blk switch (noConnection(p, s, local, remote, from)) {
                .done => .done,
                .made => |cn| .{ .new = cn },
            };
        };
        const cn = switch (got) {
            .done => return,
            .old => |cn| cn,
            .new => |cn| {
                // Made by the segment: its first segment goes now.
                const held = connLock(cn);
                tcpPump(cn);
                connUnlock(cn, held);
                unref(cn);
                return;
            },
        };
        // A new connection of the same two ends, to a listener, ends the
        // old one's TIME-WAIT if nobody holds it (as Linux): else the SYN
        // would be answered from TIME-WAIT, reset by the peer, and sent
        // again a second later. Then the SYN is looked at again: it is
        // the listener's now.
        const held = connLock(cn);
        var reopen = false;
        if (cn.c.takesNewSyn(s)) {
            const st = lock.acquire();
            reopen = cn.orphan and findListenerFor(s.dst_port, p.dst, remote) != null;
            lock.release(st);
        }
        if (reopen) {
            cn.c.endTimeWait();
            count(&tcp_stats.time_wait_reopened);
        } else if (cn.orphan and cn.c.newDataAfterClose(s)) {
            // Data for a connection nobody holds any more: a reset.
            cn.c.abort();
        } else {
            cn.c.receive(connNow(cn), s);
        }
        tcpPump(cn);
        connUnlock(cn, held);
        unref(cn);
        if (!reopen or !again) return;
        again = false;
    }
}

/// A segment for no connection, with the stack's lock held: a SYN for a
/// listener makes one, if there is room in the listener's queue, for
/// another half-open one, and in the table. Without room for half-open
/// ones (or a slot in the table) it is answered with a cookie and nothing
/// is kept; with the queue full of connections nobody accepted, nothing
/// is said (as Linux), and the peer's SYN comes again. An acknowledgment
/// for a listener may bring a cookie back. Anything else is answered
/// with a reset.
fn noConnection(p: packet.Ipv4, s: tcp.Segment, local: tcp.Endpoint, remote: tcp.Endpoint, from: ?Hw) Taken {
    if (s.flags.syn and !s.flags.ack and !s.flags.rst) {
        if (findListenerFor(s.dst_port, p.dst, remote)) |l| {
            const place = freePlace(l) orelse {
                drop();
                return .done;
            };
            if (halfOpen(l) >= halfOpenLimit(l)) {
                synCookie(l, local, remote, s, from);
                return .done;
            }
            const cn = allocConn() catch {
                synCookie(l, local, remote, s, from);
                return .done;
            };
            cn.c.accept(nowMs(), local, remote, s, initialSequence(local, remote));
            hashConn(cn);
            cameFrom(cn, from, remote.addr);
            cn.listener = l;
            place.* = cn;
            cn.refs.store(1, .release);
            return .{ .made = cn };
        }
    }
    if (s.flags.ack and !s.flags.syn and !s.flags.rst) {
        if (findListenerFor(s.dst_port, p.dst, remote)) |l| {
            if (cookieAck(l, local, remote, s, from)) |t| return t;
        }
    }
    if (p.src == tcp_lose_to) return .done;
    const at = packet.ETH_HEADER + packet.IP_HEADER;
    const len = tcp.writeReset(out[at..], s, p.src, p.dst) orelse return .done;
    ipSend(from, p.dst, p.src, packet.PROTO_TCP, len);
    return .done;
}

/// Wait on `queue` (a connection's, a listener's, a datagram socket's)
/// for something to happen to it, at most until `until` (nanoseconds of
/// the clock). False if that time has come. With `on` held, the lock of
/// what is waited for and the only one: let go while waiting.
fn tcpWait(queue: *io.Queue, on: *SpinLock, until: u64) TcpError!bool {
    const t = clock.nanos();
    if (t >= until) return false;
    // What this thread sent to ourselves is taken in before it sleeps:
    // it may be what it is about to wait for. (Unless the queue is being
    // taken in already: whoever does it wakes this thread.)
    if (myNetCpu()) |q| {
        if (@atomicLoad(usize, &q.count, .monotonic) != 0 and !@atomicLoad(bool, &q.draining, .monotonic)) {
            on.drop();
            if (drainQueue(q, 32)) wakeTcp();
            on.take();
            return true; // look again: something may have come of it
        }
    }
    // (In pieces of at most a minute: `until` may be "never".)
    const ticks = @max(timer.msToTicks(@min((until - t) / std.time.ns_per_ms, 60_000)), 1);
    if (io.waitTimeoutKillable(queue, on, ticks) == .interrupted) return error.Interrupted;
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
    const cn = blk: {
        const held = lock.acquire();
        defer lock.release(held);
        var mac: ?packet.Mac = null;
        var hop: Ip = 0;
        var ifc: u8 = 0;
        // (As the routing was before ARP was waited for: if it changed in
        // the meantime, the first segment looks again.)
        const gen = route_gen;
        const loopback = isLocal(dst);
        var src = localSource(dst);
        if (!loopback) {
            const r = routeTo(dst) orelse return if (device == null and others_used == 0) error.NoDevice else error.NoRoute;
            const f = ifaceAt(r.ifc) orelse return error.NoDevice;
            hop = r.hop;
            ifc = r.ifc;
            mac = resolveLocked(f, hop, 3000) orelse return error.NoRoute;
            // (Its address now: ARP's wait let the lock go.)
            src = f.address;
        }
        const remote: tcp.Endpoint = .{ .addr = dst, .port = port };
        var local: tcp.Endpoint = .{ .addr = src, .port = local_port };
        if (local_port != 0) {
            // Those four ends have a connection (TIME-WAIT too): as Linux.
            if (connExists(local, remote)) return error.NoPorts;
        } else {
            // A port of ours no connection to that peer has, nobody
            // listens on, and none of the last connections to that peer
            // had (`tcp.LocalPorts`).
            const Ends = struct {
                local: tcp.Endpoint,
                remote: tcp.Endpoint,
                fn taken(e: *const @This(), p: u16) bool {
                    return findListener(p) != null or connExists(.{ .addr = e.local.addr, .port = p }, e.remote);
                }
            };
            const ends: Ends = .{ .local = local, .remote = remote };
            local.port = local_ports.connectPort(local.addr, remote, &ends, Ends.taken, random.int(u32)) orelse return error.NoPorts;
        }
        const cn = try allocConn();
        cn.loopback = loopback;
        cn.hop = hop;
        cn.route_gen = gen;
        cn.mac = mac;
        cn.ifc = ifc;
        cn.c.connect(nowMs(), local, remote, initialSequence(local, remote));
        hashConn(cn);
        cn.refs.store(1, .release); // the caller's
        break :blk cn;
    };
    const held = connLock(cn);
    tcpPump(cn);
    connUnlock(cn, held);
    return cn;
}

/// Wait up to `ms` for a connection `tcpOpen` started to be open; the
/// reason, if it is not to be (refused, no answer, a signal while waiting).
pub fn tcpAwaitOpen(cn: *Conn, ms: u64) TcpError!void {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    const until = deadline(ms);
    while (cn.c.state == .syn_sent or cn.c.state == .syn_received) {
        if (!try tcpWait(&cn.waiting, &cn.lock, until)) return error.TimedOut;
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
    return tcpListenShared(port, addr, false);
}

/// `tcpListen`, sharing the port with other listeners that asked to, at
/// the same address, if `reuse_port` (`SO_REUSEPORT`): each new
/// connection goes to one of them, by a hash of its two ends.
pub fn tcpListenShared(port: u16, addr: Ip, reuse_port: bool) TcpError!*Listener {
    const held = lock.acquire();
    defer unlock(held);
    if (!mayListen(port, addr, reuse_port)) return error.PortTaken;
    for (&listeners) |*l| {
        if (l.used) continue;
        const head = listenBucket(port);
        l.* = .{ .port = port, .addr = addr, .reuse_port = reuse_port, .used = true, .hash_next = head.* };
        head.* = l;
        return l;
    }
    return error.TooMany;
}

/// Whether a socket may listen on `port` at `addr` (`mayListen`), for
/// `bind`.
pub fn tcpMayListen(port: u16, addr: Ip, reuse_port: bool) bool {
    const held = lock.acquire();
    defer unlock(held);
    return mayListen(port, addr, reuse_port);
}

/// A connection in `l`'s queue that is open (or was, and the peer has
/// closed it since). With the stack's lock held.
fn acceptable(l: *Listener) ?*?*Conn {
    for (&l.queue) |*q| {
        const cn = q.* orelse continue;
        if (cn.acceptable) return q;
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
    // One waiter is woken for each connection that comes (`tcpPump`):
    // one that leaves with one still there wakes the next.
    defer if (acceptable(l) != null) {
        _ = l.waiting.endFirst(0);
    };
    while (true) {
        if (acceptable(l)) |q| {
            const cn = q.*.?;
            q.* = null;
            @atomicStore(?*Listener, &cn.listener, null, .release);
            ref(cn); // the caller's
            return cn;
        }
        if (ms == 0) return error.WouldBlock;
        if (!try tcpWait(&l.waiting, &lock, until)) return error.TimedOut;
    }
}

/// Whether `tcpAccept` would find a connection now.
pub fn tcpAcceptReady(l: *Listener) bool {
    const held = lock.acquire();
    defer unlock(held);
    return acceptable(l) != null;
}

/// Stop listening: connections nobody accepted are reset. The listener
/// is out of its chain at once, so no SYN finds it; its slot is free
/// again once its queue is empty.
pub fn tcpUnlisten(l: *Listener) void {
    {
        const held = lock.acquire();
        defer lock.release(held);
        l.on_change = null;
        _ = l.waiting.endAll(0);
        var at = listenBucket(l.port);
        while (at.*) |one| : (at = &one.hash_next) {
            if (one == l) {
                at.* = l.hash_next;
                break;
            }
        }
    }
    while (true) {
        // One at a time: out of the queue under the stack's lock; into
        // the queue of another listener of its group if there is one
        // with room (none is lost when one of the listeners that share a
        // port closes: Linux resets them unless told to move them,
        // `tcp_migrate_req`); else reset, under its own lock.
        const cn = blk: {
            const held = lock.acquire();
            defer lock.release(held);
            for (&l.queue) |*q| {
                const one = q.* orelse continue;
                q.* = null;
                if (groupMate(l, one)) |to| {
                    if (freePlace(to)) |place| {
                        place.* = one;
                        @atomicStore(?*Listener, &one.listener, to, .release);
                        if (one.acceptable) {
                            to.arrived +%= 1; // (new there: an edge for its socket)
                            if (to.on_change) |f| f(to.ctx);
                            _ = to.waiting.endFirst(0);
                        }
                        continue;
                    }
                }
                @atomicStore(?*Listener, &one.listener, null, .release);
                ref(one);
                break :blk one;
            }
            l.* = .{};
            break :blk null;
        } orelse break;
        const held = connLock(cn);
        {
            // (Nobody holds it, nor will: written with both locks held.)
            const st = lock.acquire();
            defer lock.release(st);
            cn.orphan = true;
        }
        cn.c.abort();
        tcpPump(cn); // sends the reset, and it leaves the tables
        connUnlock(cn, held);
        unref(cn);
    }
}

/// Have `f(ctx)` called (with `cn`'s lock held) whenever something about
/// `cn` may have changed; null: no more.
pub fn tcpNotify(cn: *Conn, f: ?*const fn (usize) void, ctx: usize) void {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    cn.on_change = f;
    cn.ctx = ctx;
}

/// The same for a listener (called with the stack's lock held): a
/// connection may be there to accept.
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

/// Where `cn` stands, for `poll` and the socket calls.
pub fn tcpStatus(cn: *Conn) TcpStatus {
    const held = connLock(cn);
    defer connUnlock(cn, held);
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

/// `TcpEdges` of `cn`, from a `tcpNotify` callback: with `cn`'s lock held.
pub fn tcpEdgesLocked(cn: *Conn) TcpEdges {
    const room = cn.c.sendRoom();
    return .{
        .received = cn.c.rcv_nxt,
        .room = room,
        .writable = cn.c.canSend() and room != 0,
        .state = @as(u16, @backingInt(cn.c.state)) | @as(u16, @intFromBool(cn.c.peerClosed())) << 8 | @as(u16, @intFromBool(cn.c.err != null)) << 9,
    };
}

/// `Listener.arrived` of `l`, from a `tcpListenerNotify` callback: with
/// the stack's lock held.
pub fn tcpArrivedLocked(l: *Listener) u64 {
    return l.arrived;
}

/// The bytes of `cn` that can be read now (`FIONREAD`).
pub fn tcpPending(cn: *Conn) usize {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    return cn.c.readable();
}

/// The two ends of `cn`: ours and the peer's.
pub fn tcpEnds(cn: *Conn) struct { local: tcp.Endpoint, remote: tcp.Endpoint } {
    const held = connLock(cn);
    defer connUnlock(cn, held);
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
pub fn tcpKeepaliveTimes(cn: *Conn, idle_ms: u64, interval_ms: u64, probes: u8) void {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    cn.c.config.keep_idle = idle_ms;
    cn.c.config.keep_interval = interval_ms;
    cn.c.config.keep_count = probes;
    if (cn.c.keepalive) cn.c.setKeepalive(nowMs(), true);
    tcpPump(cn); // (for its deadline: nothing is sent for it now)
}

/// Turn keep-alive probes on or off (`SO_KEEPALIVE`).
pub fn tcpKeepalive(cn: *Conn, on: bool) void {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    cn.c.setKeepalive(nowMs(), on);
    tcpPump(cn); // (for its deadline: nothing is sent for it now)
}

/// `TCP_NODELAY`: turned on, what Nagle's rule holds goes now.
pub fn tcpNodelay(cn: *Conn, on: bool) void {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    cn.c.setNodelay(on);
    tcpPump(cn);
}

/// `TCP_QUICKACK`: turned on, an acknowledgment that waits goes now.
pub fn tcpQuickack(cn: *Conn, on: bool) void {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    cn.c.setQuickack(on);
    tcpPump(cn);
}

/// What `TCP_QUICKACK` reads back.
pub fn tcpQuickackOn(cn: *Conn) bool {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    return cn.c.quickack();
}

/// Queue what fits of `data` to be sent, without waiting; how much.
pub fn tcpSend(cn: *Conn, data: []const u8) TcpError!usize {
    const held = connLock(cn);
    defer connUnlock(cn, held);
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
    const held = connLock(cn);
    defer connUnlock(cn, held);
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
        const held = connLock(cn);
        defer connUnlock(cn, held);
        if (cn.c.canSend() and cn.c.sendRoom() == 0 and !try tcpWait(&cn.waiting, &cn.lock, until)) return error.TimedOut;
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
        const held = connLock(cn);
        defer connUnlock(cn, held);
        if (cn.c.readable() == 0 and !cn.c.peerClosed() and cn.c.state != .closed and !try tcpWait(&cn.waiting, &cn.lock, until)) return error.TimedOut;
    }
}

/// A port nothing listens on, from the range for ports nobody asked for,
/// odd ones first (`tcp.listenPort`). If every one is taken, one of them
/// anyway (`listen` then finds it taken).
pub fn tcpFreePort() u16 {
    const held = lock.acquire();
    defer unlock(held);
    const Listeners = struct {
        fn taken(_: void, p: u16) bool {
            return findListener(p) != null;
        }
    };
    return tcp.listenPort({}, Listeners.taken, random.int(u32)) orelse tcp.PORT_FIRST + 1;
}

/// Wait until `cn` has room to write (`.room`) or something to read
/// (`.data`), or can never have: its end, which the next call reports.
/// A signal ends the wait.
pub fn tcpAwait(cn: *Conn, what: enum { room, data }) TcpError!void {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    while (true) {
        switch (what) {
            .room => if (!cn.c.canSend() or cn.c.sendRoom() != 0) return,
            .data => if (cn.c.readable() != 0 or cn.c.peerClosed() or cn.c.state == .closed) return,
        }
        _ = try tcpWait(&cn.waiting, &cn.lock, FOREVER);
    }
}

/// Close our side and keep the connection: what is queued is still sent,
/// then a FIN; the peer may go on sending (`shutdown(SHUT_WR)`).
pub fn tcpShutdown(cn: *Conn) void {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    cn.c.close();
    tcpPump(cn);
}

/// A close with `SO_LINGER` and a time (`ms`): our side is closed now,
/// and the caller waits until the peer has acknowledged everything to
/// our FIN, at most `ms`, or until a signal (Linux's
/// `sk_stream_wait_close`: while in FIN-WAIT-1, CLOSING or LAST-ACK).
/// When the time is up the connection goes on being closed in order,
/// as on Linux, not reset. False, and nothing done, if there is data
/// nobody read: that close is a reset (`tcpRelease`).
pub fn tcpLinger(cn: *Conn, ms: u64) bool {
    const held = connLock(cn);
    defer connUnlock(cn, held);
    if (cn.c.readable() != 0) return false;
    cn.c.close();
    tcpPump(cn);
    const until = deadline(ms);
    while (cn.c.state == .fin_wait_1 or cn.c.state == .closing or cn.c.state == .last_ack) {
        const more = tcpWait(&cn.waiting, &cn.lock, until) catch break; // a signal
        if (!more) break; // the time is up
    }
    return true;
}

/// Let go of `cn`: what is queued is still sent, then our side is closed
/// in order, and the slot is freed when the protocol is done. If there
/// is data the caller never read, the peer is reset instead (it is told
/// that what it sent was not taken, as Linux does).
pub fn tcpClose(cn: *Conn) void {
    tcpRelease(cn, .orderly);
}

/// How a connection is let go of (`tcpRelease`).
pub const Release = enum {
    /// `tcpClose`: in order, or a reset if there is data nobody read.
    orderly,
    /// A reset now, and what was queued to send dropped: `SO_LINGER` with
    /// no time (Linux's `tcp_disconnect`). Not for a connection still
    /// opening: that one simply ends, as on Linux.
    reset,
    /// After `tcpLinger`: our side was closed then, and what came since
    /// is no reason for a reset (Linux looked for unread data before
    /// its FIN, not after).
    lingered,
};

/// Let go of `cn` (the caller's hold on it) the way `how` says.
pub fn tcpRelease(cn: *Conn, how: Release) void {
    {
        const held = connLock(cn);
        defer connUnlock(cn, held);
        cn.on_change = null;
        switch (how) {
            .orderly => if (cn.c.readable() != 0) cn.c.abort() else cn.c.close(),
            .reset => cn.c.abort(),
            .lingered => cn.c.close(),
        }
        cn.c.letGo(nowMs());
        {
            const st = lock.acquire();
            defer lock.release(st);
            cn.orphan = true;
        }
        tcpPump(cn);
    }
    unref(cn); // the caller's
}

/// For tests: the segment `s` comes from `src` to `dst` as if from the
/// wire (no options beyond a SYN's, no data). Its answers go where its
/// source is: to the loopback queue, or nowhere for `tcp_lose_to`.
pub fn tcpInject(src: Ip, dst: Ip, s: tcp.Segment) void {
    var buf: [tcp.HEADER + tcp.MAX_OPTIONS]u8 = undefined;
    const len = tcp.write(&buf, &.{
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
    const flags = cpu.saveAndDisableInterrupts();
    tcpIn(.{ .src = src, .dst = dst, .proto = packet.PROTO_TCP, .ttl = 64, .id = 0, .payload = buf[0..len] }, null);
    deliverQueued();
    cpu.restoreInterrupts(flags);
}

/// For tests: every connection nobody holds that sits out TIME-WAIT
/// ends it now, as if the wait had run out.
pub fn tcpEndTimeWaits() void {
    const held = lock.acquire();
    defer unlock(held);
    var at = tw_oldest;
    while (at) |cn| {
        at = cn.tw_next;
        markDead(cn);
    }
}

/// Connections in the table (for tests: none are left behind).
pub fn tcpCount() usize {
    const held = lock.acquire();
    defer unlock(held);
    var n: usize = 0;
    for (conns[0..conns_top]) |*cn| n += @intFromBool(cn.used);
    return n;
}

/// For a panic report: the connections by state, the loopback queues and
/// TCP's thread's timer, printed with `print`. Takes no lock (the other
/// CPUs are stopped) and reads what it finds: a table changed in the
/// middle of the report shows here as it was.
pub fn dumpForPanic(comptime print: fn (comptime []const u8, anytype) void) void {
    const states = comptime std.enums.values(tcp.State);
    var by_state: [states.len]usize = @splat(0);
    var used: usize = 0;
    var orphans: usize = 0;
    var dead: usize = 0;
    var timed_wait: usize = 0;
    for (conns[0..conns_top]) |*cn| {
        if (!cn.used) continue;
        used += 1;
        by_state[@backingInt(cn.c.state)] += 1;
        orphans += @intFromBool(cn.orphan);
        dead += @intFromBool(cn.dead);
        timed_wait += @intFromBool(cn.in_tw);
    }
    print("tcp: {d} connections in {d} slots ({d} nobody holds, {d} dead, {d} in the TIME-WAIT list)\n", .{ used, conns_top, orphans, dead, timed_wait });
    for (states, 0..) |s, i| {
        if (by_state[i] != 0) print("  {s}: {d}\n", .{ @tagName(s), by_state[i] });
    }
    print("  cookies sent {d} taken {d}; TIME-WAIT recycled {d} reopened {d}; due {}, timer at {d} ms (now {d})\n", .{
        tcp_stats.cookies_sent,   tcp_stats.cookies_taken, tcp_stats.time_wait_recycled, tcp_stats.time_wait_reopened,
        tcp_due.load(.monotonic), tcp_armed_at,            nowMs(),
    });
    for (&net_cpus, 0..) |*slot, i| {
        const q = @atomicLoad(?*NetCpu, slot, .acquire) orelse continue;
        print("  loopback queue of CPU {d}: {d} waiting, {s}taken in by CPU {d}, {d} takings-in\n", .{ i, q.count, if (q.draining) "being " else "last ", q.drainer, q.drains });
    }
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
    var n: usize = 0;
    var i: usize = 0;
    while (n < into.len) : (i += 1) {
        // The next one, with a reference; then looked at under its lock.
        const Found = struct { cn: *Conn, orphan: bool, queued: bool };
        const next: ?Found = blk: {
            const held = lock.acquire();
            defer lock.release(held);
            while (i < conns_top) : (i += 1) {
                const cn = &conns[i];
                if (!cn.used or cn.dead) continue;
                ref(cn);
                break :blk .{ .cn = cn, .orphan = cn.orphan, .queued = cn.listener != null };
            }
            break :blk null;
        };
        const found = next orelse break;
        const cn = found.cn;
        const held = connLock(cn);
        into[n] = .{
            .state = cn.c.state,
            .local = cn.c.local,
            .remote = cn.c.remote,
            .orphan = found.orphan,
            .queued = found.queued,
            .unacknowledged = cn.c.tx.len,
            .unread = cn.c.rx.len,
            .retries = cn.c.retries,
        };
        connUnlock(cn, held);
        unref(cn);
        n += 1;
    }
    return n;
}

/// Whether ARP has said where `a` is (for tests).
pub fn knows(a: Ip) bool {
    const held = lock.acquire();
    defer unlock(held);
    return card.arp.lookup(a) != null;
}

/// Where ARP has said `a` is, if it has (for tests that make frames).
pub fn macOf(a: Ip) ?packet.Mac {
    const held = lock.acquire();
    defer unlock(held);
    return card.arp.lookup(a);
}
