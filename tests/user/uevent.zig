//! `/test/uevent`: device events (`NETLINK_KOBJECT_UEVENT`, `netlink.zig`,
//! `uevent.zig`) from ring 3, as udev and libudev use them:
//!
//! - the kernel's event for a write to the display card's `uevent` file
//!   (`change`, and `add` with a UUID and arguments): from port 0 to
//!   group 1, process 0 and user 0 in `SCM_CREDENTIALS`, Linux's form
//!   (`ACTION@DEVPATH`, `ACTION`, `DEVPATH`, `SUBSYSTEM`, `SYNTH_*`, the
//!   card's own lines, `SEQNUM` last, counting up); writes that ask for
//!   nothing (`EINVAL`);
//! - a program's message to group 2 between processes: from the sender's
//!   port, with its process and user, `ECONNREFUSED` after the group got
//!   it (the kernel's port takes nothing), not to the sender itself; to
//!   a port (udevd to its worker): as unicast, and `ECONNREFUSED` for a
//!   port nobody has; nothing for the kernel's port alone;
//! - user 1000 may listen (and gets the kernel's events) and may not
//!   send (`EPERM`);
//! - a filter (`SO_ATTACH_FILTER`, classic BPF): libudev's for one
//!   subsystem passes the kernel's events and its subsystem's, drops
//!   another's; a program that is not one (`EINVAL`); locked
//!   (`SO_LOCK_FILTER`): neither replaced nor taken off (`EPERM`);
//! - a process whose view does not show `/sys` gets no device's events.
//!
//! Without a display card the kernel's events are not looked at.
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const UEVENT = abi.NETLINK.KOBJECT_UEVENT;
const CARD = "/sys/devices/platform/simple-framebuffer.0/drm/card0/uevent";
const DEVPATH = "/devices/platform/simple-framebuffer.0/drm/card0";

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

fn fork() u64 {
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    expect(!lib.isError(pid), 901);
    return pid;
}

fn socket() u64 {
    const fd = lib.syscall(Sys.socket, abi.AF.NETLINK, abi.SOCK.RAW | abi.SOCK.CLOEXEC, UEVENT);
    expect(!lib.isError(fd), 902);
    return fd;
}

fn bind(fd: u64, groups: u32) u64 {
    const a: abi.SockaddrNl = .{ .groups = groups };
    return lib.syscall(Sys.bind, fd, @intFromPtr(&a), @sizeOf(abi.SockaddrNl));
}

fn setOpt(fd: u64, name: u64, v: u32) u64 {
    return lib.syscall6(Sys.setsockopt, fd, abi.SOL.SOCKET, name, @intFromPtr(&v), 4, 0);
}

/// A listener of `groups`, told who sends.
fn listener(groups: u32) u64 {
    const fd = socket();
    expect(setOpt(fd, abi.SO.PASSCRED, 1) == 0, 903);
    expect(bind(fd, groups) == 0, 904);
    return fd;
}

fn portOf(fd: u64) u32 {
    var a: abi.SockaddrNl = .{};
    var len: u32 = @sizeOf(abi.SockaddrNl);
    expect(lib.syscall(Sys.getsockname, fd, @intFromPtr(&a), @intFromPtr(&len)) == 0, 905);
    return a.pid;
}

fn sendTo(fd: u64, data: []const u8, port: u32, groups: u32) u64 {
    const a: abi.SockaddrNl = .{ .pid = port, .groups = groups };
    return lib.syscall6(Sys.sendto, fd, @intFromPtr(data.ptr), data.len, 0, @intFromPtr(&a), @sizeOf(abi.SockaddrNl));
}

/// What a receive got: the bytes, the sender's address, its credentials.
const Got = struct {
    n: u64,
    from: abi.SockaddrNl = .{},
    creds: ?abi.Ucred = null,
};

