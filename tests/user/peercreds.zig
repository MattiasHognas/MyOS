//! `/test/peercreds`: who is at the other end of a Unix-domain socket,
//! and who sent a message, as Linux tells them (`unix.zig`):
//!
//! - `SO_PEERCRED` and `SO_PEERGROUPS` of a pair, of nobody (a fresh
//!   socket: process 0, user and group -1; `ENODATA`), with too little
//!   room (`ERANGE` and the length needed);
//! - both ways of a connection: the server reads the client's process,
//!   effective user and group and groups as they were at `connect`,
//!   after the client changed all of them; the client reads the
//!   server's as of `listen`, which a second `listen` makes new; a
//!   datagram socket's `connect` takes nobody's;
//! - `SO_PASSCRED` and `SCM_CREDENTIALS` on datagrams: nothing without
//!   it; the sender's process and real user and group when either end
//!   asks; process 0 and user 65534 for one sent when neither asked;
//!   user 0 may say any user and group of a process there is, nobody a
//!   process there is not (`ESRCH`) or -1 (`EINVAL`); with descriptors
//!   in the same message (the credentials first), with too little room
//!   (`MSG_CTRUNC`);
//! - a sender that is not user 0 says its own process and its real,
//!   effective or saved user and group, and nothing else (`EPERM`);
//! - on a stream, a read that asks ends where the sender changes, one
//!   that does not reads on; a sender that would make more changes than
//!   a stream keeps waits, as for room;
//! - a listener's `SO_PASSCRED` is its connections', from before
//!   `accept`.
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
const AF = abi.AF;
const SOCK = abi.SOCK;
const Ucred = abi.Ucred;

const NONE: u32 = 0xFFFF_FFFF;
const EPERM = lib.err(.PERM);
const EINVAL = lib.err(.INVAL);

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn getpid() u32 {
    return @intCast(lib.syscall(Sys.getpid, 0, 0, 0));
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// Wait for the child `pid`; its failing check is this program's.
fn reap(pid: u64) void {
    const status = wait(pid);
    if (status & 0x7F != 0) lib.exit(200); // killed
    const code: u64 = @intCast((status >> 8) & 0xFF);
    if (code != 0) lib.exit(code);
}

// --- Sockets.

const Addr = extern struct { family: u16 = AF.UNIX, path: [108]u8 = @splat(0) };

/// An abstract name of this process's own (two copies run at once).
fn nameOf(tag: u8) struct { a: Addr, len: u32 } {
    var a: Addr = .{};
    const text = "myos-peercreds-";
    @memcpy(a.path[1..][0..text.len], text);
    var at: usize = 1 + text.len;
    var pid = getpid();
    while (pid != 0) : (pid /= 10) {
        a.path[at] = '0' + @as(u8, @intCast(pid % 10));
        at += 1;
    }
    a.path[at] = tag;
    return .{ .a = a, .len = @intCast(2 + at + 1) };
}

fn socket(kind: u64) u64 {
    const fd = lib.syscall(Sys.socket, AF.UNIX, kind, 0);
    expect(!lib.isError(fd), 901);
    return fd;
}

fn pair(kind: u64) [2]u64 {
    var fds: [2]i32 = .{ -1, -1 };
    expect(lib.syscall6(Sys.socketpair, AF.UNIX, kind, 0, @intFromPtr(&fds), 0, 0) == 0, 902);
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

fn bindTo(fd: u64, n: anytype) u64 {
    return lib.syscall(Sys.bind, fd, @intFromPtr(&n.a), n.len);
}

fn connectTo(fd: u64, n: anytype) u64 {
    return lib.syscall(Sys.connect, fd, @intFromPtr(&n.a), n.len);
}

fn close(fd: u64) void {
    expect(lib.syscall(Sys.close, fd, 0, 0) == 0, 903);
}

fn send(fd: u64, data: []const u8, flags: u64) u64 {
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(data.ptr), data.len, flags, 0, 0);
}

fn recv(fd: u64, buf: []u8) u64 {
    return lib.syscall6(Sys.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, 0, 0, 0);
}

fn getOpt(fd: u64, name: u64, value: anytype, len: *u32) u64 {
    return lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, name, @intFromPtr(value), @intFromPtr(len), 0);
}

