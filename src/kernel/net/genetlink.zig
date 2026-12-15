//! Generic netlink (`NETLINK_GENERIC`): one netlink protocol shared by
//! families that are found by name (`nl80211` for Wi-Fi), each with its
//! commands and its multicast groups. A message's type is the family's
//! number, its body a `struct genlmsghdr` (a command, a version, two
//! reserved bytes) and attributes. The controller (`nlctrl`, family
//! 0x10) tells a family's number, version, commands and groups by its
//! name or number (`CTRL_CMD_GETFAMILY`), or of all of them (a dump), as
//! libnl's `genl_ctrl_resolve` and `wpa_supplicant` ask.
//!
//! No kernel dependencies: what is here is the layout (Linux's
//! `linux/genetlink.h` and `net/netlink/genetlink.c`), the checks a
//! request goes through before its family sees it (`route`), the
//! attributes' policies (`validate`, as Linux's `nla_parse_deprecated`
//! checks them), the answers' writer with nested attributes, and the
//! acknowledgement with extended ack (`writeAck`, as `netlink_ack`).
//! Host-tested in `tests/host/genetlink_test.zig`.
//!
//! Every byte of a request is untrusted: lengths are checked before
//! anything is read.

const std = @import("std");

pub const NETLINK_GENERIC = 16;

/// The controller's family and its one group (`notify`).
pub const GENL_ID_CTRL: u16 = 0x10;
/// The first number a family of its own gets (`GENL_START_ALLOC`).
pub const GENL_START_ALLOC: u16 = 19;
/// `struct genlmsghdr`.
pub const GENL_HDRLEN = 4;
/// A family's name, its NUL included, is at most this long.
pub const GENL_NAMSIZ = 16;

pub const CTRL_CMD_NEWFAMILY = 1;
pub const CTRL_CMD_GETFAMILY = 3;
pub const CTRL_CMD_GETPOLICY = 10;
pub const CTRL_ATTR_FAMILY_ID = 1;
pub const CTRL_ATTR_FAMILY_NAME = 2;
pub const CTRL_ATTR_VERSION = 3;
pub const CTRL_ATTR_HDRSIZE = 4;
pub const CTRL_ATTR_MAXATTR = 5;
pub const CTRL_ATTR_OPS = 6;
pub const CTRL_ATTR_MCAST_GROUPS = 7;
pub const CTRL_ATTR_OP_ID = 1;
pub const CTRL_ATTR_OP_FLAGS = 2;
pub const CTRL_ATTR_MCAST_GRP_NAME = 1;
pub const CTRL_ATTR_MCAST_GRP_ID = 2;

/// An operation's flags as the controller tells them.
pub const GENL_ADMIN_PERM: u32 = 0x01;
pub const GENL_CMD_CAP_DO: u32 = 0x02;
pub const GENL_CMD_CAP_DUMP: u32 = 0x04;
pub const GENL_CMD_CAP_HASPOL: u32 = 0x08;
pub const GENL_UNS_ADMIN_PERM: u32 = 0x10;

pub const NLMSG_HDRLEN = 16;
pub const NLMSG_ERROR = 2;
pub const NLMSG_DONE = 3;
/// The first type of a message that is not a control message.
pub const NLMSG_MIN_TYPE = 0x10;
pub const NLM_F_REQUEST: u16 = 0x1;
pub const NLM_F_MULTI: u16 = 0x2;
pub const NLM_F_ACK: u16 = 0x4;
pub const NLM_F_DUMP: u16 = 0x300;
/// In an acknowledgement: the request is not repeated, and TLVs follow.
pub const NLM_F_CAPPED: u16 = 0x100;
pub const NLM_F_ACK_TLVS: u16 = 0x200;

/// A message's header (`struct nlmsghdr`).
pub const Header = struct {
    len: u32,
    type: u16,
    flags: u16,
    seq: u32,
    pid: u32,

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
    /// The bytes after its header.
    body: []const u8,
    /// The whole message (what an error repeats).
    whole: []const u8,
};

/// The messages of a datagram, in order, none read past the bytes there
/// are; one whose length is shorter than a header or longer than what is
/// left ends them (`NLMSG_OK`). (Route netlink's framing, the same; a
/// copy so that this file stands alone in the host tests.)
pub const Messages = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(m: *Messages) ?Message {
        const left = m.bytes.len - m.at;
        if (left < NLMSG_HDRLEN) return null;
        const h = Header.read(m.bytes[m.at..][0..NLMSG_HDRLEN]);
        if (h.len < NLMSG_HDRLEN or h.len > left) return null;
        const whole = m.bytes[m.at..][0..h.len];
        m.at += @min(alignAttr(h.len), left);
        return .{ .header = h, .body = whole[NLMSG_HDRLEN..], .whole = whole };
    }
};

