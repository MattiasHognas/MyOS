//! Route netlink (`NETLINK_ROUTE`): the messages a program asks the
//! kernel about its interfaces, addresses and routes with, and changes
//! them with, and the answers. No kernel dependencies: the kernel's
//! sockets (`netlink.zig`) hand each message a program sent to `classify`
//! and write what comes back with the functions here, from a picture of
//! the network (`Config`) the stack gives them. Host-tested byte for byte
//! in `tests/host/rtnetlink_test.zig`.
//!
//! The layout is Linux's (`linux/netlink.h`, `linux/rtnetlink.h`,
//! `linux/if_link.h`, `linux/if_addr.h`): a message is a `struct
//! nlmsghdr` (16 bytes: its length with the header, its type, flags, a
//! sequence number and a port) and its body, each message starting on 4
//! bytes; a body is a fixed structure (`ifinfomsg`, `ifaddrmsg`,
//! `rtmsg`) and attributes (`struct rtattr`: a length, a type, the data,
//! padded to 4). Numbers are the machine's own order (x86-64: little
//! endian), addresses in the network's.
//!
//! What there is to tell, MyOS's network as it is: the loopback interface
//! (`lo`, number 1, 127.0.0.1/8), the card (`eth0`, number 2, when there
//! is one) and the interfaces beside it (`Config.others`: a Wi-Fi
//! station's), each with at most one IPv4 address, its subnet and one
//! default route through a gateway on it (the others' with a metric). So
//! the routes are the subnets', the default ones, and the local ones the
//! addresses make. A change is checked against that picture (`apply`)
//! and gives a new one, or the error Linux gives for it; what the picture
//! cannot hold (a second address, a route to another network, IPv6) is
//! `EOPNOTSUPP` or, for a second address on an interface, `EBUSY`.
//!
//! Every byte of a request is untrusted: lengths are checked before
//! anything is read (`Messages`, `Attrs`), and a message that does not fit
//! the bytes sent ends the batch, as on Linux (`netlink_rcv_skb`).

const std = @import("std");

// Numbers, as Linux has them.

pub const AF_UNSPEC = 0;
pub const AF_INET = 2;
pub const AF_INET6 = 10;
pub const AF_NETLINK = 16;
pub const AF_PACKET = 17;

/// `NETLINK_ROUTE`: the only protocol there is.
pub const NETLINK_ROUTE = 0;

pub const NLMSG_HDRLEN = 16;
pub const NLMSG_NOOP = 1;
pub const NLMSG_ERROR = 2;
pub const NLMSG_DONE = 3;
/// Types below this are netlink's own (`NLMSG_MIN_TYPE`).
pub const NLMSG_MIN_TYPE = 0x10;

pub const NLM_F_REQUEST: u16 = 0x1;
pub const NLM_F_MULTI: u16 = 0x2;
pub const NLM_F_ACK: u16 = 0x4;
pub const NLM_F_ROOT: u16 = 0x100;
pub const NLM_F_MATCH: u16 = 0x200;
pub const NLM_F_DUMP: u16 = NLM_F_ROOT | NLM_F_MATCH;
pub const NLM_F_REPLACE: u16 = 0x100;
pub const NLM_F_EXCL: u16 = 0x200;
pub const NLM_F_CREATE: u16 = 0x400;
/// On an error answer: the request is not repeated after it.
pub const NLM_F_CAPPED: u16 = 0x100;

pub const RTM_NEWLINK = 16;
pub const RTM_GETLINK = 18;
pub const RTM_SETLINK = 19;

pub const RTM_NEWADDR = 20;
pub const RTM_DELADDR = 21;
pub const RTM_GETADDR = 22;
pub const RTM_NEWROUTE = 24;
pub const RTM_DELROUTE = 25;
pub const RTM_GETROUTE = 26;
/// The last type route netlink knows (Linux 6.x's `RTM_MAX`); above it
/// everything is `EOPNOTSUPP`, also for who may not change anything.
pub const RTM_MAX = 123;

/// Multicast groups (bits of `nl_groups`) a change is told to.
pub const RTMGRP_LINK: u32 = 0x1;
pub const RTMGRP_IPV4_IFADDR: u32 = 0x10;
pub const RTMGRP_IPV4_ROUTE: u32 = 0x40;

pub const IFLA_ADDRESS = 1;
pub const IFLA_BROADCAST = 2;
pub const IFLA_IFNAME = 3;
pub const IFLA_MTU = 4;
pub const IFLA_TXQLEN = 13;
pub const IFLA_OPERSTATE = 16;
pub const IFLA_LINKMODE = 17;
pub const IFLA_CARRIER = 33;

pub const ARPHRD_ETHER = 1;
pub const ARPHRD_LOOPBACK = 772;

pub const IFF_UP: u32 = 0x1;
pub const IFF_BROADCAST: u32 = 0x2;
pub const IFF_LOOPBACK: u32 = 0x8;
pub const IFF_RUNNING: u32 = 0x40;
pub const IFF_MULTICAST: u32 = 0x1000;
pub const IFF_LOWER_UP: u32 = 0x10000;

pub const IF_OPER_UNKNOWN = 0;
pub const IF_OPER_DOWN = 2;
pub const IF_OPER_UP = 6;

pub const IFA_ADDRESS = 1;
pub const IFA_LOCAL = 2;
pub const IFA_LABEL = 3;
pub const IFA_BROADCAST = 4;
pub const IFA_CACHEINFO = 6;
pub const IFA_FLAGS = 8;
pub const IFA_F_PERMANENT: u32 = 0x80;
/// A lifetime that never ends (`INFINITY_LIFE_TIME`).
pub const FOREVER: u32 = 0xFFFF_FFFF;

pub const RT_SCOPE_UNIVERSE = 0;
pub const RT_SCOPE_LINK = 253;
pub const RT_SCOPE_HOST = 254;
pub const RT_TABLE_UNSPEC = 0;
pub const RT_TABLE_MAIN = 254;
pub const RT_TABLE_LOCAL = 255;
pub const RTPROT_KERNEL = 2;
pub const RTPROT_BOOT = 3;
pub const RTPROT_DHCP = 16;
pub const RTN_UNICAST = 1;
pub const RTN_LOCAL = 2;
pub const RTA_DST = 1;
pub const RTA_OIF = 4;
pub const RTA_GATEWAY = 5;
pub const RTA_PRIORITY = 6;
pub const RTA_PREFSRC = 7;
pub const RTA_TABLE = 15;
/// A route made for one destination (`ip route get`), not one of a table.
pub const RTM_F_CLONED: u32 = 0x200;

/// Error numbers an answer carries (negated), Linux's.
pub const E = struct {
    pub const PERM = 1;
    pub const SRCH = 3;
    pub const ACCES = 13;
    pub const BUSY = 16;
    pub const EXIST = 17;
    pub const NODEV = 19;
    pub const INVAL = 22;
    pub const OPNOTSUPP = 95;
    pub const AFNOSUPPORT = 97;
    pub const ADDRNOTAVAIL = 99;
    pub const NETUNREACH = 101;
    pub const NOENT = 2;
};

/// How long a dump's datagrams are at most: Linux's `NLMSG_GOODSIZE`
/// with 4 KiB pages. glibc and Go read a page at a time and give up on a
/// datagram that does not fit.
pub const GOODSIZE = 3776;

pub const LOOPBACK_INDEX = 1;
pub const CARD_INDEX = 2;
/// Interfaces beside the stack's at the most (`net/links.zig`).
pub const MAX_OTHERS = 4;
pub const MAX_LINKS = 2 + MAX_OTHERS;

// The picture of the network the answers are made from.

/// The network card as the answers show it (`eth0`).
pub const Card = struct {
    mac: [6]u8,
    /// The cable is in: running, and up as far as anyone can tell.
    carrier: bool = true,
    mtu: u32 = 1500,
};

/// An interface beside the stack's (a Wi-Fi station's): its number, name
/// and address, whether a program brought it up and whether its link is
/// there.
pub const Other = struct {
    index: u32,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,
    mac: [6]u8,
    mtu: u32 = 1500,
    up: bool = false,
    carrier: bool = false,
    /// Its IPv4 address (0: none) and prefix length, and its default
    /// route's gateway (0: none) and metric (`RTA_PRIORITY`).
    address: u32 = 0,
    prefix: u8 = 0,
    gateway: u32 = 0,
    metric: u32 = 0,
    /// Seconds left of the DHCP lease its address came with (the
    /// kernel's keeper of it); null: set by hand, for ever.
    lease_left: ?u32 = null,

    pub fn nameOf(o: *const Other) []const u8 {
        return o.name[0..o.name_len];
    }

    fn onSubnet(o: *const Other, a: u32) bool {
        return o.address != 0 and a & mask(o.prefix) == o.address & mask(o.prefix);
    }
};

