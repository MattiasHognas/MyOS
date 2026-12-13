//! `/test/setid`: set-user-ID and set-group-ID programs from ring 3
//! (`cred.exec`, `process.zig`'s `execve`), the parent staying user 0.
//! It copies itself into `/tmp`, gives the copies owners and bits, and
//! runs them as user 1000 in a child of its own each:
//!
//! - A copy set-user-ID 4321 and set-group-ID 4322: the effective and
//!   saved IDs become those, the real ones stay; started secure
//!   (`AT_SECURE`), not dumpable, `/proc/self` user 0's; a file it makes
//!   is 4321's.
//! - A copy set-user-ID root: every capability, and it may take user 0
//!   whole; its caller may signal it until it does, then not.
//! - With `no_new_privs`, under a `nosuid` mount (`/dev` mounted again
//!   with `MS_NOSUID`, which `/proc/self/mounts` says), and in a view
//!   whose users leave the owner out: the bits count for nothing.
//! - In a view a user moved or narrowed (`myos_view_move`, `myos_view`,
//!   `myos_names`, `myos_ids` without `CAP_SYS_ADMIN`): nothing either,
//!   as in a user namespace on Linux. In one user 0 moved, and inside its
//!   `chroot`, they count.
//! - A script with the bits runs as its caller; a script whose
//!   interpreter has them runs as the interpreter's owner.
//! - A write, a truncation and a `chown` clear the bits as Linux's
//!   `file_remove_privs` and `chown_common` do: not for a writer with
//!   `CAP_FSETID`, the set-group-ID bit only with the group's execute
//!   bit, a directory's not by `chown`; a FIFO's and a device node's by
//!   `chown` as a file's.
//!
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const PR = abi.PR;

const NONE: u64 = 0xFFFF_FFFF;
const EPERM = lib.err(.PERM);
const ALL: u64 = (1 << 41) - 1;
const CAP_FSETID = 4;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn prctl(option: u64, a2: u64) u64 {
    return lib.syscall6(Sys.prctl, option, a2, 0, 0, 0, 0);
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// Run `part` in a child; its failing check is this program's.
fn run(part: *const fn () noreturn) void {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) part();
    const status = wait(child);
    if (status & 0x7F != 0) lib.exit(200); // killed
    const code: u64 = @intCast((status >> 8) & 0xFF);
    if (code != 0) lib.exit(code);
}

/// The three IDs of a kind (`getresuid`, `getresgid`).
fn ids(n: u64) [3]u32 {
    var r: [3]u32 = .{ 9, 9, 9 };
    _ = lib.syscall(n, @intFromPtr(&r[0]), @intFromPtr(&r[1]), @intFromPtr(&r[2]));
    return r;
}

fn eql(a: [3]u32, b: [3]u32) bool {
    return a[0] == b[0] and a[1] == b[1] and a[2] == b[2];
}

/// The caller's permitted and effective sets (`capget`, version 3).
fn caps() [2]u64 {
    var h: abi.CapHeader = .{ .version = abi.CAP_VERSION.V3, .pid = 0 };
    var d: [2]abi.CapData = undefined;
    if (lib.syscall(Sys.capget, @intFromPtr(&h), @intFromPtr(&d), 0) != 0) return .{ 0xdead, 0xdead };
    return .{ @as(u64, d[1].permitted) << 32 | d[0].permitted, @as(u64, d[1].effective) << 32 | d[0].effective };
}

fn secure() usize {
    return lib.auxValue(abi.AT.SECURE) orelse 99;
}

fn statOf(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) != 0) return null;
    return st;
}

fn modeOf(path: [*:0]const u8) u32 {
    const st = statOf(path) orelse return 0xFFFF_FFFF;
    return st.mode & 0o7777;
}

fn chmod(path: [*:0]const u8, mode: u32) u64 {
    return lib.syscall(Sys.chmod, @intFromPtr(path), mode, 0);
}

fn chown(path: [*:0]const u8, uid: u64, gid: u64) u64 {
    return lib.syscall(Sys.chown, @intFromPtr(path), uid, gid);
}

fn openFlags(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, 0o644);
}

/// Down to user 1000 and group 100 (real, effective and saved).
fn becomeUser() void {
    expect(lib.syscall(Sys.setgroups, 0, 0, 0) == 0, 180);
    expect(lib.syscall(Sys.setresgid, 100, 100, 100) == 0 and lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 181);
}

