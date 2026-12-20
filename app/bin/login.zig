//! MyOS's `login` (`/usr/lib/myos/login`, linked as `/usr/sbin/login`):
//! a person logs in on a terminal and gets a session. Run by user 0 on
//! the terminal it is to read (standard input and output): `init` starts
//! it on the console at boot, and again after each session.
//!
//! It asks for the name (unless it was given as the argument) and the
//! password with the terminal's echo off, and checks the password
//! against `/etc/shadow` (or the second field of `/etc/passwd` where
//! that is not `x`), in the forms Debian's `passwd` and `chpasswd` write
//! (`pwhash.zig`). A wrong name or password is answered after three
//! seconds, as Debian's `FAIL_DELAY`, the same for a name that does not
//! exist (the same work is done for it), and after three tries it ends,
//! as util-linux's `login`. An account whose `/etc/shadow` says it has
//! expired, a locked password and an empty one (but user 0's, below)
//! are refused.
//!
//! User 0 with no password set at all (`x` in `/etc/passwd` and no line
//! in `/etc/shadow`, or an empty field: a system installed without one,
//! or a disk whose image has none) is not let in without one: a password
//! is chosen there, typed twice with the echo off, and written to
//! `/etc/shadow` as Debian's `passwd` writes it (yescrypt), before the
//! session (`docs/decisions.md`, "A login on the console").
//!
//! `login -f NAME` starts NAME's session without asking (util-linux's
//! `-f`, as agetty's automatic login uses it): `init` starts it so for
//! root where MyOS runs from memory, its ISO's live system.
//!
//! The session:
//!
//! - It is marked as Linux's audit marks one: `login` writes the person's
//!   user ID to its own `/proc/self/loginuid`, which gives it a new
//!   session ID (`/proc/self/sessionid`). Every process started from it
//!   has both, and a person's program cannot change them (only with
//!   `CAP_AUDIT_CONTROL`), so the session's programs are found by it,
//!   also those that left its process group or session.
//! - The person's runtime directory, `/run/user/<uid>` (their
//!   `XDG_RUNTIME_DIR`), is made at their first login: a filesystem in
//!   memory of its own, theirs with mode 0700, of at most a tenth of the
//!   memory (`logind`'s `RuntimeDirectorySize`), mounted `nosuid` and
//!   `nodev`. A second session of the same person uses the one there is.
//! - The person's shell runs as them (their groups from `/etc/group`), in
//!   their home, as a login shell (`-bash`), in a process group of its
//!   own in the terminal's foreground, with the environment of
//!   `/etc/environment` (a wrong line in it said on the terminal and
//!   passed over) and `HOME`, `SHELL`, `USER`, `LOGNAME`, `PATH`
//!   (Debian's `ENV_PATH`, and `ENV_SUPATH` for user 0), `TERM` (as
//!   `login` had it), `XDG_RUNTIME_DIR`, `XDG_SESSION_ID`,
//!   `XDG_SESSION_TYPE=tty` and `XDG_SESSION_CLASS=user`.
//!   The kernel gives what it runs the person's view (their home and
//!   runtime directory to change, `docs/decisions.md`).
//!
//! When the shell ends, every process of the session is ended: by the
//! kernel, in one step (`myos_end_session`), so one that forks meanwhile
//! does not get away; and if no process of that person's is left in any
//! session, the runtime directory is unmounted and removed. `login` then
//! ends with the shell's status.

const std = @import("std");
const u = @import("util");
const env_file = @import("env_file");
const pw = @import("pwhash");
const accounts = @import("accounts");

const TRIES = 3;
const FAIL_DELAY_NS = 3 * std.time.ns_per_s;
/// Debian's `ENV_PATH` (`/etc/login.defs`).
const PERSON_PATH = "/usr/local/bin:/usr/bin:/bin:/usr/games";
/// Debian's `ENV_SUPATH`: user 0's, with the programs of the `sbin`s.
const ROOT_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
const ENVIRONMENT = "/etc/environment";
/// Held while a runtime directory is made or removed, so two logins of
/// one person at once do not both make it, or one remove it under the
/// other.
const LOCK = "/run/myos-login.lock";

