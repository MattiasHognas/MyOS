//! `/test/login`: a person's session, from ring 3, the parent user 0.
//!
//! First the marks a session's processes carry (`/proc/<pid>/loginuid`
//! and `sessionid`, `process.setLoginUid`): none at first; set once by
//! anyone, with a new session each time; inherited by a child; changed
//! again only with `CAP_AUDIT_CONTROL`, so a person's program cannot leave
//! its session or take another's; another process's never. Then one
//! `myos_end_session` ends a session of processes that fork as fast as
//! they can, and none is left after it.
//!
//! Then MyOS's `login` (`/usr/lib/myos/login`) on pseudo-terminals, with
//! accounts of its own (memory filesystems at `/etc`, `/home` and
//! `/run`) and a table of profiles loaded by the loader, so a person's
//! programs have the default view. Each person's shell is a copy of
//! this program (`/tmp/lt/shell`, run as `-shell`), which reads what to
//! look at from the terminal:
//!
//! - `session`: `XDG_RUNTIME_DIR` is `/run/user/1000`, theirs with mode
//!   0700, its session the one `XDG_SESSION_ID` says; a file is made in
//!   it, a file filling it stops with `ENOSPC`, `/run/user` itself cannot
//!   be changed, `/proc/self/loginuid` cannot be written; then it starts
//!   processes that leave its process group and session and fork as fast
//!   as they can, and ends. `login` ends its status; no process of the
//!   session is left and the directory is gone. Its `PATH` is Debian's
//!   `ENV_PATH`, and it has the variable `/etc/environment` sets.
//! - `root`: user 0 logs in, as at the console `init` starts `login` on:
//!   the wrong line of `/etc/environment` is said on the terminal, and the
//!   shell has user 0's search path (`ENV_SUPATH`), the file's variable
//!   and login user 0.
//! - User 0 with no password set chooses one: typed twice, a second that
//!   differs refused; it is written to `/etc/shadow` (yescrypt, mode
//!   0600) and asked for at the next login. `login -f NAME` asks for none.
//! - A wrong password, a locked account and a name nobody has are
//!   refused, each after at least two and a half seconds, and the third
//!   ends `login` with status 1.
//! - `hold` keeps a session of the first person open; `peek`, the second
//!   person's, cannot read or write the first's directory and has its
//!   own; `second`, another session of the first person, shares the one
//!   there is. The directory stays while one of them is open and is gone
//!   after the last.
//!
//! Exits with 0, or with the number of the first failing check (200
//! and a signal's number: a child of its own ended by that signal).

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;

const SYS_END_SESSION: u64 = 1033;
const LOGIN = "/usr/lib/myos/login";
const LOADER = "/usr/lib/myos/profiles";
const UNSET = "4294967295";
/// "correct horse" as `chpasswd -c SHA512 -s 1000` wrote it in Debian 13.
const HASH = "$6$rounds=1000$2MMR5bg08EOfkHeJ$3hN.pdlO3g1V9aSWRUwBXi1hm6/8ul2TRdkicW0qHcfytytHfiPbSA83cAgU0H35CVfuNMCTkdaZw5AtoGlFg0";
const PASSWORD = "correct horse";
const HOPPERS = 6;

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn openFlags(path: [*:0]const u8, flags: u64, mode: u64) u64 {
    return lib.syscall6(Sys.openat, @bitCast(@as(i64, abi.AT_FDCWD)), @intFromPtr(path), flags | abi.O.CLOEXEC, mode, 0, 0);
}

fn readText(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const fd = lib.open(path);
    if (lib.isError(fd)) return null;
    defer _ = lib.close(fd);
    const n = lib.read(fd, buf);
    if (lib.isError(n)) return null;
    return buf[0..n];
}

fn writeText(path: [*:0]const u8, text: []const u8) u64 {
    const fd = openFlags(path, abi.O.WRONLY, 0);
    if (lib.isError(fd)) return fd;
    defer _ = lib.close(fd);
    const n = lib.syscall(Sys.write, fd, @intFromPtr(text.ptr), text.len);
    return if (lib.isError(n)) n else 0;
}

