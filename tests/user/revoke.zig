//! `/test/revoke`: rights taken back from running processes
//! (`revoke.zig`).
//!
//! `myos_revoke` on a pipe's end: every descriptor of the open file
//! loses it at once, a `dup`, a child's after `fork` and one passed over
//! a Unix-domain socket (which, handed on without the `revoke` right,
//! cannot take it back itself: `EPERM`); its calls are `ENODEV`, `poll`
//! and `epoll` say hung up and in error, `fstat`, `dup` and `close` still
//! work, and a second revoke is `ENODEV`. A child waiting in `read` and
//! one waiting in `poll` when it happens end at once, with `ENODEV` and
//! with the hang-up. A mapping made through a `memfd` before stays as it
//! was, a new one is refused.
//!
//! `EVIOCREVOKE` on the PS/2 keyboard's event device, as Linux's evdev:
//! a child of the same open file waiting in `read` ends with `ENODEV`;
//! `read`, `write` and `ioctl` are `ENODEV`, a second `EVIOCREVOKE` too,
//! `poll` says `POLLHUP | POLLERR`; another open of the device is not
//! touched.
//!
//! DRM master on `/dev/dri/card0`, as Linux's `drm_auth.c`: shared by a
//! child of the same open file; `DROP_MASTER` by the parent (a seat
//! manager) makes the child's mode setting `EACCES` while its other
//! calls go on, `SET_MASTER` gives it back; the open file revoked makes
//! every call `ENODEV` and leaves the device without a master, so the
//! next open is master. Left out where the machine has no such device.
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
const O = abi.O;
const POLL = abi.POLL;
const uapi = @import("drm_uapi");

fn expect(ok: bool, check: u64) void {
    if (!ok) {
        lib.print("revoke: check {d} failed\n", .{check});
        lib.exit(check);
    }
}

const REVOKE_RIGHT: u64 = 1 << 10;

fn revoke(fd: u64) u64 {
    return lib.syscall(Sys.myos_revoke, fd, 0, 0);
}

fn rights(fd: u64, mask: u64) u64 {
    return lib.syscall(Sys.myos_rights, fd, mask, 0);
}

fn pipe() [2]u64 {
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) == 0, 200);
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

fn fork() u64 {
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(pid), 201);
    return pid;
}

fn reap(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// The child's exit code if it exited, else a number no check has.
fn exitCode(pid: u64) u64 {
    const status = reap(pid);
    return if (status & 0x7f == 0) @intCast((status >> 8) & 0xff) else 999;
}

fn pollOne(fd: u64, events: i16, timeout_ms: i64) i16 {
    var pfd: abi.PollFd = .{ .fd = @intCast(fd), .events = events, .revents = 0 };
    const n = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, @bitCast(timeout_ms));
    return if (n == 1) pfd.revents else 0;
}

fn sendByte(fd: u64) void {
    _ = lib.syscall(Sys.write, fd, @intFromPtr("x"), 1);
}

fn fstatOk(fd: u64) bool {
    var st: abi.Stat = undefined;
    return lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) == 0;
}

var path_buf: [96:0]u8 = undefined;

fn pathOf(comptime fmt: []const u8, args: anytype) [*:0]const u8 {
    const s = std.fmt.bufPrint(&path_buf, fmt, args) catch unreachable;
    path_buf[s.len] = 0;
    return &path_buf;
}

/// Until the process `pid` sleeps (`S` in `/proc/<pid>/stat`): it is then
/// in the wait it was about to make. False if it never does.
fn untilAsleep(pid: u64) bool {
    var tries: u32 = 0;
    while (tries < 20000) : (tries += 1) {
        const fd = lib.syscall(Sys.open, @intFromPtr(pathOf("/proc/{d}/stat", .{pid})), O.RDONLY, 0);
        if (lib.isError(fd)) return false;
        var buf: [256]u8 = undefined;
        const n = lib.read(fd, &buf);
        _ = lib.close(fd);
        if (lib.isError(n)) return false;
        const text = buf[0..n];
        if (std.mem.lastIndexOfScalar(u8, text, ')')) |at| {
            if (at + 2 < text.len and text[at + 2] == 'S') return true;
        }
        lib.yield();
    }
    return false;
}