/// One attribute: its type (without the nested and byte-order bits) and
/// its data.
pub const Attr = struct { type: u16, data: []const u8 };

/// Attributes in turn; one whose length is shorter than its header or
/// longer than what is left ends them (`bad` set), and fewer bytes than
/// a header at the end are passed over, as Linux's lenient parse does.
pub const Attrs = struct {
    bytes: []const u8,
    at: usize = 0,
    bad: bool = false,

    pub fn next(a: *Attrs) ?Attr {
        const left = a.bytes.len - a.at;
        if (left < 4) return null;
        const len = std.mem.readInt(u16, a.bytes[a.at..][0..2], .little);
        const kind = std.mem.readInt(u16, a.bytes[a.at..][2..4], .little) & 0x3FFF;
        if (len < 4 or len > left) {
            a.bad = true;
            return null;
        }
        const data = a.bytes[a.at + 4 ..][0 .. len - 4];
        a.at += @min(alignAttr(len), left);
        return .{ .type = kind, .data = data };
    }
};

/// The extended acknowledgement's attributes (`enum nlmsgerr_attrs`).
pub const NLMSGERR_ATTR_MSG = 1;
pub const NLMSGERR_ATTR_OFFS = 2;
pub const NLMSGERR_ATTR_MISS_TYPE = 5;
pub const NLMSGERR_ATTR_MISS_NEST = 6;

/// Error numbers, Linux's (an answer carries them negated).
pub const E = struct {
    pub const PERM = 1;
    pub const NOENT = 2;
    pub const E2BIG = 7;
    pub const NOMEM = 12;
    pub const BUSY = 16;
    pub const EXIST = 17;
    pub const NODEV = 19;
    pub const NFILE = 23;
    pub const INVAL = 22;
    pub const NOSPC = 28;
    pub const RANGE = 34;
    pub const NOLINK = 67;
    pub const MSGSIZE = 90;
    pub const OPNOTSUPP = 95;
    pub const NETDOWN = 100;
    pub const NOBUFS = 105;
    pub const NOTCONN = 107;
    pub const ALREADY = 114;
};

/// The size of a dump's datagram (`NLMSG_GOODSIZE` with 4 KiB pages, as
/// route netlink's).
pub const GOODSIZE = 3776;
/// The size of a reply to a single request (`NLMSG_DEFAULT_SIZE` with 4
/// KiB pages, rounded up as `nlmsg_new(4096)` is).
pub const REPLYSIZE = 4096 + 256;

/// One command of a family: whether it answers a single request (`do`) or
/// a dump, and who may send it.
pub const Op = struct {
    cmd: u8,
    do: bool = true,
    dump: bool = false,
    /// `GENL_ADMIN_PERM` or `GENL_UNS_ADMIN_PERM`: `CAP_NET_ADMIN` only.
    flags: u32 = 0,
    /// Its attributes have a policy (`GENL_CMD_CAP_HASPOL`).
    policy: bool = true,
};

/// A family as the controller tells it.
pub const Family = struct {
    name: []const u8,
    id: u16,
    version: u32,
    hdrsize: u32 = 0,
    maxattr: u32,
    ops: []const Op,
    /// Its multicast groups' names; their numbers run from `first_group`.
    groups: []const []const u8 = &.{},
    first_group: u32 = 0,

    pub fn op(f: *const Family, cmd: u8) ?Op {
        for (f.ops) |o| if (o.cmd == cmd) return o;
        return null;
    }

    /// The number of the group named `name`.
    pub fn group(f: *const Family, name: []const u8) ?u32 {
        for (f.groups, 0..) |g, i| if (std.mem.eql(u8, g, name)) return f.first_group + @as(u32, @intCast(i));
        return null;
    }
};

/// The controller itself (`nlctrl`): version 2, its attributes told by
/// the policy of each command (its family's maximum is 0, as Linux's
/// split operations leave it), one group, `notify`.
pub const control: Family = .{
    .name = "nlctrl",
    .id = GENL_ID_CTRL,
    .version = 2,
    .maxattr = 0,
    .ops = &.{.{ .cmd = CTRL_CMD_GETFAMILY, .do = true, .dump = true }},
    .groups = &.{"notify"},
    .first_group = GENL_ID_CTRL,
};

