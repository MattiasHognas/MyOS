//! Host tests for the network grant's rules (`src/kernel/netgrant.zig`).

const std = @import("std");
const g = @import("netgrant");
const expect = std.testing.expect;

fn ip(a: u8, b: u8, c: u8, d: u8) u32 {
    return @as(u32, a) << 24 | @as(u32, b) << 16 | @as(u32, c) << 8 | d;
}

fn rule(actions: u32, addr: [4]u8, prefix: u8, lo: u16, hi: u16) g.Rule {
    return .{ .actions = actions, .addr = addr, .prefix = prefix, .port_min = lo, .port_max = hi };
}

test "no grant allows everything; a grant of no rules allows nothing" {
    try expect(g.allows(null, g.CONNECT, ip(8, 8, 8, 8), 53));
    const none = try g.narrow(null, &.{});
    try expect(!g.allows(&none, g.CONNECT, ip(127, 0, 0, 1), 80));
    try expect(!g.allows(&none, g.BIND, 0, 0));
}

test "a rule allows its action, its addresses and its ports, and nothing else" {
    const grant = try g.narrow(null, &.{
        rule(g.CONNECT, .{ 10, 0, 2, 0 }, 24, 80, 443),
        rule(g.BIND, .{ 127, 0, 0, 1 }, 32, 8080, 8080),
        rule(g.CONNECT | g.BIND, .{ 0, 0, 0, 0 }, 0, 9000, 9000),
    });
    try expect(g.allows(&grant, g.CONNECT, ip(10, 0, 2, 2), 80));
    try expect(g.allows(&grant, g.CONNECT, ip(10, 0, 2, 255), 443));
    try expect(!g.allows(&grant, g.CONNECT, ip(10, 0, 3, 2), 80)); // another network
    try expect(!g.allows(&grant, g.CONNECT, ip(10, 0, 2, 2), 79)); // below the ports
    try expect(!g.allows(&grant, g.CONNECT, ip(10, 0, 2, 2), 444));
    try expect(!g.allows(&grant, g.BIND, ip(10, 0, 2, 2), 80)); // not that action
    try expect(g.allows(&grant, g.BIND, ip(127, 0, 0, 1), 8080));
    try expect(!g.allows(&grant, g.BIND, ip(127, 0, 0, 2), 8080)); // /32: that address only
    try expect(!g.allows(&grant, g.BIND, 0, 8080)); // "any address" is not the loopback one
    try expect(g.allows(&grant, g.BIND, 0, 9000) and g.allows(&grant, g.CONNECT, ip(1, 2, 3, 4), 9000));
    // The bits of the address after the prefix do not matter in a rule.
    const sloppy = try g.narrow(null, &.{rule(g.CONNECT, .{ 10, 0, 2, 77 }, 24, 1, 65535)});
    try expect(g.allows(&sloppy, g.CONNECT, ip(10, 0, 2, 1), 5));
}

test "what is not a rule is refused" {
    try expect(g.narrow(null, &.{rule(0, .{ 0, 0, 0, 0 }, 0, 0, 0)}) == error.Invalid); // no action
    try expect(g.narrow(null, &.{rule(8, .{ 0, 0, 0, 0 }, 0, 0, 0)}) == error.Invalid); // no such action
    try expect(g.narrow(null, &.{rule(g.BIND, .{ 0, 0, 0, 0 }, 33, 0, 0)}) == error.Invalid);
    try expect(g.narrow(null, &.{rule(g.BIND, .{ 0, 0, 0, 0 }, 0, 10, 9)}) == error.Invalid); // ports out of order
    var padded = rule(g.BIND, .{ 0, 0, 0, 0 }, 0, 0, 0);
    padded._pad[1] = 1;
    try expect(g.narrow(null, &.{padded}) == error.Invalid);
    const many: [g.MAX_RULES + 1]g.Rule = @splat(rule(g.BIND, .{ 0, 0, 0, 0 }, 0, 0, 0));
    try expect(g.narrow(null, &many) == error.Invalid);
    _ = try g.narrow(null, many[0..g.MAX_RULES]);
}