/// What the machine's network is set to: the picture every answer is
/// made from, and what a change is applied to.
pub const Config = struct {
    /// The interfaces beside the stack's, in order of their numbers (the
    /// caller's).
    others: []const Other = &.{},
    /// The card, if there is one (`eth0`).
    card: ?Card = null,
    /// The card's address (host order; 0: none), its prefix length and
    /// the gateway (0: none, only the subnet is reached).
    address: u32 = 0,
    prefix: u8 = 0,
    gateway: u32 = 0,
    /// Seconds left of the DHCP lease the address came with; null: set by
    /// hand, for ever.
    lease_left: ?u32 = null,
    /// In what `apply` gives back only: the interface beside the card the
    /// change is to, as it is to be (the rest is as it was).
    other_changed: ?Other = null,

    fn other(cfg: *const Config, index: u32) ?*const Other {
        for (cfg.others) |*o| if (o.index == index) return o;
        return null;
    }
};

/// The netmask of a prefix of `prefix` bits (host order; at most 32).
pub fn mask(prefix: u8) u32 {
    return if (prefix == 0) 0 else ~@as(u32, 0) << @intCast(32 - @as(u32, @min(prefix, 32)));
}

/// The prefix length of a netmask (its leading ones).
pub fn prefixOf(netmask: u32) u8 {
    return @intCast(@clz(~netmask));
}

const LOOPBACK_ADDR: u32 = 0x7F00_0001;
const LOOPBACK_NET: u32 = 0x7F00_0000;

// Reading what was sent.

/// A netlink message's header (`struct nlmsghdr`).
pub const Header = struct {
    len: u32,
    type: u16,
    flags: u16,
    seq: u32,
    pid: u32,

    /// The header at the start of `b`.
    pub fn read(b: *const [NLMSG_HDRLEN]u8) Header {
        return .{
            .len = std.mem.readInt(u32, b[0..4], .little),
            .type = std.mem.readInt(u16, b[4..6], .little),
            .flags = std.mem.readInt(u16, b[6..8], .little),
            .seq = std.mem.readInt(u32, b[8..12], .little),
            .pid = std.mem.readInt(u32, b[12..16], .little),
        };
    }
};

/// One message of a datagram a program sent.
pub const Message = struct {
    header: Header,
    /// The message's bytes after its header (`nlmsg_len` - 16).
    body: []const u8,
    /// The whole message, header and body (what an error repeats).
    whole: []const u8,
};

fn align4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

/// The messages of a datagram a program sent, in order: each one whole,
/// none read past the bytes there are. One whose length is shorter than
/// a header or longer than what is left ends them (`NLMSG_OK`).
pub const Messages = struct {
    bytes: []const u8,
    at: usize = 0,

    /// The next whole message, or null at the end (or at one whose length
    /// is wrong, which ends the datagram).
    pub fn next(m: *Messages) ?Message {
        const left = m.bytes.len - m.at;
        if (left < NLMSG_HDRLEN) return null;
        const h = Header.read(m.bytes[m.at..][0..NLMSG_HDRLEN]);
        if (h.len < NLMSG_HDRLEN or h.len > left) return null;
        const whole = m.bytes[m.at..][0..h.len];
        m.at += @min(align4(h.len), left);
        return .{ .header = h, .body = whole[NLMSG_HDRLEN..], .whole = whole };
    }
};

/// One attribute (`struct rtattr`): its type and its data.
pub const Attr = struct { type: u16, data: []const u8 };

/// The attributes after a body's fixed part. `bad` is set (and they
/// end) for one whose length is shorter than its header or longer than
/// what is left; fewer bytes than a header at the end are passed over,
/// as Linux's lenient parsing does.
pub const Attrs = struct {
    bytes: []const u8,
    at: usize = 0,
    bad: bool = false,

    /// The next attribute, or null at the end (or at a bad one: `bad`).
    pub fn next(a: *Attrs) ?Attr {
        const left = a.bytes.len - a.at;
        if (left < 4) return null;
        const len = std.mem.readInt(u16, a.bytes[a.at..][0..2], .little);
        const kind = std.mem.readInt(u16, a.bytes[a.at..][2..4], .little) & 0x3FFF; // (not the nested and byte-order bits)
        if (len < 4 or len > left) {
            a.bad = true;
            return null;
        }
        const data = a.bytes[a.at + 4 ..][0 .. len - 4];
        a.at += @min(align4(len), left);
        return .{ .type = kind, .data = data };
    }
};

/// The attributes of `body` after its first `fixed` bytes (looked up as
/// they are asked for, the last of a type counting, as `nla_parse`
/// keeps it; nothing is copied: a kernel stack has little room).
const Parsed = struct {
    attrs: []const u8,

    fn get(p: Parsed, kind: u16) ?[]const u8 {
        var it: Attrs = .{ .bytes = p.attrs };
        var found: ?[]const u8 = null;
        while (it.next()) |a| {
            if (a.type == kind) found = a.data;
        }
        return found;
    }

    fn addr(p: Parsed, kind: u16) error{Invalid}!?u32 {
        const d = p.get(kind) orelse return null;
        if (d.len != 4) return error.Invalid;
        return std.mem.readInt(u32, d[0..4], .big);
    }

    fn int(p: Parsed, kind: u16) error{Invalid}!?u32 {
        const d = p.get(kind) orelse return null;
        if (d.len != 4) return error.Invalid;
        return std.mem.readInt(u32, d[0..4], .little);
    }
};

/// `body`'s attributes after its first `fixed` bytes; `error.Invalid` if
/// one of them is broken.
fn parse(body: []const u8, fixed: usize) error{Invalid}!Parsed {
    const start = align4(fixed);
    if (body.len <= start) return .{ .attrs = &.{} };
    var it: Attrs = .{ .bytes = body[start..] };
    while (it.next()) |_| {}
    if (it.bad) return error.Invalid;
    return .{ .attrs = body[start..] };
}

// What a message asks for.

/// What a dump lists: the interfaces, the addresses or the routes.
pub const DumpKind = enum { link, addr, route };

/// A request for a dump (`NLM_F_DUMP`): what to list, of which family.
pub const Dump = struct {
    kind: DumpKind,
    family: u8,
    /// Only this interface's (0: all); only this table's (0: all). Looked
    /// at with strict checking only, as Linux does.
    index: u32 = 0,
    table: u8 = 0,
};

/// An address to add (`RTM_NEWADDR`) or take away (`RTM_DELADDR`).
pub const AddrChange = struct {
    index: u32,
    /// The address (`IFA_LOCAL`, else `IFA_ADDRESS`); null when not given
    /// (taking one away: any).
    local: ?u32,
    /// `IFA_ADDRESS` as given, for matching when one is taken away.
    peer: ?u32,
    prefix: u8,
    flags: u16,
};

/// A route to add (`RTM_NEWROUTE`) or take away (`RTM_DELROUTE`).
pub const RouteChange = struct {
    dst: u32,
    dst_len: u8,
    gateway: ?u32,
    oif: ?u32,
    /// `RTA_PRIORITY`, if given.
    metric: ?u32 = null,
    table: u32,
    kind: u8,
    flags: u16,
};

/// A change to the network a message asks for.
pub const Change = union(enum) {
    new_addr: AddrChange,
    del_addr: AddrChange,
    new_route: RouteChange,
    del_route: RouteChange,
};

/// What one message asks for, as `classify` reads it.
pub const Request = union(enum) {
    /// Nothing to answer (not a request, netlink's own type, a body too
    /// short to say which family): only an acknowledgement if asked for.
    skip,
    /// An error to answer with (an `E` number).
    fail: u16,
    dump: Dump,
    /// One link, by its number (0: by name) or name.
    get_link: struct { index: u32, name: []const u8 },
    /// The route to `dst` (`ip route get`).
    get_route: struct { dst: u32 },
    /// An interface brought up or down (`RTM_NEWLINK`, `RTM_SETLINK` with
    /// `IFF_UP` in `ifi_change`, as `ip link set ... up`): for who may.
    set_link: struct { index: u32, name: []const u8, up: bool },
    /// A change: only for who may (`EPERM` otherwise), and only what
    /// `apply` takes.
    change: Change,
    /// A change of a kind there is none of here (`EOPNOTSUPP` for who
    /// may make changes, `EPERM` for who may not, as on Linux).
    unsupported_change,
};

