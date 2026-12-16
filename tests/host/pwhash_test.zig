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
