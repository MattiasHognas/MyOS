//! Packet sockets (`AF_PACKET`): Ethernet frames sent and taken whole
//! (`SOCK_RAW`) or with the header made and taken off by the kernel
//! (`SOCK_DGRAM`), on the interfaces of `net/links.zig` (a Wi-Fi
//! station's). What `dhclient`, `wpa_supplicant`'s EAPOL path and
//! `tcpdump` use on Linux.
//!
//! A socket listens to one protocol (an EtherType; `ETH_P_ALL`, every
//! one; 0, none until it is bound to one), on one interface or on all of
//! them, and gets a copy of each frame an interface takes in that it
//! listens for. Frames an interface sends are not given back to the
//! sockets that listen (Linux gives `ETH_P_ALL` sockets a copy marked
//! `PACKET_OUTGOING`). The stack's card (`eth0`) and the loopback are not
//! interfaces of packet sockets here: binding to one is `EOPNOTSUPP`.
//!
//! Creating one needs `CAP_NET_RAW` (the system call checks it). A
//! socket holds 32 KiB of frames at the most (Linux's default is
//! 208 KiB of `sk_rcvbuf`, counted with each buffer's overhead); a frame
//! that finds no room is dropped, as on Linux.
//!
//! One spinlock (rank `condition`) covers every socket's queue and the
//! list of sockets.