const TCGETS = 0x5401;
const TCSETS = 0x5402;
const TIOCSPGRP = 0x5410;
const ECHO: u32 = 0o10;
const SIGKILL = 9;
const SIGINT = 2;
const SIGQUIT = 3;
const SIGTSTP = 20;
const SIGTTOU = 22;
const MS_NOSUID = 2;
const MS_NODEV = 4;
const LOCK_EX = 2;
const LOCK_UN = 8;
/// MyOS's `myos_end_session(session)`: every process of a session ended.
const MYOS_END_SESSION = 1033;

var passwd_buf: [1 << 20]u8 = undefined;
var shadow_buf: [1 << 20]u8 = undefined;
var group_buf: [1 << 20]u8 = undefined;
var env_buf: [16384]u8 = undefined;
var env: env_file.Env(16384 + 4096, 256) = .{};
/// `TERM` as `login` was started with it.
var term_now: ?[]const u8 = null;
/// `/etc/passwd` as `account` read it last (in `passwd_buf`).
var passwd_text: []const u8 = "";

fn readFile(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) return null;
    defer u.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = u.read(fd, buf[len..]);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            return null;
        }
        if (n == 0) break;
        len += n;
    }
    return buf[0..len];
}

/// A line from standard input, without its newline; null at its end.
fn readLine(buf: []u8) ?[]const u8 {
    var len: usize = 0;
    while (true) {
        var c: [1]u8 = undefined;
        const n = u.read(0, &c);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            return null;
        }
        if (n == 0) return if (len == 0) null else buf[0..len];
        if (c[0] == '\n') return buf[0..len];
        if (c[0] == '\r') continue;
        if (len < buf.len) {
            buf[len] = c[0];
            len += 1;
        }
    }
}

/// The password, read with the terminal's echo off (where there is a
/// terminal), turned off before the prompt is shown, so nothing typed
/// after it is echoed.
fn readPassword(prompt: []const u8, buf: []u8) ?[]const u8 {
    var tty: [64]u8 align(4) = undefined;
    const has_tty = !u.isErr(u.sys3(.ioctl, 0, TCGETS, @intFromPtr(&tty)));
    if (has_tty) {
        var quiet = tty;
        const lflag = std.mem.readInt(u32, quiet[12..16], .little) & ~ECHO;
        std.mem.writeInt(u32, quiet[12..16], lflag, .little);
        _ = u.sys3(.ioctl, 0, TCSETS, @intFromPtr(&quiet));
    }
    u.print(1, "{s}", .{prompt});
    defer if (has_tty) {
        _ = u.sys3(.ioctl, 0, TCSETS, @intFromPtr(&tty));
        u.print(1, "\n", .{});
    };
    return readLine(buf);
}

const Person = struct {
    name: []const u8,
    uid: u32,
    gid: u32,
    home: []const u8,
    shell: []const u8,
};

const Check = union(enum) { ok: Person, wrong, expired };

/// Whether `name` and `password` are a person's who may log in.
fn check(name: []const u8, password: []const u8) Check {
    const gpa = std.heap.page_allocator;
    const passwd = readFile("/etc/passwd", &passwd_buf) orelse "";
    const entry = (if (pw.isUserName(name)) pw.findPasswd(passwd, name) else null) orelse {
        pw.spend(gpa, password);
        return .wrong;
    };
    var hash = entry.password;
    var expire: ?u64 = null;
    if (std.mem.eql(u8, hash, "x")) {
        const shadow = readFile("/etc/shadow", &shadow_buf) orelse "";
        const s = pw.findShadow(shadow, name) orelse {
            pw.spend(gpa, password);
            return .wrong;
        };
        hash = s.hash;
        expire = s.expire;
    }
    if (!pw.verify(gpa, password, hash)) return .wrong;
    if (expire) |day| {
        const today = @as(u64, @intCast(@max(0, nowSeconds()))) / 86400;
        if (today >= day) return .expired;
    }
    return .{ .ok = .{ .name = entry.name, .uid = entry.uid, .gid = entry.gid, .home = entry.home, .shell = if (entry.shell.len == 0) "/bin/sh" else entry.shell } };
}

