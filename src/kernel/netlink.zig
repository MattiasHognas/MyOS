//! Netlink sockets (`AF_NETLINK`), of route netlink (`NETLINK_ROUTE`)
//! only: how a program asks the kernel about the machine's interfaces,
//! addresses and routes (`getifaddrs` in musl and glibc, Go's
//! `net.Interfaces`, .NET's `NetworkInterface`, `ip`) and how it changes
//! them. A datagram socket whose peer is the kernel: what a program sends
//! is a batch of requests, answered at once, before `send` returns (musl
//! reads the answer with `MSG_DONTWAIT`); the answers wait in the
//! socket's queue as datagrams until they are read.
//!
//! The messages themselves are `net/rtnetlink.zig`'s (no kernel
//! dependencies, host-tested); what is here is the socket: its port (the
//! number its answers carry, chosen at the first `send` or `bind`: the
//! process's ID if free, as on Linux), the queue, waiting and readiness,
//! and who may change what.
//!
//! Who may change the machine's address and routes: as on Linux, a
//! process whose effective user is 0 (Linux: `CAP_NET_ADMIN`), on a
//! socket a process of user 0 opened (Linux looks at both: the opener's
//! credentials and the sender's); and, MyOS's own, a process with a
//! network grant (`netgrant.zig`) only within what a `CONFIGURE` rule of
//! its grant allows (`EACCES` otherwise, as the grant refuses everything).
//! Reading needs nothing, as on Linux.
//!
//! The queue holds 32 KiB of answers at the most (Linux's default is
//! 208 KiB); an answer that finds no room is lost and the next receive
//! says `ENOBUFS`, once, as Linux's `netlink_overrun` does.
//!
//! One spinlock (rank `condition`) covers every socket's queue and the
//! list of ports; it is never held while the stack is asked (its picture
//! of the network is taken before, `stack.config`).

const std = @import("std");

const heap = @import("heap.zig");
const readiness = @import("readiness.zig");
const SpinLock = @import("sync/spinlock.zig").SpinLock;
const io = @import("io.zig");
const stack = @import("net/stack.zig");
const rt = @import("net/rtnetlink.zig");
const netgrant = @import("netgrant.zig");

/// The bytes of answers a socket holds before more are lost.
pub const QUEUE_MAX = 32 * 1024;
/// The longest batch of requests one `send` takes.
pub const SEND_MAX = 64 * 1024;

pub const Error = error{ Again, Interrupted, OutOfMemory, NoBuffers, InUse, Invalid };

const Datagram = struct {
    next: ?*Datagram = null,
    bytes: []u8,
};

/// A route netlink socket: its port and groups, and the answers and
/// notices waiting for it.
pub const Netlink = struct {
    /// What `poll` and `epoll` wait on, and its edges (an answer came;
    /// writing is always possible).
    source: readiness.Source = .{},
    in_version: std.atomic.Value(u64) = .init(0),
    out_version: std.atomic.Value(u64) = .init(0),
    /// Its port (0: none yet) and the multicast groups it listens to
    /// (`nl_groups`: what `configChanged` tells it of).
    port: u32 = 0,
    groups: u32 = 0,
    /// Where `send` goes without an address (`connect`; 0: the kernel).
    peer_port: u32 = 0,
    peer_groups: u32 = 0,
    /// The answers not read yet, oldest first.
    head: ?*Datagram = null,
    tail: ?*Datagram = null,
    queued: usize = 0,
    /// Answers were lost for want of room: the next receive says so.
    overrun: bool = false,
    readers: io.Queue = .{},
    /// Opened by a process whose effective user was 0.
    admin: bool,
    /// `SOCK_RAW` (else `SOCK_DGRAM`: the same here), for `SO_TYPE`.
    raw: bool = true,
    /// `NETLINK_CAP_ACK`: an error does not repeat the request.
    cap_ack: bool = false,
    /// `NETLINK_GET_STRICT_CHK`: a dump's filters are looked at.
    strict: bool = false,
    /// `NETLINK_EXT_ACK`, `NETLINK_NO_ENOBUFS`: kept and told back.
    ext_ack: bool = false,
    no_enobufs: bool = false,
    /// The next socket in the list, and whether this one is in it: every
    /// socket with a port or a group it listens to.
    listed: bool = false,
    next: ?*Netlink = null,
};

var lock: SpinLock = .{ .rank = .condition };
/// The sockets that have a port.
var bound_list: ?*Netlink = null;
/// Ports chosen for a second socket of a process, counted down from
/// -4096 as Linux's `netlink_autobind` does.
var rover: u32 = 0xFFFF_F000;