/// `execve` of `path` with `mode` as its argument; `check` if it fails.
fn execAs(path: [*:0]const u8, mode: [*:0]const u8, check: u64) noreturn {
    const arg_list = [_:null]?[*:0]const u8{ path, mode };
    _ = lib.syscall(Sys.execve, @intFromPtr(path), @intFromPtr(&arg_list), @intFromPtr(lib.environPointers()));
    lib.exit(check);
}

/// This program's own path, and the names of its copies: made of the
/// process's ID, so two copies of the test at once do not meet.
var names: struct {
    other: [64:0]u8 = @splat(0),
    root: [64:0]u8 = @splat(0),
    script: [64:0]u8 = @splat(0),
    via: [64:0]u8 = @splat(0),
    dev: [64:0]u8 = @splat(0),
    mnt: [64:0]u8 = @splat(0),
    mnt_file: [96:0]u8 = @splat(0),
    written: [64:0]u8 = @splat(0),
    dir: [64:0]u8 = @splat(0),
    made: [64:0]u8 = @splat(0),
    fifo: [64:0]u8 = @splat(0),
    node: [64:0]u8 = @splat(0),
} = .{};

fn name(buf: []u8, comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch lib.exit(190);
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}

fn p(buf: anytype) [*:0]const u8 {
    return @ptrCast(buf);
}

/// Copy `from` to `to` (made, mode 0755), then give it `uid`, `gid` and
/// `mode`.
fn copy(from: [*:0]const u8, to: [*:0]const u8, uid: u64, gid: u64, mode: u32, check: u64) void {
    const in = lib.open(from);
    expect(!lib.isError(in), check);
    defer _ = lib.close(in);
    const out = openFlags(to, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC);
    expect(!lib.isError(out), check + 1);
    defer _ = lib.close(out);
    while (true) {
        const n = lib.syscall6(Sys.copy_file_range, in, 0, out, 0, 1 << 20, 0);
        expect(!lib.isError(n), check + 2);
        if (n == 0) break;
    }
    expect(chown(to, uid, gid) == 0 and chmod(to, mode) == 0, check + 3);
}

/// Write `text` as the whole of `path`.
fn writeFile(path: [*:0]const u8, text: []const u8, check: u64) void {
    const fd = openFlags(path, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC);
    expect(!lib.isError(fd), check);
    defer _ = lib.close(fd);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(text.ptr), text.len) == text.len, check);
}

pub fn main() noreturn {
    const av = lib.argv();
    if (av.len > 1) {
        const mode = std.mem.span(av[1]);
        if (std.mem.eql(u8, mode, "as-other")) asOther();
        if (std.mem.eql(u8, mode, "as-root")) asRoot();
        if (std.mem.eql(u8, mode, "as-caller")) asCaller();
        if (std.mem.eql(u8, mode, "script")) asCaller();
        if (std.mem.eql(u8, mode, "ids-other")) idsOther();
        lib.exit(99);
    }
    const self = av[0];
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    _ = name(&names.other, "/tmp/setid-{d}-other", .{pid});
    _ = name(&names.root, "/tmp/setid-{d}-root", .{pid});
    _ = name(&names.script, "/tmp/setid-{d}-script", .{pid});
    _ = name(&names.via, "/tmp/setid-{d}-via", .{pid});
    _ = name(&names.dev, "/dev/setid-{d}", .{pid});
    _ = name(&names.mnt, "/tmp/setid-{d}-mnt", .{pid});
    _ = name(&names.mnt_file, "/tmp/setid-{d}-mnt/setid-{d}", .{ pid, pid });
    _ = name(&names.written, "/tmp/setid-{d}-written", .{pid});
    _ = name(&names.dir, "/tmp/setid-{d}-dir", .{pid});
    _ = name(&names.made, "/tmp/setid-{d}-made", .{pid});
    _ = name(&names.fifo, "/tmp/setid-{d}-fifo", .{pid});
    _ = name(&names.node, "/tmp/setid-{d}-node", .{pid});
    copy(self, p(&names.other), 4321, 4322, 0o6755, 1);
    copy(self, p(&names.root), 0, 0, 0o4755, 5);
    expect(modeOf(p(&names.other)) == 0o6755 and statOf(p(&names.other)).?.uid == 4321, 9);
    run(otherUser);
    run(rootUser);
    run(noNewPrivs);
    run(scripts);
    run(nosuidMount);
    run(viewLeavesOut);
    run(viewMovedByUser);
    run(viewNarrowedByUser);
    run(namesNarrowedByUser);
    run(idsNarrowedByUser);
    run(viewMovedByRoot);
    run(chrootByRoot);
    run(clearing);
    for ([_][*:0]const u8{ p(&names.other), p(&names.root), p(&names.script), p(&names.via), p(&names.written), p(&names.made), p(&names.fifo), p(&names.node) }) |path| {
        _ = lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
    }
    _ = lib.syscall(Sys.rmdir, @intFromPtr(p(&names.dir)), 0, 0);
    lib.exit(0);
}