fn receive(fd: u64, buf: []u8, wait_for: bool) Got {
    var from: abi.SockaddrNl = .{};
    var iov: abi.IoVec = .{ .base = @intFromPtr(buf.ptr), .len = buf.len };
    var control: [64]u8 align(8) = undefined;
    var msg: abi.MsgHdr = .{
        .name = @intFromPtr(&from),
        .name_len = @sizeOf(abi.SockaddrNl),
        .iov = @intFromPtr(&iov),
        .iov_len = 1,
        .control = @intFromPtr(&control),
        .control_len = control.len,
    };
    const flags: u64 = if (wait_for) 0 else abi.MSG.DONTWAIT;
    const n = lib.syscall(Sys.recvmsg, fd, @intFromPtr(&msg), flags);
    var got: Got = .{ .n = n, .from = from };
    if (!lib.isError(n) and msg.control_len >= @sizeOf(abi.CmsgHdr) + @sizeOf(abi.Ucred)) {
        const h: *const abi.CmsgHdr = @ptrCast(&control);
        if (h.level == abi.SOL.SOCKET and h.type == abi.SCM.CREDENTIALS)
            got.creds = std.mem.bytesToValue(abi.Ucred, control[@sizeOf(abi.CmsgHdr)..][0..@sizeOf(abi.Ucred)]);
    }
    return got;
}

/// Whether the NUL-separated strings of `msg` hold `want`.
fn has(msg: []const u8, want: []const u8) bool {
    var it = std.mem.splitScalar(u8, msg, 0);
    while (it.next()) |s| if (std.mem.eql(u8, s, want)) return true;
    return false;
}

/// The value of `key=` in `msg`.
fn value(msg: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, msg, 0);
    while (it.next()) |s| {
        if (s.len > key.len and std.mem.startsWith(u8, s, key) and s[key.len] == '=') return s[key.len + 1 ..];
    }
    return null;
}

/// `text` written to the card's `uevent` file.
fn writeCard(text: []const u8) u64 {
    const fd = lib.syscall(Sys.open, @intFromPtr(CARD.ptr), abi.O.WRONLY | abi.O.CLOEXEC, 0);
    if (lib.isError(fd)) return fd;
    defer _ = lib.syscall(Sys.close, fd, 0, 0);
    return lib.syscall(Sys.write, fd, @intFromPtr(text.ptr), text.len);
}

fn cardPresent() bool {
    const fd = lib.syscall(Sys.open, @intFromPtr(CARD.ptr), abi.O.RDONLY | abi.O.CLOEXEC, 0);
    if (lib.isError(fd)) return false;
    _ = lib.syscall(Sys.close, fd, 0, 0);
    return true;
}

/// A pipe, for a child to say it is ready.
fn pipe() [2]u64 {
    var fds: [2]i32 = .{ -1, -1 };
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&fds), abi.O.CLOEXEC, 0) == 0, 906);
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

fn signal(fd: u64) void {
    const b: u8 = 1;
    _ = lib.syscall(Sys.write, fd, @intFromPtr(&b), 1);
}

fn waitSignal(fd: u64) void {
    var b: u8 = 0;
    expect(lib.syscall(Sys.read, fd, @intFromPtr(&b), 1) == 1, 907);
}

pub fn main() noreturn {
    var buf: [4096]u8 = undefined;

    // The socket itself.
    {
        const fd = socket();
        var v: u32 = 0;
        var len: u32 = 4;
        expect(lib.syscall6(Sys.getsockopt, fd, abi.SOL.SOCKET, abi.SO.PROTOCOL, @intFromPtr(&v), @intFromPtr(&len), 0) == 0 and v == UEVENT, 1);
        // Nothing has come, nothing to the kernel's port.
        expect(bind(fd, 1) == 0, 2);
        expect(receive(fd, &buf, false).n == lib.err(.AGAIN), 3);
        expect(sendTo(fd, "x", 0, 0) == lib.err(.CONNREFUSED), 4);
        _ = lib.syscall(Sys.close, fd, 0, 0);
    }

    if (cardPresent()) kernelEvents(&buf);
    betweenPrograms(&buf);
    users(&buf);
    filters(&buf);
    if (cardPresent()) views(&buf);
    lib.exit(0);
}