fn writeFile(path: [*:0]const u8, data: []const u8, mode: u64, check: u64) void {
    const fd = openFlags(path, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC, mode);
    expect(!lib.isError(fd), check);
    defer _ = lib.close(fd);
    expect(lib.syscall(Sys.write, fd, @intFromPtr(data.ptr), data.len) == data.len, check);
    expect(lib.syscall(Sys.chmod, @intFromPtr(path), mode, 0) == 0, check);
}

fn stat(path: [*:0]const u8) ?abi.Stat {
    var st: abi.Stat = undefined;
    return if (lib.syscall(Sys.stat, @intFromPtr(path), @intFromPtr(&st), 0) == 0) st else null;
}

fn number(text: ?[]const u8) ?u32 {
    const t = text orelse return null;
    return std.fmt.parseInt(u32, std.mem.trimEnd(u8, t, "\n"), 10) catch null;
}

fn loginOf(pid_path: [*:0]const u8) ?u32 {
    var buf: [16]u8 = undefined;
    return number(readText(pid_path, &buf));
}

/// The exit status of `pid`, or 200 and the signal that ended it.
fn wait(pid: u64) u64 {
    var status: u32 = 0;
    while (true) {
        const rc = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
        if (!lib.isError(rc) or rc != lib.err(.INTR)) break;
    }
    if (status & 0x7F != 0) return 200 + (status & 0x7F);
    return (status >> 8) & 0xFF;
}

fn become(uid: u64) void {
    expect(lib.syscall(Sys.setgroups, 0, 0, 0) == 0, 197);
    expect(lib.syscall(Sys.setresgid, uid, uid, uid) == 0 and lib.syscall(Sys.setresuid, uid, uid, uid) == 0, 197);
    // A change of user leaves the process not dumpable, and its /proc
    // files user 0's, as on Linux; made dumpable again, as after an
    // execve, its own loginuid is its own to open.
    expect(lib.syscall(Sys.prctl, abi.PR.SET_DUMPABLE, 1, 0) == 0, 197);
}

fn nowMs() u64 {
    var ts: abi.TimeSpec = .{ .sec = 0, .nsec = 0 };
    _ = lib.syscall(Sys.clock_gettime, 1, @intFromPtr(&ts), 0);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

fn sleepMs(ms: u64) void {
    const ts: abi.TimeSpec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(ms % 1000 * 1_000_000) };
    _ = lib.syscall(Sys.nanosleep, @intFromPtr(&ts), 0, 0);
}

// The loginuid and sessionid rules.

fn rules() void {
    var buf: [16]u8 = undefined;
    expect(std.mem.eql(u8, readText("/proc/self/loginuid", &buf) orelse "", UNSET), 1);
    expect(std.mem.eql(u8, readText("/proc/self/sessionid", &buf) orelse "", UNSET), 2);
    const parent = lib.syscall(Sys.getpid, 0, 0, 0);
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        expect(writeText("/proc/self/loginuid", "1000\n") == 0, 3);
        expect(loginOf("/proc/self/loginuid") == 1000, 4);
        const s1 = loginOf("/proc/self/sessionid") orelse lib.exit(5);
        // User 0 with its capabilities sets it again: a new session.
        expect(writeText("/proc/self/loginuid", "1001") == 0, 6);
        const s2 = loginOf("/proc/self/sessionid") orelse lib.exit(7);
        expect(s2 != s1, 8);
        // Another process's is never written.
        var path_buf: [32]u8 = undefined;
        const other = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/loginuid", .{parent}, 0) catch unreachable;
        expect(writeText(other.ptr, "1000") == lib.err(.PERM), 9);
        expect(writeText("/proc/self/loginuid", "x") == lib.err(.INVAL), 10);
        const grandchild = lib.syscall(Sys.fork, 0, 0, 0);
        if (grandchild == 0) {
            // Inherited.
            expect(loginOf("/proc/self/loginuid") == 1001 and loginOf("/proc/self/sessionid") == s2, 11);
            // A person cannot leave the session, nor take it away.
            become(1000);
            expect(writeText("/proc/self/loginuid", "1000") == lib.err(.PERM), 12);
            expect(writeText("/proc/self/loginuid", UNSET) == lib.err(.PERM), 13);
            expect(loginOf("/proc/self/sessionid") == s2, 14);
            // Nor end another's.
            expect(lib.syscall(SYS_END_SESSION, s2, 0, 0) == lib.err(.PERM), 15);
            lib.exit(0);
        }
        const gc = wait(grandchild);
        expect(gc == 0, gc);
        lib.exit(0);
    }
    const code = wait(pid);
    expect(code == 0, code);
    // A process with none sets one, a person's too, as on Linux.
    const p2 = lib.syscall(Sys.fork, 0, 0, 0);
    if (p2 == 0) {
        become(1000);
        expect(writeText("/proc/self/loginuid", "1000") == 0, 18);
        lib.exit(0);
    }
    const c2 = wait(p2);
    expect(c2 == 0, c2);
    expect(lib.syscall(SYS_END_SESSION, 0xFFFF_FFFF, 0, 0) == lib.err(.INVAL), 20);
}

