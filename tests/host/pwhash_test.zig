//! Host tests for the password hashes `login` checks (`app/pwhash.zig`),
//! against hashes Debian's own tools wrote: `chpasswd` of Debian 13
//! (trixie) with its defaults (yescrypt, `YESCRYPT_COST_FACTOR` 5) and
//! with `-c YESCRYPT -s 1` and `-c SHA512 [-s N]`, and OpenSSL's `passwd
//! -6`.

const std = @import("std");
const pw = @import("pwhash");

const gpa = std.testing.allocator;

const Vector = struct { password: []const u8, hash: []const u8 };

/// `printf 'tN:%s\n' PASSWORD | chpasswd` in debian:trixie.
const debian_default = [_]Vector{
    .{ .password = "correct horse", .hash = "$y$j9T$EzVpwfUdP6p069Kw70z2d1$pHhSZ4Brj8/5hpmz/o9i6nZV0N0sDZQWB1LApANzxH9" },
    .{ .password = "x", .hash = "$y$j9T$vmulKnGUWiWAx847fioJY.$9b20bexNcXawK/TehmQmOGszxdC3lj4W9SgKYgEgAh3" },
    .{ .password = "pässwörd", .hash = "$y$j9T$OSRT/U1B/yemo5kGaVBE11$SRMthOh3uv0qFobMdEg6iJ/z4cr4xdHFj.pEKE9/LX4" },
    .{ .password = "a-very-long-password-that-goes-on-and-on-past-sixty-four-bytes-of-length-for-sure-yes", .hash = "$y$j9T$nkuT4bsKa0gsxYkbY.icf1$np3zLoSOPJZNiNqZyFF50Fx1MFnJj.a.YNhmB/mwgR7" },
};

const others = [_]Vector{
    // chpasswd -c YESCRYPT -s 1: the smallest cost, without the pre-hash.
    .{ .password = "correct horse", .hash = "$y$j75$cIc6ti0e8I4j0b0.SS9YQ.$JRAipWAdDj7SDPch9/5MG.r5us4q/KrXrzK9tg7IWGA" },
    // chpasswd -c SHA512, with its default rounds and with -s 5000 and 1000.
    .{ .password = "correct horse", .hash = "$6$TkKAR4inMtHBWRv/$JRAdQhdM.pluLIDu1lqFWLJ2R4iMxZAiLoibxHMEWrxf92fXH6oM8cB6X1hlDs9y.OLki.qKmidsFUMXeC32f." },
    .{ .password = "x", .hash = "$6$UBqHgVIuDjr.Zw78$qmIvxk2xBpRejrEdvs0EPyM2MqJ5H1DOWBycFSEVCYpbB5cQ.tSrS833GWFGl0W/fB65lFmxhT1/Q7mF8RXc30" },
    .{ .password = "correct horse", .hash = "$6$rounds=1000$2MMR5bg08EOfkHeJ$3hN.pdlO3g1V9aSWRUwBXi1hm6/8ul2TRdkicW0qHcfytytHfiPbSA83cAgU0H35CVfuNMCTkdaZw5AtoGlFg0" },
    // openssl passwd -6 -salt saltstring 'Hello world!' (the
    // specification's own first example), and a salt cut at 16.
    .{ .password = "Hello world!", .hash = "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1" },
    .{ .password = "Hello world!", .hash = "$6$toolongsaltstrin$iGlL7EUUfzNQx59x3ydJZ.zXPMUu1dOynSEl/vcNhLlas77qD0DzRswhhB6LdrXTz250at0syAfUXra.XrxAI1" },
};

test "Debian's default hashes: yescrypt, cost 5" {
    for (debian_default) |v| {
        try std.testing.expect(pw.verify(gpa, v.password, v.hash));
        try std.testing.expect(!pw.verify(gpa, "wrong", v.hash));
    }
}

