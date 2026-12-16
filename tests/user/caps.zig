//! `/test/caps`: Linux's capabilities from ring 3 (`cred.zig`), each part
//! in a child of its own, the parent staying user 0 with every
//! capability:
//!
//! - `capget` as libcap asks it: the version probe, versions 1 and 3,
//!   another thread's sets, an ID no thread has; `/proc/self/status`'s
//!   `Cap*` lines and `/proc/sys/kernel/cap_last_cap`.
//! - `capset`'s rules, and what a capability left out of the effective
//!   set takes away though the user is 0: a port below 1024, `chroot`,
//!   `mount`, `reboot` (refused before its magic is read), `setuid`.
//! - `PR_SET_KEEPCAPS`: a process that drops user 0 keeps its permitted
//!   set, makes `CAP_SETUID` effective again and takes user 0 back; a
//!   program it runs has the flag cleared.
//! - The bounding set (`PR_CAPBSET_READ`, `PR_CAPBSET_DROP`): a
//!   capability dropped is not in a program user 0 runs.
//! - The ambient set (`PR_CAP_AMBIENT`): user 1000's program gets
//!   `CAP_NET_RAW` from it, effective, and is not started secure.
//! - `PR_SET_NO_NEW_PRIVS`: kept by children and programs, and a
//!   capability given up does not come back by `execve`.
//! - The secure bits (`PR_SET_SECUREBITS`): a locked bit stays.
//! - `setfsuid`: the files' capabilities follow the filesystem user.
//! - What else Linux asks by a capability, each without it and with it:
//!   a hard limit raised (`CAP_SYS_RESOURCE`); a lower nice value within
//!   `RLIMIT_NICE`, another user's process (`CAP_SYS_NICE`); a real-time
//!   policy within `RLIMIT_RTPRIO` (`CAP_SYS_NICE`); `mlock`, `mlock2`
//!   and `MAP_LOCKED` within `RLIMIT_MEMLOCK` (`CAP_IPC_LOCK`); raw and
//!   packet sockets (`CAP_NET_RAW`); `sethostname` and `setdomainname`,
//!   and another session's terminal taken by `TIOCSCTTY`
//!   (`CAP_SYS_ADMIN`); `linkat` by a descriptor alone
//!   (`CAP_DAC_READ_SEARCH`); a mapping below 64 KiB (`CAP_SYS_RAWIO`).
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
const EINVAL = lib.err(.INVAL);
const EACCES = lib.err(.ACCES);
const ESRCH = lib.err(.SRCH);

/// Every capability of Linux 6.1 (0 to 40).
const ALL: u64 = (1 << 41) - 1;

const CAP_CHOWN = 0;
const CAP_KILL = 5;
const CAP_SETUID = 7;
const CAP_SETPCAP = 8;
const CAP_NET_BIND_SERVICE = 10;
const CAP_NET_RAW = 13;
const CAP_SYS_CHROOT = 18;
const CAP_SYS_ADMIN = 21;
const CAP_SYS_BOOT = 22;

const SECBIT_KEEP_CAPS = 1 << 4;
const SECBIT_KEEP_CAPS_LOCKED = 1 << 5;

fn bit(cap: u6) u64 {
    return @as(u64, 1) << cap;
}

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn prctl(option: u64, a2: u64, a3: u64, a4: u64, a5: u64) u64 {
    return lib.syscall6(Sys.prctl, option, a2, a3, a4, a5, 0);
}

/// A thread's effective, permitted and inheritable sets.
const Sets = struct { e: u64, p: u64, i: u64 };

/// `capget` of `tid` (0: the caller) in version 3, or the error.
fn capget(tid: i32) union(enum) { sets: Sets, err: u64 } {
    var h: abi.CapHeader = .{ .version = abi.CAP_VERSION.V3, .pid = tid };
    var d: [2]abi.CapData = undefined;
    const r = lib.syscall(Sys.capget, @intFromPtr(&h), @intFromPtr(&d), 0);
    if (r != 0) return .{ .err = r };
    return .{ .sets = .{
        .e = @as(u64, d[1].effective) << 32 | d[0].effective,
        .p = @as(u64, d[1].permitted) << 32 | d[0].permitted,
        .i = @as(u64, d[1].inheritable) << 32 | d[0].inheritable,
    } };
}

fn mine() Sets {
    return switch (capget(0)) {
        .sets => |s| s,
        .err => .{ .e = 0xdead, .p = 0xdead, .i = 0xdead },
    };
}