// A program of another user.

fn otherUser() noreturn {
    becomeUser();
    execAs(p(&names.other), "as-other", 10);
}

fn asOther() noreturn {
    expect(eql(ids(Sys.getresuid), .{ 1000, 4321, 4321 }), 11);
    expect(eql(ids(Sys.getresgid), .{ 100, 4322, 4322 }), 12);
    expect(secure() == 1, 13);
    expect(prctl(PR.GET_DUMPABLE, 0) == 0, 14);
    // `/proc/self` is user 0's while it is not dumpable.
    expect(statOf("/proc/self").?.uid == 0, 15);
    // What it makes is its effective user's and group's.
    const pid = lib.syscall(Sys.getppid, 0, 0, 0);
    var buf: [64]u8 = undefined;
    const made = name(&buf, "/tmp/setid-{d}-made", .{pid});
    const fd = openFlags(made, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC);
    expect(!lib.isError(fd), 16);
    _ = lib.close(fd);
    const st = statOf(made).?;
    expect(st.uid == 4321 and st.gid == 4322, 17);
    _ = lib.syscall(Sys.unlink, @intFromPtr(made), 0, 0);
    expect(caps()[0] == 0, 18);
    // Back to the real user, and the effective one again (the saved one
    // keeps it).
    expect(lib.syscall(Sys.setresuid, NONE, 1000, NONE) == 0 and lib.syscall(Sys.setresuid, NONE, 4321, NONE) == 0, 19);
    lib.exit(0);
}

// Set-user-ID root.

fn rootUser() noreturn {
    becomeUser();
    execAs(p(&names.root), "as-root", 20);
}

fn asRoot() noreturn {
    expect(eql(ids(Sys.getresuid), .{ 1000, 0, 0 }), 21);
    expect(eql(ids(Sys.getresgid), .{ 100, 100, 100 }), 22);
    const c = caps();
    expect(c[0] == ALL and c[1] == ALL, 23);
    expect(secure() == 1 and prctl(PR.GET_DUMPABLE, 0) == 0, 24);
    // Its caller (user 1000) may signal it: its real user is 1000.
    expect(signalledBy1000() == 0, 25);
    // User 0 whole, as `su` takes it: then not.
    expect(lib.syscall(Sys.setresuid, 0, 0, 0) == 0 and eql(ids(Sys.getresuid), .{ 0, 0, 0 }), 26);
    expect(signalledBy1000() == EPERM, 27);
    lib.exit(0);
}

/// What `kill(this, 0)` from a child that became user 1000 gives.
fn signalledBy1000() u64 {
    const me = lib.syscall(Sys.getpid, 0, 0, 0);
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&fds), 0, 0) == 0, 28);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        _ = lib.syscall(Sys.setresuid, 1000, 1000, 1000);
        const r = lib.syscall(Sys.kill, me, 0, 0);
        _ = lib.syscall(Sys.write, @intCast(fds[1]), @intFromPtr(&r), 8);
        lib.exit(0);
    }
    _ = wait(child);
    var r: u64 = 0xdead;
    _ = lib.read(@intCast(fds[0]), std.mem.asBytes(&r));
    _ = lib.close(@intCast(fds[0]));
    _ = lib.close(@intCast(fds[1]));
    return r;
}

// Where the bits count for nothing.