test "chpasswd's SHA-512 and smaller yescrypt, openssl's SHA-512" {
    for (others) |v| {
        try std.testing.expect(pw.verify(gpa, v.password, v.hash));
        try std.testing.expect(!pw.verify(gpa, "Correct horse", v.hash));
    }
}

test "one character changed in the stored hash is no match" {
    for (debian_default[0..1] ++ others) |v| {
        var h: [200]u8 = undefined;
        @memcpy(h[0..v.hash.len], v.hash);
        const last = &h[v.hash.len - 2];
        last.* = if (last.* == 'a') 'b' else 'a';
        try std.testing.expect(!pw.verify(gpa, v.password, h[0..v.hash.len]));
    }
}

test "locked, empty and unknown forms never match" {
    try std.testing.expect(!pw.verify(gpa, "", ""));
    try std.testing.expect(!pw.verify(gpa, "x", "!"));
    try std.testing.expect(!pw.verify(gpa, "x", "*"));
    try std.testing.expect(!pw.verify(gpa, "x", "!$y$j9T$vmulKnGUWiWAx847fioJY.$9b20bexNcXawK/TehmQmOGszxdC3lj4W9SgKYgEgAh3"));
    // MD5 crypt of "x" (`openssl passwd -1 -salt abc x`): not taken.
    try std.testing.expect(!pw.verify(gpa, "x", "$1$abc$OGyl6dDvZCDiGmIVbeuCq/"));
    try std.testing.expect(!pw.verify(gpa, "x", "$y$"));
    try std.testing.expect(!pw.verify(gpa, "x", "$6$"));
    try std.testing.expect(!pw.verify(gpa, "x", "$y$j9T$$"));
}

test "a yescrypt hash asking for more memory than allowed is not checked" {
    // chpasswd -c YESCRYPT -s 11: 1 GiB.
    try std.testing.expect(!pw.verify(gpa, "correct horse", "$y$jFT$oHTynoUniwacrrRcSNoKG1$bLlDe06sYst4oxym4ZGhSq6HmnBVhcBJI/rJNhttAs/"));
}

test "the account files" {
    const passwd =
        \\root:x:0:0:root:/root:/bin/bash
        \\# a comment
        \\damaged:x:1
        \\ana:x:1000:1000:Ana,,,:/home/ana:/bin/bash
        \\
    ;
    const p = pw.findPasswd(passwd, "ana").?;
    try std.testing.expectEqual(@as(u32, 1000), p.uid);
    try std.testing.expectEqualStrings("/home/ana", p.home);
    try std.testing.expectEqualStrings("/bin/bash", p.shell);
    try std.testing.expect(pw.findPasswd(passwd, "damaged") == null);
    try std.testing.expect(pw.findPasswd(passwd, "an") == null);

    const shadow = "root:*:20000:0:99999:7:::\nana:$6$x$y:20802:0:99999:7::20000:\n";
    const s = pw.findShadow(shadow, "ana").?;
    try std.testing.expectEqualStrings("$6$x$y", s.hash);
    try std.testing.expectEqual(@as(?u64, 20000), s.expire);
    try std.testing.expectEqual(@as(?u64, null), pw.findShadow(shadow, "root").?.expire);

    const group = "root:x:0:\nvideo:x:44:ana,bo\nseat:x:990:bo,ana\nanas:x:1001:anab\n";
    var gids: [8]u32 = undefined;
    const n = pw.memberOf(group, "ana", &gids);
    try std.testing.expectEqualSlices(u32, &.{ 44, 990 }, gids[0..n]);

    try std.testing.expect(pw.isUserName("ana"));
    try std.testing.expect(!pw.isUserName("ana:x"));
    try std.testing.expect(!pw.isUserName("-r"));
    try std.testing.expect(!pw.isUserName(""));
}