fn nowSeconds() i64 {
    var ts: extern struct { sec: i64, nsec: i64 } = .{ .sec = 0, .nsec = 0 };
    _ = u.sys2(.clock_gettime, 0, @intFromPtr(&ts));
    return ts.sec;
}

fn hostname(buf: *[65]u8) []const u8 {
    var uts: [6 * 65]u8 = undefined;
    if (u.isErr(u.sys1(.uname, @intFromPtr(&uts)))) return "myos";
    @memcpy(buf, uts[65..130]);
    return std.mem.sliceTo(buf, 0);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    for (init.environ.block.slice) |e| {
        const entry = u.span(e orelse continue);
        if (std.mem.startsWith(u8, entry, "TERM=")) term_now = entry[5..];
    }
    if (u.sys0(.geteuid) != 0) {
        u.print(2, "login: only user 0 starts a session\n", .{});
        return 1;
    }
    var host_buf: [65]u8 = undefined;
    const host = hostname(&host_buf);
    // `-f NAME`: the person is known already (as util-linux's `-f`):
    // `init` asks it for root where MyOS runs from memory.
    if (args.len == 3 and u.eql(u.span(args[1]), "-f")) {
        const p = account(u.span(args[2])) orelse {
            u.print(2, "login: {s}: no such account\n", .{u.span(args[2])});
            return 1;
        };
        u.print(1, "{s} login: {s} (automatic login)\n", .{ host, p.name });
        return session(p);
    }
    var given: ?[]const u8 = if (args.len > 1) u.span(args[1]) else null;
    var tries: u32 = 0;
    while (tries < TRIES) : (tries += 1) {
        var name_buf: [64]u8 = undefined;
        const name = given orelse blk: {
            u.print(1, "{s} login: ", .{host});
            break :blk readLine(&name_buf) orelse return 1;
        };
        given = null;
        if (name.len == 0) {
            tries -%= 1; // an empty line asks again, as `login` does
            continue;
        }
        var name_copy: [64]u8 = undefined;
        const kept = name_copy[0..@min(name.len, name_copy.len)];
        @memcpy(kept, name[0..kept.len]);
        // User 0 with no password at all (never set, not locked): one is
        // chosen here, before the session.
        if (unsetRoot(kept)) |p| {
            if (choosePassword(p)) return session(p);
            continue;
        }
        var pass_buf: [pw.MAX_PASSWORD + 1]u8 = undefined;
        const password = readPassword("Password: ", &pass_buf) orelse return 1;
        const result = check(kept, password);
        std.crypto.secureZero(u8, &pass_buf);
        switch (result) {
            .ok => |p| return session(p),
            .expired => {
                u.print(1, "Your account has expired; please contact your system administrator.\n", .{});
                return 1;
            },
            .wrong => {
                u.sleepNs(FAIL_DELAY_NS);
                u.print(1, "\nLogin incorrect\n", .{});
            },
        }
    }
    u.print(1, "Maximum number of tries exceeded ({d})\n", .{TRIES});
    return 1;
}

/// The account `name`, as `/etc/passwd` has it.
fn account(name: []const u8) ?Person {
    const passwd = readFile("/etc/passwd", &passwd_buf) orelse return null;
    passwd_text = passwd;
    const e = (if (pw.isUserName(name)) pw.findPasswd(passwd, name) else null) orelse return null;
    return .{ .name = e.name, .uid = e.uid, .gid = e.gid, .home = e.home, .shell = if (e.shell.len == 0) "/bin/sh" else e.shell };
}