/// `capset` of the caller's own sets in version 3: 0 or the error.
fn capset(e: u64, p: u64, i: u64) u64 {
    var h: abi.CapHeader = .{ .version = abi.CAP_VERSION.V3, .pid = 0 };
    const d = [2]abi.CapData{
        .{ .effective = @truncate(e), .permitted = @truncate(p), .inheritable = @truncate(i) },
        .{ .effective = @truncate(e >> 32), .permitted = @truncate(p >> 32), .inheritable = @truncate(i >> 32) },
    };
    return lib.syscall(Sys.capset, @intFromPtr(&h), @intFromPtr(&d), 0);
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

var status_buf: [4096]u8 = undefined;

/// Whether the file `path` holds `text`.
fn fileHas(path: [*:0]const u8, text: []const u8) bool {
    const fd = lib.open(path);
    if (lib.isError(fd)) return false;
    defer _ = lib.close(fd);
    const n = lib.read(fd, &status_buf);
    if (lib.isError(n)) return false;
    return std.mem.indexOf(u8, status_buf[0..n], text) != null;
}

fn statusHas(text: []const u8) bool {
    return fileHas("/proc/self/status", text);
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

/// Run this program again with `mode` as its argument (in the caller).
fn execSelf(mode: [*:0]const u8, check: u64) noreturn {
    const name = lib.argv()[0];
    const arg_list = [_:null]?[*:0]const u8{ name, mode };
    _ = lib.syscall(Sys.execve, @intFromPtr(name), @intFromPtr(&arg_list), @intFromPtr(lib.environPointers()));
    lib.exit(check);
}

pub fn main() noreturn {
    const av = lib.argv();
    if (av.len > 1) {
        const mode = std.mem.span(av[1]);
        if (std.mem.eql(u8, mode, "after-keepcaps")) afterKeepcaps();
        if (std.mem.eql(u8, mode, "after-bound")) afterBound();
        if (std.mem.eql(u8, mode, "after-ambient")) afterAmbient();
        if (std.mem.eql(u8, mode, "after-nnp")) afterNoNewPrivs();
        lib.exit(99);
    }
    const s = mine();
    expect(s.e == ALL and s.p == ALL and s.i == 0, 1);
    run(asked);
    run(capsetRules);
    run(keepcaps);
    run(bounding);
    run(ambient);
    run(noNewPrivs);
    run(securebits);
    run(filesystemCaps);
    run(limits);
    run(nice);
    run(realtime);
    run(locking);
    run(rawSockets);
    run(names);
    run(stealTerminal);
    lib.exit(0);
}

// capget as libcap asks it, and /proc.

fn asked() noreturn {
    // The version probe: an unknown version with no data is 0, and the
    // header says version 3; with data it is EINVAL.
    var h: abi.CapHeader = .{ .version = 0, .pid = 0 };
    expect(lib.syscall(Sys.capget, @intFromPtr(&h), 0, 0) == 0 and h.version == abi.CAP_VERSION.V3, 10);
    var d: [2]abi.CapData = undefined;
    h.version = 0x1234;
    expect(lib.syscall(Sys.capget, @intFromPtr(&h), @intFromPtr(&d), 0) == EINVAL and h.version == abi.CAP_VERSION.V3, 11);
    // Version 1: the first 32 capabilities only, one part written.
    h = .{ .version = abi.CAP_VERSION.V1, .pid = 0 };
    d[1] = .{ .effective = 0x5555, .permitted = 0x5555, .inheritable = 0x5555 };
    expect(lib.syscall(Sys.capget, @intFromPtr(&h), @intFromPtr(&d), 0) == 0, 13);
    expect(d[0].effective == 0xFFFF_FFFF and d[0].permitted == 0xFFFF_FFFF and d[0].inheritable == 0 and d[1].effective == 0x5555, 14);
    // Another thread's (the parent's), and IDs no thread has.
    const parent: i32 = @intCast(lib.syscall(Sys.getppid, 0, 0, 0));
    expect(capget(parent) == .sets and capget(parent).sets.e == ALL, 15);
    expect(capget(-1) == .err and capget(-1).err == EINVAL, 16);
    expect(capget(0x3FFF_FFFF) == .err and capget(0x3FFF_FFFF).err == ESRCH, 17);
    // capset of another thread's: never.
    h = .{ .version = abi.CAP_VERSION.V3, .pid = parent };
    d = .{ .{ .effective = 0xFFFF_FFFF, .permitted = 0xFFFF_FFFF }, .{ .effective = 0x1FF, .permitted = 0x1FF } };
    expect(lib.syscall(Sys.capset, @intFromPtr(&h), @intFromPtr(&d), 0) == EPERM, 18);
    // What /proc says, as Linux prints it.
    expect(statusHas("\nCapInh:\t0000000000000000\nCapPrm:\t000001ffffffffff\nCapEff:\t000001ffffffffff\nCapBnd:\t000001ffffffffff\nCapAmb:\t0000000000000000\nNoNewPrivs:\t0\n"), 19);
    expect(fileHas("/proc/sys/kernel/cap_last_cap", "40\n"), 20);
    // No parent-death signal (`setpriv --dump` asks).
    var sig: i32 = 7;
    expect(prctl(PR.GET_PDEATHSIG, @intFromPtr(&sig), 0, 0, 0) == 0 and sig == 0, 21);
    lib.exit(0);
}

// capset, and what a capability not effective takes away.

fn bindPort(port: u16) u64 {
    const fd = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.STREAM, 0);
    if (lib.isError(fd)) return fd;
    defer _ = lib.close(fd);
    var a: abi.SockaddrIn = .{ .addr = .{ 127, 0, 0, 1 } };
    std.mem.writeInt(u16, &a.port, port, .big);
    return lib.syscall(Sys.bind, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrIn));
}