fn setOpt(fd: u64, name: u64, value: u32) u64 {
    return lib.syscall6(Sys.setsockopt, fd, abi.SOL.SOCKET, name, @intFromPtr(&value), 4, 0);
}

fn passcred(fd: u64) u32 {
    var v: u32 = 7;
    var len: u32 = 4;
    expect(getOpt(fd, abi.SO.PASSCRED, &v, &len) == 0 and len == 4, 904);
    return v;
}

fn peer(fd: u64) Ucred {
    var c: Ucred = .{ .pid = -7, .uid = 7, .gid = 7 };
    var len: u32 = @sizeOf(Ucred);
    expect(getOpt(fd, abi.SO.PEERCRED, &c, &len) == 0 and len == @sizeOf(Ucred), 905);
    return c;
}

fn is(c: Ucred, pid: u32, uid: u32, gid: u32) bool {
    return c.pid == @as(i32, @intCast(pid)) and c.uid == uid and c.gid == gid;
}

/// Whether `fd`'s peer's groups are `want`, exactly.
fn groupsAre(fd: u64, want: []const u32) bool {
    var got: [16]u32 = @splat(0xEEEE);
    var len: u32 = @sizeOf(@TypeOf(got));
    if (getOpt(fd, abi.SO.PEERGROUPS, &got, &len) != 0) return false;
    return len == 4 * want.len and std.mem.eql(u32, got[0..want.len], want);
}

// --- Messages with who sent them.

const Creds = extern struct { head: abi.CmsgHdr, cred: Ucred, _pad: u32 = 0 };
const CredsAndFd = extern struct { creds: Creds, head: abi.CmsgHdr, fd: i32, _pad: i32 = 0 };

fn credsMsg(c: Ucred) Creds {
    return .{ .head = .{ .len = @sizeOf(abi.CmsgHdr) + @sizeOf(Ucred), .level = abi.SOL.SOCKET, .type = abi.SCM.CREDENTIALS }, .cred = c };
}

/// `sendmsg` of `data` saying it is from `c`.
fn sendAs(fd: u64, data: []const u8, c: Ucred, flags: u64) u64 {
    var control = credsMsg(c);
    const piece = [_]abi.IoVec{.{ .base = @intFromPtr(data.ptr), .len = data.len }};
    const msg: abi.MsgHdr = .{ .iov = @intFromPtr(&piece), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(Creds) };
    return lib.syscall(Sys.sendmsg, fd, @intFromPtr(&msg), flags);
}

/// What `recvmsg` gave: the bytes, who sent them if it said, and the rest.
const Got = struct { n: u64, creds: ?Ucred, control_len: u64, flags: i32 };

fn recvAs(fd: u64, buf: []u8, room: u64, flags: u64) Got {
    var control: [64]u8 align(8) = @splat(0);
    const piece = [_]abi.IoVec{.{ .base = @intFromPtr(buf.ptr), .len = buf.len }};
    var msg: abi.MsgHdr = .{ .iov = @intFromPtr(&piece), .iov_len = 1, .control = @intFromPtr(&control), .control_len = room };
    const n = lib.syscall(Sys.recvmsg, fd, @intFromPtr(&msg), flags);
    var got: Got = .{ .n = n, .creds = null, .control_len = msg.control_len, .flags = msg.flags };
    const head: *const abi.CmsgHdr = @ptrCast(&control);
    if (msg.control_len >= @sizeOf(abi.CmsgHdr) + @sizeOf(Ucred) and head.level == abi.SOL.SOCKET and head.type == abi.SCM.CREDENTIALS) {
        got.creds = std.mem.bytesToValue(Ucred, control[@sizeOf(abi.CmsgHdr)..][0..@sizeOf(Ucred)]);
    }
    return got;
}

fn gotAs(g: Got, n: u64, pid: u32, uid: u32, gid: u32) bool {
    const c = g.creds orelse return false;
    return g.n == n and is(c, pid, uid, gid);
}

// --- The parts.