// The accounts and the terminals.

fn mountTmpfs(at: [*:0]const u8) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr("tmpfs"), @intFromPtr(at), @intFromPtr("tmpfs"), 0, 0, 0);
}

fn umount(at: [*:0]const u8) void {
    _ = lib.syscall(Sys.umount2, @intFromPtr(at), 0, 0);
}

fn home(path: [*:0]const u8, uid: u64) void {
    expect(lib.syscall(Sys.mkdir, @intFromPtr(path), 0o755, 0) == 0, 21);
    expect(lib.syscall(Sys.chown, @intFromPtr(path), uid, uid) == 0, 21);
}

fn copySelf(to: [*:0]const u8) void {
    const in = lib.open("/test/login");
    expect(!lib.isError(in), 22);
    defer _ = lib.close(in);
    const out = openFlags(to, abi.O.WRONLY | abi.O.CREAT | abi.O.TRUNC, 0o755);
    expect(!lib.isError(out), 22);
    defer _ = lib.close(out);
    while (true) {
        const n = lib.syscall6(Sys.copy_file_range, in, 0, out, 0, 1 << 20, 0);
        expect(!lib.isError(n), 22);
        if (n == 0) break;
    }
    expect(lib.syscall(Sys.chmod, @intFromPtr(to), 0o755, 0) == 0, 22);
}

fn setUp() void {
    expect(mountTmpfs("/etc") == 0, 23);
    writeFile("/etc/passwd",
        \\root:x:0:0:root:/root:/tmp/lt/shell
        \\ana:x:1000:1000:Ana:/home/ana:/tmp/lt/shell
        \\bo:x:1001:1001:Bo:/home/bo:/tmp/lt/shell
        \\cy:x:1002:1002:Cy:/home/cy:/tmp/lt/shell
        \\toor:x:0:0:toor:/root:/tmp/lt/shell
        \\
    , 0o644, 24);
    writeFile("/etc/shadow", "root:" ++ HASH ++ ":20000:0:99999:7:::\nana:" ++ HASH ++ ":20000:0:99999:7:::\nbo:" ++ HASH ++ ":20000:0:99999:7:::\ncy:!" ++ HASH ++ ":20000:0:99999:7:::\n", 0o640, 24);
    writeFile("/etc/group", "root:x:0:\nvideo:x:44:ana\nana:x:1000:\nbo:x:1001:\ncy:x:1002:\n", 0o644, 24);
    // A variable for every session, and a wrong line, which `login` says.
    writeFile("/etc/environment", "FROM_ETC=set\nnot a line\n", 0o644, 24);
    expect(mountTmpfs("/home") == 0, 25);
    // The test image's /run is read-only, as a booted system's is not.
    expect(mountTmpfs("/run") == 0, 25);
    home("/home/ana", 1000);
    home("/home/bo", 1001);
    home("/home/cy", 1002);
    _ = lib.syscall(Sys.mkdir, @intFromPtr("/tmp/lt"), 0o755, 0);
    copySelf("/tmp/lt/shell");
    // The table of profiles, with these homes: a person's default view.
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "profiles", "load" };
        const envp = [_:null]?[*:0]const u8{};
        _ = lib.syscall(Sys.execve, @intFromPtr(LOADER), @intFromPtr(&argv), @intFromPtr(&envp));
        lib.exit(127);
    }
    const loaded = wait(pid);
    expect(loaded == 0 or loaded == 2, 26);
}

