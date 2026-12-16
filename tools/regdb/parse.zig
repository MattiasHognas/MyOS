//! wireless-regdb's `db.txt` read as its own `dbparse.py` reads it, into
//! the rules Linux's cfg80211 holds a radio to: each country's two
//! letters, its DFS region and its rules, every frequency in kHz and
//! every power in mBm, rounded down as `db2fw.py` rounds them for
//! `regulatory.db`. The WMM rules are passed over (cfg80211's are the
//! driver's here). Anything it does not know is refused with its line,
//! never guessed at.
//!
//! No allocation: the caller gives the room. Tested on the host
//! (`tests/host/regdb_test.zig`); `main.zig` turns the tree's `db.txt`
//! into the table the kernel builds in.

const std = @import("std");

/// A rule's flags (`enum nl80211_reg_rule_flags`).
pub const RRF = struct {
    pub const NO_OFDM: u32 = 1 << 0;
    pub const NO_CCK: u32 = 1 << 1;
    pub const NO_INDOOR: u32 = 1 << 2;
    pub const NO_OUTDOOR: u32 = 1 << 3;
    pub const DFS: u32 = 1 << 4;
    pub const PTP_ONLY: u32 = 1 << 5;
    pub const PTMP_ONLY: u32 = 1 << 6;
    pub const NO_IR: u32 = 1 << 7;
    pub const AUTO_BW: u32 = 1 << 11;
    pub const NO_HT40MINUS: u32 = 1 << 13;
    pub const NO_HT40PLUS: u32 = 1 << 14;
    pub const NO_80MHZ: u32 = 1 << 15;
    pub const NO_160MHZ: u32 = 1 << 16;
    pub const NO_HE: u32 = 1 << 17;
    pub const NO_320MHZ: u32 = 1 << 18;
    pub const NO_EHT: u32 = 1 << 19;
};

/// The flags `db.txt` writes, as `dbparse.py` names them (`PASSIVE-SCAN`
/// and `NO-IBSS` are older names of `NO-IR`).
const flag_names = [_]struct { []const u8, u32 }{
    .{ "NO-OFDM", RRF.NO_OFDM },
    .{ "NO-CCK", RRF.NO_CCK },
    .{ "NO-INDOOR", RRF.NO_INDOOR },
    .{ "NO-OUTDOOR", RRF.NO_OUTDOOR },
    .{ "DFS", RRF.DFS },
    .{ "PTP-ONLY", RRF.PTP_ONLY },
    .{ "PTMP-ONLY", RRF.PTMP_ONLY },
    .{ "NO-IR", RRF.NO_IR },
    .{ "PASSIVE-SCAN", RRF.NO_IR },
    .{ "NO-IBSS", RRF.NO_IR },
    .{ "AUTO-BW", RRF.AUTO_BW },
    .{ "NO-HT40MINUS", RRF.NO_HT40MINUS },
    .{ "NO-HT40PLUS", RRF.NO_HT40PLUS },
    .{ "NO-80MHZ", RRF.NO_80MHZ },
    .{ "NO-160MHZ", RRF.NO_160MHZ },
    .{ "NO-HE", RRF.NO_HE },
    .{ "NO-320MHZ", RRF.NO_320MHZ },
    .{ "NO-EHT", RRF.NO_EHT },
};

/// A rule (`struct ieee80211_reg_rule`): kHz, mBi and mBm.
pub const Rule = struct {
    start: u32,
    end: u32,
    max_bw: u32,
    ant_gain: u32 = 0,
    eirp: u32,
    flags: u32 = 0,
    /// How long a radar channel is listened to first (ms; 0: the
    /// region's least).
    cac_ms: u32 = 0,
};

/// DFS regions (`enum nl80211_dfs_regions`).
pub const DFS_UNSET: u8 = 0;
pub const DFS_FCC: u8 = 1;
pub const DFS_ETSI: u8 = 2;
pub const DFS_JP: u8 = 3;

/// A country: its rules are `rules[first..][0..n]` of what `parse` filled.
pub const Country = struct { alpha2: [2]u8, dfs_region: u8, first: usize, n: usize };

pub const Error = error{ Malformed, TooMany };

/// What `parse` read: how many countries and rules it filled, or the
/// line (from 1) it refused.
pub const Parsed = struct { countries: usize, rules: usize };

