//! `/test/viewmounts`: a mount table for each view. Two processes, each
//! in a view of its own, mount another filesystem at one directory at
//! once: each sees its own there, in its walks and in
//! `/proc/self/mounts`, and the process outside sees neither. A mount
//! under a held working directory is not unmounted (`EBUSY`) until it is
//! let go of. Twenty mounts in one view. A mount of the machine's
//! unmounted in a view is gone there and nowhere else. A view that never
//! mounted sees what the machine mounts after it was made. What the views
//! left mounted goes with them (the kernel's case counts the slots).
//!
//! Its names are its process's, and are removed again. Exits with 0, or
//! with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const PROC_MAGIC = 0x9fa0;
const SYSFS_MAGIC = 0x62656572;
const CGROUP2_MAGIC = 0x63677270;
const TMPFS_MAGIC = 0x01021994;

/// How many mounts one view makes at once.
const MANY = 20;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn magic(path: [*:0]const u8) i64 {
    var fs: abi.StatFs = undefined;
    if (lib.syscall(Sys.statfs, @intFromPtr(path), @intFromPtr(&fs), 0) != 0) return -1;
    return fs.type;
}

fn mount(target: [*:0]const u8, kind: [*:0]const u8) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(kind), @intFromPtr(target), @intFromPtr(kind), 0, 0, 0);
}

fn umount(target: [*:0]const u8) u64 {
    return lib.syscall(Sys.umount2, @intFromPtr(target), 0, 0);
}

fn mkdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.mkdir, @intFromPtr(path), 0o755, 0);
}

fn rmdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.rmdir, @intFromPtr(path), 0, 0);
}

fn chdir(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.chdir, @intFromPtr(path), 0, 0);
}

/// Into a view of its own (all of the tree): what it mounts is its own.
fn enterView() void {
    const paths = [_][*:0]const u8{"/"};
    if (lib.syscall(Sys.myos_view, @intFromPtr(&paths), paths.len, 0) != 0) lib.exit(100);
}

var text: [16384]u8 = undefined;

/// `/proc/self/mounts`, as this process's table says it.
fn mounts() []const u8 {
    const fd = lib.open("/proc/self/mounts");
    if (lib.isError(fd)) return "";
    var len: usize = 0;
    while (len < text.len) {
        const n = lib.read(fd, text[len..]);
        if (lib.isError(n) or n == 0) break;
        len += n;
    }
    _ = lib.close(fd);
    return text[0..len];
}

fn lines() usize {
    return std.mem.count(u8, mounts(), "\n");
}

/// The type `/proc/self/mounts` gives the mount at `at`; "" if none.
fn typeAt(at: [*:0]const u8) []const u8 {
    var it = std.mem.splitScalar(u8, mounts(), '\n');
    while (it.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse continue;
        if (!std.mem.eql(u8, fields.next() orelse continue, std.mem.span(at))) continue;
        return fields.next() orelse "";
    }
    return "";
}

var names: [MANY + 4][80:0]u8 = undefined;

/// A path of this process's: `/tmp/viewmounts-<pid><rest>`.
fn own(slot: usize, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    var rest: [32]u8 = undefined;
    const r = std.fmt.bufPrint(&rest, fmt, args) catch unreachable;
    return (std.fmt.bufPrintSentinel(&names[slot], "/tmp/viewmounts-{d}{s}", .{ pid, r }, 0) catch unreachable).ptr;
}

var pid: u64 = 0;

fn waitFor(child: u64) u64 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, child, @intFromPtr(&status), 0, 0, 0, 0);
    if (status & 0x7f != 0) return 200;
    return @intCast((status >> 8) & 0xff);
}

fn pipe() [2]u64 {
    var fds: [2]i32 = undefined;
    if (lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) != 0) lib.exit(101);
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

fn say(fd: u64) void {
    _ = lib.syscall(Sys.write, fd, @intFromPtr("x"), 1);
}

fn hear(fd: u64) void {
    var b: [1]u8 = undefined;
    _ = lib.read(fd, &b);
}

fn fork() u64 {
    return lib.syscall(Sys.fork, 0, 0, 0);
}

