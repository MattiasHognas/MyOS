//! Host tests for reading wireless-regdb's `db.txt` (`tools/regdb/
//! parse.zig`): the tree's copy read whole, a few countries' rules as
//! the file writes them (checked by hand against it), the table the
//! kernel builds in the same as what was read, and malformed input
//! refused with its line.

const std = @import("std");
const p = @import("regdb_parse");
const nl = @import("nl80211");
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectError = testing.expectError;

const db_txt = @embedFile("regdb_txt");

var countries: [400]p.Country = undefined;
var rules: [4000]p.Rule = undefined;

fn rulesOf(got: p.Parsed, alpha2: *const [2]u8) []const p.Rule {
    for (countries[0..got.countries]) |c| if (std.mem.eql(u8, &c.alpha2, alpha2)) return rules[c.first..][0..c.n];
    unreachable;
}

fn dfsOf(got: p.Parsed, alpha2: *const [2]u8) u8 {
    for (countries[0..got.countries]) |c| if (std.mem.eql(u8, &c.alpha2, alpha2)) return c.dfs_region;
    unreachable;
}

const R = p.RRF;

test "db.txt read whole: every country, Sweden, the US, Japan and Germany as written" {
    var line: usize = 0;
    const got = try p.parse(db_txt, &countries, &rules, &line);
    // 182 countries (the world's among them), none twice.
    try expectEqual(@as(usize, 182), got.countries);
    for (countries[0..got.countries], 0..) |a, i| for (countries[i + 1 .. got.countries]) |b| try expect(!std.mem.eql(u8, &a.alpha2, &b.alpha2));

    // country SE: DFS-ETSI
    //   (2400 - 2483.5 @ 40), (100 mW)
    //   (5150 - 5250 @ 80), (200 mW), NO-OUTDOOR, AUTO-BW, wmmrule=ETSI
    //   (5250 - 5350 @ 80), (100 mW), NO-OUTDOOR, DFS, AUTO-BW, wmmrule=ETSI
    //   (5470 - 5725 @ 160), (500 mW), DFS, wmmrule=ETSI
    //   (5725 - 5875 @ 80), (25 mW)
    //   (5945 - 6425 @ 320), (23), NO-OUTDOOR, wmmrule=ETSI
    //   (57000 - 66000 @ 2160), (40)
    try expectEqual(p.DFS_ETSI, dfsOf(got, "SE"));
    const se = [_]p.Rule{
        .{ .start = 2400000, .end = 2483500, .max_bw = 40000, .eirp = 2000 },
        .{ .start = 5150000, .end = 5250000, .max_bw = 80000, .eirp = 2301, .flags = R.NO_OUTDOOR | R.AUTO_BW },
        .{ .start = 5250000, .end = 5350000, .max_bw = 80000, .eirp = 2000, .flags = R.NO_OUTDOOR | R.DFS | R.AUTO_BW },
        .{ .start = 5470000, .end = 5725000, .max_bw = 160000, .eirp = 2698, .flags = R.DFS },
        .{ .start = 5725000, .end = 5875000, .max_bw = 80000, .eirp = 1397 },
        .{ .start = 5945000, .end = 6425000, .max_bw = 320000, .eirp = 2300, .flags = R.NO_OUTDOOR },
        .{ .start = 57000000, .end = 66000000, .max_bw = 2160000, .eirp = 4000 },
    };
    try testing.expectEqualSlices(p.Rule, &se, rulesOf(got, "SE"));

    // Germany's are Sweden's but for 60 GHz, the same here.
    try expectEqual(p.DFS_ETSI, dfsOf(got, "DE"));
    try testing.expectEqualSlices(p.Rule, &se, rulesOf(got, "DE"));

    // country US: DFS-FCC, with its S1G channels, NO-IR at 5.85 GHz and
    // in 6 GHz.
    try expectEqual(p.DFS_FCC, dfsOf(got, "US"));
    const us = rulesOf(got, "US");
    try expectEqual(@as(usize, 11), us.len);
    try expectEqual(p.Rule{ .start = 902000, .end = 904000, .max_bw = 2000, .eirp = 3000 }, us[0]);
    try expectEqual(p.Rule{ .start = 2400000, .end = 2472000, .max_bw = 40000, .eirp = 3000 }, us[3]);
    try expectEqual(p.Rule{ .start = 5150000, .end = 5250000, .max_bw = 80000, .eirp = 2300, .flags = R.AUTO_BW }, us[4]);
    try expectEqual(p.Rule{ .start = 5470000, .end = 5730000, .max_bw = 160000, .eirp = 2400, .flags = R.DFS }, us[6]);
    try expectEqual(p.Rule{ .start = 5850000, .end = 5895000, .max_bw = 40000, .eirp = 2700, .flags = R.NO_OUTDOOR | R.AUTO_BW | R.NO_IR }, us[8]);
    try expectEqual(p.Rule{ .start = 5925000, .end = 7125000, .max_bw = 320000, .eirp = 1200, .flags = R.NO_OUTDOOR | R.NO_IR }, us[9]);

    // country JP: DFS-JP, channel 14 for 802.11b only, 10 mW at 60 GHz.
    try expectEqual(p.DFS_JP, dfsOf(got, "JP"));
    const jp = rulesOf(got, "JP");
    try expectEqual(@as(usize, 8), jp.len);
    try expectEqual(p.Rule{ .start = 2474000, .end = 2494000, .max_bw = 20000, .eirp = 2000, .flags = R.NO_OFDM }, jp[1]);
    try expectEqual(p.Rule{ .start = 4910000, .end = 4990000, .max_bw = 40000, .eirp = 2300 }, jp[2]);
    try expectEqual(p.Rule{ .start = 5925000, .end = 6425000, .max_bw = 320000, .eirp = 2301, .flags = R.NO_OUTDOOR }, jp[6]);
    try expectEqual(p.Rule{ .start = 57000000, .end = 66000000, .max_bw = 2160000, .eirp = 1000 }, jp[7]);

    // The world's as the file has it: 755 to 928 MHz passive first.
    try expectEqual(p.Rule{ .start = 755000, .end = 928000, .max_bw = 2000, .eirp = 2000, .flags = R.NO_IR }, rulesOf(got, "00")[0]);
}