fn tearDown() void {
    _ = lib.syscall(Sys.unlink, @intFromPtr("/tmp/lt/shell"), 0, 0);
    _ = lib.syscall(Sys.rmdir, @intFromPtr("/tmp/lt"), 0, 0);
    umount("/run");
    umount("/home");
    umount("/etc");
}

fn ioctl(fd: u64, req: u64, arg: u64) u64 {
    return lib.syscall(Sys.ioctl, fd, req, arg);
}

/// `login` on a new pseudo-terminal: its master and the process.
const Term = struct {
    master: u64,
    pid: u64,
    seen: [4096]u8 = undefined,
    len: usize = 0,

    fn start(check: u64) Term {
        return startWith(check, &.{"login"});
    }

    /// `login` with the arguments `args` (its name first).
    fn startWith(check: u64, args: []const [*:0]const u8) Term {
        const m = openFlags("/dev/ptmx", abi.O.RDWR | abi.O.NOCTTY, 0);
        expect(!lib.isError(m), check);
        var n: u32 = 0;
        expect(ioctl(m, abi.TIOC.TIOCGPTN, @intFromPtr(&n)) == 0, check);
        const unlock: i32 = 0;
        expect(ioctl(m, abi.TIOC.TIOCSPTLCK, @intFromPtr(&unlock)) == 0, check);
        var path_buf: [32]u8 = undefined;
        const slave = std.fmt.bufPrintSentinel(&path_buf, "/dev/pts/{d}", .{n}, 0) catch unreachable;
        const pid = lib.syscall(Sys.fork, 0, 0, 0);
        if (pid == 0) {
            _ = lib.syscall(Sys.setsid, 0, 0, 0);
            const s = lib.syscall(Sys.open, @intFromPtr(slave.ptr), abi.O.RDWR, 0);
            if (lib.isError(s)) lib.exit(120);
            _ = ioctl(s, abi.TIOC.TIOCSCTTY, 0);
            for (0..3) |fd| _ = lib.syscall(Sys.dup2, s, fd, 0);
            var argv: [4:null]?[*:0]const u8 = .{ null, null, null, null };
            for (args, 0..) |a, i| argv[i] = a;
            const envp = [_:null]?[*:0]const u8{"TERM=vt100"};
            _ = lib.syscall(Sys.execve, @intFromPtr(LOGIN), @intFromPtr(&argv), @intFromPtr(&envp));
            lib.exit(121);
        }
        return .{ .master = m, .pid = pid };
    }

    /// Read until `want` has come (20 s at most), else fail with `check`;
    /// what came up to and with it is forgotten after.
    fn until(t: *Term, want: []const u8, check: u64) void {
        if (t.came(want)) return;
        // What came instead, for the log.
        const tail = t.seen[t.len -| 200..t.len];
        lib.print("  waited for \"{s}\"; the terminal said \"{s}\"\n", .{ want, tail });
        expect(false, check);
    }

    /// Whether `want` came before the terminal closed or 20 s passed.
    fn came(t: *Term, want: []const u8) bool {
        const deadline = nowMs() + 20_000;
        while (true) {
            if (std.mem.indexOf(u8, t.seen[0..t.len], want)) |at| {
                const past = at + want.len;
                std.mem.copyForwards(u8, t.seen[0 .. t.len - past], t.seen[past..t.len]);
                t.len -= past;
                return true;
            }
            const now = nowMs();
            if (now >= deadline) return false;
            var pfd = [1]extern struct { fd: i32, events: i16, revents: i16 }{.{ .fd = @intCast(t.master), .events = 1, .revents = 0 }};
            const ready = lib.syscall(Sys.poll, @intFromPtr(&pfd), 1, deadline - now);
            if (lib.isError(ready) or ready == 0) continue;
            if (t.len == t.seen.len) {
                std.mem.copyForwards(u8, t.seen[0 .. t.seen.len / 2], t.seen[t.seen.len / 2 ..]);
                t.len = t.seen.len / 2;
            }
            const n = lib.read(t.master, t.seen[t.len..]);
            if (lib.isError(n) or n == 0) return false;
            t.len += n;
        }
    }

    fn send(t: *Term, text: []const u8) void {
        _ = lib.syscall(Sys.write, t.master, @intFromPtr(text.ptr), text.len);
    }

    fn logIn(t: *Term, name: []const u8, check: u64) void {
        t.until("login: ", check);
        t.send(name);
        t.send("\n");
        t.until("Password: ", check);
        t.send(PASSWORD ++ "\n");
        t.until("role? ", check);
    }

    fn end(t: *Term) u64 {
        const code = wait(t.pid);
        if (code > 1) {
            // What it said last, for the log.
            _ = t.came("\x00");
            lib.print("  login ended with {d}; the terminal said \"{s}\"\n", .{ code, t.seen[t.len -| 200..t.len] });
        }
        _ = lib.close(t.master);
        return code;
    }
};

