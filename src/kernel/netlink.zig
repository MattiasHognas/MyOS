//! Netlink sockets (`AF_NETLINK`) of three families.
//!
//! Route netlink (`NETLINK_ROUTE`): how a program asks the kernel about
//! the machine's interfaces, addresses and routes (`getifaddrs` in musl
//! and glibc, Go's `net.Interfaces`, .NET's `NetworkInterface`, `ip`) and
//! how it changes them. A datagram socket whose peer is the kernel: what
//! a program sends is a batch of requests, answered at once, before
//! `send` returns (musl reads the answer with `MSG_DONTWAIT`); the
//! answers wait in the socket's queue as datagrams until they are read.
//!
//! Device events (`NETLINK_KOBJECT_UEVENT`): the kernel's word that a
//! device came, went or changed (`uevent.zig` makes the messages), to the
//! sockets that listen to group 1; and messages between programs, which
//! is how udev works: `systemd-udevd` sends what it made of a device to
//! group 2, where libudev's monitors listen, and hands an event to its
//! worker by the worker's port. As on Linux anyone may listen, only a
//! sender with `CAP_NET_ADMIN` may send to a group or a port (`EPERM`),
//! a message to the kernel's port is refused (`ECONNREFUSED`: the kernel
//! takes none; after a group got it, as udev expects), and every message
//! carries who sent it: its port and group in the address, its process
//! and real user and group in `SCM_CREDENTIALS` for a socket that asks
//! (`SO_PASSCRED`), process 0 and user 0 for the kernel's. A socket's
//! classic BPF filter (`SO_ATTACH_FILTER`, `bpf.zig`) chooses what it
//! gets. A message that names a device (`DEVPATH=`) goes only to sockets
//! whose opener's view sees that device's directory under `/sys`: a
//! view learns of no device its `/sys` does not show.
//!
//! Generic netlink (`NETLINK_GENERIC`): families found by name through
//! its controller, of which there is `nl80211`, Wi-Fi's (`wireless.zig`,
//! `net/genetlink.zig`, `net/nl80211.zig`). Requests are answered at
//! once, as route netlink's; what they and the radios cause to be told
//! goes to the sockets that joined the family's groups (`scan`, `mlme`,
//! ...), or to one socket by its port (management frames). A socket's
//! closing lets go of what its port held (`wireless.portClosed`).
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
//! 208 KiB). The answers to a request that find no room wait (`later`)
//! and go into the queue as receives make room, so a dump bigger than
//! the queue is read whole, as Linux goes on with a dump at each
//! receive (`netlink_dump` from `netlink_recvmsg`). One request's
//! answers wait at a time: while some do, the answers to another that
//! find no room are lost, as an event that finds none always is, and
//! the next receive says `ENOBUFS`, once, as Linux's `netlink_overrun`
//! does.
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
const bpf = @import("bpf.zig");
const kview = @import("view.zig");
const wireless = @import("wireless.zig");
const links = @import("net/links.zig");
const genl = wireless.genl;

/// The bytes of answers a socket holds before more are lost.
pub const QUEUE_MAX = 32 * 1024;
/// The longest batch of requests one `send` takes.
pub const SEND_MAX = 64 * 1024;

pub const Error = error{ Again, Interrupted, OutOfMemory, NoBuffers, InUse, Invalid, Refused, NotPermitted };

/// The families: `socket`'s protocol.
pub const ROUTE: u32 = 0;
pub const KOBJECT_UEVENT: u32 = 15;
pub const GENERIC: u32 = 16;

/// Who sent a message (`struct ucred`): the kernel's is all 0.
pub const Creds = struct { pid: u32 = 0, uid: u32 = 0, gid: u32 = 0 };

const Datagram = struct {
    next: ?*Datagram = null,
    bytes: []u8,
    /// Of it the receiver gets this many bytes at the most (its filter's
    /// answer, `bpf.run`).
    shown: usize = std.math.maxInt(usize),
    /// The sender's port (0: the kernel) and the group it was sent to (a
    /// mask, as `nl_groups`; 0: to this socket's port).
    from: u32 = 0,
    group: u32 = 0,
    creds: Creds = .{},
};

