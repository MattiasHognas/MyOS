//! The regulatory domain, as Linux's cfg80211 keeps it (`net/wireless/
//! reg.c`): rules, each a frequency range with its widest channel, its
//! most power and what it forbids, that hold a radio's channels. The
//! world's ("00") is built in, as Linux builds it in (`world_regdom`); a
//! country's rules come from wireless-regdb's database, every country of
//! it built in (`countries`, made from its `db.txt` by `tools/regdb`). A
//! domain is applied to a channel as cfg80211's
//! `handle_channel` does it (`channel`): one no rule holds is disabled,
//! one a rule holds takes its flags and its power.
//!
//! An access point's Country element (802.11d) is never trusted to widen
//! anything: the rules it gives, and the database's for its country, are
//! intersected with those that hold already (`narrowed`), as Linux's
//! `regdom_intersect` intersects them, so a channel or a power the
//! domain forbade stays forbidden.
//!
//! No kernel dependencies: tested on the host
//! (`tests/host/regdom_test.zig`).

const std = @import("std");
const radio = @import("radio.zig");
const db = @import("regdb");

/// A rule's flags (`enum nl80211_reg_rule_flags`).
pub const RRF = struct {
    pub const NO_OFDM: u32 = 1 << 0;
    pub const NO_OUTDOOR: u32 = 1 << 3;
    pub const DFS: u32 = 1 << 4;
    pub const NO_IR: u32 = 1 << 7;
    pub const AUTO_BW: u32 = 1 << 11;
};

/// A rule (`struct ieee80211_reg_rule`): its range and widest channel in
/// kHz, its antenna gain in mBi (only the world's rules have one), its
/// power in mBm, its flags (`RRF`) and how long a radar channel is
/// listened to first (ms; 0: the region's least). The database's type.
pub const Rule = db.Rule;

/// The most rules a domain holds: Linux's `NL80211_MAX_SUPP_REG_RULES` is
/// 128; the database's longest country has 11, and an intersection of
/// two domains has no more than the two together, cut here.
pub const MAX_RULES = 16;