/// Whether a process that has not ended has session `sid`.
fn sessionLeft(sid: u32) bool {
    return eachOfSession(sid, false);
}

/// Whether a process that has not ended has session `sid`; with `kill`,
/// each one found is sent `SIGKILL`.
fn eachOfSession(sid: u32, kill: bool) bool {
    var found = false;
    // Asked through `/proc`, as a person's tools would.
    const dir = openFlags("/proc", abi.O.RDONLY | abi.O.DIRECTORY, 0);
    expect(!lib.isError(dir), 90);
    defer _ = lib.close(dir);
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = lib.syscall(Sys.getdents64, dir, @intFromPtr(&buf), buf.len);
        if (lib.isError(n) or n == 0) return found;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            const pid = std.fmt.parseInt(u32, name, 10) catch continue;
            var path_buf: [48]u8 = undefined;
            const sp = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch continue;
            var st_buf: [512]u8 = undefined;
            const st = readText(sp.ptr, &st_buf) orelse continue;
            const close_paren = std.mem.lastIndexOfScalar(u8, st, ')') orelse continue;
            if (close_paren + 2 < st.len and st[close_paren + 2] == 'Z') continue;
            const ip = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/sessionid", .{pid}, 0) catch continue;
            if (loginOf(ip.ptr) != sid) continue;
            if (!kill) return true;
            found = true;
            _ = lib.syscall(Sys.kill, pid, 9, 0);
        }
    }
}

/// One `myos_end_session` ends a session whose processes fork as fast as
/// they can: a fork that comes after the call makes nothing, so none is
/// left behind for a second call to find.
fn endOnce() void {
    var fds: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&fds), 0, 0) == 0, 110);
    const leader = lib.syscall(Sys.fork, 0, 0, 0);
    if (leader == 0) {
        expect(writeText("/proc/self/loginuid", "1000") == 0, 111);
        const sid = loginOf("/proc/self/sessionid") orelse lib.exit(111);
        // A limit on its processes, as a login sets one.
        const most: abi.RLimit = .{ .cur = 64, .max = 64 };
        expect(lib.syscall(Sys.setrlimit, abi.RLIMIT.NPROC, @intFromPtr(&most), 0) == 0, 111);
        for (0..HOPPERS) |_| {
            if (lib.syscall(Sys.fork, 0, 0, 0) == 0) hop();
        }
        const word: u32 = sid;
        _ = lib.syscall(Sys.write, @intCast(fds[1]), @intFromPtr(&word), 4);
        while (true) sleepMs(1000);
    }
    var sid: u32 = 0;
    expect(lib.read(@intCast(fds[0]), std.mem.asBytes(&sid)) == 4, 112);
    _ = lib.close(@intCast(fds[0]));
    _ = lib.close(@intCast(fds[1]));
    sleepMs(100); // the processes forking
    const ended = lib.syscall(SYS_END_SESSION, sid, 0, 0);
    expect(!lib.isError(ended) and ended > HOPPERS, 113);
    expect(wait(leader) == 200 + 9, 114);
    // Those killed end; nothing new is made meanwhile.
    var left = true;
    const deadline = nowMs() + 2000;
    while (nowMs() < deadline) {
        reap();
        left = sessionLeft(sid);
        if (!left) break;
        sleepMs(50);
    }
    if (left) {
        // Those left fork on: killed by their IDs, again until none is
        // found, so that the rest of the suite can go on.
        lib.print("  processes of an ended session are left\n", .{});
        const stop = nowMs() + 30_000;
        while (eachOfSession(sid, true) and nowMs() < stop) {
            reap();
            sleepMs(10);
        }
    }
    reap();
    expect(!left, 115);
}