/// `SO_PEERCRED` and `SO_PEERGROUPS` of pairs and of nobody.
fn pairs(me: u32) void {
    for ([_]u64{ SOCK.STREAM, SOCK.DGRAM }) |kind| {
        const s = pair(kind);
        expect(is(peer(s[0]), me, 0, 0) and is(peer(s[1]), me, 0, 0), 1);
        expect(groupsAre(s[0], &.{ 3, 5 }) and groupsAre(s[1], &.{ 3, 5 }), 2); // sorted
        // Too little room: `ERANGE`, and how much is needed.
        var two: [2]u32 = .{ 0, 0 };
        var len: u32 = 4;
        expect(getOpt(s[0], abi.SO.PEERGROUPS, &two, &len) == lib.err(.RANGE) and len == 8, 3);
        len = 0;
        expect(getOpt(s[0], abi.SO.PEERGROUPS, &two, &len) == lib.err(.RANGE) and len == 8, 4);
        // `SO_PEERCRED` as far as the room goes.
        var c: Ucred = .{ .pid = -7, .uid = 7, .gid = 7 };
        len = 4;
        expect(getOpt(s[0], abi.SO.PEERCRED, &c, &len) == 0 and len == 4 and c.pid == @as(i32, @intCast(me)) and c.uid == 7, 5);
        len = 64;
        expect(getOpt(s[0], abi.SO.PEERCRED, &c, &len) == 0 and len == @sizeOf(Ucred), 6);
        close(s[0]);
        // What the pair was made with stays when the other end is gone.
        expect(is(peer(s[1]), me, 0, 0), 7);
        close(s[1]);
    }
    // Nobody at the other end.
    const fresh = socket(SOCK.STREAM);
    expect(is(peer(fresh), 0, NONE, NONE), 8);
    var g: [1]u32 = .{0};
    var len: u32 = 4;
    expect(getOpt(fresh, abi.SO.PEERGROUPS, &g, &len) == lib.err(.NODATA), 9);
    close(fresh);
}

/// The client of `connection`, in a child: as user 1000 and group 200
/// with group 7 (user 0 kept as its saved user), it connects, checks the
/// server's as of `listen`, then changes every ID and group it has and
/// says so with a byte; then waits for the end.
fn client(name: anytype, server: u32) noreturn {
    const seven = [_]u32{7};
    expect(lib.syscall(Sys.setgroups, 1, @intFromPtr(&seven), 0) == 0, 20);
    expect(lib.syscall(Sys.setresgid, 200, 200, 200) == 0 and lib.syscall(Sys.setresuid, 1000, 1000, 0) == 0, 21);
    const c = socket(SOCK.STREAM);
    expect(connectTo(c, name) == 0, 22);
    // The server as it was at `listen`: group 0, not the 50 it has now.
    expect(is(peer(c), server, 0, 0) and groupsAre(c, &.{ 3, 5 }), 23);
    // Every ID and group changed since.
    const nine = [_]u32{9};
    expect(lib.syscall(Sys.setresuid, 0, 0, 0) == 0, 24);
    expect(lib.syscall(Sys.setresgid, 300, 300, 300) == 0 and lib.syscall(Sys.setgroups, 1, @intFromPtr(&nine), 0) == 0, 25);
    expect(lib.syscall(Sys.setresuid, 2000, 2000, 2000) == 0, 26);
    expect(send(c, "x", 0) == 1, 27);
    var buf: [4]u8 = undefined;
    expect(recv(c, &buf) == 0, 28); // the server closed
    lib.exit(0);
}

