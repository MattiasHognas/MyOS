//! Host tests for what a name lookup reads and writes (`app/dns_text.zig`).

const std = @import("std");
const d = @import("dns_text");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "dns text: /etc/hosts" {
    const hosts =
        \\# the machine itself
        \\127.0.0.1   localhost loopback   # two names
        \\::1         localhost ip6-localhost
        \\10.1.2.3    gateway.example Gateway
        \\not-an-address broken
        \\10.9.9.9
    ;
    try expectEqual([4]u8{ 127, 0, 0, 1 }, d.hostsLookup(hosts, "localhost").?);
    try expectEqual([4]u8{ 127, 0, 0, 1 }, d.hostsLookup(hosts, "LOOPBACK").?);
    try expectEqual([4]u8{ 10, 1, 2, 3 }, d.hostsLookup(hosts, "gateway").?); // no case in names
    try expectEqual([4]u8{ 10, 1, 2, 3 }, d.hostsLookup(hosts, "gateway.example").?);
    try expect(d.hostsLookup(hosts, "ip6-localhost") == null); // an address of another kind
    try expect(d.hostsLookup(hosts, "broken") == null);
    try expect(d.hostsLookup(hosts, "two") == null); // in a comment
    try expect(d.hostsLookup(hosts, "10.9.9.9") == null); // an address is no name
    try expect(d.hostsLookup("", "localhost") == null);
}

test "dns text: /etc/resolv.conf" {
    try expectEqual([4]u8{ 10, 0, 2, 3 }, d.nameserver("# From the network's configuration (DHCP).\nnameserver 10.0.2.3\n").?);
    try expectEqual([4]u8{ 1, 1, 1, 1 }, d.nameserver("search example\nnameserver fe80::1\nnameserver\t1.1.1.1 # the second\nnameserver 8.8.8.8\n").?);
    try expect(d.nameserver("# No name server is known: the network has not been told of one.\n") == null);
    try expect(d.nameserver("#nameserver 10.0.2.3\nnameservers 10.0.2.3\n") == null);
    try expect(d.nameserver("") == null);
}

test "dns text: the question" {
    var buf: [512]u8 = undefined;
    const n = d.buildQuery(&buf, 0xBEEF, "myos.test").?;
    const want = [_]u8{ 0xBE, 0xEF, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0 } ++ "\x04myos\x04test\x00".* ++ [_]u8{ 0, 1, 0, 1 };
    try std.testing.expectEqualSlices(u8, &want, buf[0..n]);
    // A dot at the end is the same name.
    try expectEqual(n, d.buildQuery(&buf, 0xBEEF, "myos.test.").?);
    // What no question can carry.
    try expect(d.buildQuery(&buf, 1, "") == null);
    try expect(d.buildQuery(&buf, 1, ".") == null);
    try expect(d.buildQuery(&buf, 1, "a..b") == null);
    try expect(d.buildQuery(&buf, 1, ".a") == null);
    const label64: [64]u8 = @splat('a');
    const label63: [63]u8 = @splat('a');
    try expect(d.buildQuery(&buf, 1, &(label64 ++ ".test".*)) == null);
    try expect(d.buildQuery(&buf, 1, &(label63 ++ ".test".*)) != null);
    // 254 bytes in all: one too many.
    var long: [254]u8 = undefined;
    for (&long, 0..) |*c, i| c.* = if (i % 9 == 8) '.' else 'a';
    long[253] = 'a';
    try expect(d.buildQuery(&buf, 1, &long) == null);
    try expect(d.buildQuery(&buf, 1, long[0..253]) != null);
    try expect(d.buildQuery(buf[0..20], 1, "myos.test") == null); // no room
}

/// An answer to the question for `name` numbered `id`, with `records`
/// after the question as they are.
fn answerTo(buf: []u8, id: u16, name: []const u8, flags: [2]u8, answers: u16, records: []const u8) []const u8 {
    const q = d.buildQuery(buf, id, name).?;
    buf[2] = flags[0];
    buf[3] = flags[1];
    std.mem.writeInt(u16, buf[6..8], answers, .big);
    @memcpy(buf[q..][0..records.len], records);
    return buf[0 .. q + records.len];
}

test "dns text: the answer" {
    var buf: [512]u8 = undefined;
    const a_record = [_]u8{ 0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 1, 2, 3 };
    try expectEqual(d.Answer{ .address = .{ 10, 1, 2, 3 } }, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x80 }, 1, &a_record), 7));
    // An alias first, then the address of what it names; and a record of
    // another kind between them.
    const alias = [_]u8{ 0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, 6, 3, 'w', 'w', 'w', 0xC0, 12 };
    const text = [_]u8{ 0xC0, 12, 0, 16, 0, 1, 0, 0, 0, 60, 0, 3, 2, 'h', 'i' };
    const second = [_]u8{ 0xC0, 0x2B, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 7 };
    try expectEqual(d.Answer{ .address = .{ 192, 0, 2, 7 } }, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x80 }, 3, &(alias ++ text ++ second)), 7));
    // No such name; a server that failed; no error and no address.
    try expectEqual(d.Answer.no_such_name, d.parseAnswer(answerTo(&buf, 7, "nowhere.test", .{ 0x81, 0x83 }, 0, ""), 7));
    try expectEqual(d.Answer.try_again, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x82 }, 0, ""), 7));
    try expectEqual(d.Answer.try_again, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x85 }, 0, ""), 7));
    try expectEqual(d.Answer.no_such_name, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x80 }, 0, ""), 7));
    try expectEqual(d.Answer.no_such_name, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x80 }, 1, &text), 7));
    // Not ours: another number, a question, too short.
    try expectEqual(d.Answer.not_ours, d.parseAnswer(answerTo(&buf, 8, "myos.test", .{ 0x81, 0x80 }, 1, &a_record), 7));
    try expectEqual(d.Answer.not_ours, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x01, 0x00 }, 1, &a_record), 7));
    try expectEqual(d.Answer.not_ours, d.parseAnswer(buf[0..11], 7));
    // Damaged: it says there are records it does not have, a record that
    // runs out of the message, an address of the wrong length.
    // (The address is found before the missing second record is missed.)
    try expectEqual(d.Answer{ .address = .{ 10, 1, 2, 3 } }, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x80 }, 2, &a_record), 7));
    try expectEqual(d.Answer.not_ours, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x80 }, 2, &text), 7));
    try expectEqual(d.Answer.not_ours, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x80 }, 1, a_record[0..14]), 7));
    const odd = [_]u8{ 0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 3, 10, 1, 2 };
    try expectEqual(d.Answer.no_such_name, d.parseAnswer(answerTo(&buf, 7, "myos.test", .{ 0x81, 0x80 }, 1, &odd), 7));
}

test "dns text: no answer, however damaged, reads outside itself" {
    var buf: [512]u8 = undefined;
    const a_record = [_]u8{ 0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 10, 1, 2, 3 };
    const good = answerTo(&buf, 7, "myos.test", .{ 0x81, 0x80 }, 1, &a_record);
    var prng = std.Random.DefaultPrng.init(0x0D15EA5E);
    const r = prng.random();
    var copy: [512]u8 = undefined;
    for (0..20_000) |_| {
        @memcpy(copy[0..good.len], good);
        for (0..1 + r.uintLessThan(usize, 4)) |_| copy[r.uintLessThan(usize, good.len)] = r.int(u8);
        const len = r.uintAtMost(usize, good.len);
        // (An index out of range would stop the test here: it is built with checks.)
        _ = d.parseAnswer(copy[0..len], 7);
    }
}