/// The account `name` if it is user 0's and has no password set at all
/// (`pwhash.noPassword`): a system installed without one, or started
/// from a disk whose image has none.
fn unsetRoot(name: []const u8) ?Person {
    const p = account(name) orelse return null;
    if (p.uid != 0) return null;
    const shadow = readFile("/etc/shadow", &shadow_buf) orelse "";
    if (!pw.noPassword(passwd_text, shadow, name)) return null;
    return p;
}

/// A password for `p` chosen and typed twice, with the terminal's echo
/// off, and written to `/etc/shadow` as Debian's `passwd` writes it
/// (yescrypt). Whether it was.
fn choosePassword(p: Person) bool {
    u.print(1, "{s} has no password yet: choose one now.\n", .{p.name});
    var first_buf: [pw.MAX_PASSWORD + 1]u8 = undefined;
    var second_buf: [pw.MAX_PASSWORD + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &first_buf);
    defer std.crypto.secureZero(u8, &second_buf);
    const first = readPassword("New password: ", &first_buf) orelse return false;
    const second = readPassword("Retype new password: ", &second_buf) orelse return false;
    if (first.len == 0) {
        u.print(1, "No password has been supplied.\n", .{});
        return false;
    }
    if (first.len > pw.MAX_PASSWORD) {
        u.print(1, "The password is longer than {d} bytes.\n", .{pw.MAX_PASSWORD});
        return false;
    }
    if (!pw.ctEql(first, second)) {
        u.print(1, "Sorry, passwords do not match.\n", .{});
        return false;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var salt: [16]u8 = undefined;
    u.random(&salt);
    var hash_buf: [pw.YESCRYPT_LEN]u8 = undefined;
    const hash = pw.makeYescrypt(a, first, &salt, &hash_buf) catch {
        u.print(2, "login: no memory to make the password's hash\n", .{});
        return false;
    };
    const old = accounts.read(a, null, "/etc") catch {
        u.print(2, "login: the account files cannot be read\n", .{});
        return false;
    };
    // Another login may have set one meanwhile: that one stands.
    if (!pw.noPassword(old.passwd, old.shadow, p.name)) {
        u.print(1, "{s} has a password now; log in with it.\n", .{p.name});
        return false;
    }
    const today = @as(u64, @intCast(@max(0, nowSeconds()))) / 86400;
    const new = pw.setPassword(a, old, p.name, hash, today) catch return false;
    if (!accounts.write("login", null, "/etc", new, old)) return false;
    u.print(1, "passwd: password updated successfully\n", .{});
    return true;
}

/// The person `p`'s session: made, run, ended. Its shell's status.
fn session(p: Person) u8 {
    var uid_buf: [16]u8 = undefined;
    const uid_text = std.fmt.bufPrint(&uid_buf, "{d}", .{p.uid}) catch unreachable;
    if (!writeSmall("/proc/self/loginuid", uid_text)) {
        u.print(2, "login: cannot mark the session (/proc/self/loginuid)\n", .{});
        return 1;
    }
    var sid_buf: [16]u8 = undefined;
    const sid_text = readFile("/proc/self/sessionid", &sid_buf) orelse "";
    const sid = std.fmt.parseInt(u32, sid_text, 10) catch {
        u.print(2, "login: no session ID\n", .{});
        return 1;
    };

    var runtime_buf: [32]u8 = undefined;
    const runtime = u.bufZ(&runtime_buf, "/run/user/{d}", .{p.uid}) catch unreachable;
    if (!makeRuntime(p, runtime)) return 1;

    // The groups, read before the child is made.
    var groups: [64]u32 = undefined;
    const group_text = readFile("/etc/group", &group_buf) orelse "";
    var ngroups = pw.memberOf(group_text, p.name, groups[1..]);
    groups[0] = p.gid;
    ngroups += 1;

    loadEnvironment(p, runtime, sid);

    // Ignored here while the shell runs: they are the person's to send
    // to their programs; and taking the terminal back after needs SIGTTOU
    // ignored.
    for ([_]usize{ SIGINT, SIGQUIT, SIGTSTP, SIGTTOU }) |sig| ignore(sig);

    const pid = u.sys0(.fork);
    if (u.isErr(pid)) {
        u.complain("login", "fork", pid);
        endSession(p.uid, sid, runtime);
        return 1;
    }
    if (pid == 0) runShell(p, groups[0..ngroups]);
    var raw: u32 = 0;
    while (true) {
        const rc = u.sys4(.wait4, pid, @intFromPtr(&raw), 0, 0);
        if (!u.isErr(rc) or u.errnoOf(rc) != 4) break;
    }
    // The terminal back to this process group.
    _ = u.sys3(.ioctl, 0, TIOCSPGRP, @intFromPtr(&@as(i32, @intCast(u.sys1(.getpgid, 0)))));
    endSession(p.uid, sid, runtime);
    return if (raw & 0x7F != 0) 128 + @as(u8, @intCast(raw & 0x7F)) else @intCast((raw >> 8) & 0xFF);
}

fn ignore(sig: usize) void {
    // `struct sigaction` as the kernel takes it: handler, flags, restorer,
    // mask. SIG_IGN is 1.
    const act = [4]usize{ 1, 0, 0, 0 };
    _ = u.sys4(.rt_sigaction, sig, @intFromPtr(&act), 0, 8);
}

fn restore(sig: usize) void {
    const act = [4]usize{ 0, 0, 0, 0 };
    _ = u.sys4(.rt_sigaction, sig, @intFromPtr(&act), 0, 8);
}

/// The child: the person's shell, as them.
fn runShell(p: Person, groups: []const u32) noreturn {
    // A process group of its own, in the terminal's foreground: taken
    // while SIGTTOU is still ignored, since the new group is not the
    // foreground one until then.
    _ = u.sys2(.setpgid, 0, 0);
    _ = u.sys3(.ioctl, 0, TIOCSPGRP, @intFromPtr(&@as(i32, @intCast(u.sys0(.getpid)))));
    for ([_]usize{ SIGINT, SIGQUIT, SIGTSTP, SIGTTOU }) |sig| restore(sig);
    if (u.isErr(u.sys2(.setgroups, groups.len, @intFromPtr(groups.ptr))) or
        u.isErr(u.sys3(.setresgid, p.gid, p.gid, p.gid)) or
        u.isErr(u.sys3(.setresuid, p.uid, p.uid, p.uid)))
    {
        u.print(2, "login: cannot become {s}\n", .{p.name});
        _ = u.sys1(.exit_group, 1);
    }
    var home_buf: [4097]u8 = undefined;
    const home = u.bufZ(&home_buf, "{s}", .{p.home}) catch "/";
    if (u.isErr(u.sys1(.chdir, @intFromPtr(home.ptr)))) {
        u.print(1, "No directory, logging in with HOME=/\n", .{});
        _ = u.sys1(.chdir, @intFromPtr("/"));
        _ = env.set("HOME", "/");
    }
    var shell_buf: [4097]u8 = undefined;
    const shell = u.bufZ(&shell_buf, "{s}", .{p.shell}) catch {
        _ = u.sys1(.exit_group, 1);
        unreachable;
    };
    // `-bash`: a login shell, by the name `login` gives it.
    var arg0_buf: [256]u8 = undefined;
    const base = p.shell[(std.mem.lastIndexOfScalar(u8, p.shell, '/') orelse return execFailed(shell)) + 1 ..];
    const arg0 = u.bufZ(&arg0_buf, "-{s}", .{base}) catch return execFailed(shell);
    const argv = [_:null]?[*:0]const u8{arg0.ptr};
    const rc = u.sys3(.execve, @intFromPtr(shell.ptr), @intFromPtr(&argv), @intFromPtr(&env.list));
    u.complain("login", p.shell, rc);
    _ = u.sys1(.exit_group, 127);
    unreachable;
}

fn execFailed(shell: [:0]const u8) noreturn {
    u.print(2, "login: {s}: not a path\n", .{shell});
    _ = u.sys1(.exit_group, 127);
    unreachable;
}

/// The person's environment, in `env`: `/etc/environment`, then what a
/// login sets.
fn loadEnvironment(p: Person, runtime: []const u8, sid: u32) void {
    env = .{};
    if (readFile(ENVIRONMENT, &env_buf)) |text| {
        var lines: env_file.Lines = .{ .text = text };
        while (lines.next()) |l| switch (l.line) {
            .nothing => {},
            .wrong => |w| u.print(2, "login: {s}: line {d}: {s}; passed over\n", .{ ENVIRONMENT, l.number, w.text() }),
            .set => |s| if (!env.set(s.name, s.value)) {
                u.print(2, "login: {s}: line {d}: no room for {s}; passed over\n", .{ ENVIRONMENT, l.number, s.name });
            },
        };
    }
    const term = term_now orelse "vt100";
    var sid_buf: [16]u8 = undefined;
    _ = env.set("HOME", p.home);
    _ = env.set("SHELL", p.shell);
    _ = env.set("USER", p.name);
    _ = env.set("LOGNAME", p.name);
    _ = env.set("PATH", if (p.uid == 0) ROOT_PATH else PERSON_PATH);
    _ = env.set("TERM", term);
    _ = env.set("XDG_RUNTIME_DIR", runtime);
    _ = env.set("XDG_SESSION_ID", std.fmt.bufPrint(&sid_buf, "{d}", .{sid}) catch unreachable);
    _ = env.set("XDG_SESSION_TYPE", "tty");
    _ = env.set("XDG_SESSION_CLASS", "user");
}

fn writeSmall(path: [*:0]const u8, text: []const u8) bool {
    const fd = u.open(path, u.O.WRONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) return false;
    defer u.close(fd);
    return u.writeAll(fd, text);
}

fn lock() usize {
    const fd = u.open(LOCK, u.O.RDWR | u.O.CREAT | u.O.CLOEXEC, 0o600);
    if (!u.isErr(fd)) _ = u.sys2(.flock, fd, LOCK_EX);
    return fd;
}

fn unlock(fd: usize) void {
    if (u.isErr(fd)) return;
    _ = u.sys2(.flock, fd, LOCK_UN);
    u.close(fd);
}

/// Whether `path` is a mount point, as `/proc/self/mounts` says.
fn mounted(path: []const u8) bool {
    var buf: [16384]u8 = undefined;
    const text = readFile("/proc/self/mounts", &buf) orelse return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ' ');
        _ = f.next();
        if (std.mem.eql(u8, f.next() orelse continue, path)) return true;
    }
    return false;
}