const std = @import("std");
const abi = @import("abi");
const heap = @import("heap.zig");
const readiness = @import("readiness.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const io = @import("io.zig");
const links = @import("net/links.zig");

pub const QUEUE_MAX = 32 * 1024;
pub const ETH_HEADER = 14;

/// What `deliver` did, for a failing test to tell: frames in, by the
/// link they came on last; copies queued; copies not queued because a
/// socket's queue was full; sockets that wanted a frame and got no copy;
/// frames no socket wanted.
pub var stats: struct { unwanted: u64 = 0, frames: u64 = 0, queued: u64 = 0, full: u64 = 0, missed: u64 = 0, last_index: u32 = 0, last_ethertype: u16 = 0 } = .{};

pub const Error = error{ Again, Interrupted, OutOfMemory, NoDevice, NotSupported, Invalid, NoAddress, TooLong, Down, NotReady };

const Frame = struct {
    next: ?*Frame = null,
    bytes: []u8,
    ifindex: u32,
    pkttype: u8,
};

pub const Packet = struct {
    source: readiness.Source = .{},
    in_version: std.atomic.Value(u64) = .init(0),
    out_version: std.atomic.Value(u64) = .init(0),
    /// `SOCK_DGRAM`: the Ethernet header is the kernel's.
    dgram: bool,
    /// The EtherType it listens for (host order; `ETH_P_ALL`, 0: none).
    protocol: u16,
    /// The interface it is bound to (0: every one).
    ifindex: u32 = 0,
    head: ?*Frame = null,
    tail: ?*Frame = null,
    queued: usize = 0,
    readers: io.Queue = .{},
    next: ?*Packet = null,
};

var lock: SpinLock = .{};
var list: ?*Packet = null;

/// A packet socket of `protocol` (host order), `dgram` for `SOCK_DGRAM`.
pub fn create(dgram: bool, protocol: u16) error{OutOfMemory}!*Packet {
    const p = try heap.allocator.create(Packet);
    p.* = .{ .dgram = dgram, .protocol = protocol };
    links.receiver = deliver;
    const held = lock.acquire();
    defer lock.release(held);
    p.next = list;
    list = p;
    return p;
}

fn free(source: *readiness.Source) void {
    const p: *Packet = @fieldParentPtr("source", source);
    heap.allocator.destroy(p);
}

fn freeList(first: ?*Frame) void {
    var it = first;
    while (it) |f| {
        it = f.next;
        heap.allocator.free(f.bytes);
        heap.allocator.destroy(f);
    }
}

/// The last descriptor on it is closed.
pub fn destroy(p: *Packet) void {
    var left: ?*Frame = null;
    {
        const held = lock.acquire();
        defer lock.release(held);
        var at = &list;
        while (at.*) |n| : (at = &n.next) if (n == p) {
            at.* = n.next;
            break;
        };
        left = p.head;
        p.head = null;
        p.tail = null;
        p.queued = 0;
        _ = p.readers.endAll(0);
    }
    freeList(left);
    p.source.retire(free);
}

/// `bind`: listen for `protocol` (0: keep the socket's) on the interface
/// `ifindex` (0: every one). `NoDevice` for an interface that is not
/// there, `NotSupported` for the loopback and the card.
pub fn bind(p: *Packet, protocol: u16, ifindex: u32) Error!void {
    if (ifindex != 0 and links.get(ifindex) == null) {
        return if (ifindex == 1 or ifindex == 2) error.NotSupported else error.NoDevice;
    }
    const held = lock.acquire();
    defer lock.release(held);
    if (protocol != 0) p.protocol = protocol;
    p.ifindex = ifindex;
}

/// What a frame is to the interface `l` (`sll_pkttype`).
fn kindOf(l: *const links.Link, dst: *const [6]u8) u8 {
    if (std.mem.eql(u8, dst, &l.mac)) return abi.PACKET.HOST;
    if (std.mem.allEqual(u8, dst, 0xFF)) return abi.PACKET.BROADCAST;
    if (dst[0] & 1 != 0) return abi.PACKET.MULTICAST;
    return abi.PACKET.OTHERHOST;
}

fn wants(p: *const Packet, index: u32, ethertype: u16) bool {
    if (p.ifindex != 0 and p.ifindex != index) return false;
    return p.protocol == abi.ETH_P_ALL or (p.protocol != 0 and p.protocol == ethertype);
}

/// A frame came in on the link numbered `index`: a copy to each socket
/// that listens for it (`links.receiver`).
pub fn deliver(index: u32, frame: []const u8, outgoing: bool) void {
    if (outgoing or frame.len < ETH_HEADER) return;
    const l = links.get(index) orelse return;
    const ethertype = std.mem.readInt(u16, frame[12..14], .big);
    const kind = kindOf(&l, frame[0..6]);
    var wanted: usize = 0;
    {
        const held = lock.acquire();
        defer lock.release(held);
        var it = list;
        while (it) |p| : (it = p.next) wanted += @intFromBool(wants(p, index, ethertype));
        if (wanted == 0) stats.unwanted += 1;
    }
    if (wanted == 0) return;
    var copies: ?*Frame = null;
    for (0..wanted) |_| {
        const f = heap.allocator.create(Frame) catch break;
        f.* = .{ .bytes = heap.allocator.dupe(u8, frame) catch {
            heap.allocator.destroy(f);
            break;
        }, .ifindex = index, .pkttype = kind, .next = copies };
        copies = f;
    }
    {
        const held = lock.acquire();
        defer lock.release(held);
        var it = list;
        stats.frames += 1;
        stats.last_index = index;
        stats.last_ethertype = ethertype;
        while (it) |p| : (it = p.next) {
            if (!wants(p, index, ethertype)) continue;
            const f = copies orelse {
                stats.missed += 1;
                continue;
            };
            if (p.queued + f.bytes.len > QUEUE_MAX) {
                stats.full += 1;
                continue;
            }
            stats.queued += 1;
            copies = f.next;
            f.next = null;
            if (p.tail) |t| t.next = f else p.head = f;
            p.tail = f;
            p.queued += f.bytes.len;
            _ = p.readers.endAll(0);
            _ = p.in_version.fetchAdd(1, .monotonic);
            p.source.changed();
        }
    }
    freeList(copies);
}

/// Where a frame goes: the interface and, for `SOCK_DGRAM`, the
/// destination and protocol of the header made.
pub const Dest = struct { ifindex: u32 = 0, protocol: u16 = 0, addr: ?[6]u8 = null };

/// Send `data` (`SOCK_RAW`: a whole Ethernet frame; `SOCK_DGRAM`: its
/// payload, the header made from `to`) through the interface `to.ifindex`
/// (0: the one bound to).
pub fn send(p: *Packet, data: []const u8, to: Dest) Error!void {
    const index = if (to.ifindex != 0) to.ifindex else p.ifindex;
    if (index == 0) return error.NoAddress;
    const l = links.get(index) orelse return if (index == 1 or index == 2) error.NotSupported else error.NoDevice;
    if (!l.up) return error.Down;
    if (!p.dgram) {
        if (data.len < ETH_HEADER) return error.Invalid;
        if (data.len > ETH_HEADER + l.mtu) return error.TooLong;
        return mapSend(links.send(index, data));
    }
    if (data.len > l.mtu) return error.TooLong;
    const dst = to.addr orelse return error.Invalid;
    const proto = if (to.protocol != 0) to.protocol else p.protocol;
    const frame = heap.allocator.alloc(u8, ETH_HEADER + data.len) catch return error.OutOfMemory;
    defer heap.allocator.free(frame);
    @memcpy(frame[0..6], &dst);
    @memcpy(frame[6..12], &l.mac);
    std.mem.writeInt(u16, frame[12..14], proto, .big);
    @memcpy(frame[ETH_HEADER..], data);
    return mapSend(links.send(index, frame));
}

fn mapSend(r: links.SendError!void) Error!void {
    r catch |e| return switch (e) {
        error.NotReady => error.Down,
        error.TooLong => error.TooLong,
        error.NoMemory => error.OutOfMemory,
    };
}

/// What a receive got.
pub const Received = struct {
    /// Bytes stored, and the frame's (or payload's) whole length.
    n: usize,
    full: usize,
    /// Where it came from (`struct sockaddr_ll`).
    from: abi.SockaddrLl,
};

/// The next frame into `buf` (`SOCK_DGRAM`: its payload); with `peek` it
/// stays. `error.Again` with none and `nonblock`.
pub fn recv(p: *Packet, buf: []u8, nonblock: bool, peek: bool) Error!Received {
    var gone: ?*Frame = null;
    defer freeList(gone);
    const held = lock.acquire();
    defer lock.release(held);
    while (true) {
        if (p.head) |f| {
            const body = if (p.dgram) f.bytes[ETH_HEADER..] else f.bytes;
            const n = @min(buf.len, body.len);
            @memcpy(buf[0..n], body[0..n]);
            var from: abi.SockaddrLl = .{
                .protocol = std.mem.nativeToBig(u16, std.mem.readInt(u16, f.bytes[12..14], .big)),
                .ifindex = @intCast(f.ifindex),
                .hatype = abi.ARPHRD_ETHER,
                .pkttype = f.pkttype,
                .halen = 6,
            };
            @memcpy(from.addr[0..6], f.bytes[6..12]);
            if (!peek) {
                p.head = f.next;
                if (p.head == null) p.tail = null;
                p.queued -= f.bytes.len;
                f.next = null;
                gone = f;
            }
            return .{ .n = n, .full = body.len, .from = from };
        }
        if (nonblock) return error.Again;
        if (!io.waitKillable(&p.readers, &lock)) return error.Interrupted;
    }
}

/// The next frame's length (`FIONREAD`; 0: none).
pub fn pending(p: *Packet) usize {
    const held = lock.acquire();
    defer lock.release(held);
    const f = p.head orelse return 0;
    return if (p.dgram) f.bytes.len - ETH_HEADER else f.bytes.len;
}

/// Whether a frame is waiting.
pub fn readable(p: *Packet) bool {
    const held = lock.acquire();
    defer lock.release(held);
    return p.head != null;
}

/// `getsockname`: the protocol and interface it is bound to, the
/// interface's address.
pub fn name(p: *Packet) abi.SockaddrLl {
    var a: abi.SockaddrLl = .{ .protocol = std.mem.nativeToBig(u16, p.protocol), .ifindex = @intCast(p.ifindex), .hatype = abi.ARPHRD_ETHER, .halen = 6 };
    if (links.get(p.ifindex)) |l| @memcpy(a.addr[0..6], &l.mac) else a.halen = 0;
    return a;
}