/// The orphans that came to this process, collected: where no `init`
/// adopts them, an orphan goes to the nearest ancestor left.
fn reap() void {
    var status: u32 = 0;
    while (true) {
        const rc = lib.syscall6(Sys.wait4, @bitCast(@as(i64, -1)), @intFromPtr(&status), 1, 0, 0, 0); // WNOHANG
        if (lib.isError(rc) or rc == 0) return;
    }
}

fn sessions() void {
    // A session: its checks, processes that fork as fast as they can,
    // all ended at its end, and its directory gone.
    var a = Term.start(30);
    a.logIn("ana", 31);
    a.send("session\n");
    _ = a.came("bye");
    const code = a.end();
    expect(code == 0, if (code >= 200) 33 else code);
    const sid = loginOf("/tmp/lt-sid") orelse lib.exit(34);
    expect(!sessionLeft(sid), 35);
    expect(stat("/run/user/1000") == null, 36);
    _ = lib.syscall(Sys.unlink, @intFromPtr("/tmp/lt-sid"), 0, 0);
}

/// User 0 logs in as `init` has a person do on the console: the wrong
/// line of `/etc/environment` said on the terminal, and its shell given
/// user 0's search path.
fn rootSession() void {
    var t = Term.start(150);
    t.until("login: ", 151);
    t.send("root\n");
    t.until("Password: ", 151);
    t.send(PASSWORD ++ "\n");
    t.until("/etc/environment: line 2: ", 152);
    t.until("role? ", 153);
    t.send("root\n");
    const code = t.end();
    expect(code == 0, if (code >= 200) 154 else code);
    expect(stat("/run/user/0") == null, 155);
}

/// User 0 with no password set (`toor`: `x`, and no line in
/// `/etc/shadow`) chooses one at login: typed twice, a second that
/// differs refused; then it is in `/etc/shadow` as yescrypt, mode 0600,
/// and asked for at the next login. And `login -f NAME`, as `init` starts
/// it where MyOS runs from memory: no password asked.
fn chosenPassword() void {
    var t = Term.start(170);
    t.until("login: ", 171);
    t.send("toor\n");
    t.until("toor has no password yet", 172);
    t.until("New password: ", 172);
    t.send("one thing\n");
    t.until("Retype new password: ", 172);
    t.send("another\n");
    t.until("Sorry, passwords do not match.", 173);
    t.until("login: ", 174);
    t.send("toor\n");
    t.until("New password: ", 174);
    t.send("chosen one\n");
    t.until("Retype new password: ", 174);
    t.send("chosen one\n");
    t.until("password updated successfully", 175);
    t.until("role? ", 175);
    t.send("plain\n");
    var code = t.end();
    expect(code == 0, if (code >= 200) 176 else code);
    var buf: [4096]u8 = undefined;
    const shadow = readText("/etc/shadow", &buf) orelse lib.exit(177);
    expect(std.mem.indexOf(u8, shadow, "\ntoor:$y$j9T$") != null, 177);
    const st = stat("/etc/shadow") orelse lib.exit(178);
    expect(st.mode & 0o7777 == 0o600 and st.uid == 0, 178);
    // Now it is asked for.
    var again = Term.start(179);
    again.until("login: ", 179);
    again.send("toor\n");
    again.until("Password: ", 179);
    again.send("chosen one\n");
    again.until("role? ", 180);
    again.send("plain\n");
    code = again.end();
    expect(code == 0, if (code >= 200) 181 else code);
    // `-f`: in at once.
    var f = Term.startWith(182, &.{ "login", "-f", "bo" });
    f.until("bo (automatic login)", 183);
    f.until("role? ", 183);
    f.send("plain\n");
    code = f.end();
    expect(code == 0, if (code >= 200) 184 else code);
}