test "the table the kernel builds in is what db.txt says, but the world's and rules for outdoors only" {
    var line: usize = 0;
    const got = try p.parse(db_txt, &countries, &rules, &line);
    const built = nl.regdom.countries;
    try expectEqual(got.countries - 1, built.len);
    var k: usize = 0;
    for (countries[0..got.countries]) |c| {
        if (std.mem.eql(u8, &c.alpha2, "00")) continue;
        try expectEqual(c.alpha2, built[k].alpha2);
        try expectEqual(c.dfs_region, built[k].dfs_region);
        var keep: [16]p.Rule = undefined;
        var n: usize = 0;
        for (rules[c.first..][0..c.n]) |r| if (p.kept(r)) {
            keep[n] = r;
            n += 1;
        };
        try expectEqual(n, built[k].rules.len);
        for (keep[0..n], built[k].rules) |a, b| {
            try expectEqual(a.start, b.start);
            try expectEqual(a.end, b.end);
            try expectEqual(a.max_bw, b.max_bw);
            try expectEqual(a.eirp, b.eirp);
            try expectEqual(a.flags, b.flags);
        }
        k += 1;
    }
    // Each fits a domain.
    for (built) |c| try expect(c.rules.len <= nl.regdom.MAX_RULES);
    // Iran's fourth rule, 5470 to 5725 MHz, is for outdoors only: left out.
    for (built) |c| if (std.mem.eql(u8, &c.alpha2, "IR")) {
        try expectEqual(@as(usize, 3), c.rules.len);
        try expect(rulesOf(got, "IR")[3].flags & p.RRF.NO_INDOOR != 0);
    };
}

