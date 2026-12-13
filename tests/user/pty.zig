//! `/test/pty`: pseudo-terminals (`/dev/ptmx`, `/dev/pts`), as glibc's
//! `posix_openpt`, `grantpt`, `unlockpt` and `ptsname` and the programs on
//! them use them: typing on the master and reading on the slave, the
//! echo and the newline the master gets back, the slave locked until
//! unlocked, `stat` of `/dev/pts/<n>` agreeing with `fstat` of the slave,
//! `TIOCGPTPEER`, a session's controlling terminal and `/dev/tty` (and
//! `/proc/self/stat`'s `tty_nr` and `tpgid` for it), none from a slave
//! opened for writing only (but by `TIOCSCTTY`), `fchmod` and `fchown` of
//! the slave as of its node, Ctrl+C
//! to its foreground group, the hang-up when the master is closed, `EIO`
//! for the master once the slaves are closed, and a shell driven through
//! one. Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const AT_FDCWD: u64 = @bitCast(@as(i64, -100));
const SIGHUP = 1;
const SIGINT = 2;
const SIG_IGN = 1;
const SA_RESTORER = 0x0400_0000;
const F_SETFL = 4;

comptime {
    asm (
        \\.section .text
        \\.global pty_restorer
        \\pty_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\  ud2
    );
}
extern fn pty_restorer() callconv(.c) void;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn openFlags(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.openat, AT_FDCWD, @intFromPtr(path), flags, 0, 0, 0);
}

fn ioctl(fd: u64, request: u64, arg: u64) u64 {
    return lib.syscall(Sys.ioctl, fd, request, arg);
}

fn write(fd: u64, s: []const u8) u64 {
    return lib.syscall(Sys.write, fd, @intFromPtr(s.ptr), s.len);
}

fn wait4(pid: u64, status: *i32) u64 {
    return lib.syscall6(Sys.wait4, pid, @intFromPtr(status), 0, 0, 0, 0);
}

fn fstat(fd: u64, st: *abi.Stat) u64 {
    return lib.syscall(Sys.fstat, fd, @intFromPtr(st), 0);
}

fn stat(path: [*:0]const u8, st: *abi.Stat) u64 {
    return lib.syscall6(Sys.newfstatat, AT_FDCWD, @intFromPtr(path), @intFromPtr(st), 0, 0, 0);
}

fn fork() u64 {
    return lib.syscall(Sys.fork, 0, 0, 0);
}

fn exitNow(code: u64) noreturn {
    _ = lib.syscall(Sys.exit_group, code, 0, 0);
    unreachable;
}

/// A new pseudo-terminal: its master, unlocked, and its number.
fn openPty(check: u64) struct { master: u64, n: u32 } {
    const m = openFlags("/dev/ptmx", abi.O.RDWR | abi.O.NOCTTY);
    expect(!lib.isError(m), check);
    var n: u32 = 0;
    expect(ioctl(m, abi.TIOC.TIOCGPTN, @intFromPtr(&n)) == 0, check);
    const unlock: i32 = 0;
    expect(ioctl(m, abi.TIOC.TIOCSPTLCK, @intFromPtr(&unlock)) == 0, check);
    return .{ .master = m, .n = n };
}

var path_buf: [32]u8 = undefined;
fn ptsPath(n: u32) [*:0]const u8 {
    return (std.fmt.bufPrintSentinel(&path_buf, "/dev/pts/{d}", .{n}, 0) catch unreachable).ptr;
}

/// Read from the master until `want` has been seen (or 2000 reads).
fn readUntil(m: u64, want: []const u8) bool {
    var seen: [1024]u8 = undefined;
    var len: usize = 0;
    var tries: usize = 0;
    while (tries < 2000) : (tries += 1) {
        if (len == seen.len) len = 0;
        const n = lib.read(m, seen[len..]);
        if (lib.isError(n) or n == 0) return false;
        len += n;
        if (std.mem.indexOf(u8, seen[0..len], want) != null) return true;
    }
    return false;
}