fn capsetRules() noreturn {
    // Not beyond the permitted set, the effective not beyond the new
    // permitted one, the inheritable not beyond the bounding set.
    expect(capset(ALL, ALL & ~bit(CAP_NET_RAW), 0) == EPERM, 30);
    expect(capset(ALL & ~bit(CAP_NET_BIND_SERVICE), ALL, 0) == 0, 31);
    expect(mine().e == ALL & ~bit(CAP_NET_BIND_SERVICE) and statusHas("\nCapEff:\t000001fffffffbff\n"), 32);
    // A port below 1024 needs CAP_NET_BIND_SERVICE, though the user is 0;
    // a port above does not.
    const pid: u16 = @truncate(lib.syscall(Sys.getpid, 0, 0, 0));
    const low: u16 = 600 + pid % 400;
    expect(bindPort(low) == EACCES, 33);
    expect(bindPort(40000 + pid % 20000) != EACCES, 34);
    // Back from the permitted set: allowed again.
    expect(capset(ALL, ALL, 0) == 0 and bindPort(low) != EACCES, 35);
    // chroot, mount and reboot each ask their own.
    expect(capset(ALL & ~bit(CAP_SYS_CHROOT), ALL, 0) == 0 and lib.syscall(Sys.chroot, @intFromPtr("/"), 0, 0) == EPERM, 36);
    expect(capset(ALL & ~bit(CAP_SYS_ADMIN), ALL, 0) == 0 and lib.syscall6(Sys.mount, @intFromPtr("none"), @intFromPtr("/tmp"), @intFromPtr("tmpfs"), 0, 0, 0) == EPERM, 37);
    expect(capset(ALL & ~bit(CAP_SYS_BOOT), ALL, 0) == 0 and lib.syscall6(Sys.reboot, 0, 0, 0, 0, 0, 0) == EPERM, 38);
    expect(capset(ALL, ALL, 0) == 0 and lib.syscall6(Sys.reboot, 0, 0, 0, 0, 0, 0) == EINVAL, 39);
    // setuid without CAP_SETUID is an unprivileged one: user 1000 is
    // refused to user 0 (real, effective and saved).
    expect(capset(ALL & ~bit(CAP_SETUID), ALL, 0) == 0 and lib.syscall(Sys.setuid, 1000, 0, 0) == EPERM, 40);
    // Dropped from the permitted set: gone for good.
    expect(capset(0, ALL & ~bit(CAP_SETUID), 0) == 0 and capset(bit(CAP_SETUID), ALL, 0) == EPERM, 41);
    // The inheritable set: within the permitted one without CAP_SETPCAP.
    expect(capset(0, bit(CAP_NET_RAW), bit(CAP_SETUID)) == EPERM and capset(0, bit(CAP_NET_RAW), bit(CAP_NET_RAW)) == 0, 42);
    expect(mine().p == bit(CAP_NET_RAW) and mine().i == bit(CAP_NET_RAW) and mine().e == 0, 43);
    lib.exit(0);
}

// PR_SET_KEEPCAPS.

fn keepcaps() noreturn {
    expect(prctl(PR.GET_KEEPCAPS, 0, 0, 0, 0) == 0, 50);
    expect(prctl(PR.SET_KEEPCAPS, 2, 0, 0, 0) == EINVAL, 51);
    expect(prctl(PR.SET_KEEPCAPS, 1, 0, 0, 0) == 0 and prctl(PR.GET_KEEPCAPS, 0, 0, 0, 0) == 1, 52);
    // Dropping user 0: the permitted set stays, the effective one goes.
    expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 53);
    expect(mine().p == ALL and mine().e == 0 and statusHas("\nCapEff:\t0000000000000000\n"), 54);
    // CAP_SETUID made effective again: user 0 back, every capability
    // effective with it.
    expect(capset(bit(CAP_SETUID), ALL, 0) == 0 and lib.syscall(Sys.setresuid, 0, 0, 0) == 0, 55);
    expect(mine().e == ALL, 56);
    // As user 1000 again, a program it runs has nothing and the flag
    // cleared.
    expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0 and mine().p == ALL, 57);
    execSelf("after-keepcaps", 58);
}

fn afterKeepcaps() noreturn {
    expect(mine().p == 0 and mine().e == 0 and prctl(PR.GET_KEEPCAPS, 0, 0, 0, 0) == 0, 60);
    expect(lib.auxValue(abi.AT.SECURE).? == 0, 61);
    lib.exit(0);
}

// The bounding set.