fn refusals() void {
    var t = Term.start(40);
    t.until("login: ", 41);
    t.send("ana\n");
    t.until("Password: ", 41);
    var began = nowMs();
    t.send("wrong\n");
    t.until("Login incorrect", 42);
    expect(nowMs() - began >= 2500, 43);
    t.until("login: ", 44);
    t.send("cy\n");
    t.until("Password: ", 44);
    began = nowMs();
    t.send(PASSWORD ++ "\n");
    t.until("Login incorrect", 45);
    expect(nowMs() - began >= 2500, 46);
    t.until("login: ", 47);
    t.send("nobody\n");
    t.until("Password: ", 47);
    began = nowMs();
    t.send("x\n");
    t.until("Maximum number of tries", 48);
    expect(nowMs() - began >= 2500, 49);
    expect(t.end() == 1, 50);
}

fn twoPersons() void {
    var a = Term.start(60);
    a.logIn("ana", 61);
    a.send("hold\n");
    a.until("held", 62);
    var b = Term.start(63);
    b.logIn("bo", 64);
    b.send("peek\n");
    const peeked = b.end();
    expect(peeked == 0, peeked);
    expect(stat("/run/user/1001") == null, 66);
    var c = Term.start(67);
    c.logIn("ana", 68);
    c.send("second\n");
    const second = c.end();
    expect(second == 0, second);
    // The first session is still there: so is its directory.
    expect(stat("/run/user/1000") != null, 70);
    a.send("go\n");
    expect(a.end() == 0, 71);
    expect(stat("/run/user/1000") == null, 72);
}

pub fn main() noreturn {
    const args = lib.argv();
    if (args.len > 0 and args[0][0] == '-') shell();
    rules();
    // Many times: a fork that slips past an end is a matter of timing.
    for (0..20) |_| endOnce();
    setUp();
    sessions();
    rootSession();
    chosenPassword();
    refusals();
    twoPersons();
    tearDown();
    lib.exit(0);
}

// The person's side: what `login` started.

fn readLine(buf: []u8) []const u8 {
    var len: usize = 0;
    while (len < buf.len) {
        var c: [1]u8 = undefined;
        const n = lib.read(0, &c);
        if (lib.isError(n) or n == 0 or c[0] == '\n') break;
        buf[len] = c[0];
        len += 1;
    }
    return buf[0..len];
}

fn say(text: []const u8) void {
    _ = lib.syscall(Sys.write, 1, @intFromPtr(text.ptr), text.len);
}

fn env(name: []const u8) ?[]const u8 {
    for (lib.environ()) |e| {
        const s = std.mem.span(e);
        if (s.len > name.len and std.mem.startsWith(u8, s, name) and s[name.len] == '=') return s[name.len + 1 ..];
    }
    return null;
}