/// `/proc/self/stat`'s `tty_nr` and `tpgid` (its seventh and eighth
/// fields); null if it cannot be read.
fn statTty() ?struct { nr: i64, tpgid: i64 } {
    const fd = lib.open("/proc/self/stat");
    if (lib.isError(fd)) return null;
    defer _ = lib.close(fd);
    var buf: [512]u8 = undefined;
    const got = lib.read(fd, &buf);
    if (lib.isError(got)) return null;
    const text = buf[0..got];
    // After the name in parentheses: state ppid pgrp session tty_nr tpgid.
    const close_paren = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, text[close_paren + 1 ..], ' ');
    var field: usize = 3;
    var nr: i64 = 0;
    while (it.next()) |word| : (field += 1) {
        const value = std.fmt.parseInt(i64, word, 10) catch 0;
        if (field == 7) nr = value;
        if (field == 8) return .{ .nr = nr, .tpgid = value };
    }
    return null;
}

/// The child's half of the controlling-terminal checks: a session of its
/// own, the slave as its controlling terminal, `/dev/tty` that slave.
/// Writes "R" when ready and then waits for a line, for Ctrl+C to end it.
fn controllingChild(n: u32, master: u64) noreturn {
    _ = lib.close(master); // (the parent's; a copy here would keep the master open)
    const me = lib.syscall(Sys.getpid, 0, 0, 0);
    if (lib.isError(lib.syscall(Sys.setsid, 0, 0, 0))) exitNow(101);
    // A new session has no terminal: `tty_nr` 0, `tpgid` -1.
    const none = statTty() orelse exitNow(109);
    if (none.nr != 0 or none.tpgid != -1) exitNow(109);
    const s = openFlags(ptsPath(n), abi.O.RDWR); // no O_NOCTTY: it becomes the controlling terminal
    if (lib.isError(s)) exitNow(102);
    // Now the slave's device number (major 136, Linux's encoding) and
    // this process's group in the foreground, as `sudo` and `ps` read them.
    const mine = statTty() orelse exitNow(110);
    const dev: i64 = (n & 0xff) | (136 << 8) | ((n & ~@as(u32, 0xff)) << 12);
    if (mine.nr != dev or mine.tpgid != @as(i64, @intCast(me))) exitNow(110);
    var g: i32 = 0;
    if (ioctl(s, abi.TIOC.TIOCGPGRP, @intFromPtr(&g)) != 0 or g != me) exitNow(103);
    var sid: i32 = 0;
    if (ioctl(s, abi.TIOC.TIOCGSID, @intFromPtr(&sid)) != 0 or sid != me) exitNow(104);
    const tty = lib.open("/dev/tty");
    if (lib.isError(tty)) exitNow(105);
    var a: abi.Stat = undefined;
    var b: abi.Stat = undefined;
    if (fstat(tty, &a) != 0 or fstat(s, &b) != 0 or a.rdev != b.rdev or a.ino != b.ino) exitNow(106);
    if (write(s, "R") != 1) exitNow(107);
    var buf: [16]u8 = undefined;
    _ = lib.read(s, &buf);
    exitNow(108); // Ctrl+C should have ended it first
}

/// A session leader on the slave as its controlling terminal; with
/// `ignore`, it ignores `SIGHUP` and checks what a hung-up slave does.
fn hangUpChild(n: u32, master: u64, ignore: bool) noreturn {
    _ = lib.close(master);
    if (lib.isError(lib.syscall(Sys.setsid, 0, 0, 0))) exitNow(111);
    if (ignore) {
        const act = abi.SigAction{ .handler = SIG_IGN, .flags = SA_RESTORER, .restorer = @intFromPtr(&pty_restorer), .mask = 0 };
        if (lib.syscall6(Sys.rt_sigaction, SIGHUP, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) != 0) exitNow(112);
    }
    const s = openFlags(ptsPath(n), abi.O.RDWR);
    if (lib.isError(s)) exitNow(113);
    if (write(s, "R") != 1) exitNow(114);
    var buf: [16]u8 = undefined;
    // After the hang-up: end of file, and writing fails.
    const r = lib.read(s, &buf);
    if (r != 0) exitNow(115);
    if (write(s, "x") != lib.err(.IO)) exitNow(116);
    exitNow(42);
}