/// The kernel's events for writes to the card's `uevent` file.
fn kernelEvents(buf: []u8) void {
    const fd = listener(1);
    defer _ = lib.syscall(Sys.close, fd, 0, 0);
    expect(writeCard("change\n") == 7, 10);
    const g = receive(fd, buf, false);
    expect(!lib.isError(g.n), 11);
    const msg = buf[0..g.n];
    // From the kernel: port 0, group 1, process 0 of user 0.
    expect(g.from.pid == 0 and g.from.groups == 1, 12);
    expect(g.creds != null and g.creds.?.pid == 0 and g.creds.?.uid == 0 and g.creds.?.gid == 0, 13);
    // Linux's form, in its order.
    expect(std.mem.startsWith(u8, msg, "change@" ++ DEVPATH ++ "\x00ACTION=change\x00DEVPATH=" ++ DEVPATH ++ "\x00SUBSYSTEM=drm\x00SYNTH_UUID=0\x00"), 14);
    expect(has(msg, "MAJOR=226") and has(msg, "MINOR=0") and has(msg, "DEVNAME=dri/card0") and has(msg, "DEVTYPE=drm_minor"), 15);
    const first = std.fmt.parseInt(u64, value(msg, "SEQNUM") orelse "", 10) catch 0;
    expect(first != 0, 16);
    expect(std.mem.endsWith(u8, msg, "\x00"), 17);
    {
        var last = std.mem.splitBackwardsScalar(u8, msg[0 .. msg.len - 1], 0);
        expect(std.mem.startsWith(u8, last.first(), "SEQNUM="), 18);
    }

    // With a UUID and arguments; the next number.
    const text = "add 01234567-89ab-cdef-0123-456789abcdef A=1 Bee=two";
    expect(writeCard(text) == text.len, 19);
    const h = receive(fd, buf, false);
    expect(!lib.isError(h.n), 20);
    const second = buf[0..h.n];
    expect(std.mem.startsWith(u8, second, "add@" ++ DEVPATH ++ "\x00ACTION=add\x00"), 21);
    expect(has(second, "SYNTH_UUID=01234567-89ab-cdef-0123-456789abcdef") and has(second, "SYNTH_ARG_A=1") and has(second, "SYNTH_ARG_Bee=two"), 22);
    const next = std.fmt.parseInt(u64, value(second, "SEQNUM") orelse "", 10) catch 0;
    expect(next > first, 23);

    // Writes that ask for nothing, and no event for them.
    expect(writeCard("bogus") == lib.err(.INVAL), 24);
    expect(writeCard("add not-a-uuid") == lib.err(.INVAL), 25);
    expect(writeCard("add 01234567-89ab-cdef-0123-456789abcdef a-b=1") == lib.err(.INVAL), 26);
    expect(writeCard("") == lib.err(.INVAL) or writeCard("") == 0, 27);
    expect(receive(fd, buf, false).n == lib.err(.AGAIN), 28);
    // Only the `uevent` file takes a write.
    const dev = lib.syscall(Sys.open, @intFromPtr("/sys/class/drm/card0/dev"), abi.O.WRONLY, 0);
    expect(dev == lib.err(.ROFS) or dev == lib.err(.ACCES), 29);
}