/// Both ways of a connection, and a datagram socket's `connect`.
fn connection(me: u32) void {
    const name = nameOf('s');
    const l = socket(SOCK.STREAM);
    expect(bindTo(l, name) == 0 and lib.syscall(Sys.listen, l, 4, 0) == 0, 30);
    // Changed after `listen`: the clients are told what was.
    expect(lib.syscall(Sys.setresgid, NONE, 50, NONE) == 0, 31);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) client(name, me);
    const conn = lib.syscall(Sys.accept, l, 0, 0);
    expect(!lib.isError(conn), 32);
    var buf: [4]u8 = undefined;
    expect(recv(conn, &buf) == 1, 33); // the client has changed
    // The client as it was at `connect`.
    expect(is(peer(conn), @intCast(child), 1000, 200) and groupsAre(conn, &.{7}), 34);
    // A second `listen` says who listens now.
    expect(lib.syscall(Sys.listen, l, 4, 0) == 0, 35);
    const c2 = socket(SOCK.STREAM);
    expect(connectTo(c2, name) == 0 and is(peer(c2), me, 0, 50), 36);
    const conn2 = lib.syscall(Sys.accept, l, 0, 0);
    expect(!lib.isError(conn2) and is(peer(conn2), me, 0, 50), 37);
    expect(lib.syscall(Sys.setresgid, NONE, 0, NONE) == 0, 38);
    close(conn);
    reap(child);
    close(conn2);
    close(c2);
    close(l);

    // A datagram socket's `connect` takes nobody's, as on Linux.
    const dname = nameOf('d');
    const server = socket(SOCK.DGRAM);
    expect(bindTo(server, dname) == 0, 39);
    const d = socket(SOCK.DGRAM);
    expect(connectTo(d, dname) == 0 and is(peer(d), 0, NONE, NONE), 40);
    // Sent to an address, with who sent it if the receiver asks.
    expect(setOpt(server, abi.SO.PASSCRED, 1) == 0, 41);
    const loose = socket(SOCK.DGRAM);
    expect(lib.syscall6(Sys.sendto, loose, @intFromPtr("to".ptr), 2, 0, @intFromPtr(&dname.a), dname.len) == 2, 42);
    var two: [8]u8 = undefined;
    expect(gotAs(recvAs(server, &two, 64, 0), 2, me, 0, 0), 43);
    close(loose);
    close(d);
    close(server);
}