test "the test image's accounts: each password its hash's, a wrong one none" {
    // tests/image/passwords: the name and the password scripts/test-qemu.sh
    // types at the console's login; tests/image/etc/shadow: their hashes.
    const shadow = @embedFile("test_shadow");
    var lines = std.mem.splitScalar(u8, @embedFile("test_passwords"), '\n');
    var accounts: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse return error.NoPassword;
        const s = pw.findShadow(shadow, line[0..space]) orelse return error.NoAccount;
        try std.testing.expect(std.mem.startsWith(u8, s.hash, "$6$"));
        try std.testing.expect(pw.verify(gpa, line[space + 1 ..], s.hash));
        try std.testing.expect(!pw.verify(gpa, "wrong", s.hash));
        try std.testing.expectEqual(@as(?u64, null), s.expire);
        accounts += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), accounts);
}

test "a hash made as Debian's passwd makes it, which the password matches" {
    var salt: [16]u8 = undefined;
    for (&salt, 0..) |*b, i| b.* = @truncate(i * 17 + 3);
    var buf: [pw.YESCRYPT_LEN]u8 = undefined;
    const h = try pw.makeYescrypt(gpa, "correct horse", &salt, &buf);
    try std.testing.expectEqual(@as(usize, 73), h.len);
    try std.testing.expect(std.mem.startsWith(u8, h, "$y$j9T$"));
    try std.testing.expect(pw.verify(gpa, "correct horse", h));
    try std.testing.expect(!pw.verify(gpa, "correct horsE", h));
    // Another salt, another hash.
    salt[0] ^= 1;
    var other: [pw.YESCRYPT_LEN]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, h, try pw.makeYescrypt(gpa, "correct horse", &salt, &other)));
}

test "no password set, as opposed to a locked one" {
    const passwd = "root:x:0:0:root:/root:/bin/sh\nana:x:1000:1000::/home/ana:/bin/sh\nbo:*:1001:1001::/:/bin/sh\ncy::1002:1002::/:/bin/sh\n";
    const shadow = "ana:$6$x$y:20000:0:99999:7:::\n";
    try std.testing.expect(pw.noPassword(passwd, shadow, "root"));
    try std.testing.expect(pw.noPassword(passwd, "root::20000:0:99999:7:::\n", "root"));
    try std.testing.expect(!pw.noPassword(passwd, "root:*:20000:0:99999:7:::\n", "root"));
    try std.testing.expect(!pw.noPassword(passwd, shadow, "ana"));
    try std.testing.expect(!pw.noPassword(passwd, shadow, "bo"));
    try std.testing.expect(pw.noPassword(passwd, shadow, "cy"));
    try std.testing.expect(!pw.noPassword(passwd, shadow, "nobody"));
}

test "a password set: the line changed, or one added" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const before: pw.Files = .{ .passwd = "root::0:0:root:/root:/bin/sh\nana:x:1000:1000::/home/ana:/bin/sh\n", .shadow = "ana:$6$x$y:20000:0:99999:7:::\n", .group = "root:x:0:\n" };
    const after = try pw.setPassword(a, before, "root", "$6$new$hash", 20500);
    try std.testing.expectEqualStrings("root:x:0:0:root:/root:/bin/sh\nana:x:1000:1000::/home/ana:/bin/sh\n", after.passwd);
    try std.testing.expectEqualStrings("ana:$6$x$y:20000:0:99999:7:::\nroot:$6$new$hash:20500:0:99999:7:::\n", after.shadow);
    try std.testing.expectEqualStrings(before.group, after.group);
    const again = try pw.setPassword(a, after, "ana", "$6$other$h", 20501);
    try std.testing.expectEqualStrings("ana:$6$other$h:20501:0:99999:7:::\nroot:$6$new$hash:20500:0:99999:7:::\n", again.shadow);
}