/// A control buffer for one descriptor (`SCM_RIGHTS`).
const OneFd = extern struct {
    head: abi.CmsgHdr = .{ .len = @sizeOf(abi.CmsgHdr) + 4, .level = abi.SOL.SOCKET, .type = abi.SCM.RIGHTS },
    fd: i32 = -1,
    pad: [4]u8 = @splat(0),
};

fn sendFd(sock: u64, fd: u64) u64 {
    var control: OneFd = .{ .fd = @intCast(fd) };
    const one = [_]abi.IoVec{.{ .base = @intFromPtr("f"), .len = 1 }};
    const msg: abi.MsgHdr = .{ .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(abi.CmsgHdr) + 4 };
    return lib.syscall(Sys.sendmsg, sock, @intFromPtr(&msg), 0);
}

fn recvFd(sock: u64) ?u64 {
    var byte: [1]u8 = undefined;
    var control: OneFd = .{};
    const one = [_]abi.IoVec{.{ .base = @intFromPtr(&byte), .len = 1 }};
    var msg: abi.MsgHdr = .{ .iov = @intFromPtr(&one), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(OneFd) };
    if (lib.syscall(Sys.recvmsg, sock, @intFromPtr(&msg), 0) != 1 or control.fd < 0) return null;
    return @intCast(control.fd);
}

pub fn main() noreturn {
    copies();
    waiting();
    mapping();
    evdev();
    drm();
    lib.exit(0);
}

/// Every copy of the open file loses it at once: a `dup`, a child's, one
/// passed over a socket; what only describes the descriptor still works.
fn copies() void {
    var buf: [8]u8 = undefined;
    const p = pipe();
    const r = p[0];
    expect(rights(r, 0xFFFF) & REVOKE_RIGHT != 0, 1); // every descriptor starts with it
    const d = lib.syscall(Sys.dup, r, 0, 0);
    expect(!lib.isError(d), 2);
    sendByte(p[1]);

    // Passed over a socket without the right to take it back.
    var sv: [2]i32 = undefined;
    expect(lib.syscall6(Sys.socketpair, abi.AF.UNIX, abi.SOCK.STREAM, 0, @intFromPtr(&sv), 0, 0) == 0, 3);
    const go = pipe();
    const child = fork();
    if (child == 0) {
        _ = lib.close(@intCast(sv[0]));
        _ = lib.close(go[1]);
        const got = recvFd(@intCast(sv[1])) orelse lib.exit(20);
        if (rights(got, 0xFFFF) & REVOKE_RIGHT != 0) lib.exit(21);
        if (revoke(got) != lib.err(.PERM)) lib.exit(22); // not the receiver's to take
        if (lib.read(got, &buf) != 1) lib.exit(23); // it works until taken back
        sendByte(@intCast(sv[1]));
        _ = lib.read(go[0], &buf); // until the parent has revoked
        // The passed one, and the child's own copy from `fork`.
        if (lib.read(got, &buf) != lib.err(.NODEV)) lib.exit(24);
        if (lib.read(r, &buf) != lib.err(.NODEV)) lib.exit(25);
        if (pollOne(got, POLL.IN, 0) != POLL.HUP | POLL.ERR) lib.exit(26);
        if (!fstatOk(got) or lib.close(got) != 0) lib.exit(27);
        lib.exit(0);
    }
    _ = lib.close(@intCast(sv[1]));
    _ = lib.close(go[0]);
    const narrow = lib.syscall(Sys.dup, r, 0, 0);
    expect(rights(narrow, 0xFFFF & ~REVOKE_RIGHT) & REVOKE_RIGHT == 0, 4);
    expect(sendFd(@intCast(sv[0]), narrow) == 1, 5);
    _ = lib.close(narrow);
    expect(lib.read(@intCast(sv[0]), &buf) == 1, 6); // the child read the byte

    // Taken back by the giver, through its own descriptor.
    const ep = lib.syscall(Sys.epoll_create1, 0, 0, 0);
    var watch: abi.EpollEvent = .{ .events = abi.EPOLL.IN, .data = 7 };
    expect(lib.syscall6(Sys.epoll_ctl, ep, abi.EPOLL.CTL_ADD, d, @intFromPtr(&watch), 0, 0) == 0, 7);
    expect(revoke(r) == 0, 8);
    sendByte(go[1]);
    expect(exitCode(child) == 0, 9);
    expect(lib.read(r, &buf) == lib.err(.NODEV) and lib.read(d, &buf) == lib.err(.NODEV), 10);
    expect(lib.syscall(Sys.ioctl, d, abi.TIOC.FIONREAD, @intFromPtr(&buf)) == lib.err(.NODEV), 11);
    expect(pollOne(r, POLL.IN, 0) == POLL.HUP | POLL.ERR, 12);
    var seen: abi.EpollEvent = .{ .events = 0, .data = 0 };
    expect(lib.syscall6(Sys.epoll_wait, ep, @intFromPtr(&seen), 1, 0, 0, 0) == 1 and seen.data == 7 and seen.events & (abi.EPOLL.HUP | abi.EPOLL.ERR) == abi.EPOLL.HUP | abi.EPOLL.ERR, 13);
    expect(revoke(d) == lib.err(.NODEV), 14); // once
    // What only describes the descriptor goes on.
    expect(fstatOk(r) and lib.syscall(Sys.fcntl, r, 1, 0) == 0, 15); // F_GETFD
    const again = lib.syscall(Sys.dup, r, 0, 0);
    expect(!lib.isError(again) and lib.read(again, &buf) == lib.err(.NODEV), 16);
    // The other end is another open file: not taken back.
    expect(lib.syscall(Sys.write, p[1], @intFromPtr("y"), 1) == 1, 17);
    expect(revoke(99) == lib.err(.BADF), 18);
    for ([_]u64{ again, r, d, p[1], ep, @intCast(sv[0]), go[1] }) |fd| expect(lib.close(fd) == 0, 19);
}