/// udev's messages between programs: to group 2, and to a port.
fn betweenPrograms(buf: []u8) void {
    const a = listener(2);
    defer _ = lib.syscall(Sys.close, a, 0, 0);
    const a_port = portOf(a);
    expect(a_port != 0, 30);
    // A child sends to group 2: the listener has it, from the child's
    // port, with its process; the sender is told `ECONNREFUSED` (nothing
    // at the kernel's port) and does not get its own.
    const ready = pipe();
    const child = fork();
    if (child == 0) {
        const b = socket();
        expect(setOpt(b, abi.SO.PASSCRED, 1) == 0, 31);
        expect(bind(b, 2) == 0, 32);
        expect(sendTo(b, "libudev\x00DEVPATH=/devices/virtual/none\x00", 0, 2) == lib.err(.CONNREFUSED), 33);
        expect(receive(b, buf, false).n == lib.err(.AGAIN), 34);
        // To the listener's port, as udevd to its worker.
        expect(sendTo(b, "to-port", a_port, 0) == 7, 35);
        // To a port nobody has.
        expect(sendTo(b, "nobody", 0x7fff_0001, 0) == lib.err(.CONNREFUSED), 36);
        signal(ready[1]);
        lib.exit(0);
    }
    reap(child);
    waitSignal(ready[0]);
    const g = receive(a, buf, false);
    expect(g.n == "libudev\x00DEVPATH=/devices/virtual/none\x00".len, 37);
    expect(g.from.groups == 2 and g.from.pid != 0, 38);
    expect(g.creds != null and g.creds.?.pid == @as(i32, @intCast(child)) and g.creds.?.uid == 0, 39);
    const u = receive(a, buf, false);
    expect(u.n == 7 and std.mem.eql(u8, buf[0..7], "to-port"), 40);
    // To its port: no group.
    expect(u.from.groups == 0 and u.from.pid == g.from.pid, 41);
    expect(receive(a, buf, false).n == lib.err(.AGAIN), 42);
}

/// Another user listens, and may not send.
fn users(buf: []u8) void {
    const ready = pipe();
    const done = pipe();
    const child = fork();
    if (child == 0) {
        expect(lib.syscall(Sys.setresuid, 1000, 1000, 1000) == 0, 50);
        const fd = listener(1 | 2);
        expect(sendTo(fd, "x", 0, 2) == lib.err(.PERM), 51);
        expect(sendTo(fd, "x", 1, 0) == lib.err(.PERM), 52);
        signal(ready[1]);
        waitSignal(done[0]);
        if (cardPresent()) {
            const g = receive(fd, buf, false);
            expect(!lib.isError(g.n) and g.from.pid == 0 and g.from.groups == 1, 53);
        }
        lib.exit(0);
    }
    waitSignal(ready[0]);
    if (cardPresent()) expect(writeCard("change") == 6, 54);
    signal(done[1]);
    reap(child);
}

const bpf = struct {
    const Insn = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
    fn stmt(code: u16, k: u32) Insn {
        return .{ .code = code, .jt = 0, .jf = 0, .k = k };
    }
    fn jump(code: u16, k: u32, jt: u8, jf: u8) Insn {
        return .{ .code = code, .jt = jt, .jf = jf, .k = k };
    }
    const LD_W_ABS = 0x00 | 0x00 | 0x20;
    const JEQ_K = 0x05 | 0x10 | 0x00;
    const JA = 0x05;
    const RET_K = 0x06;
};

fn attach(fd: u64, prog: []const bpf.Insn) u64 {
    const f: abi.SockFprog = .{ .len = @intCast(prog.len), .filter = @intFromPtr(prog.ptr) };
    return lib.syscall6(Sys.setsockopt, fd, abi.SOL.SOCKET, abi.SO.ATTACH_FILTER, @intFromPtr(&f), @sizeOf(abi.SockFprog), 0);
}

/// A message as libudev sends it: its name, its magic in network order at
/// 8, its subsystem's hash at 24.
fn udevMessage(hash: u32) [40]u8 {
    var m: [40]u8 = @splat(0);
    @memcpy(m[0..8], "libudev\x00");
    std.mem.writeInt(u32, m[8..12], 0xfeedcafe, .big);
    std.mem.writeInt(u32, m[24..28], hash, .big);
    return m;
}