/// A new route netlink socket; `admin` if its process's effective user
/// was 0 (what may change the network, with the grant: `docs/decisions.md`).
pub fn create(admin: bool) error{OutOfMemory}!*Netlink {
    const nl = try heap.allocator.create(Netlink);
    nl.* = .{ .admin = admin };
    // From the first socket on, the stack says when its configuration
    // changes (`configChanged`).
    if (!hooked.swap(true, .acq_rel)) stack.setConfigHook(configChanged);
    return nl;
}

var hooked: std.atomic.Value(bool) = .init(false);

/// The stack's configuration went from `before` to `after` (the card's
/// link, the address, the netmask, the gateway: set by a program, by
/// DHCP, by a lease running out): every socket that listens to a group
/// the change belongs to (`RTMGRP_LINK`, `RTMGRP_IPV4_IFADDR`,
/// `RTMGRP_IPV4_ROUTE`; `bind`'s `nl_groups`, `NETLINK_ADD_MEMBERSHIP`)
/// gets its messages (`rt.changes`), as .NET's `NetworkChange` and
/// programs like `systemd-networkd` wait for. A socket with no room is
/// told it missed some (`ENOBUFS` at its next receive). From a thread,
/// with no lock held.
pub fn configChanged(before: stack.Config, after: stack.Config) void {
    // The messages are made on the heap: two kilobytes and more, with
    // what makes them, is more than a function of the kernel's may have
    // on its stack (`scripts/check-frames.sh`). Without memory for them
    // nobody is told of this change.
    const Scratch = struct { buf: [rt.TOLD_BYTES]u8, list: [rt.TOLD_MAX]rt.Told };
    const s = heap.allocator.create(Scratch) catch return;
    defer heap.allocator.destroy(s);
    const told = rt.changes(toPicture(before), toPicture(after), &s.buf, &s.list);
    for (told) |t| tell(t.group, t.bytes);
}

/// `bytes` to every socket that listens to `group`: a copy each, made
/// before the lock is taken (as many as listened a moment ago; a socket
/// that came to listen since misses this one, as it would have a moment
/// earlier).
fn tell(group: u32, bytes: []const u8) void {
    var wanted: usize = 0;
    {
        const held = lock.acquire();
        defer lock.release(held);
        var it = bound_list;
        while (it) |n| : (it = n.next) wanted += @intFromBool(n.groups & group != 0);
    }
    var copies: ?*Datagram = null;
    for (0..wanted) |_| {
        const d = heap.allocator.create(Datagram) catch break;
        d.* = .{ .bytes = heap.allocator.dupe(u8, bytes) catch {
            heap.allocator.destroy(d);
            break;
        }, .next = copies };
        copies = d;
    }
    {
        const held = lock.acquire();
        defer lock.release(held);
        var it = bound_list;
        while (it) |n| : (it = n.next) {
            if (n.groups & group == 0) continue;
            const d = copies orelse {
                n.overrun = true; // (no memory for its copy: it missed one)
                continue;
            };
            if (n.queued + d.bytes.len > QUEUE_MAX) {
                n.overrun = true;
            } else {
                copies = d.next;
                d.next = null;
                if (n.tail) |t| t.next = d else n.head = d;
                n.tail = d;
                n.queued += d.bytes.len;
            }
            _ = n.readers.endAll(0);
            _ = n.in_version.fetchAdd(1, .monotonic);
            n.source.changed();
        }
    }
    freeList(copies);
}

fn free(source: *readiness.Source) void {
    const nl: *Netlink = @fieldParentPtr("source", source);
    heap.allocator.destroy(nl);
}

/// The last descriptor on it is closed: its port is free, what it had
/// not read is let go of.
pub fn destroy(nl: *Netlink) void {
    var left: ?*Datagram = null;
    {
        const held = lock.acquire();
        defer lock.release(held);
        unlist(nl);
        left = nl.head;
        nl.head = null;
        nl.tail = null;
        nl.queued = 0;
        _ = nl.readers.endAll(0);
    }
    freeList(left);
    nl.source.retire(free);
}

fn freeList(first: ?*Datagram) void {
    var it = first;
    while (it) |d| {
        it = d.next;
        heap.allocator.free(d.bytes);
        heap.allocator.destroy(d);
    }
}

fn unlist(nl: *Netlink) void {
    var at = &bound_list;
    while (at.*) |n| : (at = &n.next) {
        if (n == nl) {
            at.* = n.next;
            return;
        }
    }
}