// Requests.

/// A request to a family, after the checks every family's requests go
/// through.
pub const Request = struct {
    message: Message,
    family: *const Family,
    cmd: u8,
    version: u8,
    /// `NLM_F_DUMP` was set: a dump is asked for.
    dump: bool,
    /// The attributes, after the generic header and the family's own.
    attrs: []const u8,

    pub fn seq(r: *const Request) u32 {
        return r.message.header.seq;
    }

    /// Where `data` (a slice of this request's bytes) starts in the
    /// message, as the extended ack tells it (`NLMSGERR_ATTR_OFFS`: from
    /// the header's start, its attribute header included).
    pub fn offsetOf(r: *const Request, data: []const u8) u32 {
        return @intCast(@intFromPtr(data.ptr) - @intFromPtr(r.message.whole.ptr) - 4);
    }

    /// The last attribute of `kind` (`nla_parse` keeps the last).
    pub fn get(r: *const Request, kind: u16) ?[]const u8 {
        return find(r.attrs, kind);
    }
};

/// The last attribute of type `kind` among `attrs`.
pub fn find(attrs: []const u8, kind: u16) ?[]const u8 {
    var it: Attrs = .{ .bytes = attrs };
    var found: ?[]const u8 = null;
    while (it.next()) |a| {
        if (a.type == kind) found = a.data;
    }
    return found;
}

/// What becomes of one message of a batch.
pub const Routed = union(enum) {
    /// Not a request, or a control message: acknowledged if asked.
    skip,
    /// Refused before its family saw it.
    fail: u16,
    request: Request,
};

/// Who sent a batch: whether they may do what needs `CAP_NET_ADMIN`
/// (the socket's opener and the sender both, as `netlink_ns_capable`).
pub const Who = struct { admin: bool };

/// The checks of `genl_rcv_msg` and `genl_family_rcv_msg`: the family
/// (`ENOENT`), the header's length (`EINVAL`), the command for what is
/// asked, a single answer or a dump (`EOPNOTSUPP`), and the right to it
/// (`EPERM`).
pub fn route(m: Message, families: []const *const Family, who: Who) Routed {
    const h = m.header;
    if (h.flags & NLM_F_REQUEST == 0) return .skip;
    if (h.type < NLMSG_MIN_TYPE) return .skip;
    const family = for (families) |f| {
        if (f.id == h.type) break f;
    } else return .{ .fail = E.NOENT };
    const hdrlen = GENL_HDRLEN + family.hdrsize;
    if (m.body.len < hdrlen) return .{ .fail = E.INVAL };
    const cmd = m.body[0];
    const dump = h.flags & NLM_F_DUMP == NLM_F_DUMP;
    const op = family.op(cmd) orelse return .{ .fail = E.OPNOTSUPP };
    if (dump and !op.dump) return .{ .fail = E.OPNOTSUPP };
    if (!dump and !op.do) return .{ .fail = E.OPNOTSUPP };
    if (op.flags & (GENL_ADMIN_PERM | GENL_UNS_ADMIN_PERM) != 0 and !who.admin) return .{ .fail = E.PERM };
    const start = alignAttr(hdrlen);
    return .{ .request = .{
        .message = m,
        .family = family,
        .cmd = cmd,
        .version = m.body[1],
        .dump = dump,
        .attrs = if (m.body.len > start) m.body[start..] else &.{},
    } };
}