/// A session leader that opens the slave for writing only.
fn writeOnlyChild(n: u32, master: u64) noreturn {
    _ = lib.close(master);
    if (lib.isError(lib.syscall(Sys.setsid, 0, 0, 0))) exitNow(131);
    const s = openFlags(ptsPath(n), abi.O.WRONLY);
    if (lib.isError(s)) exitNow(132);
    const none = statTty() orelse exitNow(133);
    if (none.nr != 0) exitNow(134);
    if (ioctl(s, abi.TIOC.TIOCSCTTY, 0) != 0) exitNow(135);
    const mine = statTty() orelse exitNow(136);
    if (mine.nr == 0) exitNow(137);
    exitNow(0);
}

/// A shell on the slave as descriptors 0, 1 and 2.
fn shellChild(n: u32, master: u64) noreturn {
    _ = lib.close(master);
    if (lib.isError(lib.syscall(Sys.setsid, 0, 0, 0))) exitNow(121);
    const s = openFlags(ptsPath(n), abi.O.RDWR);
    if (lib.isError(s)) exitNow(122);
    for (0..3) |fd| _ = lib.syscall(Sys.dup2, s, fd, 0);
    if (s > 2) _ = lib.close(s);
    const argv = [_:null]?[*:0]const u8{"sh"};
    const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
    _ = lib.syscall(Sys.execve, @intFromPtr("/bin/sh"), @intFromPtr(&argv), @intFromPtr(&envp));
    exitNow(123);
}