fn asCaller() noreturn {
    expect(eql(ids(Sys.getresuid), .{ 1000, 1000, 1000 }), 31);
    expect(eql(ids(Sys.getresgid), .{ 100, 100, 100 }), 32);
    expect(secure() == 0 and caps()[0] == 0, 33);
    lib.exit(0);
}

fn noNewPrivs() noreturn {
    becomeUser();
    expect(prctl(PR.SET_NO_NEW_PRIVS, 1) == 0, 30);
    execAs(p(&names.root), "as-caller", 34);
}

fn scripts() noreturn {
    // A script with the bits: its interpreter, /test/setid, runs as the
    // caller (the interpreter's argument says which check).
    writeFile(p(&names.script), "#!/test/setid script\n", 40);
    expect(chown(p(&names.script), 4321, 4322) == 0 and chmod(p(&names.script), 0o6755) == 0, 41);
    // One whose interpreter has them: as the interpreter's owner.
    var line: [96]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "#!{s} as-other\n", .{std.mem.span(p(&names.other))}) catch lib.exit(42);
    writeFile(p(&names.via), text, 43);
    expect(chmod(p(&names.via), 0o755) == 0, 44);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        becomeUser();
        const arg_list = [_:null]?[*:0]const u8{p(&names.script)};
        _ = lib.syscall(Sys.execve, @intFromPtr(p(&names.script)), @intFromPtr(&arg_list), @intFromPtr(lib.environPointers()));
        lib.exit(45);
    }
    const status = wait(child);
    expect(status & 0x7F == 0, 46);
    if (status != 0) lib.exit(@intCast((status >> 8) & 0xFF));
    becomeUser();
    const arg_list = [_:null]?[*:0]const u8{p(&names.via)};
    _ = lib.syscall(Sys.execve, @intFromPtr(p(&names.via)), @intFromPtr(&arg_list), @intFromPtr(lib.environPointers()));
    lib.exit(47);
}

fn nosuidMount() noreturn {
    // /dev mounted again with MS_NOSUID: the same files, without what
    // their bits give.
    copy("/test/setid", p(&names.dev), 4321, 4322, 0o6755, 50);
    expect(lib.syscall(Sys.mkdir, @intFromPtr(p(&names.mnt)), 0o755, 0) == 0, 54);
    expect(lib.syscall6(Sys.mount, @intFromPtr("devtmpfs"), @intFromPtr(p(&names.mnt)), @intFromPtr("devtmpfs"), abi.MS.NOSUID, 0, 0) == 0, 55);
    var mounts: [8192]u8 = undefined;
    const fd = lib.open("/proc/self/mounts");
    expect(!lib.isError(fd), 56);
    const n = lib.read(fd, &mounts);
    _ = lib.close(fd);
    expect(!lib.isError(n), 56);
    var want: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&want, " {s} devtmpfs rw,nosuid,relatime ", .{std.mem.span(p(&names.mnt))}) catch lib.exit(57);
    const shown = std.mem.indexOf(u8, mounts[0..n], line) != null;
    const under = runAs(p(&names.mnt_file), "as-caller");
    const over = runAs(p(&names.dev), "as-other");
    // Taken away, even while another copy of this test reads the table of
    // mounts (which holds every mount for that moment).
    const unmounted = lib.syscall(Sys.umount2, @intFromPtr(p(&names.mnt)), 0, 0);
    _ = lib.syscall(Sys.rmdir, @intFromPtr(p(&names.mnt)), 0, 0);
    _ = lib.syscall(Sys.unlink, @intFromPtr(p(&names.dev)), 0, 0);
    expect(unmounted == 0, 53);
    expect(shown, 58);
    expect(under == 0, if (under < 200) under else 59);
    expect(over == 0, if (over < 200) over else 60);
    lib.exit(0);
}

/// Run `path` with `mode` as user 1000 in a child: its exit code, or 200
/// if it was killed.
fn runAs(path: [*:0]const u8, mode: [*:0]const u8) u64 {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        becomeUser();
        execAs(path, mode, 61);
    }
    const status = wait(child);
    if (status & 0x7F != 0) return 200;
    return @intCast((status >> 8) & 0xFF);
}