fn alignAttr(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

// Policies.

/// What an attribute must be (`struct nla_policy`, the kinds used here).
pub const Kind = enum {
    u8,
    u16,
    u32,
    u64,
    flag,
    /// A string with its NUL within `len` + 1 bytes.
    nul_string,
    /// Bytes, at most `len` (0: any) and at least `min_len`
    /// (`NLA_POLICY_EXACT_LEN_WARN` is both).
    binary,
    /// Attributes inside.
    nested,
};

pub const Rule = struct {
    type: u16,
    kind: Kind,
    len: u16 = 0,
    min_len: u16 = 0,
    /// The range an integer must be in (`NLA_POLICY_MAX`, `_RANGE`).
    min: u64 = 0,
    max: ?u64 = null,
    /// The bytes are 802.11 elements, each whole (`validate_ie_attr`).
    elements: bool = false,
};

/// What an extended acknowledgement tells besides the error.
pub const ExtAck = struct {
    msg: ?[]const u8 = null,
    /// The attribute at fault: its offset in the request.
    offset: ?u32 = null,
    /// A missing attribute's type, and the offset of the nest it is
    /// missing from (none: from the message itself).
    miss_type: ?u32 = null,
    miss_nest: ?u32 = null,
};

/// Check `attrs` against `rules` as `nla_parse_deprecated` does: an
/// attribute with no rule passes, as do bytes after the last whole
/// one; an integer shorter than its type, a flag with data, a string or
/// bytes past their limit are `ERANGE`, a string without its NUL
/// `EINVAL`; an integer out of its range `ERANGE`, bytes shorter than
/// their least `EINVAL`, malformed elements `EINVAL`, each with Linux's
/// message and the attribute's offset in `ext`. 0 if they pass.
pub fn validate(r: Request, attrs: []const u8, rules: []const Rule, ext: *ExtAck) u16 {
    var it: Attrs = .{ .bytes = attrs };
    while (it.next()) |a| {
        const rule = for (rules) |x| {
            if (x.type == a.type) break x;
        } else continue;
        const f = check(a.data, rule);
        if (f.errno != 0) {
            ext.msg = f.msg;
            ext.offset = r.offsetOf(a.data);
            return f.errno;
        }
    }
    // (Bytes left over that make no attribute are passed over, as the
    // lenient parse does.)
    return 0;
}

const Fault = struct { errno: u16 = 0, msg: []const u8 = "Attribute failed policy validation" };

fn check(d: []const u8, rule: Rule) Fault {
    switch (rule.kind) {
        .u8, .u16, .u32, .u64 => {
            const size: usize = switch (rule.kind) {
                .u8 => 1,
                .u16 => 2,
                .u32 => 4,
                else => 8,
            };
            // (Shorter is refused; longer passes in the lenient parse, the
            // value read from its first bytes.)
            if (d.len < size) return .{ .errno = E.RANGE };
            const v = readInt(d[0..size]);
            if (v < rule.min or v > (rule.max orelse v)) return .{ .errno = E.RANGE, .msg = "integer out of range" };
        },
        .flag => if (d.len != 0) return .{ .errno = E.RANGE },
        .nul_string => {
            const limit = if (rule.len != 0) @min(d.len, rule.len + 1) else d.len;
            if (limit == 0 or std.mem.indexOfScalar(u8, d[0..limit], 0) == null) return .{ .errno = E.INVAL };
            var n = d.len;
            if (d[n - 1] == 0) n -= 1;
            if (rule.len != 0 and n > rule.len) return .{ .errno = E.RANGE };
        },
        .binary => {
            if (rule.len != 0 and d.len > rule.len) return .{ .errno = E.RANGE };
            if (d.len < rule.min_len) return .{ .errno = E.INVAL, .msg = "binary attribute size out of range" };
            if (rule.elements and !wholeElements(d)) return .{ .errno = E.INVAL, .msg = "malformed information elements" };
        },
        .nested => if (d.len != 0 and d.len < 4) return .{ .errno = E.RANGE },
    }
    return .{};
}

/// Whether `d` is 802.11 elements (an ID, a length, the data) to its last
/// byte (`for_each_element_completed`).
pub fn wholeElements(d: []const u8) bool {
    var at: usize = 0;
    while (d.len -| at >= 2) at += 2 + @as(usize, d[at + 1]);
    return at == d.len;
}

fn readInt(b: []const u8) u64 {
    var v: u64 = 0;
    for (b, 0..) |x, i| v |= @as(u64, x) << @intCast(8 * i);
    return v;
}

pub fn u8Of(d: []const u8) u8 {
    return d[0];
}
pub fn u16Of(d: []const u8) u16 {
    return std.mem.readInt(u16, d[0..2], .little);
}
pub fn u32Of(d: []const u8) u32 {
    return std.mem.readInt(u32, d[0..4], .little);
}
pub fn u64Of(d: []const u8) u64 {
    return std.mem.readInt(u64, d[0..8], .little);
}

// Writing answers.

/// Messages with nested attributes written into a buffer; `full` once
/// something did not fit (then the message being written is dropped by
/// `end`).
pub const Writer = struct {
    buf: []u8,
    len: usize = 0,
    start: usize = 0,
    full: bool = false,

    fn room(w: *Writer, n: usize) bool {
        if (w.full or w.buf.len - w.len < n) {
            w.full = true;
            return false;
        }
        return true;
    }

    /// A message of type `kind` and its generic header.
    pub fn begin(w: *Writer, kind: u16, flags: u16, seq: u32, port: u32, cmd: u8, version: u8) void {
        w.start = w.len;
        w.full = false;
        if (!w.room(NLMSG_HDRLEN + GENL_HDRLEN)) return;
        const b = w.buf[w.len..];
        std.mem.writeInt(u32, b[0..4], 0, .little);
        std.mem.writeInt(u16, b[4..6], kind, .little);
        std.mem.writeInt(u16, b[6..8], flags, .little);
        std.mem.writeInt(u32, b[8..12], seq, .little);
        std.mem.writeInt(u32, b[12..16], port, .little);
        b[16] = cmd;
        b[17] = version;
        b[18] = 0;
        b[19] = 0;
        w.len += NLMSG_HDRLEN + GENL_HDRLEN;
    }

    /// The message begun last is whole: its length written. False (and
    /// nothing of it kept) if it did not fit.
    pub fn end(w: *Writer) bool {
        if (w.full) {
            w.len = w.start;
            return false;
        }
        std.mem.writeInt(u32, w.buf[w.start..][0..4], @intCast(w.len - w.start), .little);
        return true;
    }

    /// Forget the message begun last.
    pub fn cancel(w: *Writer) void {
        w.len = w.start;
        w.full = false;
    }

    pub fn attr(w: *Writer, kind: u16, data: []const u8) void {
        if (!w.room(4 + alignAttr(data.len))) return;
        const b = w.buf[w.len..];
        std.mem.writeInt(u16, b[0..2], @intCast(4 + data.len), .little);
        std.mem.writeInt(u16, b[2..4], kind, .little);
        @memcpy(b[4..][0..data.len], data);
        @memset(b[4 + data.len .. 4 + alignAttr(data.len)], 0);
        w.len += 4 + alignAttr(data.len);
    }

    pub fn flag(w: *Writer, kind: u16) void {
        w.attr(kind, &.{});
    }
    pub fn int8(w: *Writer, kind: u16, v: u8) void {
        w.attr(kind, &.{v});
    }
    pub fn int16(w: *Writer, kind: u16, v: u16) void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, v, .little);
        w.attr(kind, &b);
    }
    pub fn int32(w: *Writer, kind: u16, v: u32) void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        w.attr(kind, &b);
    }
    /// A 64-bit value; x86-64 reads it unaligned, so no padding
    /// attribute goes before it (`nla_put_u64_64bit`).
    pub fn int64(w: *Writer, kind: u16, v: u64) void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        w.attr(kind, &b);
    }
    /// A string with its NUL (`nla_put_string`).
    pub fn string(w: *Writer, kind: u16, s: []const u8) void {
        if (!w.room(4 + alignAttr(s.len + 1))) return;
        const b = w.buf[w.len..];
        std.mem.writeInt(u16, b[0..2], @intCast(4 + s.len + 1), .little);
        std.mem.writeInt(u16, b[2..4], kind, .little);
        @memcpy(b[4..][0..s.len], s);
        @memset(b[4 + s.len .. 4 + alignAttr(s.len + 1)], 0);
        w.len += 4 + alignAttr(s.len + 1);
    }

    /// A nest begun (`nla_nest_start_noflag`): its place, for `close`.
    pub fn open(w: *Writer, kind: u16) usize {
        const at = w.len;
        w.attr(kind, &.{});
        return at;
    }
    /// The nest begun at `at` holds what was written since.
    pub fn close(w: *Writer, at: usize) void {
        if (w.full) return;
        std.mem.writeInt(u16, w.buf[at..][0..2], @intCast(w.len - at), .little);
    }
};