test "MyOS's accounts carried into Debian's tree" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const mine: pw.Files = .{
        .passwd = "root:x:0:0:root:/root:/bin/sh\ntest:x:1000:1000:test:/home/test:/bin/sh\nlocked:x:1001:1001::/:/bin/sh\n",
        .shadow = "root:$6$r$root:20000:0:99999:7:::\ntest:$6$t$test:20000:0:99999:7:::\nlocked:!:20000:0:99999:7:::\n",
        .group = "root:x:0:\nvideo:x:44:test\ntest:x:1000:\n",
    };
    // As mmdebstrap leaves it: no /etc/shadow, root's password never set.
    const debian: pw.Files = .{
        .passwd = "root:*:0:0:root:/root:/bin/bash\ndaemon:*:1:1:daemon:/usr/sbin:/usr/sbin/nologin\n",
        .group = "root:x:0:\ndaemon:x:1:\nvideo:x:44:\n",
    };
    const c = try pw.carry(a, mine, debian);
    try std.testing.expectEqualStrings(
        "root:x:0:0:root:/root:/bin/bash\ndaemon:*:1:1:daemon:/usr/sbin:/usr/sbin/nologin\ntest:x:1000:1000:test:/home/test:/bin/sh\nlocked:x:1001:1001::/:/bin/sh\n",
        c.passwd,
    );
    try std.testing.expectEqualStrings("root:$6$r$root:20000:0:99999:7:::\ntest:$6$t$test:20000:0:99999:7:::\nlocked:!:20000:0:99999:7:::\n", c.shadow);
    try std.testing.expectEqualStrings("root:x:0:\ndaemon:x:1:\nvideo:x:44:test\ntest:x:1000:\n", c.group);
    // root's password from MyOS's: what login checks.
    try std.testing.expectEqualStrings("$6$r$root", pw.findShadow(c.shadow, "root").?.hash);

    // Carried again: nothing changes.
    const twice = try pw.carry(a, mine, c);
    try std.testing.expectEqualStrings(c.passwd, twice.passwd);
    try std.testing.expectEqualStrings(c.shadow, twice.shadow);
    try std.testing.expectEqualStrings(c.group, twice.group);

    // Debian's root with a password of its own (shadow): kept.
    const own: pw.Files = .{ .passwd = "root:x:0:0:root:/root:/bin/bash\n", .shadow = "root:$y$own:20000:0:99999:7:::\n", .group = "root:x:0:\n" };
    const kept = try pw.carry(a, mine, own);
    try std.testing.expectEqualStrings("$y$own", pw.findShadow(kept.shadow, "root").?.hash);

    // Debian's root:* in /etc/shadow (with Debian's passwd installed), and
    // MyOS's root with none set: none set in Debian's too, so the
    // console's login asks for one.
    const unset: pw.Files = .{ .passwd = "root:x:0:0:root:/root:/bin/sh\n", .group = "root:x:0:\n" };
    const shadowed: pw.Files = .{ .passwd = "root:x:0:0:root:/root:/bin/bash\n", .shadow = "root:*:20000:0:99999:7:::\n", .group = "root:x:0:\n" };
    const asks = try pw.carry(a, unset, shadowed);
    try std.testing.expectEqualStrings("", asks.shadow);
    try std.testing.expect(pw.noPassword(asks.passwd, asks.shadow, "root"));
    // A locked root of MyOS's leaves Debian's as it was.
    const locked: pw.Files = .{ .passwd = "root:x:0:0:root:/root:/bin/sh\n", .shadow = "root:!:20000:0:99999:7:::\n" };
    const same = try pw.carry(a, locked, debian);
    try std.testing.expect(std.mem.startsWith(u8, same.passwd, "root:*:"));
    try std.testing.expectEqualStrings("", same.shadow);

    // Debian's /etc/passwd over MyOS's /etc/shadow, which shows through
    // where the tree has none: root:* is what counts, and takes mine.
    const through: pw.Files = .{ .passwd = debian.passwd, .shadow = mine.shadow, .group = debian.group };
    const over = try pw.carry(a, mine, through);
    try std.testing.expect(std.mem.startsWith(u8, over.passwd, "root:x:0:0:root:/root:/bin/bash\n"));
    try std.testing.expectEqualStrings("$6$r$root", pw.findShadow(over.shadow, "root").?.hash);
    try std.testing.expect(pw.findPasswd(over.passwd, "test") != null);
}