/// The runtime directory of `p` at `path`, made unless it is there.
fn makeRuntime(p: Person, path: [:0]const u8) bool {
    const l = lock();
    defer unlock(l);
    if (mounted(path)) return true;
    _ = u.sys2(.mkdir, @intFromPtr("/run"), 0o755);
    _ = u.sys2(.mkdir, @intFromPtr("/run/user"), 0o755);
    const made = u.sys2(.mkdir, @intFromPtr(path.ptr), 0o700);
    if (u.isErr(made) and u.errnoOf(made) != 17) {
        u.complain("login", path, made);
        return false;
    }
    var opts_buf: [96]u8 = undefined;
    const opts = u.bufZ(&opts_buf, "mode=0700,uid={d},gid={d},size=10%", .{ p.uid, p.gid }) catch unreachable;
    const rc = std.os.linux.syscall5(.mount, @intFromPtr("tmpfs"), @intFromPtr(path.ptr), @intFromPtr("tmpfs"), MS_NOSUID | MS_NODEV, @intFromPtr(opts.ptr));
    if (u.isErr(rc)) {
        u.complain("login", path, rc);
        _ = u.sys1(.rmdir, @intFromPtr(path.ptr));
        return false;
    }
    return true;
}

/// Every process of session `sid` ended, and the runtime directory of
/// `uid` at `path` taken away if none of theirs is left.
fn endSession(uid: u32, sid: u32, path: [:0]const u8) void {
    // The kernel ends them in one step (`myos_end_session`), a process
    // forking meanwhile with no child left behind; asked again until none
    // has not ended. Never given up on: the directory is not taken away
    // from under a process of the session, nor shared with the next one.
    var rounds: u64 = 0;
    while (true) : (rounds += 1) {
        const left = myosEndSession(sid);
        if (u.isErr(left)) {
            u.complain("login", "myos_end_session", left);
            return;
        }
        if (left == 0) break;
        if (rounds != 0 and rounds % 1000 == 0) u.print(2, "login: {d} processes of session {d} have not ended yet; waiting for them\n", .{ left, sid });
        u.sleepNs(10 * std.time.ns_per_ms);
    }
    // This process is the person's no more.
    _ = writeSmall("/proc/self/loginuid", "4294967295");
    const l = lock();
    defer unlock(l);
    if (anyOf(uid)) return;
    if (mounted(path)) {
        const rc = u.sys2(.umount2, @intFromPtr(path.ptr), 0);
        if (u.isErr(rc)) {
            u.complain("login", path, rc);
            return;
        }
    }
    _ = u.sys1(.rmdir, @intFromPtr(path.ptr));
}