/// What the message `m` asks, as Linux's `rtnetlink_rcv_msg` reads it.
/// `strict`: the socket asked for strict checking
/// (`NETLINK_GET_STRICT_CHK`), and a dump's filters are looked at.
pub fn classify(m: Message, strict: bool) Request {
    const h = m.header;
    if (h.flags & NLM_F_REQUEST == 0 or h.type < NLMSG_MIN_TYPE) return .skip;
    if (h.type > RTM_MAX) return .{ .fail = E.OPNOTSUPP };
    // (Every message of route netlink starts with its family.)
    if (m.body.len < 1) return .skip;
    const family = m.body[0];
    const kind = (h.type - RTM_NEWLINK) & 3; // 0 new, 1 delete, 2 get, 3 set
    if (kind != 2) return classifyChange(m, family);
    if (h.flags & NLM_F_DUMP == NLM_F_DUMP) {
        var d: Dump = switch (h.type) {
            RTM_GETLINK => .{ .kind = .link, .family = family },
            RTM_GETADDR => .{ .kind = .addr, .family = family },
            RTM_GETROUTE => .{ .kind = .route, .family = family },
            else => return .{ .fail = E.OPNOTSUPP },
        };
        if (strict) switch (d.kind) {
            .addr => if (m.body.len >= 8) {
                d.index = std.mem.readInt(u32, m.body[4..8], .little);
            },
            .route => if (m.body.len >= 12) {
                d.table = m.body[4];
                const p = parse(m.body, 12) catch return .{ .fail = E.INVAL };
                if (p.int(RTA_TABLE) catch return .{ .fail = E.INVAL }) |t| d.table = @truncate(t);
            },
            .link => {},
        };
        return .{ .dump = d };
    }
    switch (h.type) {
        RTM_GETLINK => {
            if (m.body.len < 16) return .{ .fail = E.INVAL };
            const index = std.mem.readInt(u32, m.body[4..8], .little);
            const p = parse(m.body, 16) catch return .{ .fail = E.INVAL };
            const name = p.get(IFLA_IFNAME) orelse "";
            const cut = std.mem.indexOfScalar(u8, name, 0) orelse name.len;
            if (index == 0 and cut == 0) return .{ .fail = E.INVAL };
            return .{ .get_link = .{ .index = index, .name = name[0..cut] } };
        },
        RTM_GETROUTE => {
            if (m.body.len < 12) return .{ .fail = E.INVAL };
            if (family != AF_INET) return .{ .fail = E.OPNOTSUPP };
            const p = parse(m.body, 12) catch return .{ .fail = E.INVAL };
            const dst = (p.addr(RTA_DST) catch return .{ .fail = E.INVAL }) orelse 0;
            return .{ .get_route = .{ .dst = dst } };
        },
        // (No single address can be asked for in IPv4, nor anything else.)
        else => return .{ .fail = E.OPNOTSUPP },
    }
}

fn classifyChange(m: Message, family: u8) Request {
    const flags = m.header.flags;
    switch (m.header.type) {
        RTM_NEWLINK, RTM_SETLINK => {
            if (m.body.len < 16) return .{ .fail = E.INVAL };
            const p = parse(m.body, 16) catch return .{ .fail = E.INVAL };
            const index = std.mem.readInt(u32, m.body[4..8], .little);
            const ifi_flags = std.mem.readInt(u32, m.body[8..12], .little);
            const change = std.mem.readInt(u32, m.body[12..16], .little);
            const name = p.get(IFLA_IFNAME) orelse "";
            const cut = std.mem.indexOfScalar(u8, name, 0) orelse name.len;
            // (Making an interface, and changing anything but whether it
            // is up, is not here.)
            if (flags & NLM_F_CREATE != 0 or change & ~IFF_UP != 0) return .unsupported_change;
            if (change & IFF_UP == 0) return .unsupported_change;
            if (index == 0 and cut == 0) return .{ .fail = E.INVAL };
            return .{ .set_link = .{ .index = index, .name = name[0..cut], .up = ifi_flags & IFF_UP != 0 } };
        },

        RTM_NEWADDR, RTM_DELADDR => {
            if (m.body.len < 8) return .{ .fail = E.INVAL };
            if (family != AF_INET) return .unsupported_change;
            const p = parse(m.body, 8) catch return .{ .fail = E.INVAL };
            const peer = p.addr(IFA_ADDRESS) catch return .{ .fail = E.INVAL };
            const local = (p.addr(IFA_LOCAL) catch return .{ .fail = E.INVAL }) orelse peer;
            const c: AddrChange = .{
                .index = std.mem.readInt(u32, m.body[4..8], .little),
                .local = local,
                .peer = peer,
                .prefix = m.body[1],
                .flags = flags,
            };
            if (c.prefix > 32) return .{ .fail = E.INVAL };
            if (m.header.type == RTM_NEWADDR) {
                if (c.local == null) return .{ .fail = E.INVAL };
                return .{ .change = .{ .new_addr = c } };
            }
            return .{ .change = .{ .del_addr = c } };
        },
        RTM_NEWROUTE, RTM_DELROUTE => {
            if (m.body.len < 12) return .{ .fail = E.INVAL };
            if (family != AF_INET) return .unsupported_change;
            const p = parse(m.body, 12) catch return .{ .fail = E.INVAL };
            const dst_len = m.body[1];
            if (dst_len > 32) return .{ .fail = E.INVAL };
            const dst = (p.addr(RTA_DST) catch return .{ .fail = E.INVAL }) orelse 0;
            // A destination with bits past its prefix is no network.
            if (dst & ~mask(dst_len) != 0) return .{ .fail = E.INVAL };
            const table = (p.int(RTA_TABLE) catch return .{ .fail = E.INVAL }) orelse m.body[4];
            const c: RouteChange = .{
                .dst = dst,
                .dst_len = dst_len,
                .gateway = p.addr(RTA_GATEWAY) catch return .{ .fail = E.INVAL },
                .oif = p.int(RTA_OIF) catch return .{ .fail = E.INVAL },
                .metric = p.int(RTA_PRIORITY) catch return .{ .fail = E.INVAL },
                .table = table,
                .kind = m.body[7],
                .flags = flags,
            };
            // A source prefix, a type of service: routing by them is not here.
            if (m.body[2] != 0 or m.body[3] != 0) return .unsupported_change;
            return .{ .change = if (m.header.type == RTM_NEWROUTE) .{ .new_route = c } else .{ .del_route = c } };
        },
        else => return .unsupported_change,
    }
}

// Changes.

fn isSpecial(a: u32) bool {
    return a == 0 or a >> 24 == 127 or a >> 28 >= 0xE or a == 0xFFFF_FFFF;
}

/// What `apply` gives: the new configuration, or Linux's error number.
pub const Outcome = union(enum) { ok: Config, err: u16 };

/// What `cfg` becomes with `c`, or the error Linux answers (an `E`
/// number) when it cannot be made, or when this picture cannot hold it.
pub fn apply(c: Change, cfg: Config) Outcome {
    // One function a kind, none inlined: each has its own frame, one at
    // a time.
    return switch (c) {
        .new_addr => |a| newAddr(a, cfg),
        .del_addr => |a| delAddr(a, cfg),
        .new_route => |r| newRoute(r, cfg),
        .del_route => |r| delRoute(r, cfg),
    };
}