test "a grant is only narrowed: fewer addresses, fewer ports, fewer actions" {
    const wide = try g.narrow(null, &.{
        rule(g.CONNECT | g.BIND, .{ 10, 0, 0, 0 }, 8, 1024, 65535),
        rule(g.CONNECT, .{ 0, 0, 0, 0 }, 0, 443, 443),
    });
    // Inside it.
    _ = try g.narrow(&wide, &.{rule(g.CONNECT, .{ 10, 0, 2, 0 }, 24, 8000, 8100)});
    _ = try g.narrow(&wide, &.{rule(g.BIND, .{ 10, 1, 2, 3 }, 32, 1024, 1024)});
    _ = try g.narrow(&wide, &.{rule(g.CONNECT, .{ 93, 184, 216, 34 }, 32, 443, 443)});
    _ = try g.narrow(&wide, &.{}); // nothing at all is narrower than anything
    // Each action of a rule may be covered by a different one.
    _ = try g.narrow(&wide, &.{rule(g.CONNECT | g.BIND, .{ 10, 9, 9, 9 }, 32, 2000, 2000)});
    // Outside it.
    try expect(g.narrow(&wide, &.{rule(g.CONNECT, .{ 10, 0, 0, 0 }, 7, 8000, 8000)}) == error.Wider); // more addresses
    try expect(g.narrow(&wide, &.{rule(g.CONNECT, .{ 11, 0, 0, 0 }, 8, 8000, 8000)}) == error.Wider); // other addresses
    try expect(g.narrow(&wide, &.{rule(g.CONNECT, .{ 10, 0, 0, 0 }, 8, 80, 65535)}) == error.Wider); // more ports
    try expect(g.narrow(&wide, &.{rule(g.BIND, .{ 0, 0, 0, 0 }, 0, 443, 443)}) == error.Wider); // an action it has not
    try expect(g.narrow(&wide, &.{rule(g.CONNECT | g.BIND, .{ 93, 184, 216, 34 }, 32, 443, 443)}) == error.Wider);
    // And what a narrowed grant allows, the wide one allowed (random probes).
    const narrowed = try g.narrow(&wide, &.{ rule(g.CONNECT, .{ 10, 0, 2, 0 }, 24, 8000, 8100), rule(g.BIND, .{ 10, 1, 0, 0 }, 16, 5000, 6000) });
    var prng = std.Random.DefaultPrng.init(0x6e6574);
    const random = prng.random();
    for (0..200_000) |_| {
        const action: u32 = if (random.boolean()) g.CONNECT else g.BIND;
        const addr = if (random.boolean()) ip(10, random.int(u8) & 3, random.int(u8) & 3, random.int(u8)) else random.int(u32);
        const port = random.int(u16);
        if (g.allows(&narrowed, action, addr, port)) try expect(g.allows(&wide, action, addr, port));
    }
}