/// A call waiting through the open file when it is taken back ends:
/// `read` with `ENODEV`, `poll` with the hang-up.
fn waiting() void {
    var buf: [8]u8 = undefined;
    const p = pipe();
    const sync = pipe();
    const reader = fork();
    if (reader == 0) {
        _ = lib.close(sync[0]);
        sendByte(sync[1]);
        lib.exit(if (lib.read(p[0], &buf) == lib.err(.NODEV)) 0 else 1);
    }
    const poller = fork();
    if (poller == 0) {
        _ = lib.close(sync[0]);
        sendByte(sync[1]);
        lib.exit(if (pollOne(p[0], POLL.IN, -1) == POLL.HUP | POLL.ERR) 0 else 1);
    }
    expect(lib.read(sync[0], buf[0..1]) == 1 and lib.read(sync[0], buf[0..1]) == 1, 30);
    expect(untilAsleep(reader) and untilAsleep(poller), 31);
    expect(revoke(p[0]) == 0, 32);
    expect(exitCode(reader) == 0, 33);
    expect(exitCode(poller) == 0, 34);
    for ([_]u64{ p[0], p[1], sync[0], sync[1] }) |fd| _ = lib.close(fd);
}

/// A mapping made through the open file stays; a new one is refused.
fn mapping() void {
    const fd = lib.syscall(Sys.memfd_create, @intFromPtr("revoked"), 0, 0);
    expect(!lib.isError(fd), 40);
    expect(lib.syscall(Sys.ftruncate, fd, 4096, 0) == 0, 41);
    const rw = abi.PROT.READ | abi.PROT.WRITE;
    const at = lib.syscall6(Sys.mmap, 0, 4096, rw, abi.MAP.SHARED, fd, 0);
    expect(!lib.isError(at), 42);
    const bytes: [*]volatile u8 = @ptrFromInt(at);
    bytes[0] = 'A';
    expect(revoke(fd) == 0, 43);
    expect(lib.isError(lib.syscall6(Sys.mmap, 0, 4096, rw, abi.MAP.SHARED, fd, 0)) and
        lib.syscall6(Sys.mmap, 0, 4096, rw, abi.MAP.SHARED, fd, 0) == lib.err(.NODEV), 44);
    bytes[1] = 'B';
    expect(bytes[0] == 'A' and bytes[1] == 'B', 45);
    var buf: [2]u8 = undefined;
    expect(lib.syscall(Sys.pread64, fd, @intFromPtr(&buf), 2) == lib.err(.NODEV), 46);
    expect(lib.munmap(at, 4096) == 0 and lib.close(fd) == 0, 47);
}