pub fn main() noreturn {
    // posix_openpt: a master; the slave is locked until unlockpt.
    const m = openFlags("/dev/ptmx", abi.O.RDWR | abi.O.NOCTTY);
    expect(!lib.isError(m), 1);
    var n: u32 = 99;
    expect(ioctl(m, abi.TIOC.TIOCGPTN, @intFromPtr(&n)) == 0, 2);
    expect(openFlags(ptsPath(n), abi.O.RDWR | abi.O.NOCTTY) == lib.err(.IO), 3);
    var locked: i32 = 0;
    expect(ioctl(m, abi.TIOC.TIOCGPTLCK, @intFromPtr(&locked)) == 0 and locked == 1, 4);
    const unlock: i32 = 0;
    expect(ioctl(m, abi.TIOC.TIOCSPTLCK, @intFromPtr(&unlock)) == 0, 5);
    const s = openFlags(ptsPath(n), abi.O.RDWR | abi.O.NOCTTY);
    expect(!lib.isError(s), 6);

    // Both ends are terminals; the slave edits lines and echoes.
    var t: abi.Termios = undefined;
    expect(lib.tcgetattr(m, &t) == 0 and lib.tcgetattr(s, &t) == 0, 7);
    expect(t.lflag & abi.TERMIOS.ICANON != 0 and t.lflag & abi.TERMIOS.ECHO != 0, 8);
    expect(t.oflag & abi.TERMIOS.ONLCR != 0, 9);

    // Typed on the master: the slave reads the line, the master gets the
    // echo, newline as carriage return and newline.
    var buf: [64]u8 = undefined;
    expect(write(m, "hix\x7fi\n") == 6, 10);
    var got = lib.read(s, &buf);
    expect(got == 4 and std.mem.eql(u8, buf[0..4], "hii\n"), 11);
    got = lib.read(m, &buf);
    expect(!lib.isError(got) and std.mem.eql(u8, buf[0..got], "hix\x08 \x08i\r\n"), 12);
    // Written on the slave: the master reads it, with the newline turned.
    expect(write(s, "out\n") == 4, 13);
    got = lib.read(m, &buf);
    expect(got == 5 and std.mem.eql(u8, buf[0..5], "out\r\n"), 14);

    // Without line editing and echo: each key at once, nothing back.
    var raw = t;
    raw.lflag &= ~@as(u32, abi.TERMIOS.ICANON | abi.TERMIOS.ECHO);
    expect(lib.tcsetattr(s, &raw) == 0, 15);
    expect(write(m, "k") == 1, 16);
    got = lib.read(s, &buf);
    expect(got == 1 and buf[0] == 'k', 17);
    expect(lib.syscall(Sys.fcntl, m, F_SETFL, abi.O.NONBLOCK) == 0, 18);
    expect(lib.read(m, &buf) == lib.err(.AGAIN), 19);
    expect(lib.tcsetattr(s, &t) == 0, 20);

    // poll: the master is readable once the slave has written.
    var pfd = abi.PollFd{ .fd = @intCast(m), .events = abi.POLL.IN, .revents = 0 };
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 0) == 0, 21);
    expect(write(s, "z") == 1, 22);
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 0) == 1 and pfd.revents & abi.POLL.IN != 0, 23);
    expect(lib.read(m, &buf) == 1, 24);
    expect(lib.syscall(Sys.fcntl, m, F_SETFL, 0) == 0, 25);

    // `stat` of /dev/pts/<n> and `fstat` of the slave agree (what glibc's
    // ttyname compares); a character device of major 136.
    var a: abi.Stat = undefined;
    var b: abi.Stat = undefined;
    expect(stat(ptsPath(n), &a) == 0 and fstat(s, &b) == 0, 26);
    expect(a.mode & abi.S.IFMT == abi.S.IFCHR and a.rdev == b.rdev and a.ino == b.ino and a.dev == b.dev, 27);
    expect(a.rdev >> 8 == 136 + n / 256 and a.rdev & 0xFF == n % 256, 28);
    expect(stat("/dev/ptmx", &a) == 0 and a.mode & abi.S.IFMT == abi.S.IFCHR, 29);
    // The node is given to another user and group and other permission
    // bits (`sudo` gives the terminal it makes to the group `tty`; a
    // login gives it to who logs in; `mesg n`): both say so after.
    expect(stat(ptsPath(n), &a) == 0 and a.mode & 0o7777 == 0o620, 37);
    expect(lib.syscall(Sys.chown, @intFromPtr(ptsPath(n)), 0, 5) == 0, 38);
    expect(lib.syscall(Sys.chmod, @intFromPtr(ptsPath(n)), 0o600, 0) == 0, 39);
    expect(stat(ptsPath(n), &a) == 0 and fstat(s, &b) == 0, 40);
    expect(a.uid == 0 and a.gid == 5 and a.mode & 0o7777 == 0o600 and b.gid == 5 and b.mode == a.mode and a.ino == b.ino, 45);
    expect(lib.syscall(Sys.chown, @intFromPtr("/dev/pts"), 0, 5) == lib.err(.PERM), 46);
    expect(lib.syscall(Sys.chown, @intFromPtr("/dev/pts/4096"), 0, 5) == lib.err(.NOENT), 47);
    // By the slave's descriptor as by the node's name.
    expect(lib.syscall(Sys.fchmod, s, 0o640, 0) == 0 and lib.syscall(Sys.fchown, s, 0xFFFF_FFFF, 7) == 0, 48);
    expect(stat(ptsPath(n), &a) == 0 and a.mode & 0o7777 == 0o640 and a.gid == 7, 49);

    // /dev/pts lists it.
    const dir = openFlags("/dev/pts", abi.O.RDONLY | abi.O.DIRECTORY);
    expect(!lib.isError(dir), 30);
    var entries: [512]u8 align(8) = undefined;
    var listed = false;
    var name_buf: [12]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{d}", .{n}) catch unreachable;
    while (true) {
        const len = lib.syscall(Sys.getdents64, dir, @intFromPtr(&entries), entries.len);
        if (lib.isError(len) or len == 0) break;
        var at: usize = 0;
        while (at < len) {
            const reclen = std.mem.readInt(u16, entries[at + 16 ..][0..2], .little);
            const entry_name = std.mem.sliceTo(entries[at + 19 .. at + reclen], 0);
            if (std.mem.eql(u8, entry_name, name)) listed = true;
            at += reclen;
        }
    }
    _ = lib.close(dir);
    expect(listed, 31);

    // TIOCGPTPEER: the slave opened from the master.
    const peer = ioctl(m, abi.TIOC.TIOCGPTPEER, abi.O.RDWR | abi.O.NOCTTY);
    expect(!lib.isError(peer), 32);
    expect(write(peer, "p") == 1, 33);
    got = lib.read(m, &buf);
    expect(got == 1 and buf[0] == 'p', 34);

    // Window size: kept.
    const size = abi.WinSize{ .rows = 40, .cols = 120 };
    expect(ioctl(m, abi.TIOC.TIOCSWINSZ, @intFromPtr(&size)) == 0, 35);
    var back: abi.WinSize = undefined;
    expect(ioctl(s, abi.TIOC.TIOCGWINSZ, @intFromPtr(&back)) == 0 and back.rows == 40 and back.cols == 120, 36);

    // Job control: a session leader takes the slave as its controlling
    // terminal; Ctrl+C typed on the master interrupts it.
    {
        const pty = openPty(40);
        const child = fork();
        if (child == 0) controllingChild(pty.n, pty.master);
        expect(readUntil(pty.master, "R"), 41);
        expect(write(pty.master, "\x03") == 1, 42);
        var status: i32 = 0;
        expect(wait4(child, &status) == child, 43);
        expect(status == SIGINT, 44); // ended by SIGINT, no core
        _ = lib.close(pty.master);
    }

    // Hang-up: the master closed, the session leader gets SIGHUP; one that
    // ignores it reads end of file and cannot write.
    {
        const pty = openPty(50);
        const child = fork();
        if (child == 0) hangUpChild(pty.n, pty.master, false);
        expect(readUntil(pty.master, "R"), 51);
        _ = lib.close(pty.master);
        var status: i32 = 0;
        expect(wait4(child, &status) == child and status == SIGHUP, 52);
        expect(stat(ptsPath(pty.n), &a) == lib.err(.NOENT), 53); // gone from /dev/pts
    }
    {
        const pty = openPty(55);
        const child = fork();
        if (child == 0) hangUpChild(pty.n, pty.master, true);
        expect(readUntil(pty.master, "R"), 56);
        _ = lib.close(pty.master);
        var status: i32 = 0;
        expect(wait4(child, &status) == child and status == 42 << 8, 57);
    }

    // Opened for writing only, by a session leader with every capability:
    // no controlling terminal (Linux's `tty_open_proc_set_tty`); taken
    // with `TIOCSCTTY`, which `CAP_SYS_ADMIN` lets have it.
    {
        const pty = openPty(64);
        const child = fork();
        if (child == 0) writeOnlyChild(pty.n, pty.master);
        var status: i32 = 0;
        expect(wait4(child, &status) == child, 65);
        expect(status == 0, if (status & 0x7F == 0) @intCast((status >> 8) & 0xFF) else 66);
        _ = lib.close(pty.master);
    }

    // The master reads EIO once every slave is closed and nothing is left.
    expect(write(s, "last") == 4, 60);
    _ = lib.close(s);
    _ = lib.close(peer);
    got = lib.read(m, &buf);
    expect(got == 4, 61);
    expect(lib.read(m, &buf) == lib.err(.IO), 62);
    pfd = .{ .fd = @intCast(m), .events = abi.POLL.IN, .revents = 0 };
    expect(lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, 0) == 1 and pfd.revents & abi.POLL.HUP != 0, 63);
    _ = lib.close(m);

    // A shell driven through one: a command typed, its output read back.
    {
        const pty = openPty(70);
        const child = fork();
        if (child == 0) shellChild(pty.n, pty.master);
        // Quoted, so that the echo of what is typed does not hold the output.
        expect(write(pty.master, "echo 'p'ty-ok\n") == 14, 71);
        expect(readUntil(pty.master, "pty-ok\r\n"), 72);
        expect(write(pty.master, "exit\n") == 5, 73);
        var status: i32 = 0;
        expect(wait4(child, &status) == child and status == 0, 74);
        _ = lib.close(pty.master);
    }

    lib.exit(0);
}