test "setting the network's addresses and routes is a right of its own" {
    // No grant: as far as the grant goes, anything.
    try expect(g.allowsConfigure(null, 0, 0));
    // A grant for the network that says nothing of it: nothing.
    const plain = try g.narrow(null, &.{rule(g.CONNECT | g.BIND, .{ 0, 0, 0, 0 }, 0, 0, 65535)});
    try expect(!g.allowsConfigure(&plain, ip(10, 0, 2, 15), 32));
    try expect(g.narrow(&plain, &.{rule(g.CONFIGURE, .{ 10, 0, 0, 0 }, 8, 0, 0)}) == error.Wider);
    // Within 10.0.0.0/8: an address in it, a route to a network in it;
    // not the default route (all addresses), nor what is outside. Its
    // ports are not looked at.
    const lan = try g.narrow(null, &.{rule(g.CONFIGURE, .{ 10, 0, 0, 0 }, 8, 7, 7)});
    try expect(g.allowsConfigure(&lan, ip(10, 0, 2, 15), 32));
    try expect(g.allowsConfigure(&lan, ip(10, 1, 0, 0), 16));
    try expect(!g.allowsConfigure(&lan, 0, 0));
    try expect(!g.allowsConfigure(&lan, ip(192, 168, 1, 1), 32));
    try expect(!g.allows(&lan, g.CONNECT, ip(10, 0, 2, 2), 7)); // and nothing else
    // Narrowed: within it, whatever its ports; never wider.
    const one = try g.narrow(&lan, &.{rule(g.CONFIGURE, .{ 10, 0, 2, 0 }, 24, 0, 65535)});
    try expect(g.allowsConfigure(&one, ip(10, 0, 2, 99), 32));
    try expect(!g.allowsConfigure(&one, ip(10, 0, 3, 1), 32));
    try expect(g.narrow(&lan, &.{rule(g.CONFIGURE, .{ 0, 0, 0, 0 }, 0, 0, 0)}) == error.Wider);
    try expect(g.narrow(&one, &.{rule(g.CONFIGURE, .{ 10, 0, 0, 0 }, 16, 0, 0)}) == error.Wider);
    const all = try g.narrow(null, &.{rule(g.CONFIGURE, .{ 0, 0, 0, 0 }, 0, 0, 0)});
    try expect(g.allowsConfigure(&all, 0, 0));
}

test "a profile's network is what both it and the grant before allow" {
    var out: [g.MAX_RULES]g.Rule = undefined;
    // With no grant before: the profile's rules as they are.
    try expect(g.intersect(null, &.{rule(g.CONNECT, .{ 0, 0, 0, 0 }, 0, 0, 65535)}, &out) == 1);
    // A grant of one network and some ports, a profile of any address
    // and other ports: the network, the ports of both, the actions of both.
    const before = try g.narrow(null, &.{rule(g.CONNECT | g.BIND, .{ 10, 0, 2, 0 }, 24, 80, 443)});
    const n = g.intersect(&before, &.{rule(g.CONNECT, .{ 0, 0, 0, 0 }, 0, 400, 9000)}, &out);
    try expect(n == 1);
    const got: g.Grant = .{ .count = n, .rules = out };
    try expect(g.allows(&got, g.CONNECT, ip(10, 0, 2, 2), 443));
    try expect(!g.allows(&got, g.CONNECT, ip(10, 0, 2, 2), 80)); // not the profile's
    try expect(!g.allows(&got, g.CONNECT, ip(10, 0, 3, 2), 443)); // not the grant's
    try expect(!g.allows(&got, g.BIND, ip(10, 0, 2, 2), 443)); // the profile's actions alone
    // No rule in common: nothing; none listed: nothing.
    try expect(g.intersect(&before, &.{rule(g.CONNECT, .{ 192, 168, 0, 0 }, 16, 0, 65535)}, &out) == 0);
    try expect(g.intersect(null, &.{}, &out) == 0);
}

test "a packet socket only within a grant that reaches every address and port" {
    try expect(g.allowsLink(null));
    const all = try g.narrow(null, &.{rule(g.CONNECT | g.BIND, .{ 0, 0, 0, 0 }, 0, 0, 65535)});
    try expect(g.allowsLink(&all));
    const split = try g.narrow(null, &.{ rule(g.CONNECT, .{ 0, 0, 0, 0 }, 0, 0, 65535), rule(g.BIND | g.CONFIGURE, .{ 0, 0, 0, 0 }, 0, 0, 65535) });
    try expect(g.allowsLink(&split));
    for ([_]g.Rule{
        rule(g.CONNECT, .{ 0, 0, 0, 0 }, 0, 0, 65535), // not binding
        rule(g.CONNECT | g.BIND, .{ 10, 0, 0, 0 }, 8, 0, 65535), // one network
        rule(g.CONNECT | g.BIND, .{ 0, 0, 0, 0 }, 0, 1, 65535), // not port 0
    }) |r| {
        const some = try g.narrow(null, &.{r});
        try expect(!g.allowsLink(&some));
    }
    const none = try g.narrow(null, &.{});
    try expect(!g.allowsLink(&none));
}