const Event = extern struct { sec: i64, usec: i64, type: u16, code: u16, value: i32 };

fn ioc(dir: u32, nr: u8, size: u32) u64 {
    return @as(u64, dir) << 30 | @as(u64, size) << 16 | @as(u64, 'E') << 8 | nr;
}
const EVIOCGVERSION = ioc(2, 0x01, 4);
const EVIOCREVOKE = ioc(1, 0x91, 4);
fn EVIOCGNAME(len: u32) u64 {
    return ioc(2, 0x06, len);
}

/// The event device of the PS/2 keyboard, by its name: its number.
fn keyboard() ?u32 {
    var i: u32 = 0;
    while (i < 32) : (i += 1) {
        const fd = lib.syscall(Sys.open, @intFromPtr(pathOf("/dev/input/event{d}", .{i})), O.RDONLY | O.NONBLOCK, 0);
        if (lib.isError(fd)) continue;
        defer _ = lib.close(fd);
        var buf: [128]u8 = undefined;
        const n = lib.syscall(Sys.ioctl, fd, EVIOCGNAME(buf.len), @intFromPtr(&buf));
        if (lib.isError(n) or n == 0) continue;
        if (std.mem.eql(u8, buf[0 .. n - 1], "AT Translated Set 2 keyboard")) return i;
    }
    return null;
}

/// `EVIOCREVOKE`: as Linux's evdev, for every descriptor of the open
/// file, a child's waiting in `read` too.
fn evdev() void {
    const k = keyboard() orelse return lib.print("revoke: no PS/2 keyboard, EVIOCREVOKE left out\n", .{});
    const fd = lib.syscall(Sys.open, @intFromPtr(pathOf("/dev/input/event{d}", .{k})), O.RDWR, 0);
    expect(!lib.isError(fd), 50);
    const other = lib.syscall(Sys.open, @intFromPtr(pathOf("/dev/input/event{d}", .{k})), O.RDWR | O.NONBLOCK, 0);
    expect(!lib.isError(other), 51);
    var events: [4]Event = undefined;
    const sync = pipe();
    const child = fork();
    if (child == 0) {
        sendByte(sync[1]);
        const n = lib.syscall(Sys.read, fd, @intFromPtr(&events), @sizeOf(@TypeOf(events)));
        lib.exit(if (n == lib.err(.NODEV)) 0 else 1);
    }
    var buf: [1]u8 = undefined;
    expect(lib.read(sync[0], &buf) == 1 and untilAsleep(child), 52);
    expect(lib.syscall(Sys.ioctl, fd, EVIOCREVOKE, 1) == lib.err(.INVAL), 53);
    expect(lib.syscall(Sys.ioctl, fd, EVIOCREVOKE, 0) == 0, 54);
    expect(exitCode(child) == 0, 55);
    var version: u32 = 0;
    expect(lib.syscall(Sys.ioctl, fd, EVIOCGVERSION, @intFromPtr(&version)) == lib.err(.NODEV), 56);
    expect(lib.syscall(Sys.ioctl, fd, EVIOCREVOKE, 0) == lib.err(.NODEV), 57);
    const key = [_]Event{
        .{ .sec = 0, .usec = 0, .type = 1, .code = 30, .value = 1 },
        .{ .sec = 0, .usec = 0, .type = 0, .code = 0, .value = 0 },
    };
    expect(lib.syscall(Sys.write, fd, @intFromPtr(&key), @sizeOf(@TypeOf(key))) == lib.err(.NODEV), 58);
    expect(lib.syscall(Sys.read, fd, @intFromPtr(&events), @sizeOf(@TypeOf(events))) == lib.err(.NODEV), 59);
    expect(pollOne(fd, POLL.IN | POLL.OUT, 0) == POLL.HUP | POLL.ERR, 60);
    // Another open of the device is its own: it goes on.
    expect(lib.syscall(Sys.ioctl, other, EVIOCGVERSION, @intFromPtr(&version)) == 0, 61);
    expect(lib.syscall(Sys.write, other, @intFromPtr(&key), @sizeOf(@TypeOf(key))) == @sizeOf(@TypeOf(key)), 62);
    expect(lib.syscall(Sys.read, other, @intFromPtr(&events), @sizeOf(@TypeOf(events))) == 2 * @sizeOf(Event), 63);
    const up = [_]Event{
        .{ .sec = 0, .usec = 0, .type = 1, .code = 30, .value = 0 },
        .{ .sec = 0, .usec = 0, .type = 0, .code = 0, .value = 0 },
    };
    _ = lib.syscall(Sys.write, other, @intFromPtr(&up), @sizeOf(@TypeOf(up))); // the key let go again
    for ([_]u64{ fd, other, sync[0], sync[1] }) |f| _ = lib.close(f);
}