fn shell() noreturn {
    say("role? ");
    var buf: [32]u8 = undefined;
    const role = readLine(&buf);
    if (std.mem.eql(u8, role, "session")) inSession();
    if (std.mem.eql(u8, role, "plain")) lib.exit(0);
    if (std.mem.eql(u8, role, "root")) {
        expect(std.mem.eql(u8, env("PATH") orelse "", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"), 156);
        expect(std.mem.eql(u8, env("USER") orelse "", "root"), 157);
        expect(std.mem.eql(u8, env("FROM_ETC") orelse "", "set"), 158);
        expect(loginOf("/proc/self/loginuid") == 0, 159);
        lib.exit(0);
    }
    if (std.mem.eql(u8, role, "hold")) {
        writeFile("/run/user/1000/held", "held", 0o600, 80);
        say("held\n");
        _ = readLine(&buf);
        lib.exit(0);
    }
    if (std.mem.eql(u8, role, "second")) {
        expect(stat("/run/user/1000/held") != null, 81);
        expect(std.mem.eql(u8, env("XDG_RUNTIME_DIR") orelse "", "/run/user/1000"), 82);
        lib.exit(0);
    }
    if (std.mem.eql(u8, role, "peek")) {
        // The first person's directory is theirs alone: not listed, read
        // or written by the second.
        const d = openFlags("/run/user/1000", abi.O.RDONLY | abi.O.DIRECTORY, 0);
        expect(d == lib.err(.ACCES) or d == lib.err(.NOENT), 83);
        expect(stat("/run/user/1000/held") == null, 84);
        const f = openFlags("/run/user/1000/x", abi.O.WRONLY | abi.O.CREAT, 0o600);
        expect(lib.isError(f), 85);
        expect(std.mem.eql(u8, env("XDG_RUNTIME_DIR") orelse "", "/run/user/1001"), 86);
        writeFile("/run/user/1001/mine", "mine", 0o600, 87);
        lib.exit(0);
    }
    lib.exit(79);
}

fn inSession() noreturn {
    const dir = env("XDG_RUNTIME_DIR") orelse lib.exit(91);
    expect(std.mem.eql(u8, dir, "/run/user/1000"), 91);
    expect(std.mem.eql(u8, env("XDG_SESSION_TYPE") orelse "", "tty"), 92);
    expect(std.mem.eql(u8, env("PATH") orelse "", "/usr/local/bin:/usr/bin:/bin:/usr/games"), 160);
    expect(std.mem.eql(u8, env("FROM_ETC") orelse "", "set"), 161);
    expect(loginOf("/proc/self/loginuid") == 1000, 93);
    const sid = loginOf("/proc/self/sessionid") orelse lib.exit(94);
    expect(number(env("XDG_SESSION_ID")) == sid, 94);
    const st = stat("/run/user/1000") orelse lib.exit(95);
    expect(st.mode & 0o7777 == 0o700 and st.uid == 1000 and st.gid == 1000, 95);
    writeFile("/run/user/1000/made", "made", 0o600, 96);
    // Filled, it stops at its limit.
    {
        const fd = openFlags("/run/user/1000/fill", abi.O.WRONLY | abi.O.CREAT, 0o600);
        expect(!lib.isError(fd), 97);
        const chunk = lib.mmap(0, 1 << 20, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.PRIVATE | abi.MAP.ANONYMOUS);
        expect(!lib.isError(chunk), 97);
        var rc: u64 = 0;
        var total: u64 = 0;
        while (total < 4 << 30) {
            rc = lib.syscall(Sys.write, fd, chunk, 1 << 20);
            if (lib.isError(rc) or rc == 0) break;
            total += rc;
        }
        expect(rc == lib.err(.NOSPC), 98);
        // At a tenth of the memory, not the half a tmpfs has by default.
        expect(total <= memTotal() / 10 + (1 << 20), 98);
        _ = lib.close(fd);
        expect(lib.syscall(Sys.unlink, @intFromPtr("/run/user/1000/fill"), 0, 0) == 0, 99);
    }
    // `/run/user` itself is not the person's to change.
    expect(lib.isError(lib.syscall(Sys.mkdir, @intFromPtr("/run/user/other"), 0o700, 0)), 100);
    // Nor can they leave the session.
    expect(writeText("/proc/self/loginuid", "1000") == lib.err(.PERM), 101);
    // For the parent: the session's ID.
    var id_buf: [16]u8 = undefined;
    writeFile("/tmp/lt-sid", std.fmt.bufPrint(&id_buf, "{d}", .{sid}) catch unreachable, 0o644, 102);
    // Processes that leave the process group and the session, and fork as
    // fast as they can, each a new process every time.
    for (0..HOPPERS) |_| {
        const pid = lib.syscall(Sys.fork, 0, 0, 0);
        if (pid == 0) hop();
    }
    sleepMs(100);
    say("bye\n");
    lib.exit(0);
}

/// The machine's memory in bytes, as `/proc/meminfo` says it.
fn memTotal() u64 {
    var buf: [4096]u8 = undefined;
    const text = readText("/proc/meminfo", &buf) orelse lib.exit(98);
    const at = std.mem.indexOf(u8, text, "MemTotal:") orelse lib.exit(98);
    var words = std.mem.tokenizeAny(u8, text[at + "MemTotal:".len ..], " \n");
    const kib = std.fmt.parseInt(u64, words.next() orelse "", 10) catch lib.exit(98);
    return kib * 1024;
}

fn hop() noreturn {
    const null_fd = openFlags("/dev/null", abi.O.RDWR, 0);
    for (0..3) |fd| _ = lib.syscall(Sys.dup2, null_fd, fd, 0);
    _ = lib.syscall(Sys.setsid, 0, 0, 0);
    while (true) {
        const pid = lib.syscall(Sys.fork, 0, 0, 0);
        if (pid == 0) continue; // the child goes on
        if (!lib.isError(pid)) lib.exit(0);
    }
}