/// The most instructions a socket's filter has (`bpf.MAX_INSNS`).
pub const FILTER_MAX = bpf.MAX_INSNS;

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
    /// A request's answers that found no room yet, oldest first: each
    /// goes into the queue when a receive makes room for it.
    later: ?*Datagram = null,
    later_tail: ?*Datagram = null,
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
    /// Its family (`ROUTE`, `KOBJECT_UEVENT`).
    protocol: u32 = ROUTE,
    /// `SO_PASSCRED`: what it receives comes with who sent it.
    passcred: bool = false,
    /// `SO_ATTACH_FILTER`: what chooses the messages it gets (the heap's,
    /// checked); `SO_LOCK_FILTER` keeps it.
    filter: ?[]bpf.Insn = null,
    filter_locked: bool = false,
    /// The view of the process that opened it (a reference; null: none),
    /// which decides which devices' messages it gets.
    view: ?*kview.View = null,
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

/// A new netlink socket of `protocol`; `admin` if its process's
/// effective user was 0 (what may change the network, with the grant:
/// `docs/decisions.md`), `view` its process's (a reference is taken).
pub fn create(admin: bool, protocol: u32, view: ?*kview.View) error{OutOfMemory}!*Netlink {
    const nl = try heap.allocator.create(Netlink);
    nl.* = .{ .admin = admin, .protocol = protocol, .view = view };
    if (view) |v| kview.retain(v);
    // From the first socket on, the stack says when its configuration
    // changes (`configChanged`).
    if (protocol == ROUTE and !hooked.swap(true, .acq_rel)) {
        stack.setConfigHook(configChanged);
        links.state_listener = linkChanged;
    }
    return nl;
}

var hooked: std.atomic.Value(bool) = .init(false);

/// The stack's configuration went from `before` to `after` (the card's
/// link, an interface's address, netmask or default route: set by a program, by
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
    const Scratch = struct { buf: [rt.TOLD_BYTES]u8, list: [rt.TOLD_MAX]rt.Told, was: [rt.MAX_OTHERS]rt.Other, is: [rt.MAX_OTHERS]rt.Other };
    const s = heap.allocator.create(Scratch) catch return;
    defer heap.allocator.destroy(s);
    const told = rt.changes(toPicture(before, &s.was), toPicture(after, &s.is), &s.buf, &s.list);
    for (told) |t| tell(t.group, t.bytes);
}

/// `bytes` to every socket that listens to `group`: a copy each, made
/// before the lock is taken (as many as listened a moment ago; a socket
/// that came to listen since misses this one, as it would have a moment
/// earlier).
/// An interface beside the stack's (`net/links.zig`) came, went up or
/// down, or its link did: an `RTM_NEWLINK` with its flags and which of
/// them changed (`was`: its flags before) to `RTMGRP_LINK`. With no lock
/// held.
pub fn linkChanged(index: u32, was: u32) void {
    var store: [rt.MAX_OTHERS]rt.Other = undefined;
    const cfg = picture(&store);
    const l = rt.findLink(&cfg, index, "") orelse return;
    var buf: [256]u8 = undefined;
    var w: rt.Writer = .{ .buf = &buf };
    if (!rt.writeLinkChanged(&w, l, was ^ l.flags, 0, 0, 0)) return;
    tell(rt.RTMGRP_LINK, buf[0..w.len]);
}

