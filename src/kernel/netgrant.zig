//! The network as a grant: what of the network a process may use.
//!
//! A grant is a short list of rules, each allowing an action (connecting
//! or sending to an address, or binding and listening on one) for a range
//! of addresses and ports. A process with no grant (`null`) may use all of
//! the network. A child gets its parent's grant, `execve` keeps it, and a
//! process can only narrow its own: never reach more than it could
//! (`docs/decisions.md`, "Security by design"). What is not allowed fails
//! with `EACCES`; nothing is killed.
//!
//! A socket is a capability, like any descriptor: one that is connected,
//! bound or listening goes on working when the grant is narrowed, and can
//! be handed to a process whose grant would not let it make one.
//!
//! What may still be done with a socket (where it may connect, send and
//! bind) is the grant of whoever does it, unless the socket carries a
//! grant of its own (`myos_socket_net`, `socket.narrowGrant`): then that
//! decides, whoever holds the socket. So a process can hand another one
//! (`SCM_RIGHTS`, `fork`, `execve`) a socket that may connect to one
//! address and nothing else, also when the receiver's own grant allows
//! nothing at all; and the receiver can narrow it further, never widen
//! it. A socket's grant is made from what its narrower could do with it
//! at that moment (the socket's grant, or else its own process's).
//!
//! Only the logic is here, with no kernel dependencies (tested on the
//! host, `tests/host/netgrant_test.zig`); `process.zig` keeps a process's
//! grant, and the socket calls ask it (`syscall.zig`).

const std = @import("std");

pub const MAX_RULES = 16;

/// Actions a rule allows (bits of `Rule.actions`).
pub const CONNECT: u32 = 1; // `connect`, and `sendto` with an address
pub const BIND: u32 = 2; // `bind` and `listen`
/// Setting the machine's addresses and routes (route netlink,
/// `netlink.zig`) within the rule's addresses; its ports are not looked
/// at. Only with Linux's own right for it as well (the effective user 0).
pub const CONFIGURE: u32 = 4;

/// One rule, as `myos_net` takes it: the actions, the addresses (those
/// whose first `prefix` bits are `addr`'s; 0: any), and the ports.
pub const Rule = extern struct {
    actions: u32,
    addr: [4]u8,
    prefix: u8,
    _pad: [3]u8 = .{ 0, 0, 0 },
    port_min: u16,
    port_max: u16,

    fn net(r: Rule) u32 {
        return std.mem.readInt(u32, &r.addr, .big) & mask(r.prefix);
    }
};

fn mask(prefix: u8) u32 {
    return if (prefix == 0) 0 else ~@as(u32, 0) << @intCast(32 - @as(u32, prefix));
}

/// What of the network a process may reach: its rules, shared by the
/// processes and sockets that hold it.
pub const Grant = struct {
    refs: std.atomic.Value(u32) = .init(1),
    count: usize = 0,
    rules: [MAX_RULES]Rule = undefined,
    /// The grant it narrowed, kept while this one is: a thread still
    /// looking at the old one in the middle of a call is safe without a
    /// lock (as `view.zig`).
    parent: ?*Grant = null,
    /// Which application of a profile made it (`view.View.key`; 0: none).
    key: u64 = 0,
};

/// Give up a hold on `g`: freed, and the grants it narrowed with it, once
/// nobody holds them (`allocator` is where they were made).
pub fn release(g: *Grant, allocator: std.mem.Allocator) void {
    var at: ?*Grant = g;
    while (at) |one| {
        if (one.refs.fetchSub(1, .acq_rel) != 1) return;
        at = one.parent;
        allocator.destroy(one);
    }
}

/// Whether `r` is a rule at all: known actions, a prefix of at most 32
/// bits, ports in order, nothing in the padding.
pub fn valid(r: Rule) bool {
    if (r.actions == 0 or r.actions & ~(CONNECT | BIND | CONFIGURE) != 0) return false;
    if (r.prefix > 32 or r.port_min > r.port_max) return false;
    return r._pad[0] == 0 and r._pad[1] == 0 and r._pad[2] == 0;
}