const R = uapi.IOCTL;

fn drmIoctl(fd: u64, request: u32, arg: anytype) u64 {
    return lib.syscall(Sys.ioctl, fd, request, @intFromPtr(arg));
}

/// A mode-setting call, which needs master (`DRM_MASTER`): `EACCES`
/// without it, something else (no CRTC 0) with it.
fn setCrtc(fd: u64) u64 {
    var c: uapi.Crtc = .{};
    return drmIoctl(fd, R.MODE_SETCRTC, &c);
}

/// A call anyone may make.
fn resources(fd: u64) u64 {
    var res: uapi.CardRes = .{};
    return drmIoctl(fd, R.MODE_GETRESOURCES, &res);
}

/// Asks the child of `drm` to check what it may do now (`what`): true
/// if it found it so.
fn childFinds(to: u64, from: u64, what: *const [1]u8) bool {
    var buf: [1]u8 = undefined;
    _ = lib.syscall(Sys.write, to, @intFromPtr(what), 1);
    return lib.read(from, &buf) == 1 and buf[0] == '1';
}

/// DRM master as Linux's `drm_auth.c` has it, taken away and given back
/// by a seat manager holding the same open file, then the open file
/// revoked.
fn drm() void {
    const card = lib.syscall(Sys.open, @intFromPtr("/dev/dri/card0"), O.RDWR | O.CLOEXEC, 0);
    if (lib.isError(card)) return lib.print("revoke: no display, DRM master left out\n", .{});
    expect(setCrtc(card) != lib.err(.ACCES), 70); // the first open is master
    const ask = pipe();
    const told = pipe();
    const child = fork();
    if (child == 0) {
        // The compositor: what it may do after each step the parent takes.
        _ = lib.close(ask[1]);
        _ = lib.close(told[0]);
        var buf: [1]u8 = undefined;
        while (lib.read(ask[0], &buf) == 1) {
            const ok = switch (buf[0]) {
                'm' => setCrtc(card) != lib.err(.ACCES) and resources(card) == 0, // master
                'n' => setCrtc(card) == lib.err(.ACCES) and resources(card) == 0, // not master
                'r' => setCrtc(card) == lib.err(.NODEV) and resources(card) == lib.err(.NODEV), // revoked
                else => false,
            };
            _ = lib.syscall(Sys.write, told[1], @intFromPtr(if (ok) "1" else "0"), 1);
        }
        lib.exit(0);
    }
    _ = lib.close(ask[0]);
    _ = lib.close(told[1]);
    expect(childFinds(ask[1], told[0], "m"), 71); // shared by the child of the same open file
    expect(lib.syscall(Sys.ioctl, card, R.DROP_MASTER, 0) == 0, 72);
    expect(childFinds(ask[1], told[0], "n"), 73); // mode setting refused, the rest goes on
    expect(lib.syscall(Sys.ioctl, card, R.DROP_MASTER, 0) == lib.err(.INVAL), 74); // not master
    expect(lib.syscall(Sys.ioctl, card, R.SET_MASTER, 0) == 0, 75);
    expect(childFinds(ask[1], told[0], "m"), 76);
    expect(revoke(card) == 0, 77);
    expect(childFinds(ask[1], told[0], "r"), 78);
    expect(lib.syscall(Sys.ioctl, card, R.SET_MASTER, 0) == lib.err(.NODEV), 79);
    _ = lib.close(ask[1]);
    expect(exitCode(child) == 0, 80);
    // Nobody is master now: the next open is.
    const next = lib.syscall(Sys.open, @intFromPtr("/dev/dri/card0"), O.RDWR | O.CLOEXEC, 0);
    expect(!lib.isError(next) and setCrtc(next) != lib.err(.ACCES), 81);
    for ([_]u64{ next, card, told[0] }) |fd| _ = lib.close(fd);
}