/// The answers of a batch, as the datagrams they go in: messages packed
/// into datagrams of `size` bytes, a new one begun when the next does
/// not fit.
pub const Out = struct {
    allocator: std.mem.Allocator,
    parts: std.ArrayList([]u8) = .empty,
    cur: ?[]u8 = null,
    w: Writer = .{ .buf = &.{} },
    size: usize = GOODSIZE,
    failed: bool = false,

    pub fn deinit(o: *Out) void {
        for (o.parts.items) |p| o.allocator.free(p);
        o.parts.deinit(o.allocator);
        if (o.cur) |c| o.allocator.free(c);
        o.* = undefined;
    }

    /// The datagram being filled is done (kept at its length).
    pub fn flush(o: *Out) void {
        const buf = o.cur orelse return;
        o.cur = null;
        defer o.allocator.free(buf);
        if (o.w.len == 0) return;
        const exact = o.allocator.dupe(u8, buf[0..o.w.len]) catch {
            o.failed = true;
            return;
        };
        o.parts.append(o.allocator, exact) catch {
            o.allocator.free(exact);
            o.failed = true;
        };
    }

    fn fresh(o: *Out, size: usize) bool {
        o.flush();
        const buf = o.allocator.alloc(u8, size) catch {
            o.failed = true;
            return false;
        };
        o.cur = buf;
        o.w = .{ .buf = buf };
        return true;
    }

    /// Write one message with `write(ctx, writer)` (which begins and ends
    /// it, and says whether it fit): in the datagram being filled, else
    /// in a new one. False if it fits in no datagram (or without memory).
    pub fn put(o: *Out, ctx: anytype, comptime write: fn (@TypeOf(ctx), *Writer) bool) bool {
        if (o.cur != null) {
            if (write(ctx, &o.w)) return true;
        }
        if (!o.fresh(o.size)) return false;
        if (write(ctx, &o.w)) return true;
        return false;
    }

    /// A message on its own datagram of `size` bytes at the most (a reply
    /// to a single request, `genlmsg_reply`).
    pub fn putAlone(o: *Out, size: usize, ctx: anytype, comptime write: fn (@TypeOf(ctx), *Writer) bool) bool {
        if (!o.fresh(size)) return false;
        const ok = write(ctx, &o.w);
        o.flush();
        return ok;
    }

    /// The acknowledgement of `m`, alone in its datagram.
    pub fn ack(o: *Out, m: Message, errno: u16, port: u32, opts: AckOptions, ext: ExtAck) void {
        o.flush();
        const buf = o.allocator.alloc(u8, ackSize(m, errno, opts, ext)) catch {
            o.failed = true;
            return;
        };
        const n = writeAck(buf, m, errno, port, opts, ext);
        o.parts.append(o.allocator, buf[0..n]) catch {
            o.allocator.free(buf);
            o.failed = true;
        };
    }

    /// The end of a dump (`NLMSG_DONE`, with the dump's error), in the
    /// datagram being filled if there is room.
    pub fn done(o: *Out, m: Message, errno: u16, port: u32, opts: AckOptions, ext: ExtAck) void {
        const Ctx = struct { m: Message, errno: u16, port: u32, opts: AckOptions, ext: ExtAck };
        const write = struct {
            fn f(c: Ctx, w: *Writer) bool {
                return writeDone(w, c.m, c.errno, c.port, c.opts, c.ext);
            }
        }.f;
        _ = o.put(Ctx{ .m = m, .errno = errno, .port = port, .opts = opts, .ext = ext }, write);
        o.flush();
    }
};