/// Read `text` into `countries` and `rules`. On an error, `line` is the
/// line it was found on.
pub fn parse(text: []const u8, countries: []Country, rules: []Rule, line: *usize) Error!Parsed {
    var nc: usize = 0;
    var nr: usize = 0;
    var in_wmm = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    line.* = 0;
    while (it.next()) |raw| {
        line.* += 1;
        const no_comment = if (std.mem.indexOfScalar(u8, raw, '#')) |h| raw[0..h] else raw;
        const l = std.mem.trim(u8, no_comment, " \t\r");
        if (l.len == 0) continue;
        if (std.mem.startsWith(u8, l, "country ")) {
            in_wmm = false;
            if (nc == countries.len) return error.TooMany;
            countries[nc] = try countryLine(l["country ".len..]);
            countries[nc].first = nr;
            nc += 1;
        } else if (std.mem.startsWith(u8, l, "wmmrule ")) {
            if (l[l.len - 1] != ':') return error.Malformed;
            in_wmm = true;
        } else if (l[0] == '(') {
            if (in_wmm or nc == 0) return error.Malformed;
            if (nr == rules.len) return error.TooMany;
            rules[nr] = try ruleLine(l);
            nr += 1;
            countries[nc - 1].n += 1;
        } else if (in_wmm) {
            // An access category's parameters ("vo_c: cw_min=3, ...").
            if (std.mem.indexOfScalar(u8, l, ':') == null) return error.Malformed;
        } else return error.Malformed;
    }
    return .{ .countries = nc, .rules = nr };
}

/// "XX:" and maybe a DFS region.
fn countryLine(s: []const u8) Error!Country {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return error.Malformed;
    const name = std.mem.trim(u8, s[0..colon], " \t");
    if (name.len != 2 or !std.ascii.isAlphanumeric(name[0]) or !std.ascii.isAlphanumeric(name[1])) return error.Malformed;
    const rest = std.mem.trim(u8, s[colon + 1 ..], " \t");
    const dfs: u8 = if (rest.len == 0)
        DFS_UNSET
    else if (std.mem.eql(u8, rest, "DFS-FCC"))
        DFS_FCC
    else if (std.mem.eql(u8, rest, "DFS-ETSI"))
        DFS_ETSI
    else if (std.mem.eql(u8, rest, "DFS-JP"))
        DFS_JP
    else
        return error.Malformed;
    return .{ .alpha2 = .{ std.ascii.toUpper(name[0]), std.ascii.toUpper(name[1]) }, .dfs_region = dfs, .first = 0, .n = 0 };
}

/// "(start - end @ bw), (power)[, (cac)][, FLAG...]": the band in MHz,
/// the power in dBm or mW (and an antenna gain in dBi before it, or
/// N/A), the time to listen for radar in ms.
fn ruleLine(l: []const u8) Error!Rule {
    var at: usize = 0;
    const band = try group(l, &at);
    const at_sign = std.mem.indexOfScalar(u8, band, '@') orelse return error.Malformed;
    const dash = std.mem.indexOfScalar(u8, band[0..at_sign], '-') orelse return error.Malformed;
    var r: Rule = .{
        .start = try thousandths(band[0..dash]),
        .end = try thousandths(band[dash + 1 .. at_sign]),
        .max_bw = try thousandths(band[at_sign + 1 ..]),
        .eirp = 0,
    };
    if (r.end <= r.start or r.max_bw == 0) return error.Malformed;
    try comma(l, &at);
    const power = try group(l, &at);
    if (std.mem.indexOfScalar(u8, power, ',')) |c| {
        const gain = std.mem.trim(u8, power[0..c], " \t");
        if (!std.mem.eql(u8, gain, "N/A")) r.ant_gain = try hundredths(gain);
        r.eirp = try eirpOf(power[c + 1 ..]);
    } else r.eirp = try eirpOf(power);
    while (at < l.len) {
        try comma(l, &at);
        if (at < l.len and l[at] == '(') {
            const cac = try group(l, &at);
            r.cac_ms = std.fmt.parseInt(u32, std.mem.trim(u8, cac, " \t"), 10) catch return error.Malformed;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, l, at, ',') orelse l.len;
        const word = std.mem.trim(u8, l[at..end], " \t");
        at = end;
        if (std.mem.startsWith(u8, word, "wmmrule=")) continue;
        r.flags |= for (flag_names) |f| {
            if (std.mem.eql(u8, f[0], word)) break f[1];
        } else return error.Malformed;
    }
    return r;
}

/// The text inside the parentheses at `at.*` (spaces before them
/// skipped), `at.*` moved past them.
fn group(l: []const u8, at: *usize) Error![]const u8 {
    while (at.* < l.len and (l[at.*] == ' ' or l[at.*] == '\t')) at.* += 1;
    if (at.* >= l.len or l[at.*] != '(') return error.Malformed;
    const close = std.mem.indexOfScalarPos(u8, l, at.*, ')') orelse return error.Malformed;
    const inside = l[at.* + 1 .. close];
    at.* = close + 1;
    return inside;
}

