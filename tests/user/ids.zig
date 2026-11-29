//! `/test/ids`: users and groups (`process.Cred`). Every process starts
//! as user 0, group 0, with no supplementary groups. A child drops to
//! another user as a server does (`setgroups`, `setresgid`, `setresuid`),
//! and then: it reports the new IDs, may not take user 0 back nor set
//! groups, owns what it makes in `/tmp` (`stat` says so), may give its
//! file to one of its groups but not to another user or group;
//! `/proc/self/status` says the same. A saved user 0 lets one come back
//! (`setuid(0)` with the real user 0). The parent stays user 0. Exits
//! with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const NONE: u64 = 0xFFFF_FFFF;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

fn ids(nr: u64) [3]u32 {
    var v: [3]u32 = .{ 9, 9, 9 };
    _ = lib.syscall(nr, @intFromPtr(&v[0]), @intFromPtr(&v[1]), @intFromPtr(&v[2]));
    return v;
}

fn stat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

var path_buf: [32]u8 = undefined;
var status_buf: [2048]u8 = undefined;

pub fn main() noreturn {
    expect(lib.syscall(Sys.getuid, 0, 0, 0) == 0 and lib.syscall(Sys.geteuid, 0, 0, 0) == 0 and lib.syscall(Sys.getgid, 0, 0, 0) == 0, 1);
    expect(lib.syscall(Sys.getgroups, 0, 0, 0) == 0, 2);
    const text = std.fmt.bufPrint(path_buf[0..31], "/tmp/ids-{d}", .{lib.syscall(Sys.getpid, 0, 0, 0)}) catch unreachable;
    path_buf[text.len] = 0;
    const path: [*:0]const u8 = @ptrCast(&path_buf);

    // --- A server dropping root: groups first, then the group, the user.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        const groups = [_]u32{ 10, 20 };
        expect(lib.syscall(Sys.setgroups, 2, @intFromPtr(&groups), 0) == 0, 10);
        var got: [4]u32 = undefined;
        expect(lib.syscall(Sys.getgroups, 4, @intFromPtr(&got), 0) == 2 and got[0] == 10 and got[1] == 20, 11);
        expect(lib.syscall(Sys.getgroups, 1, @intFromPtr(&got), 0) == lib.err(.INVAL), 12);
        expect(lib.syscall(Sys.setresgid, 100, 100, 100) == 0, 13);
        expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 14);
        expect(std.mem.eql(u32, &ids(Sys.getresuid), &.{ 1000, 1000, 1000 }) and std.mem.eql(u32, &ids(Sys.getresgid), &.{ 100, 100, 100 }), 15);
        expect(lib.syscall(Sys.getuid, 0, 0, 0) == 1000 and lib.syscall(Sys.getegid, 0, 0, 0) == 100, 16);
        // No way back, no other groups.
        expect(lib.syscall(Sys.setuid, 0, 0, 0) == lib.err(.PERM) and lib.syscall(Sys.setresuid, NONE, 0, NONE) == lib.err(.PERM), 17);
        expect(lib.syscall(Sys.setgroups, 0, 0, 0) == lib.err(.PERM) and lib.syscall(Sys.setgid, 0, 0, 0) == lib.err(.PERM), 18);
        expect(lib.syscall(Sys.setuid, 1000, 0, 0) == 0, 19); // its own: fine
        // What it makes is its own.
        const f = lib.syscall(Sys.open, @intFromPtr(path), abi.O.WRONLY | abi.O.CREAT, 0o644);
        expect(!lib.isError(f), 20);
        _ = lib.close(f);
        const st = stat(path) orelse lib.exit(21);
        expect(st.uid == 1000 and st.gid == 100, 22);
        // To one of its groups: yes. To another user or group: no.
        expect(lib.syscall(Sys.chown, @intFromPtr(path), NONE, 20) == 0 and stat(path).?.gid == 20, 23);
        expect(lib.syscall(Sys.chown, @intFromPtr(path), 0, NONE) == lib.err(.PERM), 24);
        expect(lib.syscall(Sys.chown, @intFromPtr(path), NONE, 30) == lib.err(.PERM), 25);
        expect(lib.syscall(Sys.chown, @intFromPtr("/tmp"), NONE, 20) == lib.err(.PERM), 26); // not its own
        // /proc/self/status says the same.
        const fd = lib.open("/proc/self/status");
        const n = lib.read(fd, &status_buf);
        _ = lib.close(fd);
        const status = status_buf[0..n];
        expect(std.mem.indexOf(u8, status, "\nUid:\t1000\t1000\t1000\t1000\n") != null, 27);
        expect(std.mem.indexOf(u8, status, "\nGid:\t100\t100\t100\t100\n") != null and std.mem.indexOf(u8, status, "\nGroups:\t10 20 \n") != null, 28);
        // Its children are the same user.
        const grandchild = lib.syscall(Sys.fork, 0, 0, 0);
        if (grandchild == 0) lib.exit(if (lib.syscall(Sys.geteuid, 0, 0, 0) == 1000) 0 else 1);
        expect(wait(grandchild) == 0, 29);
        lib.exit(0);
    }
    expect(wait(child) == 0, 30);

    // --- Dropped for a while, with root kept as the saved user: back.
    const second = lib.syscall(Sys.fork, 0, 0, 0);
    if (second == 0) {
        expect(lib.syscall(Sys.setresuid, NONE, 1000, 0) == 0, 40);
        expect(std.mem.eql(u32, &ids(Sys.getresuid), &.{ 0, 1000, 0 }), 41);
        expect(lib.syscall(Sys.setgroups, 0, 0, 0) == lib.err(.PERM), 42); // not as user 1000
        expect(lib.syscall(Sys.setuid, 0, 0, 0) == 0 and lib.syscall(Sys.geteuid, 0, 0, 0) == 0, 43); // its real user: allowed
        // setreuid: real and effective swapped about, the saved one follows.
        expect(lib.syscall(Sys.setreuid, 500, 600, 0) == 0 and std.mem.eql(u32, &ids(Sys.getresuid), &.{ 500, 600, 600 }), 44);
        expect(lib.syscall(Sys.setreuid, 600, 500, 0) == 0 and std.mem.eql(u32, &ids(Sys.getresuid), &.{ 600, 500, 500 }), 45);
        expect(lib.syscall(Sys.setreuid, 7, NONE, 0) == lib.err(.PERM), 46);
        lib.exit(0);
    }
    expect(wait(second) == 0, 47);

    // The parent is still user 0, and root may give its file to anyone.
    expect(lib.syscall(Sys.getuid, 0, 0, 0) == 0 and lib.syscall(Sys.geteuid, 0, 0, 0) == 0, 50);
    expect(lib.syscall(Sys.chown, @intFromPtr(path), 42, 43) == 0 and stat(path).?.uid == 42 and stat(path).?.gid == 43, 51);
    expect(lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0) == 0, 52);
    lib.exit(0);
}