/// The socket's options an acknowledgement follows.
pub const AckOptions = struct {
    /// `NETLINK_CAP_ACK`: an error does not repeat the request.
    cap: bool = false,
    /// `NETLINK_EXT_ACK`: TLVs tell more.
    ext: bool = false,
};

fn tlvSize(errno: u16, opts: AckOptions, ext: ExtAck) usize {
    if (!opts.ext) return 0;
    var n: usize = 0;
    if (ext.msg) |s| n += 4 + alignAttr(s.len + 1);
    if (errno != 0) {
        if (ext.offset != null) n += 8;
        if (ext.miss_type != null) n += 8;
        if (ext.miss_nest != null) n += 8;
    }
    return n;
}

/// The bytes `writeAck` needs.
pub fn ackSize(m: Message, errno: u16, opts: AckOptions, ext: ExtAck) usize {
    const repeat = errno != 0 and !opts.cap;
    return NLMSG_HDRLEN + 4 + alignAttr(if (repeat) m.whole.len else NLMSG_HDRLEN) + tlvSize(errno, opts, ext);
}

fn writeTlvs(w: *Writer, errno: u16, opts: AckOptions, ext: ExtAck) void {
    if (!opts.ext) return;
    if (ext.msg) |s| w.string(NLMSGERR_ATTR_MSG, s);
    if (errno == 0) return;
    if (ext.offset) |x| w.int32(NLMSGERR_ATTR_OFFS, x);
    if (ext.miss_type) |x| w.int32(NLMSGERR_ATTR_MISS_TYPE, x);
    if (ext.miss_nest) |x| w.int32(NLMSGERR_ATTR_MISS_NEST, x);
}