/// `SO_PASSCRED` and `SCM_CREDENTIALS` on datagrams, as user 0.
fn datagrams(me: u32) void {
    const d = pair(SOCK.DGRAM);
    var buf: [16]u8 = undefined;
    // Not asked: nothing.
    expect(passcred(d[1]) == 0 and send(d[0], "a", 0) == 1, 50);
    const plain = recvAs(d[1], &buf, 64, 0);
    expect(plain.n == 1 and plain.creds == null and plain.control_len == 0, 51);
    // Asked: the sender's process, real user and real group.
    expect(setOpt(d[1], abi.SO.PASSCRED, 1) == 0 and passcred(d[1]) == 1, 52);
    expect(send(d[0], "bb", 0) == 2, 53);
    const asked = recvAs(d[1], &buf, 64, 0);
    expect(gotAs(asked, 2, me, 0, 0) and asked.control_len == 32 and asked.flags == 0, 54);
    // User 0 may say any user and group, of a process there is.
    expect(sendAs(d[0], "c", .{ .pid = @intCast(me), .uid = 1234, .gid = 5678 }, 0) == 1, 55);
    expect(gotAs(recvAs(d[1], &buf, 64, 0), 1, me, 1234, 5678), 56);
    {
        // Another process's, while it is there.
        const hold = pair(SOCK.STREAM);
        const other = lib.syscall(Sys.fork, 0, 0, 0);
        if (other == 0) lib.exit(if (recv(hold[1], &buf) == 1) 0 else 57);
        expect(sendAs(d[0], "d", .{ .pid = @intCast(other), .uid = 0, .gid = 0 }, 0) == 1, 57);
        expect(gotAs(recvAs(d[1], &buf, 64, 0), 1, @intCast(other), 0, 0), 58);
        expect(send(hold[0], "x", 0) == 1, 57);
        reap(other);
        close(hold[0]);
        close(hold[1]);
    }
    expect(sendAs(d[0], "e", .{ .pid = 999_999, .uid = 0, .gid = 0 }, 0) == lib.err(.SRCH), 59);
    expect(sendAs(d[0], "e", .{ .pid = 0, .uid = 0, .gid = 0 }, 0) == lib.err(.SRCH), 60);
    expect(sendAs(d[0], "e", .{ .pid = @intCast(me), .uid = NONE, .gid = 0 }, 0) == EINVAL, 61);
    expect(sendAs(d[0], "e", .{ .pid = @intCast(me), .uid = 0, .gid = NONE }, 0) == EINVAL, 62);
    {
        // A `struct ucred` of the wrong length.
        var control = credsMsg(.{ .pid = @intCast(me), .uid = 0, .gid = 0 });
        control.head.len -= 4;
        const piece = [_]abi.IoVec{.{ .base = @intFromPtr("e".ptr), .len = 1 }};
        const msg: abi.MsgHdr = .{ .iov = @intFromPtr(&piece), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(Creds) };
        expect(lib.syscall(Sys.sendmsg, d[0], @intFromPtr(&msg), 0) == EINVAL, 63);
    }
    expect(lib.syscall6(Sys.recvfrom, d[1], @intFromPtr(&buf), buf.len, abi.MSG.DONTWAIT, 0, 0) == lib.err(.AGAIN), 64); // none of those went
    // Sent when neither end asked, read when the receiver does: process
    // 0, user and group 65534.
    expect(setOpt(d[1], abi.SO.PASSCRED, 0) == 0 and send(d[0], "f", 0) == 1 and setOpt(d[1], abi.SO.PASSCRED, 1) == 0, 65);
    expect(gotAs(recvAs(d[1], &buf, 64, 0), 1, 0, 65534, 65534), 66);
    // The sender's asking is enough to send them.
    expect(setOpt(d[1], abi.SO.PASSCRED, 0) == 0 and setOpt(d[0], abi.SO.PASSCRED, 1) == 0, 67);
    expect(send(d[0], "g", 0) == 1 and setOpt(d[1], abi.SO.PASSCRED, 1) == 0, 68);
    // Looked at, then taken: both say who.
    expect(gotAs(recvAs(d[1], &buf, 64, abi.MSG.PEEK), 1, me, 0, 0), 69);
    expect(gotAs(recvAs(d[1], &buf, 64, 0), 1, me, 0, 0), 70);
    expect(setOpt(d[0], abi.SO.PASSCRED, 0) == 0, 71);
    // Too little room for them: cut, and said so.
    expect(send(d[0], "h", 0) == 1, 72);
    const cut = recvAs(d[1], &buf, 20, 0);
    expect(cut.n == 1 and cut.flags & abi.MSG.CTRUNC != 0 and cut.control_len == 20, 73);
    // With a descriptor in the same message: who sent it first.
    {
        var fds: [2]i32 = .{ -1, -1 };
        expect(lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) == 0, 74);
        var control: CredsAndFd = .{
            .creds = credsMsg(.{ .pid = @intCast(me), .uid = 77, .gid = 88 }),
            .head = .{ .len = @sizeOf(abi.CmsgHdr) + 4, .level = abi.SOL.SOCKET, .type = abi.SCM.RIGHTS },
            .fd = fds[1],
        };
        const piece = [_]abi.IoVec{.{ .base = @intFromPtr("i".ptr), .len = 1 }};
        const msg: abi.MsgHdr = .{ .iov = @intFromPtr(&piece), .iov_len = 1, .control = @intFromPtr(&control), .control_len = @sizeOf(CredsAndFd) };
        expect(lib.syscall(Sys.sendmsg, d[0], @intFromPtr(&msg), 0) == 1, 75);
        var into: CredsAndFd = undefined;
        const back = [_]abi.IoVec{.{ .base = @intFromPtr(&buf), .len = buf.len }};
        var in: abi.MsgHdr = .{ .iov = @intFromPtr(&back), .iov_len = 1, .control = @intFromPtr(&into), .control_len = @sizeOf(CredsAndFd) };
        expect(lib.syscall(Sys.recvmsg, d[1], @intFromPtr(&in), 0) == 1, 76);
        expect(in.control_len == @sizeOf(CredsAndFd) and into.creds.head.type == abi.SCM.CREDENTIALS and is(into.creds.cred, me, 77, 88), 77);
        expect(into.head.type == abi.SCM.RIGHTS and into.head.len == @sizeOf(abi.CmsgHdr) + 4 and into.fd >= 0, 78);
        close(@intCast(into.fd));
        close(@intCast(fds[0]));
        close(@intCast(fds[1]));
    }
    close(d[0]);
    close(d[1]);
}