noinline fn newAddr(a: AddrChange, cfg: Config) Outcome {
    const local = a.local.?;
    if (a.index == LOOPBACK_INDEX) {
        // 127.0.0.1/8 is there, and the only one it has.
        if (local == LOOPBACK_ADDR and a.prefix == 8) return existing(a.flags, cfg);
        return .{ .err = E.OPNOTSUPP };
    }
    if (a.index != CARD_INDEX) {
        const o = cfg.other(a.index) orelse return .{ .err = E.NODEV };
        if (isSpecial(local)) return .{ .err = E.INVAL };
        if (o.address != 0) {
            if (o.address == local and o.prefix == a.prefix) return existing(a.flags, cfg);
            if (a.flags & NLM_F_REPLACE == 0) return .{ .err = E.BUSY };
        }
        var n = o.*;
        n.address = local;
        n.prefix = a.prefix;
        n.lease_left = null;
        if (n.gateway != 0 and !n.onSubnet(n.gateway)) n.gateway = 0;
        return withOther(cfg, n);
    }
    if (cfg.card == null) return .{ .err = E.NODEV };
    if (isSpecial(local)) return .{ .err = E.INVAL };
    if (cfg.address != 0) {
        if (cfg.address == local and cfg.prefix == a.prefix) return existing(a.flags, cfg);
        // One address on the card: another one takes its place
        // only when asked to (`ip address replace`).
        if (a.flags & NLM_F_REPLACE == 0) return .{ .err = E.BUSY };
    }
    var n = cfg;
    n.address = local;
    n.prefix = a.prefix;
    n.lease_left = null;
    // The default route goes if its gateway is not on the new subnet.
    if (n.gateway != 0 and (n.gateway & mask(n.prefix)) != (local & mask(n.prefix))) n.gateway = 0;
    return .{ .ok = n };
}

noinline fn delAddr(a: AddrChange, cfg: Config) Outcome {
    if (a.index == LOOPBACK_INDEX) {
        if (addrMatches(a, LOOPBACK_ADDR, 8)) return .{ .err = E.OPNOTSUPP };
        return .{ .err = E.ADDRNOTAVAIL };
    }
    if (a.index != CARD_INDEX) {
        const o = cfg.other(a.index) orelse return .{ .err = E.NODEV };
        if (o.address == 0 or !addrMatches(a, o.address, o.prefix)) return .{ .err = E.ADDRNOTAVAIL };
        var n = o.*;
        n.address = 0;
        n.prefix = 0;
        n.gateway = 0; // (its routes go with it)
        n.metric = 0;
        n.lease_left = null;
        return withOther(cfg, n);
    }
    if (cfg.card == null) return .{ .err = E.NODEV };
    if (cfg.address == 0 or !addrMatches(a, cfg.address, cfg.prefix)) return .{ .err = E.ADDRNOTAVAIL };
    var n = cfg;
    n.address = 0;
    n.prefix = 0;
    n.gateway = 0; // (its routes go with it)
    n.lease_left = null;
    return .{ .ok = n };
}

noinline fn newRoute(r: RouteChange, cfg: Config) Outcome {
    if (!mainTable(r.table) or r.kind != RTN_UNICAST) return .{ .err = E.OPNOTSUPP };
    if (r.oif) |o| {
        if (o != LOOPBACK_INDEX and (o != CARD_INDEX or cfg.card == null) and cfg.other(o) == null) return .{ .err = E.NODEV };
        if (o == LOOPBACK_INDEX) return .{ .err = E.OPNOTSUPP };
    }
    // On an interface beside the card: named, or the one whose
    // subnet holds the gateway (the card's first).
    const other: ?*const Other = blk: {
        if (r.oif) |o| break :blk if (o == CARD_INDEX) null else cfg.other(o);
        const g = r.gateway orelse break :blk null;
        if (cfg.address != 0 and g & mask(cfg.prefix) == cfg.address & mask(cfg.prefix)) break :blk null;
        for (cfg.others) |*o| if (o.onSubnet(g)) break :blk o;
        break :blk null;
    };
    if (other) |o| return otherRoute(r, cfg, o);
    if (r.dst_len == 0) {
        // The default route: through a gateway on the subnet.
        const gw = r.gateway orelse return .{ .err = E.OPNOTSUPP };
        if (cfg.address == 0 or gw & mask(cfg.prefix) != cfg.address & mask(cfg.prefix) or gw == cfg.address or isSpecial(gw))
            return .{ .err = E.NETUNREACH };
        if (cfg.gateway != 0) {
            if (r.flags & NLM_F_EXCL != 0) return .{ .err = E.EXIST };
            // One default route: another takes its place only
            // when asked to.
            if (r.flags & NLM_F_REPLACE == 0) return .{ .err = E.EXIST };
        } else if (r.flags & NLM_F_CREATE == 0) return .{ .err = E.NOENT };
        var n = cfg;
        n.gateway = gw;
        return .{ .ok = n };
    }
    // The subnet's route is there while the address is.
    if (isSubnetRoute(r, cfg)) return existing(r.flags, cfg);
    return .{ .err = E.OPNOTSUPP };
}

noinline fn delRoute(r: RouteChange, cfg: Config) Outcome {
    if (!mainTable(r.table)) return .{ .err = E.OPNOTSUPP };
    if (r.dst_len == 0) {
        if (cardDefault(r, cfg)) {
            var n = cfg;
            n.gateway = 0;
            return .{ .ok = n };
        }
        if (otherDefault(r, cfg)) |o| {
            var n = o.*;
            n.gateway = 0;
            n.metric = 0;
            return withOther(cfg, n);
        }
        return .{ .err = E.SRCH };
    }
    // (It goes with the address.)
    if (isSubnetRoute(r, cfg)) return .{ .err = E.OPNOTSUPP };
    for (cfg.others) |*o| if (isOtherSubnetRoute(r, o)) return .{ .err = E.OPNOTSUPP };
    return .{ .err = E.SRCH };
}

/// `cfg` with the interface beside the card `o` to be as it is now.
fn withOther(cfg: Config, o: Other) Outcome {
    var n = cfg;
    n.other_changed = o;
    return .{ .ok = n };
}

/// A route through `o`, an interface beside the card: its default route
/// (one, with a gateway on its subnet and a metric), or its subnet's.
fn otherRoute(r: RouteChange, cfg: Config, o: *const Other) Outcome {
    if (r.dst_len == 0) {
        const gw = r.gateway orelse return .{ .err = E.OPNOTSUPP };
        if (!o.onSubnet(gw) or gw == o.address or isSpecial(gw)) return .{ .err = E.NETUNREACH };
        if (o.gateway != 0) {
            if (r.flags & NLM_F_EXCL != 0 or r.flags & NLM_F_REPLACE == 0) return .{ .err = E.EXIST };
        } else if (r.flags & NLM_F_CREATE == 0) return .{ .err = E.NOENT };
        var n = o.*;
        n.gateway = gw;
        n.metric = r.metric orelse 0;
        return withOther(cfg, n);
    }
    if (isOtherSubnetRoute(r, o)) return existing(r.flags, cfg);
    return .{ .err = E.OPNOTSUPP };
}

fn isOtherSubnetRoute(r: RouteChange, o: *const Other) bool {
    if (o.address == 0 or r.gateway != null) return false;
    if (r.oif) |i| if (i != o.index) return false;
    return r.dst_len == o.prefix and r.dst == o.address & mask(o.prefix);
}

/// Whether a request to take a default route away names the card's.
fn cardDefault(r: RouteChange, cfg: Config) bool {
    if (cfg.gateway == 0) return false;
    if (r.gateway) |g| if (g != cfg.gateway) return false;
    if (r.oif) |o| if (o != CARD_INDEX) return false;
    return true;
}

/// The interface beside the card whose default route a request to take
/// one away names, if any.
fn otherDefault(r: RouteChange, cfg: Config) ?*const Other {
    for (cfg.others) |*o| {
        if (o.gateway == 0) continue;
        if (r.gateway) |g| if (g != o.gateway) continue;
        if (r.oif) |i| if (i != o.index) continue;
        if (r.metric) |m| if (m != o.metric) continue;
        return o;
    }
    return null;
}

/// What is asked for is there already: `EEXIST`, unless replacing
/// without `NLM_F_EXCL` (then nothing changes), as Linux answers.
fn existing(flags: u16, cfg: Config) Outcome {
    if (flags & NLM_F_EXCL != 0 or flags & NLM_F_REPLACE == 0) return .{ .err = E.EXIST };
    return .{ .ok = cfg };
}

fn mainTable(t: u32) bool {
    return t == RT_TABLE_MAIN or t == RT_TABLE_UNSPEC;
}

fn isSubnetRoute(r: RouteChange, cfg: Config) bool {
    if (cfg.address == 0 or r.gateway != null) return false;
    return r.dst_len == cfg.prefix and r.dst == cfg.address & mask(cfg.prefix);
}