/// The answer to `m` with error `errno` (0: an acknowledgement), as
/// Linux's `netlink_ack`: an `NLMSG_ERROR` with the error negated and the
/// request after it, whole for an error unless capped, its header only
/// otherwise (and then `NLM_F_CAPPED`); with `NETLINK_EXT_ACK` the
/// message, the offending attribute's offset and a missing attribute
/// follow as TLVs (`NLM_F_ACK_TLVS`). The bytes written.
pub fn writeAck(buf: []u8, m: Message, errno: u16, port: u32, opts: AckOptions, ext: ExtAck) usize {
    const repeat = errno != 0 and !opts.cap;
    var flags: u16 = if (repeat) 0 else NLM_F_CAPPED;
    if (tlvSize(errno, opts, ext) != 0) flags |= NLM_F_ACK_TLVS;
    var w: Writer = .{ .buf = buf };
    // (Not a generic message: the header, then `struct nlmsgerr`.)
    if (buf.len < ackSize(m, errno, opts, ext)) return 0;
    std.mem.writeInt(u16, buf[4..6], NLMSG_ERROR, .little);
    std.mem.writeInt(u16, buf[6..8], flags, .little);
    std.mem.writeInt(u32, buf[8..12], m.header.seq, .little);
    std.mem.writeInt(u32, buf[12..16], port, .little);
    std.mem.writeInt(i32, buf[16..20], -@as(i32, errno), .little);
    const echoed = if (repeat) m.whole else m.whole[0..NLMSG_HDRLEN];
    @memcpy(buf[20..][0..echoed.len], echoed);
    @memset(buf[20 + echoed.len .. 20 + alignAttr(echoed.len)], 0);
    w.len = 20 + alignAttr(echoed.len);
    writeTlvs(&w, errno, opts, ext);
    std.mem.writeInt(u32, buf[0..4], @intCast(w.len), .little);
    return w.len;
}

/// The end of a dump of `m`'s, `NLMSG_DONE` with the dump's error (0, or
/// what stopped it), and the extended ack's TLVs (`netlink_dump_done`).
pub fn writeDone(w: *Writer, m: Message, errno: u16, port: u32, opts: AckOptions, ext: ExtAck) bool {
    w.start = w.len;
    w.full = false;
    if (!w.room(NLMSG_HDRLEN + 4)) return false;
    var flags: u16 = NLM_F_MULTI;
    if (tlvSize(errno, opts, ext) != 0) flags |= NLM_F_ACK_TLVS;
    const b = w.buf[w.len..];
    std.mem.writeInt(u32, b[0..4], 0, .little);
    std.mem.writeInt(u16, b[4..6], NLMSG_DONE, .little);
    std.mem.writeInt(u16, b[6..8], flags, .little);
    std.mem.writeInt(u32, b[8..12], m.header.seq, .little);
    std.mem.writeInt(u32, b[12..16], port, .little);
    std.mem.writeInt(i32, b[16..20], -@as(i32, errno), .little);
    w.len += 20;
    writeTlvs(w, errno, opts, ext);
    return w.end();
}

// The controller.

/// A family as `ctrl_fill_info` tells it: its name, number, version,
/// header size and largest attribute; its commands (nested by their
/// index from 1, each its number and flags); its groups (nested from 1,
/// each its number and name).
pub fn writeFamily(w: *Writer, f: *const Family, flags: u16, seq: u32, port: u32) bool {
    w.begin(GENL_ID_CTRL, flags, seq, port, CTRL_CMD_NEWFAMILY, @intCast(control.version));
    w.string(CTRL_ATTR_FAMILY_NAME, f.name);
    w.int16(CTRL_ATTR_FAMILY_ID, f.id);
    w.int32(CTRL_ATTR_VERSION, f.version);
    w.int32(CTRL_ATTR_HDRSIZE, f.hdrsize);
    w.int32(CTRL_ATTR_MAXATTR, f.maxattr);
    if (f.ops.len != 0) {
        const ops = w.open(CTRL_ATTR_OPS);
        for (f.ops, 1..) |o, i| {
            const one = w.open(@intCast(i));
            var fl = o.flags;
            if (o.do) fl |= GENL_CMD_CAP_DO;
            if (o.dump) fl |= GENL_CMD_CAP_DUMP;
            if (o.policy) fl |= GENL_CMD_CAP_HASPOL;
            w.int32(CTRL_ATTR_OP_ID, o.cmd);
            w.int32(CTRL_ATTR_OP_FLAGS, fl);
            w.close(one);
        }
        w.close(ops);
    }
    if (f.groups.len != 0) {
        const groups = w.open(CTRL_ATTR_MCAST_GROUPS);
        for (f.groups, 0..) |g, i| {
            const one = w.open(@intCast(i + 1));
            w.int32(CTRL_ATTR_MCAST_GRP_ID, f.first_group + @as(u32, @intCast(i)));
            w.string(CTRL_ATTR_MCAST_GRP_NAME, g);
            w.close(one);
        }
        w.close(groups);
    }
    return w.end();
}

