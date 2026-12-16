//! Host tests for the regulatory domain (`src/kernel/net/regdom.zig`):
//! a radio's channels and power held to the world's rules, a country's
//! rules from the database, and an access point's Country element that
//! narrows what holds and never widens it.

const std = @import("std");
const nl = @import("nl80211");
const reg = nl.regdom;
const radio = nl.radio;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

const C = radio.Channel;

fn ch(freq: u32) C {
    return .{ .freq = freq, .max_power = 30 };
}

fn chan2(n: u32) u32 {
    return if (n == 14) 2484 else 2407 + 5 * n;
}

fn chan5(n: u32) u32 {
    return 5000 + 5 * n;
}

test "the world's rules: channels 1 to 11 open, 12 to 14 and 5 GHz passive, radar where it must be, 20 dBm" {
    const w = &reg.world;
    for (1..12) |n| {
        const c = reg.channel(w, ch(chan2(@intCast(n))));
        try expectEqual(@as(u32, 0), c.flags);
        try expectEqual(@as(u8, 20), c.max_power);
    }
    for (12..15) |n| {
        const c = reg.channel(w, ch(chan2(@intCast(n))));
        try expectEqual(C.NO_IR, c.flags);
        try expectEqual(@as(u8, 20), c.max_power);
    }
    for (radio.channels_5ghz) |c5| {
        const n = (c5.freq - 5000) / 5;
        const c = reg.channel(w, c5);
        try expect(c.flags & C.NO_IR != 0);
        try expect(c.flags & C.DISABLED == 0);
        try expectEqual(n >= 52 and n <= 144, c.flags & C.RADAR != 0);
        try expectEqual(@as(u8, 20), c.max_power);
    }
    // Outside every rule: disabled (channel 173, 4.9 GHz).
    try expect(reg.channel(w, ch(chan5(173))).flags & C.DISABLED != 0);
    try expect(reg.channel(w, ch(4920)).flags & C.DISABLED != 0);
    // A radio weaker than the rule keeps its own power.
    try expectEqual(@as(u8, 15), reg.channel(w, .{ .freq = 2412, .max_power = 15 }).max_power);
}

test "a country's rules from the database" {
    try expect(reg.find("XX") == null);
    try expect(reg.find("00").?.isWorld());
    const se = reg.find("se").?;
    try expectEqual([2]u8{ 'S', 'E' }, se.alpha2);
    try expectEqual(@as(u8, 2), se.dfs_region);
    // In Sweden channels 12 and 13 and UNII-1 are open; UNII-2 has radar
    // but may be probed (no NO-IR); UNII-3 at 5.8 GHz is 13 dBm.
    try expectEqual(@as(u32, 0), reg.channel(&se, ch(chan2(13))).flags);
    try expectEqual(@as(u32, 0), reg.channel(&se, ch(chan5(36))).flags);
    try expectEqual(@as(u8, 23), reg.channel(&se, ch(chan5(36))).max_power);
    try expectEqual(C.RADAR, reg.channel(&se, ch(chan5(100))).flags);
    try expectEqual(@as(u8, 13), reg.channel(&se, ch(chan5(149))).max_power);
    // Channel 14 is Japan's alone.
    try expect(reg.channel(&se, ch(2484)).flags & C.DISABLED != 0);
    const jp = reg.find("JP").?;
    try expect(reg.channel(&jp, ch(2484)).flags & C.DISABLED == 0);
    // The US: 30 dBm at 2.4 GHz, channels 12 and 13 not at all.
    const us = reg.find("US").?;
    try expectEqual(@as(u8, 30), reg.channel(&us, ch(chan2(6))).max_power);
    try expect(reg.channel(&us, ch(chan2(12))).flags & C.DISABLED != 0);
    try expect(reg.validAlpha2("00") and reg.validAlpha2("de") and !reg.validAlpha2("1A") and !reg.validAlpha2("D"));
}