/// Whether the address `have`/`prefix` is the one a request to take one
/// away names (Linux's `inet_rtm_deladdr`: `IFA_LOCAL` the same, and
/// `IFA_ADDRESS` with the same prefix on the same network).
fn addrMatches(a: AddrChange, have: u32, prefix: u8) bool {
    if (a.local) |l| if (l != have) return false;
    if (a.peer) |p| {
        if (a.prefix != prefix or (p & mask(prefix)) != (have & mask(prefix))) return false;
    }
    return true;
}

/// The addresses a change sets or takes away, for a grant to allow:
/// the address (an address change), or the destination network and the
/// gateway (a route).
pub const Touched = struct { net: u32, prefix: u8, gateway: ?u32 };

/// What `c` sets or takes away; `cfg` fills in what the message left out
/// (the address or the gateway being taken away).
pub fn touched(c: Change, cfg: Config) Touched {
    return switch (c) {
        .new_addr => |a| .{ .net = a.local.?, .prefix = 32, .gateway = null },
        .del_addr => |a| .{ .net = a.local orelse if (cfg.other(a.index)) |o| o.address else cfg.address, .prefix = 32, .gateway = null },
        .new_route, .del_route => |r| .{ .net = r.dst, .prefix = r.dst_len, .gateway = r.gateway orelse if (c == .del_route and r.dst_len == 0) defaultGateway(r, cfg) else null },
    };
}

/// The gateway of the default route a request to take one away names.
fn defaultGateway(r: RouteChange, cfg: Config) u32 {
    if (cardDefault(r, cfg)) return cfg.gateway;
    if (otherDefault(r, cfg)) |o| return o.gateway;
    return cfg.gateway;
}

// Writing answers.

/// Messages written into a buffer; `full` once one did not fit (what
/// was written of it is not counted).
pub const Writer = struct {
    buf: []u8,
    len: usize = 0,
    start: usize = 0,
    full: bool = false,

    fn put(w: *Writer, bytes: []const u8) void {
        if (w.full) return;
        if (w.buf.len - w.len < align4(bytes.len)) {
            w.full = true;
            return;
        }
        @memcpy(w.buf[w.len..][0..bytes.len], bytes);
        @memset(w.buf[w.len + bytes.len ..][0 .. align4(bytes.len) - bytes.len], 0);
        w.len += align4(bytes.len);
    }

    fn begin(w: *Writer, kind: u16, flags: u16, seq: u32, pid: u32) void {
        w.start = w.len;
        var h: [NLMSG_HDRLEN]u8 = undefined;
        std.mem.writeInt(u32, h[0..4], 0, .little);
        std.mem.writeInt(u16, h[4..6], kind, .little);
        std.mem.writeInt(u16, h[6..8], flags, .little);
        std.mem.writeInt(u32, h[8..12], seq, .little);
        std.mem.writeInt(u32, h[12..16], pid, .little);
        w.put(&h);
    }

    /// The message begun last is complete: its length written. False
    /// (and nothing of it kept) if it did not fit.
    fn end(w: *Writer) bool {
        if (w.full) {
            w.len = w.start;
            return false;
        }
        std.mem.writeInt(u32, w.buf[w.start..][0..4], @intCast(w.len - w.start), .little);
        return true;
    }

    fn attr(w: *Writer, kind: u16, data: []const u8) void {
        var h: [4]u8 = undefined;
        std.mem.writeInt(u16, h[0..2], @intCast(4 + data.len), .little);
        std.mem.writeInt(u16, h[2..4], kind, .little);
        if (w.full or w.buf.len - w.len < 4 + align4(data.len)) {
            w.full = true;
            return;
        }
        w.put(&h);
        w.put(data);
    }

    fn attrU32(w: *Writer, kind: u16, v: u32) void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        w.attr(kind, &b);
    }

    fn attrAddr(w: *Writer, kind: u16, a: u32) void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, a, .big);
        w.attr(kind, &b);
    }
};

/// The answer to a request with error `errno` (0: an acknowledgement),
/// as `netlink_ack` writes it: an `NLMSG_ERROR` message with the error
/// negated and the request's header after it, and with an error the
/// rest of the request too, unless `capped` (`NETLINK_CAP_ACK`). The
/// bytes it takes: `errorSize`.
pub fn writeError(buf: []u8, errno: u16, req: Message, port: u32, capped: bool) usize {
    var w: Writer = .{ .buf = buf };
    const cut = errno == 0 or capped;
    w.begin(NLMSG_ERROR, if (errno != 0 and capped) NLM_F_CAPPED else 0, req.header.seq, port);
    var e: [4]u8 = undefined;
    std.mem.writeInt(i32, &e, -@as(i32, errno), .little);
    w.put(&e);
    w.put(if (cut) req.whole[0..NLMSG_HDRLEN] else req.whole);
    return if (w.end()) w.len else 0;
}

/// The bytes `writeError` needs for the answer to `req`.
pub fn errorSize(errno: u16, req: Message, capped: bool) usize {
    const cut = errno == 0 or capped;
    return NLMSG_HDRLEN + 4 + align4(if (cut) NLMSG_HDRLEN else req.whole.len);
}

/// The end of a dump (`NLMSG_DONE`, with the error 0), into `w`.
pub fn writeDone(w: *Writer, seq: u32, port: u32) bool {
    w.begin(NLMSG_DONE, NLM_F_MULTI, seq, port);
    w.put(&.{ 0, 0, 0, 0 });
    return w.end();
}

/// An interface as `RTM_NEWLINK` describes it.
pub const Link = struct {
    index: u32,
    name: []const u8,
    type: u16,
    flags: u32,
    mtu: u32,
    mac: [6]u8,
    broadcast: [6]u8,
    operstate: u8,
    /// Whether it has a link (`netif_carrier_ok`), whether it is up or
    /// not: `IFLA_CARRIER`.
    carrier: bool,
};

/// The flags of an interface beside the stack's.
pub fn otherFlags(o: *const Other) u32 {
    var f: u32 = IFF_BROADCAST | IFF_MULTICAST;
    if (o.up) f |= IFF_UP;
    if (o.up and o.carrier) f |= IFF_RUNNING | IFF_LOWER_UP;
    return f;
}

/// The interfaces, in order of their numbers. Their names are `cfg`'s.
pub fn links(cfg: *const Config, out: *[MAX_LINKS]Link) []Link {
    const n = stackLinks(cfg, out[0..2]);
    var k: usize = n;
    for (cfg.others[0..@min(cfg.others.len, MAX_OTHERS)]) |*o| {
        out[k] = .{
            .index = o.index,
            .name = o.nameOf(),
            .type = ARPHRD_ETHER,
            .flags = otherFlags(o),
            .mtu = o.mtu,
            .mac = o.mac,
            .broadcast = @splat(0xFF),
            .operstate = if (o.up and o.carrier) IF_OPER_UP else IF_OPER_DOWN,
            .carrier = o.carrier,
        };
        k += 1;
    }
    return out[0..k];
}

/// The loopback interface and the card: their number.
fn stackLinks(cfg: *const Config, out: *[2]Link) usize {
    out[0] = .{
        .index = LOOPBACK_INDEX,
        .name = "lo",
        .type = ARPHRD_LOOPBACK,
        .flags = IFF_UP | IFF_LOOPBACK | IFF_RUNNING | IFF_LOWER_UP,
        .mtu = 65536,
        .mac = @splat(0),
        .broadcast = @splat(0),
        // (Linux's loopback says it does not know.)
        .operstate = IF_OPER_UNKNOWN,
        .carrier = true,
    };
    const card = cfg.card orelse return 1;
    out[1] = .{
        .index = CARD_INDEX,
        .name = "eth0",
        .type = ARPHRD_ETHER,
        .flags = IFF_UP | IFF_BROADCAST | IFF_MULTICAST | if (card.carrier) IFF_RUNNING | IFF_LOWER_UP else 0,
        .mtu = card.mtu,
        .mac = card.mac,
        .broadcast = @splat(0xFF),
        .operstate = if (card.carrier) IF_OPER_UP else IF_OPER_DOWN,
        .carrier = card.carrier,
    };
    return 2;
}

/// An `RTM_NEWLINK` message for `l` (in a dump: `NLM_F_MULTI`), as
/// Linux's `rtnl_fill_ifinfo` lays it out, with the attributes programs
/// read: the name, the queue length, the state, the MTU, whether it has
/// a link (`IFLA_CARRIER`, which Linux always gives and waybar takes the
/// link from), the hardware and broadcast addresses.
pub fn writeLink(w: *Writer, l: Link, flags: u16, seq: u32, port: u32) bool {
    return writeLinkChanged(w, l, 0, flags, seq, port);
}

