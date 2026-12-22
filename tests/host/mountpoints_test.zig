//! Host tests of the mount points' index (`src/kernel/mountpoints.zig`):
//! the one cache line that tells a path walk whether a name is a mount
//! point.

const std = @import("std");
const mountpoints = @import("vfs").mountpoints;

const Index = mountpoints.Index(24);
const keyOf = mountpoints.keyOf;

/// The slots `ix` points to for `path`, a bit each; 0 if its filter says
/// there is none.
fn slotsFor(ix: *const Index, path: []const u8) u32 {
    const key = keyOf(path);
    if (!ix.mayHold(key)) return 0;
    var found: u32 = 0;
    var at = ix.next(key, 0);
    while (at) |i| : (at = ix.next(key, i + 1)) found |= @as(u32, 1) << @intCast(i);
    return found;
}

test "mount points: the index is one cache line for walks, two with the writers' part" {
    try std.testing.expectEqual(64, @alignOf(Index));
    try std.testing.expectEqual(128, @sizeOf(Index));
    try std.testing.expectEqual(0, @offsetOf(Index, "line"));
    try std.testing.expect(@offsetOf(Index, "busy") >= 60);
}

test "mount points: a key's tag is never 0, and a key is the path's alone" {
    var prng = std.Random.DefaultPrng.init(82);
    const random = prng.random();
    var buf: [64]u8 = undefined;
    for (0..20000) |_| {
        const n = random.uintLessThan(usize, buf.len + 1);
        random.bytes(buf[0..n]);
        const key = keyOf(buf[0..n]);
        try std.testing.expect(key.tag != 0);
        const again = keyOf(buf[0..n]);
        try std.testing.expectEqual(key.bit, again.bit);
        try std.testing.expectEqual(key.tag, again.tag);
    }
    // Every length a key is read at, down to none.
    for ([_][]const u8{ "", "/", "/a", "/ab", "/abc", "/abcd", "/abcde", "/abcdef", "/abcdefg", "/abcdefgh" }) |path| {
        try std.testing.expect(keyOf(path).tag != 0);
    }
    // The bytes before the last eight are not in it; the length is.
    try std.testing.expectEqual(keyOf("/a/12345678"), keyOf("/b/12345678"));
    try std.testing.expect(!std.meta.eql(keyOf("/a/12345678"), keyOf("/aa/12345678")));
}

test "mount points: the bytes of a word that are a tag, and no others" {
    var prng = std.Random.DefaultPrng.init(8);
    const random = prng.random();
    for (0..50000) |round| {
        var bytes: [8]u8 = undefined;
        random.bytes(&bytes);
        // Mostly few different values, so that tags are often there, next
        // to each other, and one apart (where a borrow would show).
        if (round % 2 == 0) for (&bytes) |*b| {
            b.* = random.uintLessThan(u8, 4) +% @as(u8, if (round % 4 == 0) 0xfe else 0x7e);
        };
        const tag = if (round % 3 == 0) random.int(u8) else bytes[random.uintLessThan(usize, 8)];
        var want: u64 = 0;
        for (bytes, 0..) |b, i| {
            if (b == tag) want |= @as(u64, 0x80) << @intCast(i * 8);
        }
        try std.testing.expectEqual(want, mountpoints.sameBytes(std.mem.readInt(u64, &bytes, .little), tag));
    }
}

test "mount points: every slot of a full table is found, and none once it is removed" {
    var ix: Index = .{};
    var paths: [24][16]u8 = undefined;
    var names: [24][]const u8 = undefined;
    for (&paths, &names, 0..) |*buf, *name, i| {
        name.* = try std.fmt.bufPrint(buf, "/mnt/m{d}", .{i});
        ix.add(i, keyOf(name.*));
    }
    try std.testing.expectEqual(0xffffff, ix.live());
    for (names, 0..) |name, i| {
        try std.testing.expect(slotsFor(&ix, name) & @as(u32, 1) << @intCast(i) != 0);
    }
    // Removed in another order than added: each is gone, the rest stay.
    const order = [_]usize{ 5, 23, 0, 12, 7, 8, 16, 15, 1, 22, 2, 21, 3, 20, 4, 19, 6, 18, 9, 17, 10, 14, 11, 13 };
    for (order, 0..) |i, done| {
        ix.remove(i);
        try std.testing.expectEqual(0, ix.live() >> @intCast(i) & 1);
        try std.testing.expectEqual(0, slotsFor(&ix, names[i]) >> @intCast(i) & 1);
        for (order[done + 1 ..]) |left| {
            try std.testing.expect(slotsFor(&ix, names[left]) & @as(u32, 1) << @intCast(left) != 0);
        }
    }
    // Nothing is left of them: the line is as it was.
    try std.testing.expectEqual(0, ix.live());
    for (&ix.line.filter) |*word| try std.testing.expectEqual(0, word.load(.monotonic));
    for (&ix.line.tags) |*word| try std.testing.expectEqual(0, word.load(.monotonic));
}