fn viewLeavesOut() noreturn {
    // A view that lists users 0 and 1000 alone: user 4321's program runs
    // as its caller.
    const users = [_]u32{ 0, 1000 };
    const groups = [_]u32{ 0, 100 };
    expect(lib.syscall6(Sys.myos_ids, @intFromPtr(&users), users.len, @intFromPtr(&groups), groups.len, 0, 0) == 0, 70);
    becomeUser();
    execAs(p(&names.other), "as-caller", 71);
}

// What clears the bits.

fn clearing() noreturn {
    const f = p(&names.written);
    writeFile(f, "x", 80);
    expect(chown(f, 4321, 4322) == 0 and chmod(f, 0o6777) == 0, 81);
    // User 0 (CAP_FSETID) writes: they stay.
    writeAt(f, 82);
    expect(modeOf(f) == 0o6777, 83);
    // Without CAP_FSETID: gone, both.
    expect(capsetEffective(ALL & ~(@as(u64, 1) << CAP_FSETID)) == 0, 84);
    writeAt(f, 85);
    expect(modeOf(f) == 0o777, 86);
    expect(capsetEffective(ALL) == 0, 87);
    // Set-group-ID without the group's execute bit stays; with it goes.
    expect(chmod(f, 0o2767) == 0, 88);
    expect(capsetEffective(ALL & ~(@as(u64, 1) << CAP_FSETID)) == 0, 89);
    writeAt(f, 90);
    expect(modeOf(f) == 0o2767, 91);
    expect(capsetEffective(ALL) == 0 and chmod(f, 0o2777) == 0 and capsetEffective(ALL & ~(@as(u64, 1) << CAP_FSETID)) == 0, 92);
    writeAt(f, 93);
    expect(modeOf(f) == 0o777, 94);
    expect(capsetEffective(ALL) == 0, 95);
    // A truncation, by descriptor, by path and by O_TRUNC, by user 1000;
    // and a write by it.
    for ([_]*const fn () noreturn{ truncateFd, truncatePath, truncateOpen, writeByUser }, 0..) |part, i| {
        expect(chmod(f, 0o6777) == 0, 96);
        run(part);
        expect(modeOf(f) == 0o777, 120 + i);
    }
    // chown by user 0, even to the owner it has: gone. Not a directory's.
    expect(chmod(f, 0o6755) == 0 and chown(f, NONE, NONE) == 0 and modeOf(f) == 0o755, 110);
    expect(chmod(f, 0o4755) == 0 and chown(f, 4321, 4322) == 0 and modeOf(f) == 0o755, 111);
    const fd = openFlags(f, abi.O.RDONLY);
    expect(!lib.isError(fd), 112);
    expect(chmod(f, 0o6755) == 0 and lib.syscall(Sys.fchown, fd, 4321, NONE) == 0, 113);
    _ = lib.close(fd);
    expect(modeOf(f) == 0o755, 114);
    const d = p(&names.dir);
    expect(lib.syscall(Sys.mkdir, @intFromPtr(d), 0o755, 0) == 0 and chmod(d, 0o2775) == 0, 115);
    expect(chown(d, 4321, 4322) == 0 and modeOf(d) == 0o2775, 116);
    // A FIFO's and a device node's, as a file's (what is not a directory).
    for ([_]struct { at: [*:0]const u8, kind: u64, dev: u64 }{
        .{ .at = p(&names.fifo), .kind = abi.S.IFIFO, .dev = 0 },
        .{ .at = p(&names.node), .kind = abi.S.IFCHR, .dev = 0x103 },
    }, 0..) |s, i| {
        expect(lib.syscall(Sys.mknod, @intFromPtr(s.at), s.kind | 0o600, s.dev) == 0, 130 + i);
        expect(chmod(s.at, 0o6670) == 0 and modeOf(s.at) == 0o6670, 132 + i);
        expect(chown(s.at, 4321, 4322) == 0 and modeOf(s.at) == 0o0670, 134 + i);
    }
    lib.exit(0);
}

fn truncateFd() noreturn {
    becomeUser();
    const fd = openFlags(p(&names.written), abi.O.WRONLY);
    expect(!lib.isError(fd), 100);
    expect(lib.syscall(Sys.ftruncate, fd, 1, 0) == 0, 101);
    lib.exit(0);
}

fn truncatePath() noreturn {
    becomeUser();
    expect(lib.syscall(Sys.truncate, @intFromPtr(p(&names.written)), 1, 0) == 0, 102);
    lib.exit(0);
}