/// `writeLink`, saying which of the flags changed (`ifi_change`: 0 in an
/// answer to a question; in a message to `RTMGRP_LINK`, the flags that
/// are not as they were).
pub fn writeLinkChanged(w: *Writer, l: Link, change: u32, flags: u16, seq: u32, port: u32) bool {
    w.begin(RTM_NEWLINK, flags, seq, port);
    var body: [16]u8 = @splat(0);
    body[0] = AF_UNSPEC;
    std.mem.writeInt(u16, body[2..4], l.type, .little);
    std.mem.writeInt(i32, body[4..8], @intCast(l.index), .little);
    std.mem.writeInt(u32, body[8..12], l.flags, .little);
    std.mem.writeInt(u32, body[12..16], change, .little);
    w.put(&body);
    var name: [16]u8 = @splat(0);
    @memcpy(name[0..l.name.len], l.name);
    w.attr(IFLA_IFNAME, name[0 .. l.name.len + 1]);
    w.attrU32(IFLA_TXQLEN, 1000);
    w.attr(IFLA_OPERSTATE, &.{l.operstate});
    w.attr(IFLA_LINKMODE, &.{0});
    w.attrU32(IFLA_MTU, l.mtu);
    w.attr(IFLA_CARRIER, &.{@intFromBool(l.carrier)});
    w.attr(IFLA_ADDRESS, &l.mac);
    w.attr(IFLA_BROADCAST, &l.broadcast);
    return w.end();
}

/// An address of an interface as `RTM_NEWADDR` describes it.
pub const Addr = struct {
    index: u32,
    address: u32,
    prefix: u8,
    scope: u8,
    broadcast: ?u32,
    label: []const u8,
    /// Seconds it is ours for (`FOREVER`: set by hand).
    valid: u32,
};

/// The most addresses there are: the loopback's, the card's, one each of
/// the interfaces beside it.
pub const MAX_ADDRS = 2 + MAX_OTHERS;

/// The addresses: the loopback one, the card's if it has one, then those
/// of the interfaces beside it, as many as `out` holds. Their labels are
/// `cfg`'s.
pub fn addrs(cfg: Config, out: []Addr) []Addr {
    out[0] = .{ .index = LOOPBACK_INDEX, .address = LOOPBACK_ADDR, .prefix = 8, .scope = RT_SCOPE_HOST, .broadcast = null, .label = "lo", .valid = FOREVER };
    var n: usize = 1;
    if (cfg.card != null and cfg.address != 0 and n < out.len) {
        out[n] = .{
            .index = CARD_INDEX,
            .address = cfg.address,
            .prefix = cfg.prefix,
            .scope = RT_SCOPE_UNIVERSE,
            .broadcast = if (cfg.prefix < 31) cfg.address | ~mask(cfg.prefix) else null,
            .label = "eth0",
            .valid = cfg.lease_left orelse FOREVER,
        };
        n += 1;
    }
    for (cfg.others) |*o| {
        if (o.address == 0 or n == out.len) continue;
        out[n] = .{
            .index = o.index,
            .address = o.address,
            .prefix = o.prefix,
            .scope = RT_SCOPE_UNIVERSE,
            .broadcast = if (o.prefix < 31) o.address | ~mask(o.prefix) else null,
            .label = o.nameOf(),
            .valid = o.lease_left orelse FOREVER,
        };
        n += 1;
    }
    return out[0..n];
}

/// An `RTM_NEWADDR` message for `a`, laid out as Linux's
/// `inet_fill_ifaddr` does.
pub fn writeAddr(w: *Writer, a: Addr, flags: u16, seq: u32, port: u32) bool {
    return writeAddrAs(w, RTM_NEWADDR, a, flags, seq, port);
}

/// `writeAddr` as a message of type `kind`: `RTM_NEWADDR`, or
/// `RTM_DELADDR` for an address that is gone (the same layout).
pub fn writeAddrAs(w: *Writer, kind: u16, a: Addr, flags: u16, seq: u32, port: u32) bool {
    w.begin(kind, flags, seq, port);
    const ifa_flags: u32 = if (a.valid == FOREVER) IFA_F_PERMANENT else 0;
    var body: [8]u8 = .{ AF_INET, a.prefix, @truncate(ifa_flags), a.scope, 0, 0, 0, 0 };
    std.mem.writeInt(u32, body[4..8], a.index, .little);
    w.put(&body);
    w.attrAddr(IFA_ADDRESS, a.address);
    w.attrAddr(IFA_LOCAL, a.address);
    if (a.broadcast) |b| w.attrAddr(IFA_BROADCAST, b);
    var label: [16]u8 = @splat(0);
    @memcpy(label[0..a.label.len], a.label);
    w.attr(IFA_LABEL, label[0 .. a.label.len + 1]);
    w.attrU32(IFA_FLAGS, ifa_flags);
    var info: [16]u8 = @splat(0); // preferred, valid, made, changed
    std.mem.writeInt(u32, info[0..4], a.valid, .little);
    std.mem.writeInt(u32, info[4..8], a.valid, .little);
    w.attr(IFA_CACHEINFO, &info);
    return w.end();
}

/// A route as `RTM_NEWROUTE` describes it.
pub const Route = struct {
    table: u8,
    dst: u32,
    dst_len: u8,
    protocol: u8,
    scope: u8,
    type: u8,
    gateway: ?u32 = null,
    oif: u32,
    prefsrc: ?u32 = null,
    /// Its metric (`RTA_PRIORITY`, told when not 0).
    priority: u32 = 0,
    flags: u32 = 0,
};

/// The most routes there are: the card's three, the loopback's two, and
/// three of each interface beside the card.
pub const MAX_ROUTES = 5 + 3 * MAX_OTHERS;

/// The routes of the main table, then of the local one, as many as `out`
/// holds: the default routes (the card's, then the others', each with its
/// metric), the subnets, then the local addresses.
pub fn routes(cfg: Config, out: []Route) []Route {
    var n: usize = 0;
    const R = struct {
        fn add(o: []Route, k: *usize, r: Route) void {
            if (k.* == o.len) return;
            o[k.*] = r;
            k.* += 1;
        }
    };
    const card = cfg.card != null and cfg.address != 0;
    if (card and cfg.gateway != 0) R.add(out, &n, .{ .table = RT_TABLE_MAIN, .dst = 0, .dst_len = 0, .protocol = if (cfg.lease_left != null) RTPROT_DHCP else RTPROT_BOOT, .scope = RT_SCOPE_UNIVERSE, .type = RTN_UNICAST, .gateway = cfg.gateway, .oif = CARD_INDEX });
    for (cfg.others) |*o| if (o.address != 0 and o.gateway != 0)
        R.add(out, &n, .{ .table = RT_TABLE_MAIN, .dst = 0, .dst_len = 0, .protocol = if (o.lease_left != null) RTPROT_DHCP else RTPROT_BOOT, .scope = RT_SCOPE_UNIVERSE, .type = RTN_UNICAST, .gateway = o.gateway, .oif = o.index, .priority = o.metric });
    if (card) R.add(out, &n, .{ .table = RT_TABLE_MAIN, .dst = cfg.address & mask(cfg.prefix), .dst_len = cfg.prefix, .protocol = RTPROT_KERNEL, .scope = RT_SCOPE_LINK, .type = RTN_UNICAST, .oif = CARD_INDEX, .prefsrc = cfg.address });
    for (cfg.others) |*o| if (o.address != 0)
        R.add(out, &n, .{ .table = RT_TABLE_MAIN, .dst = o.address & mask(o.prefix), .dst_len = o.prefix, .protocol = RTPROT_KERNEL, .scope = RT_SCOPE_LINK, .type = RTN_UNICAST, .oif = o.index, .prefsrc = o.address });
    if (card) R.add(out, &n, .{ .table = RT_TABLE_LOCAL, .dst = cfg.address, .dst_len = 32, .protocol = RTPROT_KERNEL, .scope = RT_SCOPE_HOST, .type = RTN_LOCAL, .oif = CARD_INDEX, .prefsrc = cfg.address });
    for (cfg.others) |*o| if (o.address != 0)
        R.add(out, &n, .{ .table = RT_TABLE_LOCAL, .dst = o.address, .dst_len = 32, .protocol = RTPROT_KERNEL, .scope = RT_SCOPE_HOST, .type = RTN_LOCAL, .oif = o.index, .prefsrc = o.address });
    R.add(out, &n, .{ .table = RT_TABLE_LOCAL, .dst = LOOPBACK_NET, .dst_len = 8, .protocol = RTPROT_KERNEL, .scope = RT_SCOPE_HOST, .type = RTN_LOCAL, .oif = LOOPBACK_INDEX, .prefsrc = LOOPBACK_ADDR });
    R.add(out, &n, .{ .table = RT_TABLE_LOCAL, .dst = LOOPBACK_ADDR, .dst_len = 32, .protocol = RTPROT_KERNEL, .scope = RT_SCOPE_HOST, .type = RTN_LOCAL, .oif = LOOPBACK_INDEX, .prefsrc = LOOPBACK_ADDR });
    return out[0..n];
}