fn bounding() noreturn {
    expect(prctl(PR.CAPBSET_READ, CAP_NET_RAW, 0, 0, 0) == 1 and prctl(PR.CAPBSET_READ, 41, 0, 0, 0) == EINVAL, 70);
    expect(prctl(PR.CAPBSET_DROP, 41, 0, 0, 0) == EINVAL, 71);
    expect(prctl(PR.CAPBSET_DROP, CAP_NET_RAW, 0, 0, 0) == 0 and prctl(PR.CAPBSET_READ, CAP_NET_RAW, 0, 0, 0) == 0, 72);
    // Still permitted and effective now; not in a program it runs.
    expect(mine().e == ALL and statusHas("\nCapBnd:\t000001ffffffdfff\n"), 73);
    // Without CAP_SETPCAP, nothing more is dropped.
    expect(capset(ALL & ~bit(CAP_SETPCAP), ALL, 0) == 0 and prctl(PR.CAPBSET_DROP, CAP_KILL, 0, 0, 0) == EPERM, 74);
    execSelf("after-bound", 75);
}

fn afterBound() noreturn {
    const s = mine();
    expect(s.p == ALL & ~bit(CAP_NET_RAW) and s.e == s.p, 76);
    expect(prctl(PR.CAPBSET_READ, CAP_NET_RAW, 0, 0, 0) == 0 and prctl(PR.CAPBSET_READ, CAP_KILL, 0, 0, 0) == 1, 77);
    lib.exit(0);
}

// The ambient set.

fn ambient() noreturn {
    const A = PR.CAP_AMBIENT;
    expect(prctl(A, PR.CAP_AMBIENT_IS_SET, CAP_NET_RAW, 0, 0) == 0, 80);
    // Not inheritable yet: refused.
    expect(prctl(A, PR.CAP_AMBIENT_RAISE, CAP_NET_RAW, 0, 0) == EPERM, 81);
    expect(prctl(A, PR.CAP_AMBIENT_RAISE, 41, 0, 0) == EINVAL and prctl(A, 9, CAP_NET_RAW, 0, 0) == EINVAL, 82);
    expect(prctl(A, PR.CAP_AMBIENT_CLEAR_ALL, 1, 0, 0) == EINVAL and prctl(A, PR.CAP_AMBIENT_IS_SET, CAP_NET_RAW, 0, 1) == EINVAL, 83);
    expect(capset(ALL, ALL, bit(CAP_NET_RAW) | bit(CAP_CHOWN)) == 0, 84);
    expect(prctl(A, PR.CAP_AMBIENT_RAISE, CAP_NET_RAW, 0, 0) == 0 and prctl(A, PR.CAP_AMBIENT_RAISE, CAP_CHOWN, 0, 0) == 0, 85);
    expect(prctl(A, PR.CAP_AMBIENT_IS_SET, CAP_NET_RAW, 0, 0) == 1 and statusHas("\nCapAmb:\t0000000000002001\n"), 86);
    expect(prctl(A, PR.CAP_AMBIENT_LOWER, CAP_CHOWN, 0, 0) == 0 and prctl(A, PR.CAP_AMBIENT_IS_SET, CAP_CHOWN, 0, 0) == 0 and prctl(A, PR.CAP_AMBIENT_RAISE, CAP_CHOWN, 0, 0) == 0, 87);
    // Lowered with the inheritable set.
    expect(capset(ALL, ALL, bit(CAP_NET_RAW)) == 0 and statusHas("\nCapAmb:\t0000000000002000\n"), 88);
    // Dropping user 0 clears the ambient set, PR_SET_KEEPCAPS or not:
    // `setpriv` raises it after the change.
    expect(prctl(PR.SET_KEEPCAPS, 1, 0, 0, 0) == 0 and lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 89);
    expect(prctl(A, PR.CAP_AMBIENT_IS_SET, CAP_NET_RAW, 0, 0) == 0, 90);
    expect(capset(bit(CAP_NET_RAW), ALL, bit(CAP_NET_RAW)) == 0 and prctl(A, PR.CAP_AMBIENT_RAISE, CAP_NET_RAW, 0, 0) == 0, 91);
    execSelf("after-ambient", 92);
}

fn afterAmbient() noreturn {
    var r: [3]u32 = .{ 9, 9, 9 };
    _ = lib.syscall(Sys.getresuid, @intFromPtr(&r[0]), @intFromPtr(&r[1]), @intFromPtr(&r[2]));
    expect(r[0] == 1000 and r[1] == 1000 and r[2] == 1000, 93);
    const s = mine();
    expect(s.p == bit(CAP_NET_RAW) and s.e == bit(CAP_NET_RAW) and s.i == bit(CAP_NET_RAW), 94);
    expect(prctl(PR.CAP_AMBIENT, PR.CAP_AMBIENT_IS_SET, CAP_NET_RAW, 0, 0) == 1, 95);
    expect(lib.auxValue(abi.AT.SECURE).? == 0, 96);
    // Cleared, and nothing for the next program.
    expect(prctl(PR.CAP_AMBIENT, PR.CAP_AMBIENT_CLEAR_ALL, 0, 0, 0) == 0 and statusHas("\nCapAmb:\t0000000000000000\n"), 97);
    lib.exit(0);
}