fn comma(l: []const u8, at: *usize) Error!void {
    while (at.* < l.len and (l[at.*] == ' ' or l[at.*] == '\t')) at.* += 1;
    if (at.* >= l.len or l[at.*] != ',') return error.Malformed;
    at.* += 1;
    while (at.* < l.len and (l[at.*] == ' ' or l[at.*] == '\t')) at.* += 1;
}

/// A power in dBm ("20", "23.5", "20 dBm") or mW ("100 mW", "100mW") in
/// mBm: 100 times 10·log10 of the milliwatts, rounded down as `db2fw.py`
/// stores it.
fn eirpOf(s: []const u8) Error!u32 {
    const t = std.mem.trim(u8, s, " \t");
    if (std.mem.endsWith(u8, t, "mW")) {
        const mw = try thousandths(t[0 .. t.len - 2]);
        if (mw < 1000) return error.Malformed;
        const dbm = 10.0 * std.math.log10(@as(f64, @floatFromInt(mw)) / 1000.0);
        return @intFromFloat(@trunc(dbm * 100.0));
    }
    const dbm = if (std.mem.endsWith(u8, t, "dBm")) t[0 .. t.len - 3] else t;
    return hundredths(dbm);
}

/// A decimal number ("2483.5") times 1000; at most three decimals.
fn thousandths(s: []const u8) Error!u32 {
    return scaled(s, 3);
}

/// A decimal number times 100; at most two decimals.
fn hundredths(s: []const u8) Error!u32 {
    return scaled(s, 2);
}

fn scaled(s: []const u8, comptime digits: u5) Error!u32 {
    const t = std.mem.trim(u8, s, " \t");
    const dot = std.mem.indexOfScalar(u8, t, '.') orelse t.len;
    if (dot == 0) return error.Malformed;
    var v: u64 = std.fmt.parseInt(u32, t[0..dot], 10) catch return error.Malformed;
    const frac = if (dot < t.len) t[dot + 1 ..] else "";
    if (dot < t.len and frac.len == 0) return error.Malformed;
    if (frac.len > digits) return error.Malformed;
    for (0..digits) |k| {
        v *= 10;
        if (k < frac.len) {
            if (!std.ascii.isDigit(frac[k])) return error.Malformed;
            v += frac[k] - '0';
        }
    }
    return std.math.cast(u32, v) orelse error.Malformed;
}

/// Whether a rule goes into the table: one for outdoors only (`NO-INDOOR`)
/// does not, as `db2fw.py` leaves it out of Linux's `regulatory.db`
/// (cfg80211 has no such flag to hold a radio to).
pub fn kept(r: Rule) bool {
    return r.flags & RRF.NO_INDOOR == 0;
}

/// The table `parse` read, as a Zig source file the kernel builds in:
/// `Rule`, `Country` and `countries`, every country of the database but
/// the world's ("00", which the kernel builds in as Linux builds it in),
/// with the rules `kept` keeps.
pub fn writeTable(w: *std.Io.Writer, countries: []const Country, rules: []const Rule, header: []const u8) std.Io.Writer.Error!void {
    try w.print("{s}\n", .{header});
    try w.writeAll(
        \\pub const Rule = struct { start: u32, end: u32, max_bw: u32, ant_gain: u32 = 0, eirp: u32, flags: u32 = 0, cac_ms: u32 = 0 };
        \\pub const Country = struct { alpha2: [2]u8, dfs_region: u8, rules: []const Rule };
        \\
        \\pub const countries = [_]Country{
        \\
    );
    for (countries) |c| {
        if (std.mem.eql(u8, &c.alpha2, "00")) continue;
        try w.print("    .{{ .alpha2 = \"{s}\".*, .dfs_region = {d}, .rules = &.{{\n", .{ &c.alpha2, c.dfs_region });
        for (rules[c.first..][0..c.n]) |r| if (kept(r)) {
            try w.print("        .{{ .start = {d}, .end = {d}, .max_bw = {d}, .ant_gain = {d}, .eirp = {d}, .flags = 0x{x}, .cac_ms = {d} }},\n", .{ r.start, r.end, r.max_bw, r.ant_gain, r.eirp, r.flags, r.cac_ms });
        };
        try w.writeAll("    } },\n");
    }
    try w.writeAll("};\n");
}