test "mount points: mounts with one key share its bit, which stays until the last is gone" {
    var ix: Index = .{};
    const key = keyOf("/again");
    ix.add(3, key);
    ix.add(9, key);
    ix.add(20, key);
    try std.testing.expectEqual(@as(u32, 1 << 3 | 1 << 9 | 1 << 20), slotsFor(&ix, "/again"));
    try std.testing.expectEqual(9, ix.next(key, 4));
    try std.testing.expectEqual(9, ix.next(key, 9));
    try std.testing.expectEqual(20, ix.next(key, 10));
    try std.testing.expectEqual(null, ix.next(key, 21));
    try std.testing.expectEqual(null, ix.next(key, 24));
    ix.remove(9);
    try std.testing.expectEqual(@as(u32, 1 << 3 | 1 << 20), slotsFor(&ix, "/again"));
    ix.remove(3);
    ix.remove(20);
    try std.testing.expectEqual(0, slotsFor(&ix, "/again"));
    try std.testing.expect(!ix.mayHold(key));
}

/// What a Debian install has mounted: the boot's mounts and the tree's.
const debian_mounts = [_][]const u8{
    "/",                   "/tmp",                "/dev",                    "/dev/pts", "/proc",
    "/sys",                "/sys/fs/cgroup",      "/root",                   "/home",    "/var/lib/debian/proc",
    "/var/lib/debian/sys", "/var/lib/debian/dev", "/var/lib/debian/dev/pts",
};

/// Paths walks go through that are no mount points.
const other_paths = [_][]const u8{
    "/usr",                "/bin",                    "/lib",                                "/lib64",                      "/etc",                "/var",           "/run",            "/opt",
    "/srv",                "/mnt",                    "/boot",                               "/sbin",                       "/test",               "/usr/bin",       "/usr/lib",        "/usr/share",
    "/usr/sbin",           "/usr/local",              "/usr/include",                        "/usr/lib/x86_64-linux-gnu",   "/etc/passwd",         "/etc/group",     "/etc/hosts",      "/etc/resolv.conf",
    "/etc/ld.so.cache",    "/var/lib",                "/var/lib/dpkg",                       "/var/lib/dpkg/status",        "/var/lib/dpkg/info",  "/var/cache",     "/var/log",        "/var/tmp",
    "/var/lib/debian",     "/var/lib/debian/usr",     "/var/lib/debian/etc",                 "/var/lib/debian/bin",         "/var/lib/debian/var", "/dev/null",      "/dev/zero",       "/dev/tty",
    "/dev/urandom",        "/dev/pts/0",              "/proc/self",                          "/proc/self/maps",             "/proc/meminfo",       "/proc/1",        "/sys/fs",         "/sys/devices",
    "/sys/devices/system", "/sys/devices/system/cpu", "/home/user",                          "/home/user/.bashrc",          "/root/.profile",      "/tmp/a",         "/tmp/x/y/z",      "/bin/sh",
    "/usr/bin/dpkg",       "/usr/bin/apt",            "/usr/lib/x86_64-linux-gnu/libc.so.6", "/lib64/ld-linux-x86-64.so.2", "/usr/share/zoneinfo", "/usr/share/doc", "/usr/lib/locale", "/etc/apt/sources.list",
};

test "mount points: with a Debian tree's mounts, the names of a walk that are none read no slot" {
    var ix: Index = .{};
    for (debian_mounts, 0..) |path, i| ix.add(i, keyOf(path));
    for (debian_mounts, 0..) |path, i| {
        try std.testing.expect(slotsFor(&ix, path) & @as(u32, 1) << @intCast(i) != 0);
    }
    var past_filter: usize = 0;
    var to_a_slot: usize = 0;
    for (other_paths) |path| {
        if (ix.mayHold(keyOf(path))) past_filter += 1;
        if (slotsFor(&ix, path) != 0) to_a_slot += 1;
    }
    // 13 bits of 256 are set: about one name in twenty goes on to the
    // tags, and next to none from there to a slot.
    try std.testing.expect(past_filter <= other_paths.len / 8);
    try std.testing.expectEqual(0, to_a_slot);
}

test "mount points: the keys of paths of one length are spread as chance would spread them" {
    var prng = std.Random.DefaultPrng.init(1);
    const random = prng.random();
    for ([_]usize{ 2, 3, 4, 5, 6, 7, 8, 9, 12, 20, 40 }) |len| {
        var seen: [65536]u16 = @splat(0);
        var bits: [256]u32 = @splat(0);
        var buf: [40]u8 = undefined;
        @memcpy(&buf, "/var/lib/debian/usr/share/doc/something/");
        // Lower-case names that differ in their last four letters at most.
        const count: usize = if (len == 2) 26 else if (len == 3) 26 * 26 else 5000;
        for (0..count) |n| {
            if (len == 2) buf[1] = 'a' + @as(u8, @intCast(n));
            if (len == 3) {
                buf[1] = 'a' + @as(u8, @intCast(n / 26));
                buf[2] = 'a' + @as(u8, @intCast(n % 26));
            }
            if (len > 3) for (buf[@max(1, len - 4)..len]) |*c| {
                c.* = 'a' + random.uintLessThan(u8, 26);
            };
            const key = keyOf(buf[0..len]);
            seen[@as(u16, key.bit) << 8 | key.tag] += 1;
            bits[key.bit] += 1;
        }
        var same: usize = 0;
        for (seen) |s| same += @as(usize, s) * (s -| 1) / 2;
        var most: u32 = 0;
        for (bits) |b| most = @max(most, b);
        // 5000 keys of 65280: about 190 pairs by chance, and as many more
        // as names were drawn twice (most of four letters, about 30; of
        // three, about 700); 20 keys to a bit.
        if (len > 3) try std.testing.expect(same < @as(usize, if (len == 4) 1300 else 320));
        if (len > 3) try std.testing.expect(most < 60);
        if (len <= 3) try std.testing.expect(same < 12);
    }
}

