//! `/test/utimes <overlay> <lower>`: `utimensat` through an overlay whose
//! lower layer is the directory `<lower>` and whose top is a filesystem
//! that keeps times (the kernel's test lays it over a myfs volume read
//! cold). Times named and `UTIME_NOW`, `UTIME_OMIT` for one of them, on a
//! file of the lower layer not copied up yet and on it again once it is,
//! on a directory of the lower layer, on a link of it with
//! `AT_SYMLINK_NOFOLLOW` (the link's own) and without (what it leads
//! to): each read back through the overlay, and the lower layer's own
//! times not changed, to the nanosecond (as two looks at an image's file
//! some milliseconds apart give the same). Exits with 0, or with the number of the first
//! failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const cwd: u64 = @bitCast(@as(i64, abi.AT_FDCWD));

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

/// `dir ++ name` as a string, in `buf`.
fn join(buf: []u8, dir: []const u8, name: []const u8) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(buf, "{s}{s}", .{ dir, name }, 0) catch unreachable).ptr;
}

fn statOf(path: [*:0]const u8, flags: u64, check: u64) abi.Stat {
    var st: abi.Stat = .{};
    expect(lib.syscall6(Sys.newfstatat, cwd, @intFromPtr(path), @intFromPtr(&st), flags, 0, 0) == 0, check);
    return st;
}

fn utimensat(path: [*:0]const u8, times: ?*const [2]abi.TimeSpec, flags: u64) u64 {
    return lib.syscall6(Sys.utimensat, cwd, @intFromPtr(path), if (times) |t| @intFromPtr(t) else 0, flags, 0, 0);
}

fn same(a: abi.TimeSpec, b: abi.TimeSpec) bool {
    return a.sec == b.sec and a.nsec == b.nsec;
}

fn nanos(t: abi.TimeSpec) i64 {
    return t.sec * 1_000_000_000 + t.nsec;
}

fn wallNow() i64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, abi.CLOCK.REALTIME, @intFromPtr(&ts), 0);
    return nanos(ts);
}

/// The lower layer's `path` has the times `before` had (`AT_SYMLINK_NOFOLLOW`
/// in `flags` for a link's own).
fn untouched(path: [*:0]const u8, flags: u64, before: abi.Stat, check: u64) void {
    const now = statOf(path, flags, check);
    if (!same(now.atime, before.atime) or !same(now.mtime, before.mtime)) {
        lib.print("utimes: {s}: atime {d}.{d} -> {d}.{d}, mtime {d}.{d} -> {d}.{d}\n", .{ std.mem.span(path), before.atime.sec, before.atime.nsec, now.atime.sec, now.atime.nsec, before.mtime.sec, before.mtime.nsec, now.mtime.sec, now.mtime.nsec });
        lib.exit(check);
    }
}