/// A sender that is not user 0, in a child: user 1000, 2000 and 3000
/// (real, effective, saved), group 200, 300 and 400.
fn unprivileged() noreturn {
    expect(lib.syscall(Sys.setgroups, 0, 0, 0) == 0, 80);
    expect(lib.syscall(Sys.setresgid, 200, 300, 400) == 0 and lib.syscall(Sys.setresuid, 1000, 2000, 3000) == 0, 81);
    const me = getpid();
    const d = pair(SOCK.DGRAM);
    var buf: [8]u8 = undefined;
    // `SO_PEERCRED` tells the effective ones; a message the real ones.
    expect(is(peer(d[0]), me, 2000, 300) and groupsAre(d[0], &.{}), 82);
    expect(setOpt(d[1], abi.SO.PASSCRED, 1) == 0 and send(d[0], "a", 0) == 1, 83);
    expect(gotAs(recvAs(d[1], &buf, 64, 0), 1, me, 1000, 200), 84);
    // Its own process, and a user and group it has: any of the three.
    for ([_][2]u32{ .{ 1000, 200 }, .{ 2000, 300 }, .{ 3000, 400 }, .{ 1000, 400 } }) |ids| {
        expect(sendAs(d[0], "b", .{ .pid = @intCast(me), .uid = ids[0], .gid = ids[1] }, 0) == 1, 85);
        expect(gotAs(recvAs(d[1], &buf, 64, 0), 1, me, ids[0], ids[1]), 86);
    }
    // Another's: refused, and nothing sent.
    const parent: i32 = @intCast(lib.syscall(Sys.getppid, 0, 0, 0));
    expect(sendAs(d[0], "c", .{ .pid = @intCast(me), .uid = 0, .gid = 200 }, 0) == EPERM, 87);
    expect(sendAs(d[0], "c", .{ .pid = @intCast(me), .uid = 1000, .gid = 0 }, 0) == EPERM, 88);
    expect(sendAs(d[0], "c", .{ .pid = parent, .uid = 1000, .gid = 200 }, 0) == EPERM, 89);
    expect(sendAs(d[0], "c", .{ .pid = 0, .uid = 1000, .gid = 200 }, 0) == EPERM, 90);
    expect(sendAs(d[0], "c", .{ .pid = @intCast(me), .uid = 4000, .gid = 200 }, 0) == EPERM, 91);
    // Over a stream the same.
    const s = pair(SOCK.STREAM);
    expect(sendAs(s[0], "c", .{ .pid = @intCast(me), .uid = 0, .gid = 200 }, 0) == EPERM, 92);
    expect(lib.syscall6(Sys.recvfrom, d[1], @intFromPtr(&buf), buf.len, abi.MSG.DONTWAIT, 0, 0) == lib.err(.AGAIN), 93);
    expect(lib.syscall6(Sys.recvfrom, s[1], @intFromPtr(&buf), buf.len, abi.MSG.DONTWAIT, 0, 0) == lib.err(.AGAIN), 94);
    lib.exit(0);
}

/// Write `data` to `fd` from a child of user 1000 and group 200.
fn writeAsOther(fd: u64, data: []const u8) u32 {
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        expect(lib.syscall(Sys.setresgid, 200, 200, 200) == 0 and lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 100);
        expect(send(fd, data, 0) == data.len, 101);
        lib.exit(0);
    }
    reap(child);
    return @intCast(child);
}