const Proc = struct { pid: u32, uid: u32, sid: u32 };

/// Every process but this one, as `/proc` shows it, that has not
/// ended: its login user and session, to `each`.
fn eachProcess(ctx: anytype, comptime each: fn (@TypeOf(ctx), Proc) void) void {
    const me: u32 = @intCast(u.sys0(.getpid));
    const dir = u.open("/proc", u.O.RDONLY | u.O.DIRECTORY | u.O.CLOEXEC, 0);
    if (u.isErr(dir)) return;
    defer u.close(dir);
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = u.sys3(.getdents64, dir, @intFromPtr(&buf), buf.len);
        if (u.isErr(n) or n == 0) return;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            const pid = std.fmt.parseInt(u32, name, 10) catch continue;
            if (pid == me) continue;
            if (ended(pid)) continue;
            const uid = readNumber(pid, "loginuid") orelse continue;
            const sid = readNumber(pid, "sessionid") orelse continue;
            each(ctx, .{ .pid = pid, .uid = uid, .sid = sid });
        }
    }
}

fn readNumber(pid: u32, file: []const u8) ?u32 {
    var path_buf: [48]u8 = undefined;
    const path = u.bufZ(&path_buf, "/proc/{d}/{s}", .{ pid, file }) catch return null;
    var buf: [16]u8 = undefined;
    const text = readFile(path.ptr, &buf) orelse return null;
    return std.fmt.parseInt(u32, std.mem.trimEnd(u8, text, "\n"), 10) catch null;
}