pub fn main() noreturn {
    const args = lib.argv();
    expect(args.len == 3, 1);
    const over = std.mem.span(args[1]);
    const lower = std.mem.span(args[2]);
    var b: [6][96]u8 = undefined;
    const motd = join(&b[0], over, "/etc/motd");
    const lower_motd = join(&b[1], lower, "/etc/motd");
    const dir = join(&b[2], over, "/test");
    const lower_dir = join(&b[3], lower, "/test");
    // `/sbin` is a link to `usr/sbin` in the image.
    const link = join(&b[4], over, "/sbin");
    const lower_link = join(&b[5], lower, "/sbin");
    var tb: [2][96]u8 = undefined;
    const target = join(&tb[0], over, "/usr/sbin");
    const lower_target = join(&tb[1], lower, "/usr/sbin");

    const was_motd = statOf(lower_motd, 0, 2);
    const was_dir = statOf(lower_dir, 0, 3);
    const was_link = statOf(lower_link, abi.AT_SYMLINK_NOFOLLOW, 4);
    const was_target = statOf(lower_target, 0, 5);

    // The image's file, looked at twice some milliseconds apart with
    // nothing written: the same times, to the nanosecond (they are when
    // the system started, taken once).
    const pause: abi.TimeSpec = .{ .sec = 0, .nsec = 5_000_000 };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&pause), 0, 0);
    untouched(lower_motd, 0, was_motd, 6);

    // A file of the lower layer, not copied up yet: times named. Its
    // copy has them, and the lower file's data; the lower file is as it
    // was.
    const named: [2]abi.TimeSpec = .{ .{ .sec = 1000, .nsec = 5 }, .{ .sec = 2000, .nsec = 7 } };
    expect(utimensat(motd, &named, 0) == 0, 10);
    const copied = statOf(motd, 0, 11);
    expect(same(copied.atime, named[0]) and same(copied.mtime, named[1]), 12);
    expect(copied.size == was_motd.size, 13);
    untouched(lower_motd, 0, was_motd, 14);

    // Copied up by now: the time now for the modification, the access
    // time left as it is (`UTIME_OMIT`).
    const t0 = wallNow();
    const omit_now: [2]abi.TimeSpec = .{ .{ .sec = 0, .nsec = abi.UTIME_OMIT }, .{ .sec = 0, .nsec = abi.UTIME_NOW } };
    expect(utimensat(motd, &omit_now, 0) == 0, 20);
    const again = statOf(motd, 0, 21);
    expect(same(again.atime, named[0]), 22);
    expect(nanos(again.mtime) >= t0 - 1_000_000_000 and nanos(again.mtime) <= wallNow() + 1_000_000_000, 23);
    // No times given: both now.
    expect(utimensat(motd, null, 0) == 0, 24);
    const both = statOf(motd, 0, 25);
    expect(nanos(both.atime) >= t0 - 1_000_000_000 and nanos(both.mtime) >= nanos(again.mtime), 26);
    untouched(lower_motd, 0, was_motd, 27);

    // A directory of the lower layer.
    const dir_times: [2]abi.TimeSpec = .{ .{ .sec = 3000, .nsec = 0 }, .{ .sec = 4000, .nsec = 999_999_999 } };
    expect(utimensat(dir, &dir_times, 0) == 0, 30);
    const d = statOf(dir, 0, 31);
    expect(d.mode & abi.S.IFMT == abi.S.IFDIR, 32);
    expect(same(d.atime, dir_times[0]) and same(d.mtime, dir_times[1]), 33);
    untouched(lower_dir, 0, was_dir, 34);

    // A link of the lower layer, its own times (`AT_SYMLINK_NOFOLLOW`):
    // what it leads to keeps its own.
    const link_times: [2]abi.TimeSpec = .{ .{ .sec = 5000, .nsec = 1 }, .{ .sec = 6000, .nsec = 2 } };
    expect(utimensat(link, &link_times, abi.AT_SYMLINK_NOFOLLOW) == 0, 40);
    const l = statOf(link, abi.AT_SYMLINK_NOFOLLOW, 41);
    expect(l.mode & abi.S.IFMT == abi.S.IFLNK, 42);
    expect(same(l.atime, link_times[0]) and same(l.mtime, link_times[1]), 43);
    const t = statOf(target, 0, 44);
    expect(!same(t.mtime, link_times[1]), 45);
    untouched(lower_link, abi.AT_SYMLINK_NOFOLLOW, was_link, 46);

    // Through the link (followed): what it leads to, a directory of the
    // lower layer, has the times; the link keeps its own.
    const through: [2]abi.TimeSpec = .{ .{ .sec = 7000, .nsec = 3 }, .{ .sec = 8000, .nsec = 4 } };
    expect(utimensat(link, &through, 0) == 0, 50);
    const t2 = statOf(target, 0, 51);
    expect(same(t2.atime, through[0]) and same(t2.mtime, through[1]), 52);
    const l2 = statOf(link, abi.AT_SYMLINK_NOFOLLOW, 53);
    expect(same(l2.atime, link_times[0]) and same(l2.mtime, link_times[1]), 54);
    untouched(lower_target, 0, was_target, 55);
    untouched(lower_link, abi.AT_SYMLINK_NOFOLLOW, was_link, 56);

    // A bad nanosecond value: `EINVAL`, nothing changed.
    const bad: [2]abi.TimeSpec = .{ .{ .sec = 1, .nsec = 1_000_000_000 }, .{ .sec = 1, .nsec = 0 } };
    expect(utimensat(motd, &bad, 0) == lib.err(.INVAL), 60);
    expect(same(statOf(motd, 0, 61).mtime, both.mtime), 62);
    lib.exit(0);
}