/// A Country element's body: the country, the environment, and
/// triplets of first channel, number of channels and power in dBm.
fn country(comptime alpha2: *const [2]u8, comptime triplets: []const [3]u8) []const u8 {
    const all = comptime blk: {
        var b: []const u8 = alpha2 ++ " ";
        for (triplets) |t| b = b ++ &t;
        var fixed: [b.len]u8 = undefined;
        @memcpy(&fixed, b);
        break :blk fixed;
    };
    return &all;
}

/// `after` allows no more than `before`: disabled, or with every flag
/// `before` had and no more power.
fn narrower(before: C, after: C) !void {
    if (after.flags & C.DISABLED != 0) return;
    try expect(before.flags & C.DISABLED == 0);
    try expect(after.max_power <= before.max_power);
    try expectEqual(before.flags, before.flags & after.flags);
}

test "a Country element narrows the world's rules and never widens them" {
    // An access point that says the US's 30 dBm on channels 1 to 13 and
    // 5 GHz open: no channel the world forbade is allowed, no power
    // above the world's, and channels 12 and 13 stay passive.
    const loud = reg.narrowed(&reg.world, country("US", &.{ .{ 1, 13, 30 }, .{ 36, 4, 30 }, .{ 149, 5, 36 } })).?;
    try expectEqual(reg.TYPE_INTERSECTION, reg.typeOf(&loud));
    for (1..15) |n| try narrower(reg.channel(&reg.world, ch(chan2(@intCast(n)))), reg.channel(&loud, ch(chan2(@intCast(n)))));
    for (radio.channels_5ghz) |c5| try narrower(reg.channel(&reg.world, c5), reg.channel(&loud, c5));
    try expect(reg.channel(&loud, ch(chan2(13))).flags & (C.NO_IR | C.DISABLED) != 0);
    try expect(reg.channel(&loud, ch(chan5(36))).flags & C.NO_IR != 0);
    try expectEqual(@as(u32, 0), reg.channel(&loud, ch(chan2(6))).flags);

    // One that says less narrows: channels 1 to 11 at 10 dBm, nothing
    // at 5 GHz: those at 10 dBm, the rest disabled.
    const quiet = reg.narrowed(&reg.world, country("DE", &.{.{ 1, 11, 10 }})).?;
    try expectEqual(@as(u8, 10), reg.channel(&quiet, ch(chan2(6))).max_power);
    try expectEqual(@as(u32, 0), reg.channel(&quiet, ch(chan2(6))).flags);
    try expect(reg.channel(&quiet, ch(chan2(13))).flags & C.DISABLED != 0);
    try expect(reg.channel(&quiet, ch(chan5(36))).flags & C.DISABLED != 0);

    // From a country set by hand (Sweden: 13 dBm at 5.8 GHz), an access
    // point claiming the US (30 dBm there) gets no more than Sweden's; the
    // US's own rules cut it further (no channel 12 or 13).
    const se = reg.find("SE").?;
    const in_se = reg.narrowed(&se, country("US", &.{ .{ 1, 13, 30 }, .{ 149, 5, 30 } })).?;
    try expectEqual(@as(u8, 13), reg.channel(&in_se, ch(chan5(149))).max_power);
    try expectEqual(@as(u8, 20), reg.channel(&in_se, ch(chan2(6))).max_power);
    try expect(reg.channel(&in_se, ch(chan2(13))).flags & C.DISABLED != 0);

    // Narrowing again never undoes it.
    const twice = reg.narrowed(&quiet, country("US", &.{.{ 1, 13, 30 }})).?;
    try expectEqual(@as(u8, 10), reg.channel(&twice, ch(chan2(6))).max_power);
    try expect(reg.channel(&twice, ch(chan2(13))).flags & C.DISABLED != 0);

    // An element with nothing to go by changes nothing.
    try expect(reg.narrowed(&reg.world, "US ") == null);
    try expect(reg.narrowed(&reg.world, "1") == null);
    try expect(reg.narrowed(&reg.world, country("US", &.{.{ 201, 1, 0 }})) == null);
}