const ctrl_rules = [_]Rule{
    .{ .type = CTRL_ATTR_FAMILY_ID, .kind = .u16 },
    .{ .type = CTRL_ATTR_FAMILY_NAME, .kind = .nul_string, .len = GENL_NAMSIZ - 1 },
};

/// What became of a request: answered with a dump (and its end, so no
/// acknowledgement follows), or the error to acknowledge it with (0:
/// done; acknowledged only if asked) and what the extended ack tells.
pub const Result = struct {
    errno: u16 = 0,
    ext: ExtAck = .{},
    /// A dump was answered, its end written.
    dumped: bool = false,

    pub fn fail(errno: u16) Result {
        return .{ .errno = errno };
    }
    pub fn failMsg(errno: u16, msg: []const u8) Result {
        return .{ .errno = errno, .ext = .{ .msg = msg } };
    }
    /// `GENL_REQ_ATTR_CHECK`: the attribute `kind` is missing (`EINVAL`).
    pub fn missing(kind: u16) Result {
        return .{ .errno = E.INVAL, .ext = .{ .miss_type = kind } };
    }
    /// `NL_SET_ERR_MSG_ATTR`: `data` of `r` is at fault.
    pub fn bad(r: Request, errno: u16, data: []const u8, msg: ?[]const u8) Result {
        return .{ .errno = errno, .ext = .{ .msg = msg, .offset = r.offsetOf(data) } };
    }
};

/// Finish `r` with `res`: the acknowledgement (always for an error, for
/// success when `NLM_F_ACK` asks), unless a dump was answered.
pub fn finish(out: *Out, r: Message, res: Result, port: u32, opts: AckOptions) void {
    if (res.dumped) return;
    if (res.errno != 0 or r.header.flags & NLM_F_ACK != 0) out.ack(r, res.errno, port, opts, res.ext);
}

/// A request to the controller answered into `out`: a family by its
/// number or its name (the name counts if both are given; `ENOENT` for
/// none of that name or number, `EINVAL` for neither), or every family
/// (a dump).
pub fn controlRequest(r: Request, families: []const *const Family, port: u32, out: *Out, opts: AckOptions) Result {
    var ext: ExtAck = .{};
    const Ctx = struct { f: *const Family, flags: u16, seq: u32, port: u32 };
    const write = struct {
        fn f(c: Ctx, w: *Writer) bool {
            return writeFamily(w, c.f, c.flags, c.seq, c.port);
        }
    }.f;
    if (r.dump) {
        for (families) |f| {
            if (!out.put(Ctx{ .f = f, .flags = NLM_F_MULTI, .seq = r.seq(), .port = port }, write)) break;
        }
        out.done(r.message, 0, port, opts, .{});
        return .{ .dumped = true };
    }
    const e = validate(r, r.attrs, &ctrl_rules, &ext);
    if (e != 0) return .{ .errno = e, .ext = ext };
    var found: ?*const Family = null;
    var err: u16 = E.INVAL;
    if (r.get(CTRL_ATTR_FAMILY_ID)) |d| {
        const id = u16Of(d);
        found = for (families) |f| {
            if (f.id == id) break f;
        } else null;
        err = E.NOENT;
    }
    if (r.get(CTRL_ATTR_FAMILY_NAME)) |d| {
        const name = std.mem.sliceTo(d, 0);
        found = for (families) |f| {
            if (std.mem.eql(u8, f.name, name)) break f;
        } else null;
        err = E.NOENT;
    }
    const f = found orelse return .fail(err);
    if (!out.putAlone(REPLYSIZE, Ctx{ .f = f, .flags = 0, .seq = r.seq(), .port = port }, write)) return .fail(E.NOBUFS);
    return .{};
}