/// Whether `pid` has ended and is waiting for its parent (a zombie), or
/// is gone.
fn ended(pid: u32) bool {
    var path_buf: [48]u8 = undefined;
    const path = u.bufZ(&path_buf, "/proc/{d}/stat", .{pid}) catch return true;
    var buf: [512]u8 = undefined;
    const text = readFile(path.ptr, &buf) orelse return true;
    const close_paren = std.mem.lastIndexOfScalar(u8, text, ')') orelse return true;
    return close_paren + 2 >= text.len or text[close_paren + 2] == 'Z' or text[close_paren + 2] == 'X';
}

/// Whether a process of user `uid`'s sessions is left.
fn anyOf(uid: u32) bool {
    var found = false;
    eachProcess(AnyCtx{ .uid = uid, .found = &found }, AnyCtx.each);
    return found;
}

const AnyCtx = struct {
    uid: u32,
    found: *bool,
    fn each(c: AnyCtx, p: Proc) void {
        if (p.uid == c.uid) c.found.* = true;
    }
};

/// `myos_end_session(session)`, MyOS's own call, which the standard
/// library's list of Linux's numbers does not have; its raw result.
fn myosEndSession(sid: u32) usize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> usize),
        : [number] "{rax}" (@as(usize, MYOS_END_SESSION)),
          [arg1] "{rdi}" (@as(usize, sid)),
        : .{ .rcx = true, .r11 = true, .memory = true });
}