/// The route a datagram to `dst` takes (`ip route get`), as the stack
/// takes it: a local address; else the subnet of the longest prefix that
/// holds it; else the default route of the lowest metric (the card's,
/// metric 0, first). Null when there is none (`ENETUNREACH`).
pub fn lookup(cfg: Config, dst: u32) ?Route {
    var local = dst >> 24 == 127 or (cfg.address != 0 and dst == cfg.address);
    for (cfg.others) |*o| local = local or (o.address != 0 and dst == o.address);
    if (local)
        return .{ .table = RT_TABLE_LOCAL, .dst = dst, .dst_len = 32, .protocol = 0, .scope = RT_SCOPE_UNIVERSE, .type = RTN_LOCAL, .oif = LOOPBACK_INDEX, .prefsrc = if (dst >> 24 == 127) LOOPBACK_ADDR else dst, .flags = RTM_F_CLONED };
    const card = cfg.card != null and cfg.address != 0;
    var best: ?Route = null;
    var best_len: i32 = -1;
    const base: Route = .{ .table = RT_TABLE_MAIN, .dst = dst, .dst_len = 32, .protocol = 0, .scope = RT_SCOPE_UNIVERSE, .type = RTN_UNICAST, .oif = CARD_INDEX, .flags = RTM_F_CLONED };
    if (card and dst & mask(cfg.prefix) == cfg.address & mask(cfg.prefix)) {
        best = base;
        best.?.prefsrc = cfg.address;
        best_len = cfg.prefix;
    }
    for (cfg.others) |*o| if (o.onSubnet(dst) and @as(i32, o.prefix) > best_len) {
        best = base;
        best.?.oif = o.index;
        best.?.prefsrc = o.address;
        best_len = o.prefix;
    };
    if (best) |b| return b;
    var metric: u64 = std.math.maxInt(u64);
    if (card and cfg.gateway != 0) {
        best = base;
        best.?.prefsrc = cfg.address;
        best.?.gateway = cfg.gateway;
        metric = 0;
    }
    for (cfg.others) |*o| if (o.address != 0 and o.gateway != 0 and o.metric < metric) {
        best = base;
        best.?.oif = o.index;
        best.?.prefsrc = o.address;
        best.?.gateway = o.gateway;
        metric = o.metric;
    };
    return best;
}

/// An `RTM_NEWROUTE` message for `r`, laid out as Linux's
/// `fib_dump_info` does.
pub fn writeRoute(w: *Writer, r: Route, flags: u16, seq: u32, port: u32) bool {
    return writeRouteAs(w, RTM_NEWROUTE, r, flags, seq, port);
}

/// `writeRoute` as a message of type `kind`: `RTM_NEWROUTE`, or
/// `RTM_DELROUTE` for a route that is gone (the same layout).
pub fn writeRouteAs(w: *Writer, kind: u16, r: Route, flags: u16, seq: u32, port: u32) bool {
    w.begin(kind, flags, seq, port);
    var body: [12]u8 = .{ AF_INET, r.dst_len, 0, 0, r.table, r.protocol, r.scope, r.type, 0, 0, 0, 0 };
    std.mem.writeInt(u32, body[8..12], r.flags, .little);
    w.put(&body);
    w.attrU32(RTA_TABLE, r.table);
    if (r.dst_len != 0) w.attrAddr(RTA_DST, r.dst);
    if (r.prefsrc) |s| w.attrAddr(RTA_PREFSRC, s);
    if (r.gateway) |g| w.attrAddr(RTA_GATEWAY, g);
    if (r.priority != 0) w.attrU32(RTA_PRIORITY, r.priority);
    w.attrU32(RTA_OIF, r.oif);
    return w.end();
}

/// One message of a change, for the sockets that listen to `group`
/// (`RTMGRP_LINK`, `RTMGRP_IPV4_IFADDR`, `RTMGRP_IPV4_ROUTE`).
pub const Told = struct { group: u32, bytes: []const u8 };

/// The most messages one change makes (`changes`): the link, every
/// address gone and come, every route gone and come.
pub const TOLD_MAX = 1 + 2 * MAX_ADDRS + 2 * MAX_ROUTES;
/// Room for all of them.
pub const TOLD_BYTES = 128 * TOLD_MAX;

fn sameAddr(a: Addr, b: Addr) bool {
    return a.index == b.index and a.address == b.address and a.prefix == b.prefix;
}

fn sameRoute(a: Route, b: Route) bool {
    return a.table == b.table and a.dst == b.dst and a.dst_len == b.dst_len and a.protocol == b.protocol and a.scope == b.scope and a.type == b.type and a.gateway == b.gateway and a.oif == b.oif and a.prefsrc == b.prefsrc and a.priority == b.priority;
}

/// What the sockets that listen are told when the configuration goes
/// from `before` to `after`, as Linux tells it: the card's link up or
/// down is an `RTM_NEWLINK` with the flags as they are now and which of
/// them changed; an address gone an `RTM_DELADDR`, one come an
/// `RTM_NEWADDR`; each route of the tables that is no longer there an
/// `RTM_DELROUTE`, each new one an `RTM_NEWROUTE` (what goes before what
/// comes). Sequence number and port 0: from the kernel, asked by nobody.
/// Written into `buf`; the messages are slices of it, in `out`.
pub fn changes(before: Config, after: Config, buf: *[TOLD_BYTES]u8, out: *[TOLD_MAX]Told) []Told {
    var t: Telling = .{ .w = .{ .buf = buf }, .out = out };
    // A part a function, none inlined: each has its own frame, one at a
    // time.
    linkChanges(&t, &before, &after);
    addrChanges(&t, &before, &after);
    routeChanges(&t, &before, &after);
    return out[0..t.n];
}

/// The messages `changes` has written so far.
const Telling = struct {
    w: Writer,
    out: *[TOLD_MAX]Told,
    n: usize = 0,

    fn add(t: *Telling, group: u32, ok: bool) void {
        if (!ok or t.n == TOLD_MAX) return;
        t.out[t.n] = .{ .group = group, .bytes = t.w.buf[t.w.start..t.w.len] };
        t.n += 1;
    }
};

/// The card's link.
noinline fn linkChanges(t: *Telling, before: *const Config, after: *const Config) void {
    var old_links: [2]Link = undefined;
    var new_links: [2]Link = undefined;
    const lb = old_links[0..stackLinks(before, &old_links)];
    const la = new_links[0..stackLinks(after, &new_links)];
    if (la.len == 2) {
        const was: u32 = if (lb.len == 2) lb[1].flags else 0;
        if (lb.len != 2 or was != la[1].flags) t.add(RTMGRP_LINK, writeLinkChanged(&t.w, la[1], was ^ la[1].flags, 0, 0, 0));
    }
}

/// The addresses: those gone, then those come.
noinline fn addrChanges(t: *Telling, before: *const Config, after: *const Config) void {
    var old_addrs: [MAX_ADDRS]Addr = undefined;
    var new_addrs: [MAX_ADDRS]Addr = undefined;
    const ab = addrs(before.*, &old_addrs);
    const aa = addrs(after.*, &new_addrs);
    for (ab) |a| {
        const stays = for (aa) |x| {
            if (sameAddr(a, x)) break true;
        } else false;
        if (!stays) t.add(RTMGRP_IPV4_IFADDR, writeAddrAs(&t.w, RTM_DELADDR, a, 0, 0, 0));
    }
    for (aa) |a| {
        const was = for (ab) |x| {
            if (sameAddr(a, x)) break true;
        } else false;
        if (!was) t.add(RTMGRP_IPV4_IFADDR, writeAddrAs(&t.w, RTM_NEWADDR, a, 0, 0, 0));
    }
}

