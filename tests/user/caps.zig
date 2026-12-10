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
    lib.exit(0);
}

// --- capget as libcap asks it, and /proc.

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

// --- capset, and what a capability not effective takes away.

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

// --- PR_SET_KEEPCAPS.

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

// --- The bounding set.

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

// --- The ambient set.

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

// --- PR_SET_NO_NEW_PRIVS.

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

// --- The secure bits.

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

// --- The files' capabilities follow the filesystem user.

fn filesystemCaps() noreturn {
    expect(lib.syscall(Sys.setfsuid, 1000, 0, 0) == 0, 120);
    const s = mine();
    expect(s.e & bit(CAP_CHOWN) == 0 and s.e & bit(CAP_SETUID) != 0 and s.p == ALL, 121);
    expect(lib.syscall(Sys.setfsuid, 0, 0, 0) == 1000 and mine().e == ALL, 122);
    lib.exit(0);
}