fn taken(port: u32) bool {
    var it = bound_list;
    while (it) |n| : (it = n.next) if (n.port == port) return true;
    return false;
}

/// Put `nl` in the list of sockets that have a port or listen to a group
/// (once). With the lock.
fn listLocked(nl: *Netlink) void {
    if (nl.listed) return;
    nl.listed = true;
    nl.next = bound_list;
    bound_list = nl;
}

/// Give `nl` a port if it has none: `pid` if nobody has it, else one of
/// Linux's chosen ones. With the lock.
fn autobindLocked(nl: *Netlink, pid: u32) void {
    if (nl.port != 0) return;
    var port = pid;
    while (port == 0 or taken(port)) {
        port = rover;
        rover -%= 1;
        if (rover < 0x8000_0000) rover = 0xFFFF_F000; // (negative: never a process's)
    }
    nl.port = port;
    listLocked(nl);
}

/// `bind`: the port `port` (0: one chosen, as at the first `send`), and
/// the groups. A socket that has a port keeps it (`EINVAL` for another);
/// one taken is `EADDRINUSE`.
pub fn bind(nl: *Netlink, port: u32, groups: u32, pid: u32) Error!void {
    const held = lock.acquire();
    defer lock.release(held);
    if (nl.port != 0) {
        if (port != 0 and port != nl.port) return error.Invalid;
    } else if (port != 0) {
        if (taken(port)) return error.InUse;
        nl.port = port;
        listLocked(nl);
    } else autobindLocked(nl, pid);
    nl.groups = groups;
}

/// `connect`: where `send` goes (only the kernel answers: port 0), and a
/// port for it now, as Linux gives one.
pub fn connect(nl: *Netlink, port: u32, groups: u32, pid: u32) void {
    const held = lock.acquire();
    defer lock.release(held);
    nl.peer_port = port;
    nl.peer_groups = groups;
    autobindLocked(nl, pid);
}

/// A socket's port and groups, and those of the peer it is connected to.
pub const Names = struct { port: u32, groups: u32, peer_port: u32, peer_groups: u32 };

/// `nl`'s names (`getsockname`, `getpeername`).
pub fn names(nl: *Netlink) Names {
    const held = lock.acquire();
    defer lock.release(held);
    return .{ .port = nl.port, .groups = nl.groups, .peer_port = nl.peer_port, .peer_groups = nl.peer_groups };
}

/// Join or leave a group (`NETLINK_ADD_MEMBERSHIP`, `..._DROP_...`):
/// groups 1 to 32. False for another.
pub fn membership(nl: *Netlink, group: u32, join: bool) bool {
    if (group == 0 or group > 32) return false;
    const held = lock.acquire();
    defer lock.release(held);
    const bit = @as(u32, 1) << @intCast(group - 1);
    if (join) nl.groups |= bit else nl.groups &= ~bit;
    // (Told of the group's changes from now, also with no port yet, as
    // Linux's sockets are.)
    if (join) listLocked(nl);
    return true;
}

/// Who sends a batch of requests: whether Linux would let them make
/// changes (the effective user 0), and their network grant.
pub const Who = struct { admin: bool, grant: ?*const netgrant.Grant, pid: u32 };

/// The answers of one batch, gathered before they are queued, in order.
const Answers = struct {
    first: ?*Datagram = null,
    last: ?*Datagram = null,
    /// The dump's datagram being filled.
    part: ?[]u8 = null,
    w: rt.Writer = .{ .buf = &.{} },
    failed: bool = false,

    fn add(a: *Answers, bytes: []u8) void {
        const d = heap.allocator.create(Datagram) catch {
            heap.allocator.free(bytes);
            a.failed = true;
            return;
        };
        d.* = .{ .bytes = bytes };
        if (a.last) |l| l.next = d else a.first = d;
        a.last = d;
    }

    /// A new datagram for a dump's messages; false without memory.
    fn newPart(a: *Answers) bool {
        a.flushPart();
        const buf = heap.allocator.alloc(u8, rt.GOODSIZE) catch {
            a.failed = true;
            return false;
        };
        a.part = buf;
        a.w = .{ .buf = buf };
        return true;
    }

    fn flushPart(a: *Answers) void {
        const buf = a.part orelse return;
        a.part = null;
        if (a.w.len == 0) {
            heap.allocator.free(buf);
            return;
        }
        // (Kept at its length: the queue counts what it holds.)
        defer heap.allocator.free(buf);
        const exact = heap.allocator.dupe(u8, buf[0..a.w.len]) catch {
            a.failed = true;
            return;
        };
        a.add(exact);
    }

    /// The answer to `m` with error `errno` (0: an acknowledgement).
    fn ack(a: *Answers, m: rt.Message, errno: u16, port: u32, capped: bool) void {
        a.flushPart();
        const buf = heap.allocator.alloc(u8, rt.errorSize(errno, m, capped)) catch {
            a.failed = true;
            return;
        };
        _ = rt.writeError(buf, errno, m, port, capped);
        a.add(buf);
    }
};