pub fn main() noreturn {
    pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const top = own(0, "", .{});
    const at = own(1, "/at", .{});
    const late = own(2, "/late", .{});
    expect(mkdir(top) == 0 and mkdir(at) == 0 and mkdir(late) == 0, 1);
    for (0..MANY) |i| expect(mkdir(own(4 + i, "/m{d}", .{i})) == 0, 1);
    const base = lines();
    expect(base > 0 and typeAt(at).len == 0, 2);

    // Two views mount at one place at once, each its own filesystem.
    const ready = pipe();
    const go = pipe();
    const a = fork();
    if (a == 0) {
        enterView();
        if (mount(at, "proc") != 0) lib.exit(10);
        if (magic(at) != PROC_MAGIC or !std.mem.eql(u8, typeAt(at), "proc")) lib.exit(11);
        if (lines() != base + 1) lib.exit(12);
        say(ready[1]);
        hear(go[0]);
        // The other view's mount at the same place is not seen here.
        if (magic(at) != PROC_MAGIC or !std.mem.eql(u8, typeAt(at), "proc") or lines() != base + 1) lib.exit(13);
        // Held as the working directory: not unmounted; then it is.
        if (chdir(at) != 0) lib.exit(14);
        if (umount(at) != lib.err(.BUSY)) lib.exit(15);
        if (chdir("/") != 0) lib.exit(16);
        if (umount(at) != 0 or magic(at) != TMPFS_MAGIC or lines() != base) lib.exit(17);
        // Mounted again and left: it goes with the view.
        if (mount(at, "proc") != 0) lib.exit(18);
        lib.exit(0);
    }
    hear(ready[0]);
    const b = fork();
    if (b == 0) {
        enterView();
        if (mount(at, "sysfs") != 0) lib.exit(20);
        if (magic(at) != SYSFS_MAGIC or !std.mem.eql(u8, typeAt(at), "sysfs")) lib.exit(21);
        if (lines() != base + 1) lib.exit(22);
        lib.exit(0); // its mount left for the view's end
    }
    expect(waitFor(b) == 0, 3);
    // Outside both views: neither mount.
    expect(magic(at) == TMPFS_MAGIC and typeAt(at).len == 0 and lines() == base, 4);
    say(go[1]);
    const a_code = waitFor(a);
    expect(a_code == 0, a_code);
    expect(magic(at) == TMPFS_MAGIC and lines() == base, 5);

    // Twenty mounts in one view; none seen outside it.
    const many = fork();
    if (many == 0) {
        enterView();
        for (0..MANY) |i| if (mount(own(4 + i, "/m{d}", .{i}), "proc") != 0) lib.exit(30);
        if (lines() != base + MANY) lib.exit(31);
        for (0..MANY) |i| if (magic(own(4 + i, "/m{d}", .{i})) != PROC_MAGIC) lib.exit(32);
        lib.exit(0);
    }
    const many_code = waitFor(many);
    expect(many_code == 0, many_code);
    expect(lines() == base and magic(own(4, "/m0", .{})) == TMPFS_MAGIC, 6);

    // The machine's `/sys/fs/cgroup` unmounted in a view: gone there,
    // here as it was.
    const cut = fork();
    if (cut == 0) {
        enterView();
        if (umount("/sys/fs/cgroup") != 0) lib.exit(40);
        if (magic("/sys/fs/cgroup") != SYSFS_MAGIC or typeAt("/sys/fs/cgroup").len != 0) lib.exit(41);
        if (lines() != base - 1) lib.exit(42);
        lib.exit(0);
    }
    const cut_code = waitFor(cut);
    expect(cut_code == 0, cut_code);
    expect(magic("/sys/fs/cgroup") == CGROUP2_MAGIC and std.mem.eql(u8, typeAt("/sys/fs/cgroup"), "cgroup2"), 7);

    // A view that never mounted sees what the machine mounts after it
    // was made (it is in the machine's table, as a `chroot` is in its
    // namespace on Linux).
    const seen = pipe();
    const mounted = pipe();
    const watcher = fork();
    if (watcher == 0) {
        enterView();
        say(seen[1]);
        hear(mounted[0]);
        if (magic(late) != PROC_MAGIC or !std.mem.eql(u8, typeAt(late), "proc")) lib.exit(50);
        lib.exit(0);
    }
    hear(seen[0]);
    expect(mount(late, "proc") == 0, 8);
    say(mounted[1]);
    const watcher_code = waitFor(watcher);
    expect(watcher_code == 0, watcher_code);
    expect(umount(late) == 0, 9);

    // The views' own mounts are no table's now: the next mount takes
    // them apart (the kernel's case counts what is left).
    expect(mount(at, "proc") == 0 and umount(at) == 0, 60);
    for (0..MANY) |i| expect(rmdir(own(4 + i, "/m{d}", .{i})) == 0, 61);
    expect(rmdir(at) == 0 and rmdir(late) == 0 and rmdir(top) == 0, 62);
    lib.exit(0);
}