/// Whether a process with grant `g` may do `action` (one of the bits) to
/// `addr`:`port`.
pub fn allows(g: ?*const Grant, action: u32, addr: u32, port: u16) bool {
    const grant = g orelse return true;
    for (grant.rules[0..grant.count]) |r| {
        if (r.actions & action == 0) continue;
        if (addr & mask(r.prefix) != r.net()) continue;
        if (port < r.port_min or port > r.port_max) continue;
        return true;
    }
    return false;
}

/// Whether a process with grant `g` may open a packet socket: frames
/// as they are go to any address and port on a link, so only a grant
/// that lets it connect and bind anywhere does (no grant, or a rule
/// with both for every address and port).
pub fn allowsLink(g: ?*const Grant) bool {
    return covered(g, .{ .actions = CONNECT | BIND, .addr = .{ 0, 0, 0, 0 }, .prefix = 0, .port_min = 0, .port_max = 0xffff });
}

/// Whether everything `wanted` allows is allowed by `g` already: each of
/// its actions, for all its addresses and ports, by one rule of `g`.
fn covered(g: ?*const Grant, wanted: Rule) bool {
    const grant = g orelse return true;
    var action: u32 = 1;
    while (action <= CONFIGURE) : (action <<= 1) {
        if (wanted.actions & action == 0) continue;
        const found = for (grant.rules[0..grant.count]) |r| {
            if (r.actions & action == 0) continue;
            // `r`'s addresses hold `wanted`'s: no longer a prefix, the same net.
            if (r.prefix > wanted.prefix or wanted.net() & mask(r.prefix) != r.net()) continue;
            if (action == CONFIGURE) break true; // (no ports)
            if (wanted.port_min < r.port_min or wanted.port_max > r.port_max) continue;
            break true;
        } else false;
        if (!found) return false;
    }
    return true;
}

pub const Error = error{ Invalid, Wider };

/// The grant of `rules`, made from `old` (the process's now; null:
/// everything): `error.Wider` if any rule allows what `old` does not,
/// `error.Invalid` for a rule that is none or too many. No rules: no
/// network at all.
pub fn narrow(old: ?*const Grant, rules: []const Rule) Error!Grant {
    if (rules.len > MAX_RULES) return error.Invalid;
    var g: Grant = .{};
    for (rules) |r| {
        if (!valid(r)) return error.Invalid;
        if (!covered(old, r)) return error.Wider;
        g.rules[g.count] = r;
        g.count += 1;
    }
    return g;
}

/// Whether a process with grant `g` may set or take away an address or a
/// route of the network `net`/`prefix` (an address: a prefix of 32): a
/// rule for it whose network holds all of that one.
pub fn allowsConfigure(g: ?*const Grant, net: u32, prefix: u8) bool {
    const grant = g orelse return true;
    for (grant.rules[0..grant.count]) |r| {
        if (r.actions & CONFIGURE == 0) continue;
        if (r.prefix > prefix or net & mask(r.prefix) != r.net()) continue;
        return true;
    }
    return false;
}

/// The rules that allow what both `g` (null: everything) and one of
/// `wanted` allow, into `out` (`MAX_RULES` at most): for each pair, the
/// actions of both, the narrower of the two networks where one holds the
/// other, and the ports of both; a pair with nothing in common gives
/// none. Its length. What does not fit is left out, which only allows
/// less. A profile's network at `execve` (`profiles.zig`): never more
/// than the process had.
pub fn intersect(g: ?*const Grant, wanted: []const Rule, out: []Rule) usize {
    var n: usize = 0;
    for (wanted) |w| {
        const grant = g orelse {
            if (n == out.len) return n;
            out[n] = w;
            n += 1;
            continue;
        };
        for (grant.rules[0..grant.count]) |r| {
            const actions = r.actions & w.actions;
            if (actions == 0) continue;
            const lo = @max(r.port_min, w.port_min);
            const hi = @min(r.port_max, w.port_max);
            if (lo > hi) continue;
            const narrower = if (r.prefix >= w.prefix) r else w;
            const wider = if (r.prefix >= w.prefix) w else r;
            if (narrower.net() & mask(wider.prefix) != wider.net()) continue;
            if (n == out.len) return n;
            out[n] = .{ .actions = actions, .addr = narrower.addr, .prefix = narrower.prefix, .port_min = lo, .port_max = hi };
            n += 1;
        }
    }
    return n;
}