/// A stream: a read that asks ends where the sender changes.
fn streams(me: u32) void {
    const s = pair(SOCK.STREAM);
    var buf: [64]u8 = undefined;
    expect(setOpt(s[1], abi.SO.PASSCRED, 1) == 0, 110);
    expect(send(s[0], "aa", 0) == 2, 111);
    const other = writeAsOther(s[0], "bbb");
    expect(send(s[0], "cc", 0) == 2, 112);
    expect(gotAs(recvAs(s[1], &buf, 64, 0), 2, me, 0, 0) and std.mem.eql(u8, buf[0..2], "aa"), 113);
    // Looked at: the same run, left there.
    expect(gotAs(recvAs(s[1], &buf, 64, abi.MSG.PEEK), 3, other, 1000, 200), 114);
    expect(gotAs(recvAs(s[1], &buf, 64, 0), 3, other, 1000, 200) and std.mem.eql(u8, buf[0..3], "bbb"), 115);
    expect(gotAs(recvAs(s[1], &buf, 64, 0), 2, me, 0, 0) and std.mem.eql(u8, buf[0..2], "cc"), 116);
    // A read that does not ask reads on.
    expect(send(s[0], "dd", 0) == 2, 117);
    _ = writeAsOther(s[0], "ee");
    expect(setOpt(s[1], abi.SO.PASSCRED, 0) == 0, 118);
    expect(recv(s[1], &buf) == 4 and std.mem.eql(u8, buf[0..4], "ddee"), 119);
    // What the sender says; and bytes sent when neither end asked.
    expect(setOpt(s[1], abi.SO.PASSCRED, 1) == 0, 120);
    expect(sendAs(s[0], "ff", .{ .pid = @intCast(me), .uid = 1234, .gid = 5678 }, 0) == 2, 121);
    expect(setOpt(s[1], abi.SO.PASSCRED, 0) == 0 and send(s[0], "gg", 0) == 2 and setOpt(s[1], abi.SO.PASSCRED, 1) == 0, 122);
    expect(gotAs(recvAs(s[1], &buf, 64, 0), 2, me, 1234, 5678), 123);
    expect(gotAs(recvAs(s[1], &buf, 64, 0), 2, 0, 65534, 65534) and std.mem.eql(u8, buf[0..2], "gg"), 124);
    // As many changes as a stream keeps (16), then the sender waits.
    var sent: u32 = 0;
    while (sent < 20) : (sent += 1) {
        const r = sendAs(s[0], "h", .{ .pid = @intCast(me), .uid = 100 + sent, .gid = 0 }, abi.MSG.DONTWAIT);
        if (r == lib.err(.AGAIN)) break;
        expect(r == 1, 125);
    }
    expect(sent == 16, 126);
    for (0..sent) |i| expect(gotAs(recvAs(s[1], &buf, 64, abi.MSG.DONTWAIT), 1, me, 100 + @as(u32, @intCast(i)), 0), 127);
    expect(sendAs(s[0], "h", .{ .pid = @intCast(me), .uid = 1, .gid = 0 }, abi.MSG.DONTWAIT) == 1, 128);
    expect(gotAs(recvAs(s[1], &buf, 64, 0), 1, me, 1, 0), 129);
    // Read at the end: all 0, as Linux's.
    close(s[0]);
    expect(gotAs(recvAs(s[1], &buf, 64, 0), 0, 0, 0, 0), 130);
    close(s[1]);
}

/// A listener's `SO_PASSCRED` is its connections', before `accept` too.
fn listener(me: u32) void {
    const name = nameOf('p');
    const l = socket(SOCK.STREAM);
    expect(bindTo(l, name) == 0 and setOpt(l, abi.SO.PASSCRED, 1) == 0 and lib.syscall(Sys.listen, l, 4, 0) == 0, 140);
    const c = socket(SOCK.STREAM);
    expect(connectTo(c, name) == 0 and send(c, "hi", 0) == 2, 141);
    const conn = lib.syscall(Sys.accept, l, 0, 0);
    expect(!lib.isError(conn) and passcred(conn) == 1, 142);
    var buf: [8]u8 = undefined;
    expect(gotAs(recvAs(conn, &buf, 64, 0), 2, me, 0, 0), 143);
    close(conn);
    close(c);
    close(l);
}

pub fn main() noreturn {
    const me = getpid();
    const groups = [_]u32{ 5, 3 };
    expect(lib.syscall(Sys.setgroups, 2, @intFromPtr(&groups), 0) == 0, 10);
    pairs(me);
    connection(me);
    datagrams(me);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) unprivileged();
    reap(child);
    streams(me);
    listener(me);
    expect(lib.syscall(Sys.setgroups, 0, 0, 0) == 0, 11);
    lib.exit(0);
}