fn refused(text: []const u8) !usize {
    var cs: [4]p.Country = undefined;
    var rs: [8]p.Rule = undefined;
    var line: usize = 0;
    try expectError(error.Malformed, p.parse(text, &cs, &rs, &line));
    return line;
}

test "malformed input refused with its line, never guessed at" {
    // A rule before any country; inside the WMM rules.
    try expectEqual(@as(usize, 1), try refused("\t(2400 - 2483.5 @ 40), (20)\n"));
    try expectEqual(@as(usize, 2), try refused("wmmrule ETSI:\n\t(2400 - 2483.5 @ 40), (20)\n"));
    // A country's name, its DFS region.
    try expectEqual(@as(usize, 1), try refused("country SWE: DFS-ETSI\n"));
    try expectEqual(@as(usize, 1), try refused("country SE DFS-ETSI\n"));
    try expectEqual(@as(usize, 1), try refused("country SE: DFS-MARS\n"));
    // The band: its parts, its order, a width of 0, too many decimals.
    const bad = [_][]const u8{
        "\t(2400 2483.5 @ 40), (20)",
        "\t(2400 - 2483.5), (20)",
        "\t(2483.5 - 2400 @ 40), (20)",
        "\t(2400 - 2483.5 @ 0), (20)",
        "\t(2400 - 2483.5555 @ 40), (20)",
        "\t(2400 - 2483. @ 40), (20)",
        "\t(2400 - x @ 40), (20)",
        "\t(2400 - 2483.5 @ 40, (20)",
        "\t(2400 - 2483.5 @ 40) (20)",
        // The power: missing, not a number, below 1 mW.
        "\t(2400 - 2483.5 @ 40)",
        "\t(2400 - 2483.5 @ 40), (loud)",
        "\t(2400 - 2483.5 @ 40), (0.5 mW)",
        // A flag it does not know, an empty one.
        "\t(2400 - 2483.5 @ 40), (20), NO-WIFI",
        "\t(2400 - 2483.5 @ 40), (20), , DFS",
        "\t(2400 - 2483.5 @ 40), (20), DFS,",
    };
    for (bad) |b| {
        var buf: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "country SE: DFS-ETSI\n{s}\n", .{b});
        try expectEqual(@as(usize, 2), try refused(text));
    }
    // A line that is none of these.
    try expectEqual(@as(usize, 3), try refused("country SE:\n\t(2400 - 2483.5 @ 40), (20)\nsomething\n"));

    // What is not malformed: comments, a gain, dBm written out, a CAC
    // time, flags of any order, older names, carriage returns.
    var cs: [2]p.Country = undefined;
    var rs: [4]p.Rule = undefined;
    var line: usize = 0;
    const got = try p.parse("# x\ncountry se: # y\r\n  (5250 - 5330 @ 80), (N/A, 20 dBm), (60000), PASSIVE-SCAN, DFS # z\n\t(2400 - 2483.5 @ 40), (6, 100mW)\n", &cs, &rs, &line);
    try expectEqual(@as(usize, 1), got.countries);
    try expectEqual([2]u8{ 'S', 'E' }, cs[0].alpha2);
    try expectEqual(p.Rule{ .start = 5250000, .end = 5330000, .max_bw = 80000, .eirp = 2000, .flags = R.NO_IR | R.DFS, .cac_ms = 60000 }, rs[0]);
    try expectEqual(p.Rule{ .start = 2400000, .end = 2483500, .max_bw = 40000, .ant_gain = 600, .eirp = 2000 }, rs[1]);
    // More than there is room for.
    try expectError(error.TooMany, p.parse("country SE:\ncountry DE:\ncountry FR:\n", cs[0..2], &rs, &line));
    try expectError(error.TooMany, p.parse("country SE:\n(1 - 2 @ 1), (1)\n(1 - 2 @ 1), (1)\n", &cs, rs[0..1], &line));
}