test "mount points: a mount that stays is found by readers while others come and go" {
    const Shared = struct {
        ix: Index = .{},
        stop: std.atomic.Value(bool) = .init(false),
        missed: std.atomic.Value(u32) = .init(0),
        looks: std.atomic.Value(u64) = .init(0),

        fn read(sh: *@This()) void {
            var n: u64 = 0;
            while (!sh.stop.load(.acquire)) : (n += 1) {
                if (slotsFor(&sh.ix, "/proc") & 1 << 4 == 0) _ = sh.missed.fetchAdd(1, .monotonic);
                if (sh.ix.live() & 1 << 4 == 0) _ = sh.missed.fetchAdd(1, .monotonic);
            }
            _ = sh.looks.fetchAdd(n, .monotonic);
        }

        fn write(sh: *@This(), first: usize) void {
            var buf: [24]u8 = undefined;
            var round: usize = 0;
            while (round < 100000) : (round += 1) {
                // Slots of its own, keys of every bit and tag in turn.
                const i = first + round % 4;
                const path = std.fmt.bufPrint(&buf, "/m/{d}", .{round *% 2654435761}) catch unreachable;
                sh.ix.add(i, keyOf(path));
                if (slotsFor(&sh.ix, path) >> @intCast(i) & 1 == 0) _ = sh.missed.fetchAdd(1, .monotonic);
                sh.ix.remove(i);
            }
        }
    };
    var sh: Shared = .{};
    sh.ix.add(4, keyOf("/proc"));
    var readers: [2]std.Thread = undefined;
    for (&readers) |*t| t.* = try std.Thread.spawn(.{}, Shared.read, .{&sh});
    const w1 = try std.Thread.spawn(.{}, Shared.write, .{ &sh, 8 });
    const w2 = try std.Thread.spawn(.{}, Shared.write, .{ &sh, 16 });
    w1.join();
    w2.join();
    sh.stop.store(true, .release);
    for (readers) |t| t.join();
    try std.testing.expectEqual(0, sh.missed.load(.monotonic));
    try std.testing.expect(sh.looks.load(.monotonic) != 0);
    // What is left is the one that stayed.
    try std.testing.expectEqual(1 << 4, sh.ix.live());
    try std.testing.expectEqual(@as(u32, 1 << 4), slotsFor(&sh.ix, "/proc"));
}

/// What a kernel gives `Index.quiet` and `Index.wake`, counting: wrong if
/// the index is taken when either is called, or `wake` is not given what
/// the `quiet` before it returned.
const Quiet = struct {
    var ix: *Index = undefined;
    var quiets: u32 = 0;
    var wakes: u32 = 0;
    var wrong: u32 = 0;

    fn quiet() u64 {
        if (ix.busy.load(.monotonic) or quiets != wakes) wrong += 1;
        quiets += 1;
        return 0x5a00 + quiets;
    }

    fn wake(token: u64) void {
        if (ix.busy.load(.monotonic) or token != 0x5a00 + quiets or wakes + 1 != quiets) wrong += 1;
        wakes += 1;
    }
};

test "mount points: every write is made between quiet and wake, the index taken only between them" {
    var ix: Index = .{ .quiet = Quiet.quiet, .wake = Quiet.wake };
    Quiet.ix = &ix;
    Quiet.quiets = 0;
    Quiet.wakes = 0;
    Quiet.wrong = 0;
    ix.add(3, keyOf("/proc"));
    ix.add(5, keyOf("/tmp"));
    try std.testing.expectEqual(@as(u32, 1 << 3), slotsFor(&ix, "/proc"));
    ix.remove(3);
    try std.testing.expectEqual(@as(u32, 0), slotsFor(&ix, "/proc"));
    try std.testing.expectEqual(@as(u32, 1 << 5), slotsFor(&ix, "/tmp"));
    try std.testing.expectEqual(@as(u32, 3), Quiet.quiets);
    try std.testing.expectEqual(@as(u32, 3), Quiet.wakes);
    try std.testing.expectEqual(@as(u32, 0), Quiet.wrong);
    try std.testing.expect(!ix.busy.load(.monotonic));
}