// PR_SET_NO_NEW_PRIVS.

fn noNewPrivs() noreturn {
    expect(prctl(PR.GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 0, 100);
    expect(prctl(PR.SET_NO_NEW_PRIVS, 2, 0, 0, 0) == EINVAL and prctl(PR.SET_NO_NEW_PRIVS, 1, 1, 0, 0) == EINVAL, 101);
    expect(prctl(PR.GET_NO_NEW_PRIVS, 1, 0, 0, 0) == EINVAL, 102);
    expect(prctl(PR.SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0 and prctl(PR.GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 1, 103);
    expect(statusHas("\nNoNewPrivs:\t1\n"), 104);
    // A child keeps it.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) lib.exit(if (prctl(PR.GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 1) 0 else 1);
    expect(wait(child) == 0, 105);
    // CAP_SYS_ADMIN given up: not back from user 0's program.
    expect(capset(ALL & ~bit(CAP_SYS_ADMIN), ALL & ~bit(CAP_SYS_ADMIN), 0) == 0, 106);
    execSelf("after-nnp", 107);
}

fn afterNoNewPrivs() noreturn {
    expect(prctl(PR.GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 1, 108);
    const s = mine();
    expect(s.p == ALL & ~bit(CAP_SYS_ADMIN) and s.e == s.p, 109);
    lib.exit(0);
}

// The secure bits.

fn securebits() noreturn {
    expect(prctl(PR.GET_SECUREBITS, 0, 0, 0, 0) == 0, 110);
    expect(prctl(PR.SET_SECUREBITS, SECBIT_KEEP_CAPS, 0, 0, 0) == 0 and prctl(PR.GET_KEEPCAPS, 0, 0, 0, 0) == 1, 111);
    // A bit Linux does not know.
    expect(prctl(PR.SET_SECUREBITS, 0x100, 0, 0, 0) == EPERM, 112);
    // Locked: PR_SET_KEEPCAPS may not change it, nor may the lock go.
    expect(prctl(PR.SET_SECUREBITS, SECBIT_KEEP_CAPS | SECBIT_KEEP_CAPS_LOCKED, 0, 0, 0) == 0, 113);
    expect(prctl(PR.SET_KEEPCAPS, 0, 0, 0, 0) == EPERM and prctl(PR.SET_SECUREBITS, SECBIT_KEEP_CAPS, 0, 0, 0) == EPERM, 114);
    expect(prctl(PR.GET_SECUREBITS, 0, 0, 0, 0) == SECBIT_KEEP_CAPS | SECBIT_KEEP_CAPS_LOCKED, 115);
    // Without CAP_SETPCAP nothing may be set.
    expect(capset(ALL & ~bit(CAP_SETPCAP), ALL, 0) == 0 and prctl(PR.SET_SECUREBITS, SECBIT_KEEP_CAPS | SECBIT_KEEP_CAPS_LOCKED, 0, 0, 0) == EPERM, 116);
    lib.exit(0);
}

// The files' capabilities follow the filesystem user.

fn filesystemCaps() noreturn {
    expect(lib.syscall(Sys.setfsuid, 1000, 0, 0) == 0, 120);
    const s = mine();
    expect(s.e & bit(CAP_CHOWN) == 0 and s.e & bit(CAP_SETUID) != 0 and s.p == ALL, 121);
    expect(lib.syscall(Sys.setfsuid, 0, 0, 0) == 1000 and mine().e == ALL, 122);
    lib.exit(0);
}

// What else Linux asks by a capability. Each part drops the capability
// from the effective set (it stays permitted), to be refused as any
// other user, and takes it back.

const CAP_DAC_READ_SEARCH = 2;
const CAP_IPC_LOCK = 14;
const CAP_SYS_RAWIO = 17;
const CAP_SYS_NICE = 23;
const CAP_SYS_RESOURCE = 24;

const ENOENT = lib.err(.NOENT);
const ENOMEM = lib.err(.NOMEM);
const EAGAIN = lib.err(.AGAIN);
const ENOTTY = lib.err(.NOTTY);
const INF = abi.RLIM_INFINITY;
const AT_FDCWD: u64 = @bitCast(@as(i64, -100));
const AT_EMPTY_PATH = 0x1000;

/// Every capability effective but `cap`.
fn without(cap: u6) bool {
    return capset(ALL & ~bit(cap), ALL, 0) == 0;
}

/// Every capability effective again.
fn withAll() bool {
    return capset(ALL, ALL, 0) == 0;
}

fn getLimit(resource: u64) abi.RLimit {
    var r: abi.RLimit = .{ .cur = 7, .max = 7 };
    _ = lib.syscall(Sys.getrlimit, resource, @intFromPtr(&r), 0);
    return r;
}

fn setLimit(resource: u64, cur: u64, max: u64) u64 {
    const r: abi.RLimit = .{ .cur = cur, .max = max };
    return lib.syscall(Sys.setrlimit, resource, @intFromPtr(&r), 0);
}

fn limits() noreturn {
    // Linux's defaults: 8 MiB locked, no lower nice value, no real-time
    // priority.
    const ml = getLimit(abi.RLIMIT.MEMLOCK);
    expect(ml.cur == 8 << 20 and ml.max == 8 << 20, 130);
    const ni = getLimit(abi.RLIMIT.NICE);
    const rt = getLimit(abi.RLIMIT.RTPRIO);
    expect(ni.cur == 0 and ni.max == 0 and rt.cur == 0 and rt.max == 0, 131);
    // Lowered by anyone; raised again only with CAP_SYS_RESOURCE.
    const CORE = 4;
    expect(without(CAP_SYS_RESOURCE) and setLimit(CORE, 0, 4096) == 0, 132);
    expect(setLimit(CORE, 4096, 4096) == 0 and setLimit(CORE, 0, 8192) == EPERM, 133);
    expect(setLimit(abi.RLIMIT.NOFILE, 64, 64) == 0 and setLimit(abi.RLIMIT.NOFILE, 64, 128) == EPERM, 134);
    expect(withAll() and setLimit(CORE, INF, INF) == 0 and getLimit(CORE).max == INF, 135);
    expect(setLimit(abi.RLIMIT.NOFILE, 128, 1024) == 0, 136);
    // The descriptors' ceiling is MyOS's table, for anyone.
    expect(setLimit(abi.RLIMIT.NOFILE, 128, 1025) == EPERM, 137);
    lib.exit(0);
}

fn getNice(pid: u64) u64 {
    return lib.syscall(Sys.getpriority, 0, pid, 0);
}

fn setNice(pid: u64, value: i64) u64 {
    return lib.syscall(Sys.setpriority, 0, pid, @bitCast(value));
}

var path_text: [64]u8 = undefined;

/// Whether `/proc/<pid>/status` holds `text`.
fn statusOfHas(pid: u64, text: []const u8) bool {
    const path = std.fmt.bufPrintSentinel(&path_text, "/proc/{d}/status", .{pid}, 0) catch return false;
    return fileHas(path.ptr, text);
}

fn nice() noreturn {
    expect(without(CAP_SYS_NICE), 140);
    // Up is always allowed; down not, with RLIMIT_NICE at 0 (EACCES).
    expect(setNice(0, 5) == 0 and getNice(0) == 15, 141);
    expect(setNice(0, 0) == EACCES and getNice(0) == 15, 142);
    // RLIMIT_NICE 20 allows down to 0 and no lower.
    expect(setLimit(abi.RLIMIT.NICE, 20, 20) == 0, 143);
    expect(setNice(0, 0) == 0 and setNice(0, -1) == EACCES and getNice(0) == 20, 144);
    // Another user's process: EPERM, whatever the value.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        _ = lib.syscall(Sys.setresuid, 1000, 1000, 1000);
        while (true) _ = lib.syscall(Sys.pause, 0, 0, 0);
    }
    const user1000 = "\nUid:\t1000\t1000\t1000\t1000\n";
    var tries: usize = 0;
    while (tries < 100_000 and !statusOfHas(child, user1000)) : (tries += 1) _ = lib.syscall(Sys.sched_yield, 0, 0, 0);
    expect(statusOfHas(child, user1000), 145);
    expect(setNice(child, 10) == EPERM and getNice(child) == 20, 146);
    // With CAP_SYS_NICE: another user's, and below the limit.
    expect(withAll() and setNice(child, 10) == 0 and getNice(child) == 10, 147);
    expect(setNice(0, -20) == 0 and getNice(0) == 40, 148);
    _ = lib.syscall(Sys.kill, child, 9, 0);
    _ = wait(child);
    lib.exit(0);
}

fn setScheduler(policy: u64, priority: i32) u64 {
    return lib.syscall(Sys.sched_setscheduler, 0, policy, @intFromPtr(&priority));
}

fn realtime() noreturn {
    const FIFO = abi.SCHED.FIFO;
    const RR = abi.SCHED.RR;
    // A priority out of range is EINVAL for anyone, first.
    expect(setScheduler(FIFO, 0) == EINVAL and setScheduler(RR, 100) == EINVAL, 150);
    // RLIMIT_RTPRIO 0 and no CAP_SYS_NICE: EPERM, as on Linux.
    expect(without(CAP_SYS_NICE) and setScheduler(FIFO, 1) == EPERM and setScheduler(RR, 99) == EPERM, 151);
    // Within RLIMIT_RTPRIO it would be allowed: there is no real-time
    // scheduler to give it to (EINVAL); above it, EPERM.
    expect(setLimit(abi.RLIMIT.RTPRIO, 50, 50) == 0, 152);
    expect(setScheduler(FIFO, 50) == EINVAL and setScheduler(FIFO, 51) == EPERM, 153);
    expect(withAll() and setScheduler(FIFO, 99) == EINVAL, 154);
    // SCHED_OTHER stays everyone's.
    expect(without(CAP_SYS_NICE) and setScheduler(abi.SCHED.OTHER, 0) == 0, 155);
    lib.exit(0);
}

fn mlock(addr: u64, len: u64) u64 {
    return lib.syscall(Sys.mlock, addr, len, 0);
}

fn munlock(addr: u64, len: u64) u64 {
    return lib.syscall(Sys.munlock, addr, len, 0);
}

fn locking() noreturn {
    const P = 4096;
    const rw = abi.PROT.READ | abi.PROT.WRITE;
    const m = lib.mmap(0, 8 * P, rw, 0);
    expect(!lib.isError(m), 160);
    // User 0, with CAP_IPC_LOCK: past the limit, and VmLck says it.
    expect(mlock(m, 8 * P) == 0 and statusHas("\nVmLck:\t32 kB\n"), 161);
    expect(munlock(m, 8 * P) == 0 and statusHas("\nVmLck:\t0 kB\n"), 162);
    expect(setLimit(abi.RLIMIT.MEMLOCK, 2 * P, 2 * P) == 0 and mlock(m, 8 * P) == 0, 163);
    expect(munlock(m, 8 * P) == 0, 164);
    // Without it: two pages and not three; a page locked twice counts
    // once; a part of a page is the whole page.
    expect(without(CAP_IPC_LOCK), 165);
    expect(mlock(m, 2 * P) == 0 and mlock(m + P, P) == 0 and statusHas("\nVmLck:\t8 kB\n"), 166);
    expect(mlock(m + 2 * P, 1) == ENOMEM and mlock(m, 3 * P) == ENOMEM, 167);
    expect(munlock(m, P) == 0 and mlock(m + 5 * P + 100, 10) == 0 and statusHas("\nVmLck:\t8 kB\n"), 168);
    // Not mapped: ENOMEM; mlock2's one flag.
    expect(munlock(m, 8 * P) == 0 and lib.munmap(m + 7 * P, P) == 0 and mlock(m + 6 * P, 2 * P) == ENOMEM, 169);
    expect(lib.syscall(Sys.mlock2, m, P, 2) == EINVAL and lib.syscall(Sys.mlock2, m, P, 1) == 0, 170);
    // A child has nothing locked.
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) lib.exit(if (statusHas("\nVmLck:\t0 kB\n")) 0 else 1);
    expect(wait(child) == 0 and statusHas("\nVmLck:\t4 kB\n"), 171);
    // MAP_LOCKED: within the limit, then EAGAIN past it.
    const locked = lib.mmap(0, P, rw, abi.MAP.LOCKED);
    expect(!lib.isError(locked) and statusHas("\nVmLck:\t8 kB\n"), 172);
    expect(lib.mmap(0, P, rw, abi.MAP.LOCKED) == EAGAIN, 173);
    // A limit of 0: EPERM for mlock and MAP_LOCKED; munlock still goes.
    expect(setLimit(abi.RLIMIT.MEMLOCK, 0, 0) == 0, 174);
    expect(mlock(m, P) == EPERM and lib.mmap(0, P, rw, abi.MAP.LOCKED) == EPERM and munlock(m, 7 * P) == 0, 175);
    expect(withAll() and mlock(m, P) == 0, 176);
    lib.exit(0);
}

fn rawSockets() noreturn {
    const RAW = abi.SOCK.RAW;
    expect(without(CAP_NET_RAW), 180);
    expect(lib.syscall(Sys.socket, abi.AF.INET, RAW, 1) == EPERM and lib.syscall(Sys.socket, abi.AF.PACKET, RAW, 0) == EPERM, 181);
    // The ICMP datagram socket `ping` uses is anyone's.
    const echo = lib.syscall(Sys.socket, abi.AF.INET, abi.SOCK.DGRAM, 1);
    expect(!lib.isError(echo), 182);
    _ = lib.close(echo);
    // With it: a raw ICMP socket, as Linux makes one (one of a protocol
    // MyOS has none of, UDP's, is not there); a packet socket.
    expect(withAll(), 183);
    const raw = lib.syscall(Sys.socket, abi.AF.INET, RAW, 1);
    expect(!lib.isError(raw), 185);
    _ = lib.close(raw);
    expect(lib.syscall(Sys.socket, abi.AF.INET, RAW, 17) == lib.err(.PROTONOSUPPORT), 186);
    const pk = lib.syscall(Sys.socket, abi.AF.PACKET, RAW, 0);
    expect(!lib.isError(pk), 184);
    _ = lib.close(pk);
    lib.exit(0);
}

fn names() noreturn {
    // The domain name, which nothing else reads; the host name set to
    // what it is.
    var u: abi.UtsName = .{};
    expect(lib.syscall(Sys.uname, @intFromPtr(&u), 0, 0) == 0 and std.mem.eql(u8, std.mem.sliceTo(&u.nodename, 0), "myos"), 190);
    expect(without(CAP_SYS_ADMIN) and lib.syscall(Sys.setdomainname, @intFromPtr("caps"), 4, 0) == EPERM, 191);
    expect(lib.syscall(Sys.sethostname, @intFromPtr("myos"), 4, 0) == EPERM, 192);
    // Set and read back: a name of this process's own, made again while
    // another copy of this program (the suite runs two at once) has put
    // its own there meanwhile.
    expect(withAll(), 193);
    var own_buf: [16]u8 = undefined;
    var file_buf: [17]u8 = undefined;
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const own = std.fmt.bufPrint(&own_buf, "caps{d}", .{pid}) catch unreachable;
    const in_file = std.fmt.bufPrint(&file_buf, "{s}\n", .{own}) catch unreachable;
    var seen = false;
    var tries: usize = 0;
    while (!seen and tries < 1000) : (tries += 1) {
        expect(lib.syscall(Sys.setdomainname, @intFromPtr(own.ptr), own.len, 0) == 0, 194);
        seen = lib.syscall(Sys.uname, @intFromPtr(&u), 0, 0) == 0 and std.mem.eql(u8, std.mem.sliceTo(&u.domainname, 0), own) and
            fileHas("/proc/sys/kernel/domainname", in_file);
    }
    expect(seen, 195);
    var long: [65]u8 = @splat('a');
    expect(lib.syscall(Sys.sethostname, @intFromPtr(&long), 65, 0) == EINVAL, 196);
    expect(lib.syscall(Sys.sethostname, @intFromPtr("myos"), 4, 0) == 0 and fileHas("/proc/sys/kernel/hostname", "myos\n"), 197);
    // Back to none, as it was.
    expect(lib.syscall(Sys.setdomainname, @intFromPtr(&long), 0, 0) == 0, 198);
    // linkat by a descriptor alone: CAP_DAC_READ_SEARCH (ENOENT).
    const fd = lib.open("/etc/motd");
    expect(!lib.isError(fd), 201);
    expect(without(CAP_DAC_READ_SEARCH) and lib.syscall6(Sys.linkat, fd, @intFromPtr(""), AT_FDCWD, @intFromPtr("/tmp/caps-link"), AT_EMPTY_PATH, 0) == ENOENT, 202);
    // Below 64 KiB: CAP_SYS_RAWIO (EPERM); MyOS maps nothing there.
    const rw = abi.PROT.READ | abi.PROT.WRITE;
    expect(without(CAP_SYS_RAWIO) and lib.mmap(0x1000, 4096, rw, abi.MAP.FIXED) == EPERM, 203);
    expect(withAll() and lib.mmap(0x1000, 4096, rw, abi.MAP.FIXED) == ENOMEM, 204);
    lib.exit(0);
}

fn stealTerminal() noreturn {
    const m = lib.syscall6(Sys.openat, AT_FDCWD, @intFromPtr("/dev/ptmx"), abi.O.RDWR | abi.O.NOCTTY, 0, 0, 0);
    expect(!lib.isError(m), 210);
    const unlock: i32 = 0;
    expect(lib.syscall(Sys.ioctl, m, abi.TIOC.TIOCSPTLCK, @intFromPtr(&unlock)) == 0, 211);
    const s = lib.syscall(Sys.ioctl, m, abi.TIOC.TIOCGPTPEER, abi.O.RDWR | abi.O.NOCTTY);
    expect(!lib.isError(s), 212);
    // This process leads a session of its own and takes the terminal.
    expect(!lib.isError(lib.syscall(Sys.setsid, 0, 0, 0)), 213);
    expect(lib.syscall(Sys.ioctl, s, abi.TIOC.TIOCSCTTY, 0) == 0, 214);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        // A session of its own: the terminal is another session's.
        expect(!lib.isError(lib.syscall(Sys.setsid, 0, 0, 0)), 215);
        expect(lib.syscall(Sys.ioctl, s, abi.TIOC.TIOCSCTTY, 0) == EPERM, 216);
        expect(without(CAP_SYS_ADMIN) and lib.syscall(Sys.ioctl, s, abi.TIOC.TIOCSCTTY, 1) == EPERM, 217);
        expect(withAll() and lib.syscall(Sys.ioctl, s, abi.TIOC.TIOCSCTTY, 1) == 0, 218);
        var sid: i32 = 0;
        const me = lib.syscall(Sys.getpid, 0, 0, 0);
        expect(lib.syscall(Sys.ioctl, s, abi.TIOC.TIOCGSID, @intFromPtr(&sid)) == 0 and sid == me, 219);
        lib.exit(0);
    }
    const status = wait(child);
    expect(status & 0x7F == 0, 220);
    if ((status >> 8) & 0xFF != 0) lib.exit(@intCast((status >> 8) & 0xFF));
    // Taken from this session.
    var sid: i32 = 0;
    expect(lib.syscall(Sys.ioctl, s, abi.TIOC.TIOCGSID, @intFromPtr(&sid)) == ENOTTY, 221);
    lib.exit(0);
}
