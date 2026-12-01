//! What looking a name up reads and writes as bytes: the lines of
//! `/etc/hosts` and `/etc/resolv.conf`, a question to a name server and
//! its answer (RFC 1035). No system calls: tested on the host
//! (`tests/host/dns_text_test.zig`). The asking itself is `util.resolve`.

const std = @import("std");

fn parseIp4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&out) |*byte| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        for (part) |c| if (c < '0' or c > '9') return null;
        byte.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return out;
}

/// The lines of a configuration file without their comments (`#` to the
/// end of the line), each as its words.
fn words(line: []const u8) std.mem.TokenIterator(u8, .any) {
    const end = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
    return std.mem.tokenizeAny(u8, line[0..end], " \t\r");
}

/// The IPv4 address `/etc/hosts` (its text in `hosts`) gives `name`: the
/// first line that has it among its names, whatever the case of its
/// letters. Lines with other kinds of address are passed over.
pub fn hostsLookup(hosts: []const u8, name: []const u8) ?[4]u8 {
    var lines = std.mem.splitScalar(u8, hosts, '\n');
    while (lines.next()) |line| {
        var it = words(line);
        const addr = parseIp4(it.next() orelse continue) orelse continue;
        while (it.next()) |one| {
            if (std.ascii.eqlIgnoreCase(one, name)) return addr;
        }
    }
    return null;
}

/// The first name server `/etc/resolv.conf` (its text in `conf`) names
/// with an IPv4 address.
pub fn nameserver(conf: []const u8) ?[4]u8 {
    var lines = std.mem.splitScalar(u8, conf, '\n');
    while (lines.next()) |line| {
        var it = words(line);
        if (!std.mem.eql(u8, it.next() orelse continue, "nameserver")) continue;
        if (parseIp4(it.next() orelse continue)) |addr| return addr;
    }
    return null;
}

const HEADER = 12;
const TYPE_A = 1;
const TYPE_CNAME = 5;
const CLASS_IN = 1;

/// A question for the IPv4 address of `name`, numbered `id`, with
/// recursion asked for, into `buf`; its length. Null if `name` is not a
/// name a question can carry (a label empty or over 63 bytes, the whole
/// over 253), or `buf` is too small.
pub fn buildQuery(buf: []u8, id: u16, name: []const u8) ?usize {
    const trimmed = if (name.len != 0 and name[name.len - 1] == '.') name[0 .. name.len - 1] else name;
    if (trimmed.len == 0 or trimmed.len > 253) return null;
    if (buf.len < HEADER + trimmed.len + 2 + 4) return null;
    @memset(buf[0..HEADER], 0);
    std.mem.writeInt(u16, buf[0..2], id, .big);
    buf[2] = 0x01; // recursion desired
    buf[5] = 1; // one question
    var at: usize = HEADER;
    var labels = std.mem.splitScalar(u8, trimmed, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return null;
        buf[at] = @intCast(label.len);
        @memcpy(buf[at + 1 ..][0..label.len], label);
        at += 1 + label.len;
    }
    buf[at] = 0;
    std.mem.writeInt(u16, buf[at + 1 ..][0..2], TYPE_A, .big);
    std.mem.writeInt(u16, buf[at + 3 ..][0..2], CLASS_IN, .big);
    return at + 5;
}

/// What a DNS answer says of the name asked for.
pub const Answer = union(enum) {
    /// The name's address (the first one the answer has).
    address: [4]u8,
    /// The server says there is no such name, or the name has no IPv4
    /// address.
    no_such_name,
    /// The server could not say (it failed, or refused): another try, or
    /// another server, might.
    try_again,
    /// Not an answer to the question numbered so: something else that
    /// came to the socket, or damaged. To be passed over.
    not_ours,
};

/// Where the name at `msg[at]` ends (the index after it); null if it
/// runs out of the message. A pointer (compression) ends a name.
fn skipName(msg: []const u8, start: usize) ?usize {
    var at = start;
    while (at < msg.len) {
        const len = msg[at];
        if (len == 0) return at + 1;
        if (len & 0xC0 == 0xC0) return if (at + 2 <= msg.len) at + 2 else null;
        if (len & 0xC0 != 0) return null;
        at += 1 + @as(usize, len);
    }
    return null;
}

/// What the message `msg` answers to the question numbered `id`. The
/// records are not matched against the name asked for: a recursive
/// server answers the question it was asked, with the aliases (CNAME) on
/// the way, and the first address among them is the answer. Everything
/// is checked against the message's length.
pub fn parseAnswer(msg: []const u8, id: u16) Answer {
    if (msg.len < HEADER) return .not_ours;
    if (std.mem.readInt(u16, msg[0..2], .big) != id) return .not_ours;
    if (msg[2] & 0x80 == 0) return .not_ours; // a question, not an answer
    const rcode = msg[3] & 0x0F;
    if (rcode == 3) return .no_such_name;
    if (rcode != 0) return .try_again;
    const questions = std.mem.readInt(u16, msg[4..6], .big);
    const answers = std.mem.readInt(u16, msg[6..8], .big);
    var at: usize = HEADER;
    for (0..questions) |_| {
        at = skipName(msg, at) orelse return .not_ours;
        at += 4;
        if (at > msg.len) return .not_ours;
    }
    for (0..answers) |_| {
        at = skipName(msg, at) orelse return .not_ours;
        if (at + 10 > msg.len) return .not_ours;
        const rtype = std.mem.readInt(u16, msg[at..][0..2], .big);
        const class = std.mem.readInt(u16, msg[at + 2 ..][0..2], .big);
        const len: usize = std.mem.readInt(u16, msg[at + 8 ..][0..2], .big);
        at += 10;
        if (at + len > msg.len) return .not_ours;
        if (rtype == TYPE_A and class == CLASS_IN and len == 4) return .{ .address = msg[at..][0..4].* };
        at += len;
    }
    // No error and no address: the name is there, without one.
    return .no_such_name;
}