fn tell(group: u32, bytes: []const u8) void {
    var wanted: usize = 0;
    {
        const held = lock.acquire();
        defer lock.release(held);
        var it = bound_list;
        while (it) |n| : (it = n.next) wanted += @intFromBool(n.protocol == ROUTE and n.groups & group != 0);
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
            if (n.protocol != ROUTE or n.groups & group == 0) continue;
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
    if (nl.filter) |f| heap.allocator.free(f);
    heap.allocator.destroy(nl);
}

/// The last descriptor on it is closed: its port is free, what it had
/// not read is let go of.
pub fn destroy(nl: *Netlink) void {
    var left: ?*Datagram = null;
    var closed_port: u32 = 0;
    {
        const held = lock.acquire();
        defer lock.release(held);
        unlist(nl);
        closed_port = if (nl.protocol == GENERIC) nl.port else 0;
        left = nl.head;
        nl.head = null;
        nl.tail = null;
        nl.queued = 0;
        if (nl.later_tail) |t| {
            t.next = left;
            left = nl.later;
        }
        nl.later = null;
        nl.later_tail = null;
        _ = nl.readers.endAll(0);
    }
    freeList(left);
    if (closed_port != 0) wireless.portClosed(closed_port);
    if (nl.view) |v| kview.release(v);
    nl.view = null;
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

/// Whether a socket of `protocol` has `port` (each family has its ports).
fn taken(port: u32, protocol: u32) bool {
    var it = bound_list;
    while (it) |n| : (it = n.next) if (n.port == port and n.protocol == protocol) return true;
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
    while (port == 0 or taken(port, nl.protocol)) {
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
        if (taken(port, nl.protocol)) return error.InUse;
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
    if (nl.protocol == GENERIC) return sendGeneric(nl, bytes, who, port);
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

/// A datagram on a generic netlink socket: its requests answered by the
/// controller or `nl80211` (`wireless.request`), the answers queued.
/// Who may change anything is Linux's rule (`CAP_NET_ADMIN`: the
/// effective user 0, of the opener and the sender); a network grant
/// covers addresses and routes, not Wi-Fi.
fn sendGeneric(nl: *Netlink, bytes: []const u8, who: Who, port: u32) Error!void {
    var out: genl.Out = .{ .allocator = heap.allocator };
    defer out.deinit();
    wireless.request(bytes, .{ .admin = allowedAtAll(nl, who) }, port, .{ .cap = nl.cap_ack, .ext = nl.ext_ack }, &out);
    var answers: Answers = .{};
    for (out.parts.items) |p| answers.add(p);
    out.parts.clearRetainingCapacity();
    queue(nl, answers.first);
    if (answers.failed or out.failed) return error.OutOfMemory;
}

/// An event of a generic netlink family to the sockets that joined its
/// group `group` (1 to 32; 0: none) or to the socket of `port` (0: none),
/// from the kernel. With no lock held.
pub fn genericEvent(group: u32, port: u32, bytes: []const u8) void {
    _ = deliver(.{
        .protocol = GENERIC,
        .group = if (group == 0 or group > 32) 0 else @as(u32, 1) << @intCast(group - 1),
        .port = port,
        .exclude = null,
        .devpath = null,
    }, bytes, 0, .{});
}

/// Answer `m`. The error to acknowledge it with (0: none), or null if it
/// was answered already. (Not inlined: with it, `send` would have a frame
/// over the limit for the kernel.)
noinline fn handle(nl: *Netlink, m: rt.Message, who: Who, port: u32, answers: *Answers) ?u16 {
    const seq = m.header.seq;
    var store: [rt.MAX_OTHERS]rt.Other = undefined;
    switch (rt.classify(m, nl.strict)) {
        .skip => return 0,
        .fail => |e| return e,
        .dump => |d| return dump(d, seq, port, answers),
        .get_link => |g| {
            const cfg = picture(&store);
            const l = rt.findLink(&cfg, g.index, g.name) orelse return rt.E.NODEV;
            return one(answers, m, port, .{ .link = l });
        },
        .set_link => |s| {
            if (!allowedAtAll(nl, who)) return rt.E.PERM;
            const cfg = picture(&store);
            return applySetUp(rt.setUp(&cfg, s.index, s.name, s.up));
        },
        .get_route => |g| {
            const r = rt.lookup(picture(&store), g.dst) orelse return rt.E.NETUNREACH;
            return one(answers, m, port, .{ .route = r });
        },
        .unsupported_change => return if (allowedAtAll(nl, who)) rt.E.OPNOTSUPP else rt.E.PERM,
        .change => |c| return change(nl, who, c),
    }
}

/// Make the change `c` asked for: the error to acknowledge it with (0:
/// none).
noinline fn change(nl: *Netlink, who: Who, c: rt.Change) u16 {
    if (!allowedAtAll(nl, who)) return rt.E.PERM;
    var store: [rt.MAX_OTHERS]rt.Other = undefined;
    // The picture may change between the look and the change (DHCP,
    // another program): then the change is looked at again.
    var tries: usize = 0;
    while (tries < 8) : (tries += 1) {
        const now = stack.config();
        const cfg = toPicture(now, &store);
        const t = rt.touched(c, cfg);
        if (!netgrant.allowsConfigure(who.grant, t.net, t.prefix)) return rt.E.ACCES;
        if (t.gateway) |g| if (!netgrant.allowsConfigure(who.grant, g, 32)) return rt.E.ACCES;
        const next = switch (rt.apply(c, cfg)) {
            .ok => |n| n,
            .err => |e| return e,
        };
        if (next.other_changed) |o| {
            // An interface beside the card: what it has, and what
            // it is to have.
            var old: stack.OtherConfig = .{ .ifindex = o.index };
            for (now.others) |x| if (x.ifindex == o.index) {
                old = x;
            };
            const new: stack.OtherConfig = .{ .ifindex = o.index, .address = o.address, .netmask = rt.mask(o.prefix), .gateway = o.gateway, .metric = o.metric };
            if (stack.changeOther(o.index, old, new)) return 0;
            if (links.get(o.index) == null) return rt.E.NODEV;
            continue;
        }
        if (stack.changeConfig(now, next.address, rt.mask(next.prefix), next.gateway)) return 0;
    }
    return rt.E.BUSY;
}

/// Answer the dump `d`, its parts in `answers` (`NLM_F_MULTI`, then
/// `NLMSG_DONE`): null, answered already, or the error to acknowledge it
/// with. (Not inlined, as `change`: each has its own frame.)
noinline fn dump(d: rt.Dump, seq: u32, port: u32, answers: *Answers) ?u16 {
    var store: [rt.MAX_OTHERS]rt.Other = undefined;
    const cfg = picture(&store);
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

/// The network as `c` has it, as route netlink tells it: the interfaces
/// beside the card in `store` (`others`).
fn toPicture(c: stack.Config, store: *[rt.MAX_OTHERS]rt.Other) rt.Config {
    return .{
        .card = if (c.card) |k| .{ .mac = k.mac, .carrier = k.link_up } else null,
        .address = c.address,
        .prefix = rt.prefixOf(c.netmask),
        .gateway = c.gateway,
        .lease_left = c.lease_left_s,
        .others = others(c, store),
    };
}

/// The interfaces beside the card (`net/links.zig`) as route netlink
/// tells them, with the addresses and routes `c` gives them, copied into
/// `store`. One `c` has an address for and that is gone is there, with no
/// name, so its address can be told gone.
noinline fn others(c: stack.Config, store: *[rt.MAX_OTHERS]rt.Other) []const rt.Other {
    var all: [links.MAX]links.Link = undefined;
    var n: usize = 0;
    for (links.all(&all)) |l| {
        if (n == rt.MAX_OTHERS) break;
        store[n] = .{ .index = l.index, .mac = l.mac, .mtu = l.mtu, .up = l.up, .carrier = l.carrier, .name_len = @intCast(l.name_len) };
        @memcpy(store[n].name[0..l.name_len], l.nameOf());
        n += 1;
    }
    for (c.others) |o| {
        if (o.ifindex == 0) continue;
        const at = for (store[0..n]) |*s| {
            if (s.index == o.ifindex) break s;
        } else blk: {
            if (n == rt.MAX_OTHERS) continue;
            store[n] = .{ .index = o.ifindex, .mac = @splat(0) };
            n += 1;
            break :blk &store[n - 1];
        };
        at.address = o.address;
        at.prefix = rt.prefixOf(o.netmask);
        at.gateway = o.gateway;
        at.metric = o.metric;
        at.lease_left = stack.otherLeaseLeft(o.ifindex);
    }
    return store[0..n];
}

/// An interface's question through `ioctl` on any socket (`struct ifreq`
/// in `r`, answered in it): 0, or an `rt.E` number.
pub fn interfaceIoctl(request: u64, r: *[rt.IFREQ]u8) u16 {
    var store: [rt.MAX_OTHERS]rt.Other = undefined;
    const cfg = picture(&store);
    return rt.ifreq(request, r, &cfg);
}

/// `SIOCSIFFLAGS` (`struct ifreq` in `r`): an interface brought up or
/// down; `admin` the caller may change the network (`EPERM` otherwise,
/// asked first, as Linux's `dev_ioctl`). 0, or an `rt.E` number.
pub fn setInterfaceFlags(r: *const [rt.IFREQ]u8, admin: bool) u16 {
    if (!admin) return rt.E.PERM;
    var store: [rt.MAX_OTHERS]rt.Other = undefined;
    const cfg = picture(&store);
    return applySetUp(rt.setFlags(r, &cfg));
}

pub const SIOCSIFFLAGS = rt.SIOCSIFFLAGS;

fn applySetUp(what: rt.SetUp) u16 {
    return switch (what) {
        .done => 0,
        .err => |e| e,
        .other => |o| if (links.setUp(o.index, o.up)) 0 else rt.E.NODEV,
    };
}

pub const isInterfaceIoctl = rt.isIfreq;
pub const IFREQ = rt.IFREQ;

/// The network as route netlink tells it; the interfaces beside the
/// stack's in `store`.
fn picture(store: *[rt.MAX_OTHERS]rt.Other) rt.Config {
    return toPicture(stack.config(), store);
}

/// `/proc/net/dev`: the interfaces and what has passed through them, in
/// Linux's format (`ifconfig` reads it). Nothing keeps the counters per
/// interface yet, so they are zero; the stack's own totals are not of one
/// interface, and telling them as if they were would be a lie.
pub fn procNetDev(allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
    var all: [rt.MAX_LINKS]rt.Link = undefined;
    var store: [rt.MAX_OTHERS]rt.Other = undefined;
    const cfg = picture(&store);

    const list = rt.links(&cfg, &all);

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

/// Put the answers `first` to a request in `nl`'s queue while there is
/// room; from the first that finds none on they wait (`later`), unless
/// another request's answers wait already: then those that find none
/// are lost (`overrun`).
fn queue(nl: *Netlink, first: ?*Datagram) void {
    if (first == null) return;
    var lost: ?*Datagram = null;
    {
        const held = lock.acquire();
        defer lock.release(held);
        const may_wait = nl.later == null;
        var waiting = false;
        var it = first;
        while (it) |d| {
            it = d.next;
            d.next = null;
            if (!waiting and may_wait and nl.head != null and nl.queued + d.bytes.len > QUEUE_MAX) waiting = true;
            if (waiting) {
                if (nl.later_tail) |t| t.next = d else nl.later = d;
                nl.later_tail = d;
                continue;
            }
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
    /// Who sent it: its port, the group it went to (a mask), and its
    /// process and users.
    from: u32 = 0,
    group: u32 = 0,
    creds: Creds = .{},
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
            const size = @min(d.bytes.len, d.shown);
            const n = @min(buf.len, size);
            @memcpy(buf[0..n], d.bytes[0..n]);
            if (!peek) {
                nl.head = d.next;
                if (nl.head == null) nl.tail = null;
                nl.queued -= d.bytes.len;
                d.next = null;
                gone = d;
                moveLater(nl);
            }
            return .{ .n = n, .full = size, .from = d.from, .group = d.group, .creds = d.creds };
        }
        if (nonblock) return error.Again;
        if (!io.waitKillable(&nl.readers, &lock)) return error.Interrupted;
    }
}

/// A request's answers that wait go into the queue while there is room
/// (the lock held); with the queue empty, one goes in whatever its size.
fn moveLater(nl: *Netlink) void {
    while (nl.later) |d| {
        if (nl.head != null and nl.queued + d.bytes.len > QUEUE_MAX) return;
        nl.later = d.next;
        if (nl.later == null) nl.later_tail = null;
        d.next = null;
        if (nl.tail) |t| t.next = d else nl.head = d;
        nl.tail = d;
        nl.queued += d.bytes.len;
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

// Device events and the messages of programs (`NETLINK_KOBJECT_UEVENT`).

/// Where a message goes: the sockets of `protocol` that listen to
/// `group` (a mask; 0: none), and the one whose port is `port` (0:
/// none), but the sender's own (`exclude`).
const Target = struct {
    protocol: u32,
    group: u32,
    port: u32,
    exclude: ?*Netlink,
    /// The device the message names (`DEVPATH=`, as `/sys` has it below
    /// `/sys`), if any.
    devpath: ?[]const u8,
};

/// Whether `n` is one `t` names. With the lock.
fn aimed(n: *const Netlink, t: *const Target) bool {
    if (n.protocol != t.protocol or n == t.exclude) return false;
    if (t.group != 0 and n.groups & t.group != 0) return true;
    return t.port != 0 and n.port == t.port;
}

/// Whether the opener of `n` sees the device at `devpath` in its `/sys`
/// (its view shows `/sys` and that directory below it); every socket
/// sees a message that names no device. With the lock.
fn sees(n: *const Netlink, devpath: ?[]const u8) bool {
    const v = n.view orelse return true;
    const path = devpath orelse return true;
    var shown_buf: [192]u8 = undefined;
    var real_buf: [384]u8 = undefined;
    const shown = std.fmt.bufPrint(&shown_buf, "/sys{s}", .{path}) catch return false;
    const real = kview.realOf(v, shown, &real_buf) orelse return false;
    return kview.sees(v, real);
}

/// How many bytes of `bytes` `n` gets: its filter's answer (0: none of
/// them), all without a filter. With the lock.
fn filtered(n: *const Netlink, bytes: []const u8) usize {
    const f = n.filter orelse return bytes.len;
    return @min(bytes.len, bpf.run(f, bytes, .network));
}

/// The device a message names: the value of its `DEVPATH=` (the kernel's
/// messages and libudev's both carry it among their NUL-ended strings).
pub fn devpathOf(bytes: []const u8) ?[]const u8 {
    const key = "DEVPATH=";
    var it = std.mem.splitScalar(u8, bytes, 0);
    while (it.next()) |part| {
        if (std.mem.startsWith(u8, part, key)) return part[key.len..];
    }
    return null;
}

/// `bytes` to every socket `t` names, a copy each, made before the lock
/// is taken (as many as were named a moment ago: one named since misses
/// this message, as it would have a moment earlier). A socket with no
/// room, or none for want of memory, is told it missed one (`ENOBUFS`).
/// Whether the socket of `t.port` was found.
fn deliver(t: Target, bytes: []const u8, from: u32, creds: Creds) bool {
    var wanted: usize = 0;
    {
        const held = lock.acquire();
        defer lock.release(held);
        var it = bound_list;
        while (it) |n| : (it = n.next) wanted += @intFromBool(aimed(n, &t));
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
    var found = false;
    {
        const held = lock.acquire();
        defer lock.release(held);
        var it = bound_list;
        while (it) |n| : (it = n.next) {
            if (!aimed(n, &t)) continue;
            if (t.port != 0 and n.port == t.port) found = true;
            if (!sees(n, t.devpath)) continue;
            const keep = filtered(n, bytes);
            if (keep == 0) continue;
            const d = copies orelse {
                n.overrun = true;
                _ = n.readers.endAll(0);
                n.source.changed();
                continue;
            };
            if (n.queued + d.bytes.len > QUEUE_MAX) {
                n.overrun = true;
            } else {
                copies = d.next;
                d.* = .{
                    .bytes = d.bytes,
                    .shown = keep,
                    .from = from,
                    // (Told as the one group it was sent to; to a port, none.)
                    .group = if (t.group != 0 and n.groups & t.group != 0) t.group else 0,
                    .creds = creds,
                };
                if (n.tail) |last| last.next = d else n.head = d;
                n.tail = d;
                n.queued += d.bytes.len;
            }
            _ = n.readers.endAll(0);
            _ = n.in_version.fetchAdd(1, .monotonic);
            n.source.changed();
        }
    }
    freeList(copies);
    return found;
}

/// The kernel's group of device events, and udev's (libudev's monitors).
pub const GROUP_KERNEL: u32 = 1;
pub const GROUP_UDEV: u32 = 2;

/// A device event of the kernel's (`uevent.zig` made it) to the sockets
/// that listen to group 1: from port 0, process 0, user and group 0.
/// From a thread, with no lock held.
pub fn kernelEvent(bytes: []const u8) void {
    _ = deliver(.{
        .protocol = KOBJECT_UEVENT,
        .group = GROUP_KERNEL,
        .port = 0,
        .exclude = null,
        .devpath = devpathOf(bytes),
    }, bytes, 0, .{});
}

/// A program's message on a socket of device events, to `to_groups`'s
/// lowest group (Linux sends to that one only) and to the port
/// `to_port`, from `creds` (the sender's process, real user and group),
/// which `admin` says may send at all (`CAP_NET_ADMIN`; `NotPermitted`
/// without). A message to the kernel's port (0) is refused after the
/// group has it (`Refused`, as Linux's kernel socket of this family takes
/// nothing), as is one to a port nobody has.
pub fn sendUevent(nl: *Netlink, bytes: []const u8, to_port: u32, to_groups: u32, creds: Creds, admin: bool, pid: u32) Error!void {
    if (to_port == 0 and to_groups == 0) return error.Refused;
    if (!admin) return error.NotPermitted;
    {
        const held = lock.acquire();
        defer lock.release(held);
        autobindLocked(nl, pid);
    }
    const group: u32 = if (to_groups == 0) 0 else @as(u32, 1) << @intCast(@ctz(to_groups));
    const found = deliver(.{
        .protocol = KOBJECT_UEVENT,
        .group = group,
        .port = to_port,
        .exclude = nl,
        .devpath = devpathOf(bytes),
    }, bytes, nl.port, creds);
    if (to_port == 0 or !found) return error.Refused;
}

/// `SO_ATTACH_FILTER`: `prog` (the heap's, checked by the caller) chooses
/// what `nl` gets from now on, in place of the one it had. `Invalid`
/// (`EPERM` to the caller) while a filter is locked; then `prog` is the
/// caller's still.
pub fn attachFilter(nl: *Netlink, prog: []bpf.Insn) Error!void {
    var old: ?[]bpf.Insn = null;
    {
        const held = lock.acquire();
        defer lock.release(held);
        if (nl.filter_locked) return error.NotPermitted;
        old = nl.filter;
        nl.filter = prog;
    }
    if (old) |f| heap.allocator.free(f);
}

/// `SO_DETACH_FILTER`: no filter (`Invalid` if it had none: `ENOENT`;
/// `NotPermitted` while locked).
pub fn detachFilter(nl: *Netlink) Error!void {
    var old: ?[]bpf.Insn = null;
    {
        const held = lock.acquire();
        defer lock.release(held);
        if (nl.filter_locked) return error.NotPermitted;
        old = nl.filter orelse return error.Invalid;
        nl.filter = null;
    }
    heap.allocator.free(old.?);
}