fn truncateOpen() noreturn {
    becomeUser();
    expect(!lib.isError(openFlags(p(&names.written), abi.O.WRONLY | abi.O.TRUNC)), 103);
    lib.exit(0);
}

fn writeByUser() noreturn {
    becomeUser();
    writeAt(p(&names.written), 104);
    lib.exit(0);
}

/// One byte written at the start of `path`.
fn writeAt(path: [*:0]const u8, check: u64) void {
    const fd = openFlags(path, abi.O.WRONLY);
    expect(!lib.isError(fd), check);
    defer _ = lib.close(fd);
    expect(lib.syscall(Sys.write, fd, @intFromPtr("y"), 1) == 1, check);
}

/// `capset` of the caller's effective set, the permitted one all.
fn capsetEffective(e: u64) u64 {
    var h: abi.CapHeader = .{ .version = abi.CAP_VERSION.V3, .pid = 0 };
    const d = [2]abi.CapData{
        .{ .effective = @truncate(e), .permitted = @truncate(ALL), .inheritable = 0 },
        .{ .effective = @truncate(e >> 32), .permitted = @truncate(ALL >> 32), .inheritable = 0 },
    };
    return lib.syscall(Sys.capset, @intFromPtr(&h), @intFromPtr(&d), 0);
}

// Views a user arranged: the bits count for nothing (a user could
// otherwise show `su` another `/etc`). One user 0 arranged: they count.

/// The program of another user run as `ids-other`, its IDs checked only
/// (inside a `chroot` there is no `/proc` or `/tmp` to look at).
fn idsOther() noreturn {
    expect(eql(ids(Sys.getresuid), .{ 1000, 4321, 4321 }), 140);
    expect(eql(ids(Sys.getresgid), .{ 100, 4322, 4322 }), 141);
    lib.exit(0);
}

/// `myos_view_move` of `/` at `/` alone: nothing moves, but it is a
/// view made by a move all the same.
fn moveRoot() u64 {
    const moves = [_]abi.ViewMove{.{ .shown = @intFromPtr("/"), .path = @intFromPtr("/") }};
    return lib.syscall(Sys.myos_view_move, @intFromPtr(&moves), moves.len, 0);
}

fn viewMovedByUser() noreturn {
    becomeUser();
    expect(moveRoot() == 0, 142);
    execAs(p(&names.other), "as-caller", 143);
}

fn viewNarrowedByUser() noreturn {
    becomeUser();
    const paths = [_][*:0]const u8{"/"};
    expect(lib.syscall(Sys.myos_view, @intFromPtr(&paths), paths.len, 0) == 0, 144);
    execAs(p(&names.other), "as-caller", 145);
}

fn namesNarrowedByUser() noreturn {
    becomeUser();
    const prefix = "setid";
    const list = [_]abi.IoVec{.{ .base = @intFromPtr(prefix.ptr), .len = prefix.len }};
    expect(lib.syscall(Sys.myos_names, @intFromPtr(&list), list.len, 0) == 0, 146);
    execAs(p(&names.other), "as-caller", 147);
}

fn idsNarrowedByUser() noreturn {
    becomeUser();
    // The owner listed: only the user's own narrowing keeps the bits out.
    const users = [_]u32{ 1000, 4321 };
    const groups = [_]u32{ 100, 4322 };
    expect(lib.syscall6(Sys.myos_ids, @intFromPtr(&users), users.len, @intFromPtr(&groups), groups.len, 0, 0) == 0, 148);
    execAs(p(&names.other), "as-caller", 149);
}

fn viewMovedByRoot() noreturn {
    expect(moveRoot() == 0, 150);
    becomeUser();
    execAs(p(&names.other), "ids-other", 151);
}

fn chrootByRoot() noreturn {
    expect(lib.syscall(Sys.chroot, @intFromPtr("/tmp"), 0, 0) == 0, 152);
    expect(lib.syscall(Sys.chdir, @intFromPtr("/"), 0, 0) == 0, 153);
    becomeUser();
    // The copy, as the new root shows it.
    const inside: [*:0]const u8 = @ptrCast(p(&names.other) + "/tmp".len);
    execAs(inside, "ids-other", 154);
}