/// A domain (`struct ieee80211_regdomain`): the country ("00" the world,
/// "98" an intersection), its DFS region (`enum nl80211_dfs_regions`)
/// and its rules.
pub const Domain = struct {
    alpha2: [2]u8,
    dfs_region: u8 = 0,
    n: u8 = 0,
    all: [MAX_RULES]Rule = undefined,

    pub fn rules(d: *const Domain) []const Rule {
        return d.all[0..d.n];
    }

    fn add(d: *Domain, r: Rule) void {
        if (d.n == MAX_RULES) return;
        d.all[d.n] = r;
        d.n += 1;
    }

    pub fn of(alpha2: [2]u8, dfs_region: u8, list: []const Rule) Domain {
        var d: Domain = .{ .alpha2 = alpha2, .dfs_region = dfs_region };
        for (list) |r| d.add(r);
        return d;
    }

    /// The same country and rules (what is past the rules not looked at).
    pub fn eql(a: *const Domain, b: *const Domain) bool {
        if (!std.mem.eql(u8, &a.alpha2, &b.alpha2) or a.dfs_region != b.dfs_region or a.n != b.n) return false;
        for (a.rules(), b.rules()) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    pub fn isWorld(d: *const Domain) bool {
        return std.mem.eql(u8, &d.alpha2, "00");
    }
};

/// The kind of domain an `REG_CHANGE` event tells (`enum
/// nl80211_reg_type`).
pub const TYPE_COUNTRY: u8 = 0;
pub const TYPE_WORLD: u8 = 1;
pub const TYPE_INTERSECTION: u8 = 3;

pub fn typeOf(d: *const Domain) u8 {
    if (d.isWorld()) return TYPE_WORLD;
    if (std.mem.eql(u8, &d.alpha2, "98")) return TYPE_INTERSECTION;
    return TYPE_COUNTRY;
}

/// Who asked for a domain (`enum nl80211_reg_initiator`).
pub const INITIATOR_CORE: u8 = 0;
pub const INITIATOR_USER: u8 = 1;
pub const INITIATOR_COUNTRY_IE: u8 = 3;

const ANT_GAIN = 600;

/// Linux's built-in world domain: channels 1 to 11 for anyone; 12 to 14
/// and all of 5 GHz passive (no initiating radiation until an access
/// point is heard there), 5.25 to 5.73 GHz with radar detection; 60 GHz
/// channels 1 to 4.
pub const world: Domain = .of("00".*, 0, &.{
    .{ .start = 2402000, .end = 2472000, .max_bw = 40000, .ant_gain = ANT_GAIN, .eirp = 2000 },
    .{ .start = 2457000, .end = 2482000, .max_bw = 20000, .ant_gain = ANT_GAIN, .eirp = 2000, .flags = RRF.NO_IR | RRF.AUTO_BW },
    .{ .start = 2474000, .end = 2494000, .max_bw = 20000, .ant_gain = ANT_GAIN, .eirp = 2000, .flags = RRF.NO_IR | RRF.NO_OFDM },
    .{ .start = 5170000, .end = 5250000, .max_bw = 80000, .ant_gain = ANT_GAIN, .eirp = 2000, .flags = RRF.NO_IR | RRF.AUTO_BW },
    .{ .start = 5250000, .end = 5330000, .max_bw = 80000, .ant_gain = ANT_GAIN, .eirp = 2000, .flags = RRF.DFS | RRF.NO_IR | RRF.AUTO_BW },
    .{ .start = 5490000, .end = 5730000, .max_bw = 160000, .ant_gain = ANT_GAIN, .eirp = 2000, .flags = RRF.DFS | RRF.NO_IR },
    .{ .start = 5735000, .end = 5835000, .max_bw = 80000, .ant_gain = ANT_GAIN, .eirp = 2000, .flags = RRF.NO_IR },
    .{ .start = 57240000, .end = 63720000, .max_bw = 2160000, .eirp = 0 },
});

/// The countries of wireless-regdb's database (ISC licence), every one
/// Linux knows, made at build time from the release's `db.txt`
/// (`tools/regdb`).
pub const Country = db.Country;
pub const countries = db.countries;

/// Whether `alpha2` is a country code at all (two capital letters) or
/// the world's, as `regulatory_hint_user` checks it.
pub fn validAlpha2(a: []const u8) bool {
    if (a.len < 2) return false;
    if (a[0] == '0' and a[1] == '0') return true;
    return std.ascii.isAlphabetic(a[0]) and std.ascii.isAlphabetic(a[1]);
}

/// The database's domain for `alpha2` (upper or lower case): the world's
/// for "00"; null for a country it does not hold.
pub fn find(alpha2: []const u8) ?Domain {
    if (alpha2.len < 2) return null;
    const a: [2]u8 = .{ std.ascii.toUpper(alpha2[0]), std.ascii.toUpper(alpha2[1]) };
    if (std.mem.eql(u8, &a, "00")) return world;
    const c = countryOf(a) orelse return null;
    return .of(c.alpha2, c.dfs_region, c.rules);
}

fn countryOf(a: [2]u8) ?*const Country {
    for (&countries) |*c| if (std.mem.eql(u8, &c.alpha2, &a)) return c;
    return null;
}

/// The intersection of two domains (`regdom_intersect`): for every pair
/// of rules that overlap, the overlap, with the narrower channel, the
/// lower powers, the flags of both and the longer listening; "98", the
/// DFS region kept when both agree.
pub fn intersect(a: *const Domain, b: *const Domain) Domain {
    var d: Domain = undefined;
    intersectInto(&d, a, b);
    return d;
}

fn intersectInto(d: *Domain, a: *const Domain, b: *const Domain) void {
    intersectRules(d, a, b.rules(), b.dfs_region);
}

/// `a` intersected with the rules `b` of the DFS region `b_dfs`, into `d`
/// (not `a`).
fn intersectRules(d: *Domain, a: *const Domain, b: []const Rule, b_dfs: u8) void {
    d.* = .{ .alpha2 = "98".*, .dfs_region = if (a.dfs_region == b_dfs) a.dfs_region else 0 };
    for (a.rules()) |x| for (b) |y| {
        const start = @max(x.start, y.start);
        const end = @min(x.end, y.end);
        if (end <= start) continue;
        const bw = @min(x.max_bw, y.max_bw, end - start);
        if (bw == 0) continue;
        d.add(.{ .start = start, .end = end, .max_bw = bw, .ant_gain = @min(x.ant_gain, y.ant_gain), .eirp = @min(x.eirp, y.eirp), .flags = x.flags | y.flags, .cac_ms = @max(x.cac_ms, y.cac_ms) });
    };
}

/// The rule of `d` a 20 MHz channel at `freq` MHz falls in whole
/// (`freq_reg_info`); null if none.
pub fn ruleFor(d: *const Domain, freq: u32) ?Rule {
    const lo = (freq - 10) * 1000;
    const hi = (freq + 10) * 1000;
    for (d.rules()) |r| if (r.start <= lo and hi <= r.end and r.max_bw >= 20000) return r;
    return null;
}

/// `ch`, as the radio gives it, held to `d` (`handle_channel`): disabled
/// if no rule holds it whole; else with the rule's passive (`NO_IR`)
/// and radar flags, its power no more than the rule's.
pub fn channel(d: *const Domain, ch: radio.Channel) radio.Channel {
    var out = ch;
    const r = ruleFor(d, ch.freq) orelse {
        out.flags |= radio.Channel.DISABLED;
        return out;
    };
    if (r.flags & RRF.NO_IR != 0) out.flags |= radio.Channel.NO_IR;
    if (r.flags & RRF.DFS != 0) out.flags |= radio.Channel.RADAR;
    out.max_power = @intCast(@min(ch.max_power, r.eirp / 100));
    return out;
}

/// The domain an access point's Country element (802.11d, `ie`: its
/// body, the country string then triplets of first channel, number of
/// channels and most power in dBm) gives (`country_ie_2_rd`): each run
/// of channels a rule of 40 MHz channels at its power; operating class
/// triplets (a first number of 201 and more) passed over. Null if it
/// gives no rule.
pub fn fromCountryIe(ie: []const u8) ?Domain {
    var d: Domain = undefined;
    return if (countryIeInto(&d, ie)) d else null;
}

fn countryIeInto(d: *Domain, ie: []const u8) bool {
    if (ie.len < 3 or !validAlpha2(ie[0..2])) return false;
    d.* = .{ .alpha2 = .{ std.ascii.toUpper(ie[0]), std.ascii.toUpper(ie[1]) } };
    var i: usize = 3;
    while (i + 3 <= ie.len) : (i += 3) {
        const first = ie[i];
        const count = ie[i + 1];
        const power = ie[i + 2];
        if (first >= 201 or count == 0) continue;
        const two = first <= 14;
        const step: u32 = if (two) 1 else 4;
        const last = @as(u32, first) + (@as(u32, count) - 1) * step;
        if (two and last > 14) continue;
        const f0 = if (two) freqOf2(first) else 5000 + 5 * @as(u32, first);
        const f1 = if (two) freqOf2(@intCast(last)) else 5000 + 5 * last;
        d.add(.{ .start = (f0 - 10) * 1000, .end = (f1 + 10) * 1000, .max_bw = 40000, .eirp = @as(u32, power) * 100 });
    }
    return d.n != 0;
}

fn freqOf2(n: u32) u32 {
    return if (n == 14) 2484 else 2407 + 5 * n;
}

/// What `current` becomes when an access point's Country element `ie`
/// is heard: `current` intersected with what the element gives and, when
/// the database holds its country, with that country's rules. Never more
/// than `current` allows; null when the element gives nothing to go by.
pub fn narrowed(current: *const Domain, ie: []const u8) ?Domain {
    var d: Domain = undefined;
    return if (narrow(&d, current, ie)) d else null;
}

/// `narrowed`, into `out` (not `current`): false, `out` undefined, when the
/// element gives nothing to go by. (One domain in this frame besides,
/// some 450 bytes; the database's rules are used where they are.)
pub fn narrow(out: *Domain, current: *const Domain, ie: []const u8) bool {
    var told: Domain = undefined;
    if (!countryIeInto(out, ie)) return false;
    if (countryOf(out.alpha2)) |c| {
        intersectRules(&told, out, c.rules, c.dfs_region);
    } else told = out.*;
    intersectInto(out, current, &told);
    return true;
}