/// What a program sent to the kernel (`bytes`, a datagram): every request
/// in it answered, in order, the answers queued. Changes are made as
/// they come; a request the batch ends with that is cut short is passed
/// over, as on Linux. `error.OutOfMemory` if not every answer could be
/// made (those made are queued).
pub fn send(nl: *Netlink, bytes: []const u8, who: Who) Error!void {
    {
        const held = lock.acquire();
        defer lock.release(held);
        autobindLocked(nl, who.pid);
    }
    const port = nl.port;
    var answers: Answers = .{};
    var it: rt.Messages = .{ .bytes = bytes };
    while (it.next()) |m| {
        const errno = handle(nl, m, who, port, &answers);
        // (A dump or a question answered says no more; anything else is
        // acknowledged if asked, and an error always is.)
        if (errno) |e| {
            if (e != 0 or m.header.flags & rt.NLM_F_ACK != 0) answers.ack(m, e, port, nl.cap_ack);
        }
    }
    answers.flushPart();
    queue(nl, answers.first);
    if (answers.failed) return error.OutOfMemory;
}

/// Answer `m`. The error to acknowledge it with (0: none), or null if it
/// was answered already.
fn handle(nl: *Netlink, m: rt.Message, who: Who, port: u32, answers: *Answers) ?u16 {
    const seq = m.header.seq;
    switch (rt.classify(m, nl.strict)) {
        .skip => return 0,
        .fail => |e| return e,
        .dump => |d| {
            const cfg = picture();
            if (!answers.newPart()) return null;
            var i: usize = 0;
            while (true) {
                switch (rt.dumpStep(d, cfg, i, &answers.w, seq, port)) {
                    .written, .skipped => i += 1,
                    .no_room => if (!answers.newPart()) return null,
                    .end => break,
                }
            }
            if (!rt.writeDone(&answers.w, seq, port)) {
                if (!answers.newPart()) return null;
                _ = rt.writeDone(&answers.w, seq, port);
            }
            answers.flushPart();
            return null;
        },
        .get_link => |g| {
            const l = rt.findLink(picture(), g.index, g.name) orelse return rt.E.NODEV;
            return one(answers, m, port, .{ .link = l });
        },
        .get_route => |g| {
            const r = rt.lookup(picture(), g.dst) orelse return rt.E.NETUNREACH;
            return one(answers, m, port, .{ .route = r });
        },
        .unsupported_change => return if (allowedAtAll(nl, who)) rt.E.OPNOTSUPP else rt.E.PERM,
        .change => |c| {
            if (!allowedAtAll(nl, who)) return rt.E.PERM;
            // The picture may change between the look and the change (DHCP,
            // another program): then the change is looked at again.
            var tries: usize = 0;
            while (tries < 8) : (tries += 1) {
                const now = stack.config();
                const cfg = toPicture(now);
                const t = rt.touched(c, cfg);
                if (!netgrant.allowsConfigure(who.grant, t.net, t.prefix)) return rt.E.ACCES;
                if (t.gateway) |g| if (!netgrant.allowsConfigure(who.grant, g, 32)) return rt.E.ACCES;
                const next = switch (rt.apply(c, cfg)) {
                    .ok => |n| n,
                    .err => |e| return e,
                };
                if (stack.changeConfig(now, next.address, rt.mask(next.prefix), next.gateway)) return 0;
            }
            return rt.E.BUSY;
        },
    }
}

/// Whether `who` may change anything through `nl` (Linux's
/// `netlink_net_capable`: the socket's opener and the sender).
fn allowedAtAll(nl: *Netlink, who: Who) bool {
    return nl.admin and who.admin;
}

fn one(answers: *Answers, m: rt.Message, port: u32, what: union(enum) { link: rt.Link, route: rt.Route }) u16 {
    answers.flushPart();
    var buf: [256]u8 = undefined;
    var w: rt.Writer = .{ .buf = &buf };
    _ = switch (what) {
        .link => |l| rt.writeLink(&w, l, 0, m.header.seq, port),
        .route => |r| rt.writeRoute(&w, r, 0, m.header.seq, port),
    };
    const copy = heap.allocator.dupe(u8, buf[0..w.len]) catch {
        answers.failed = true;
        return 0;
    };
    answers.add(copy);
    return 0;
}