/// Filters: libudev's for one subsystem, a program that is not one, a
/// locked one.
fn filters(buf: []u8) void {
    const a = listener(1 | 2);
    defer _ = lib.syscall(Sys.close, a, 0, 0);
    const prog = [_]bpf.Insn{
        bpf.stmt(bpf.LD_W_ABS, 8),
        bpf.jump(bpf.JEQ_K, 0xfeedcafe, 1, 0),
        bpf.stmt(bpf.RET_K, 0xffff_ffff),
        bpf.stmt(bpf.LD_W_ABS, 24),
        bpf.jump(bpf.JEQ_K, 0x1234, 1, 0),
        bpf.stmt(bpf.RET_K, 0),
        bpf.stmt(bpf.RET_K, 0xffff_ffff),
    };
    expect(attach(a, &prog) == 0, 60);
    const b = socket();
    defer _ = lib.syscall(Sys.close, b, 0, 0);
    const wanted = udevMessage(0x1234);
    const other = udevMessage(0x9999);
    _ = sendTo(b, &other, 0, 2);
    _ = sendTo(b, &wanted, 0, 2);
    const g = receive(a, buf, false);
    expect(g.n == wanted.len and std.mem.readInt(u32, buf[24..28], .big) == 0x1234, 61);
    expect(receive(a, buf, false).n == lib.err(.AGAIN), 62);
    // The kernel's events pass it.
    if (cardPresent()) {
        expect(writeCard("change") == 6, 63);
        const k = receive(a, buf, false);
        expect(!lib.isError(k.n) and std.mem.startsWith(u8, buf[0..k.n], "change@"), 64);
    }
    // Not programs: empty, a jump backwards (past the end as unsigned),
    // no return at the end.
    expect(attach(a, &.{}) == lib.err(.INVAL), 65);
    expect(attach(a, &.{ bpf.stmt(bpf.JA, 0xffff_ffff), bpf.stmt(bpf.RET_K, 0) }) == lib.err(.INVAL), 66);
    expect(attach(a, &.{bpf.stmt(bpf.LD_W_ABS, 0)}) == lib.err(.INVAL), 67);
    // Taken off; then locked on.
    const none: u32 = 0;
    expect(lib.syscall6(Sys.setsockopt, a, abi.SOL.SOCKET, abi.SO.DETACH_FILTER, @intFromPtr(&none), 4, 0) == 0, 68);
    expect(lib.syscall6(Sys.setsockopt, a, abi.SOL.SOCKET, abi.SO.DETACH_FILTER, @intFromPtr(&none), 4, 0) == lib.err(.NOENT), 69);
    _ = sendTo(b, &other, 0, 2);
    expect(receive(a, buf, false).n == other.len, 70);
    expect(attach(a, &prog) == 0, 71);
    expect(setOpt(a, abi.SO.LOCK_FILTER, 1) == 0, 72);
    expect(attach(a, &prog) == lib.err(.PERM), 73);
    expect(lib.syscall6(Sys.setsockopt, a, abi.SOL.SOCKET, abi.SO.DETACH_FILTER, @intFromPtr(&none), 4, 0) == lib.err(.PERM), 74);
    _ = sendTo(b, &other, 0, 2);
    expect(receive(a, buf, false).n == lib.err(.AGAIN), 75);
}

/// A process whose view does not show `/sys` hears of no device; one
/// that shows it does.
fn views(buf: []u8) void {
    const ready = pipe();
    const done = pipe();
    const child = fork();
    if (child == 0) {
        const paths = [_][*:0]const u8{ "/test", "/tmp" };
        expect(lib.syscall(Sys.myos_view, @intFromPtr(&paths), paths.len, 0) == 0, 80);
        const fd = listener(1);
        signal(ready[1]);
        waitSignal(done[0]);
        expect(receive(fd, buf, false).n == lib.err(.AGAIN), 81);
        lib.exit(0);
    }
    const mine = listener(1);
    defer _ = lib.syscall(Sys.close, mine, 0, 0);
    waitSignal(ready[0]);
    expect(writeCard("change") == 6, 82);
    expect(!lib.isError(receive(mine, buf, false).n), 83);
    signal(done[1]);
    reap(child);
}