/// The routes: those gone, then those come.
noinline fn routeChanges(t: *Telling, before: *const Config, after: *const Config) void {
    var old_routes: [MAX_ROUTES]Route = undefined;
    var new_routes: [MAX_ROUTES]Route = undefined;
    const rb = routes(before.*, &old_routes);
    const ra = routes(after.*, &new_routes);
    for (rb) |r| {
        const stays = for (ra) |x| {
            if (sameRoute(r, x)) break true;
        } else false;
        if (!stays) t.add(RTMGRP_IPV4_ROUTE, writeRouteAs(&t.w, RTM_DELROUTE, r, 0, 0, 0));
    }
    for (ra) |r| {
        const was = for (rb) |x| {
            if (sameRoute(r, x)) break true;
        } else false;
        if (!was) t.add(RTMGRP_IPV4_ROUTE, writeRouteAs(&t.w, RTM_NEWROUTE, r, 0, 0, 0));
    }
}

/// What `dumpStep` did with one message.
pub const Step = enum {
    /// Written.
    written,
    /// Not one this dump shows (a filter): go on with the next.
    skipped,
    /// No room left in `w`: the same again in a new datagram.
    no_room,
    /// There are no more.
    end,
};

/// Write the `i`th message of the dump `d` into `w` (`NLM_F_MULTI`). Not
/// inlined: its lists are large.
pub noinline fn dumpStep(d: Dump, cfg: Config, i: usize, w: *Writer, seq: u32, port: u32) Step {
    switch (d.kind) {
        .link => {
            var all: [MAX_LINKS]Link = undefined;
            const list = links(&cfg, &all);
            if (i >= list.len) return .end;
            return if (writeLink(w, list[i], NLM_F_MULTI, seq, port)) .written else .no_room;
        },
        .addr => {
            // (No IPv6 here: a dump of its addresses is empty.)
            if (d.family == AF_INET6) return .end;
            var all: [MAX_ADDRS]Addr = undefined;
            const list = addrs(cfg, &all);
            if (i >= list.len) return .end;
            if (d.index != 0 and list[i].index != d.index) return .skipped;
            return if (writeAddr(w, list[i], NLM_F_MULTI, seq, port)) .written else .no_room;
        },
        .route => {
            if (d.family == AF_INET6) return .end;
            var all: [MAX_ROUTES]Route = undefined;
            const list = routes(cfg, &all);
            if (i >= list.len) return .end;
            if (d.table != 0 and list[i].table != d.table) return .skipped;
            return if (writeRoute(w, list[i], NLM_F_MULTI, seq, port)) .written else .no_room;
        },
    }
}

/// The one link `get` names; null if there is none (`ENODEV`). Its name
/// is `cfg`'s.
pub fn findLink(cfg: *const Config, index: u32, name: []const u8) ?Link {
    var all: [MAX_LINKS]Link = undefined;
    for (links(cfg, &all)) |l| {
        if (index != 0 and l.index != index) continue;
        if (name.len != 0 and !std.mem.eql(u8, name, l.name)) continue;
        return l;
    }
    return null;
}

// The same through `ioctl` (`struct ifreq`), as the C libraries'
// `if_nametoindex` and `if_indextoname` ask, and .NET with them.

pub const SIOCGIFNAME = 0x8910;
pub const SIOCGIFFLAGS = 0x8913;
pub const SIOCGIFADDR = 0x8915;
pub const SIOCGIFBRDADDR = 0x8919;
pub const SIOCGIFNETMASK = 0x891B;
pub const SIOCGIFMTU = 0x8921;
pub const SIOCGIFHWADDR = 0x8927;
pub const SIOCGIFINDEX = 0x8933;
pub const SIOCGIFTXQLEN = 0x8942;

/// `sizeof(struct ifreq)`: a name of 16 bytes and a union of 24.
pub const IFREQ = 40;

/// Setting an interface's flags (`dev_change_flags`): only `IFF_UP` is
/// looked at.
pub const SIOCSIFFLAGS = 0x8914;

/// What bringing an interface up or down comes to.
pub const SetUp = union(enum) {
    /// Nothing to do: it is as asked already.
    done,
    /// An interface beside the stack's, to be brought up or down.
    other: struct { index: u32, up: bool },
    /// An `E` number: `ENODEV` for none, `EOPNOTSUPP` for the loopback or
    /// the card taken down (the stack keeps them up).
    err: u16,
};

/// The interface numbered `index` (0: the one named `name`) up or down.
pub fn setUp(cfg: *const Config, index: u32, name: []const u8, up: bool) SetUp {
    const l = findLink(cfg, index, name) orelse return .{ .err = E.NODEV };
    if (l.index == LOOPBACK_INDEX or l.index == CARD_INDEX) return if (up) .done else .{ .err = E.OPNOTSUPP };
    return .{ .other = .{ .index = l.index, .up = up } };
}

/// `SIOCSIFFLAGS` in `r` (a `struct ifreq`: the name, then the flags).
pub fn setFlags(r: *const [IFREQ]u8, cfg: *const Config) SetUp {
    const cut = std.mem.indexOfScalar(u8, r[0..16], 0) orelse 16;
    if (cut == 0) return .{ .err = E.NODEV };
    const flags = std.mem.readInt(u16, r[16..18], .little);
    return setUp(cfg, 0, r[0..cut], flags & IFF_UP != 0);
}

/// Whether `request` is one of the questions `ifreq` answers.
pub fn isIfreq(request: u64) bool {
    return switch (request) {
        SIOCGIFNAME, SIOCGIFFLAGS, SIOCGIFADDR, SIOCGIFBRDADDR, SIOCGIFNETMASK, SIOCGIFMTU, SIOCGIFHWADDR, SIOCGIFINDEX, SIOCGIFTXQLEN => true,
        else => false,
    };
}

/// Answer `request` in `r` (the program's `struct ifreq`), as Linux's
/// `dev_ifsioc_locked` does: the interface named in it (by number for
/// `SIOCGIFNAME`). 0, or an `E` number: `ENODEV` for none,
/// `EADDRNOTAVAIL` for an address it does not have.
pub fn ifreq(request: u64, r: *[IFREQ]u8, cfg: *const Config) u16 {
    var all: [MAX_LINKS]Link = undefined;
    const list = links(cfg, &all);
    const l: Link = blk: {
        if (request == SIOCGIFNAME) {
            const index = std.mem.readInt(u32, r[16..20], .little);
            for (list) |one| if (one.index == index) break :blk one;
            return E.NODEV;
        }
        const cut = std.mem.indexOfScalar(u8, r[0..16], 0) orelse 16;
        for (list) |one| if (std.mem.eql(u8, one.name, r[0..cut])) break :blk one;
        return E.NODEV;
    };
    const u = r[16..];
    switch (request) {
        SIOCGIFNAME => {
            @memset(r[0..16], 0);
            @memcpy(r[0..l.name.len], l.name);
        },
        SIOCGIFINDEX => std.mem.writeInt(u32, u[0..4], l.index, .little),
        SIOCGIFTXQLEN => std.mem.writeInt(i32, u[0..4], 1000, .little), // as Linux's loopback: a thousand
        SIOCGIFFLAGS => std.mem.writeInt(u16, u[0..2], @truncate(l.flags), .little),
        SIOCGIFMTU => std.mem.writeInt(u32, u[0..4], l.mtu, .little),
        SIOCGIFHWADDR => {
            @memset(u[0..16], 0);
            std.mem.writeInt(u16, u[0..2], l.type, .little);
            @memcpy(u[2..8], &l.mac);
        },
        SIOCGIFADDR, SIOCGIFNETMASK, SIOCGIFBRDADDR => {
            var addrs_: [MAX_ADDRS]Addr = undefined;
            const a = for (addrs(cfg.*, &addrs_)) |one| {
                if (one.index == l.index) break one;
            } else return E.ADDRNOTAVAIL;
            const v: u32 = switch (request) {
                SIOCGIFADDR => a.address,
                SIOCGIFNETMASK => mask(a.prefix),
                else => a.broadcast orelse return E.ADDRNOTAVAIL,
            };
            @memset(u[0..16], 0);
            std.mem.writeInt(u16, u[0..2], AF_INET, .little);
            std.mem.writeInt(u32, u[4..8], v, .big);
        },
        else => return E.INVAL,
    }
    return 0;
}