fn toPicture(c: stack.Config) rt.Config {
    return .{
        .card = if (c.card) |k| .{ .mac = k.mac, .carrier = k.link_up } else null,
        .address = c.address,
        .prefix = rt.prefixOf(c.netmask),
        .gateway = c.gateway,
        .lease_left = c.lease_left_s,
    };
}

/// An interface's question through `ioctl` on any socket (`struct ifreq`
/// in `r`, answered in it): 0, or an `rt.E` number.
pub fn interfaceIoctl(request: u64, r: *[rt.IFREQ]u8) u16 {
    return rt.ifreq(request, r, picture());
}

pub const isInterfaceIoctl = rt.isIfreq;
pub const IFREQ = rt.IFREQ;

fn picture() rt.Config {
    return toPicture(stack.config());
}

/// `/proc/net/dev`: the interfaces and what has passed through them, in
/// Linux's format (`ifconfig` reads it). Nothing keeps the counters per
/// interface yet, so they are zero; the stack's own totals are not of one
/// interface, and telling them as if they were would be a lie.
pub fn procNetDev(allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
    var all: [2]rt.Link = undefined;
    const list = rt.links(picture(), &all);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator,
        \\Inter-|   Receive                                                |  Transmit
        \\ face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
        \\
    );
    var line: [96]u8 = undefined;
    for (list) |l| {
        const text = std.fmt.bufPrint(&line, "{s: >5}: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n", .{l.name}) catch unreachable; // a name is at most IFNAMSIZ
        try out.appendSlice(allocator, text);
    }
    return out.toOwnedSlice(allocator);
}

/// Put the answers `first` in `nl`'s queue, each while there is room;
/// those that find none are lost (`overrun`).
fn queue(nl: *Netlink, first: ?*Datagram) void {
    if (first == null) return;
    var lost: ?*Datagram = null;
    {
        const held = lock.acquire();
        defer lock.release(held);
        var it = first;
        while (it) |d| {
            it = d.next;
            d.next = null;
            if (nl.queued + d.bytes.len > QUEUE_MAX) {
                nl.overrun = true;
                d.next = lost;
                lost = d;
                continue;
            }
            if (nl.tail) |t| t.next = d else nl.head = d;
            nl.tail = d;
            nl.queued += d.bytes.len;
        }
        _ = nl.readers.endAll(0);
        _ = nl.in_version.fetchAdd(1, .monotonic);
        nl.source.changed();
    }
    freeList(lost);
}

/// What a receive got.
pub const Received = struct {
    /// Bytes stored into the buffer.
    n: usize,
    /// The datagram's whole length (more than `n`: it did not fit, and
    /// the rest is lost unless only looked at).
    full: usize,
};

/// The next answer into `buf`: as much as fits; with `peek` it stays.
/// `error.NoBuffers` once after answers were lost; `error.Again` with
/// none and `nonblock`.
pub fn recv(nl: *Netlink, buf: []u8, nonblock: bool, peek: bool) Error!Received {
    var gone: ?*Datagram = null;
    defer freeList(gone);
    const held = lock.acquire();
    defer lock.release(held);
    while (true) {
        if (nl.overrun) {
            nl.overrun = false;
            return error.NoBuffers;
        }
        if (nl.head) |d| {
            const n = @min(buf.len, d.bytes.len);
            @memcpy(buf[0..n], d.bytes[0..n]);
            if (!peek) {
                nl.head = d.next;
                if (nl.head == null) nl.tail = null;
                nl.queued -= d.bytes.len;
                d.next = null;
                gone = d;
            }
            return .{ .n = n, .full = d.bytes.len };
        }
        if (nonblock) return error.Again;
        if (!io.waitKillable(&nl.readers, &lock)) return error.Interrupted;
    }
}

/// The next answer's length (`FIONREAD`; 0: none).
pub fn pending(nl: *Netlink) usize {
    const held = lock.acquire();
    defer lock.release(held);
    return if (nl.head) |d| d.bytes.len else 0;
}

/// Whether an answer is waiting, and whether an error is to be told.
pub const Ready = struct { in: bool, err: bool };

/// Readable with an answer waiting or an overrun to tell (`POLLERR`, as
/// Linux's `sk_err`); always writable.
pub fn ready(nl: *Netlink) Ready {
    const held = lock.acquire();
    defer lock.release(held);
    return .{ .in = nl.head != null or nl.overrun, .err = nl.overrun };
}
