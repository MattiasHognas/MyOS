//! `desktop`: a desktop set up, started and taken away again, under
//! Debian (`userland install debian`). The one there is niri, with its
//! bar (waybar), its launcher (fuzzel) and a terminal (foot).
//!
//!   desktop install niri [--from URL [--sha256 HEX]] [--archive URL]
//!   desktop start niri
//!   desktop remove niri [--yes]
//!   desktop boot
//!   desktop list
//!
//! A program of the image's own, at `/usr/lib/myos/desktop` with
//! `/usr/bin/desktop` naming it, as `userland` is: no package of Debian's
//! has the name, so it is found under Debian's tree too.
//!
//! **install**, as user 0. What it brings is the list built into the
//! program (`app/desktops/niri.list`, read by `app/desktop.zig`):
//!
//! 1. niri's binary, fetched over https from MyOS's own release of it (or
//!    from `--from URL`) by MyOS's own fetcher (`app/http_get.zig`, the CA
//!    bundle as `firmware` takes it), into `/usr/local/bin/.niri.part`,
//!    its SHA-256 taken as it comes; renamed to `/usr/local/bin/niri`
//!    only with the size and SHA-256 of the list (with `--sha256 HEX`,
//!    that SHA-256 instead, for a binary built here). One there already
//!    with the right SHA-256 is kept; one there that this program did
//!    not put there and that is another is not replaced (refused, saying
//!    how to go on). First, so that a fetch that fails stops it before
//!    anything is installed; Ctrl-C ends the fetch, and is not taken
//!    from there on. Before it is put in place, niri's default
//!    configuration is looked for in it: the list has its size and
//!    SHA-256, and the list's own binary carries it. A binary given with
//!    `--sha256` may be another version: its configuration is then found
//!    by how it begins and where its braces close, and where there is
//!    none the install goes on without one.
//! 2. What was installed before, `dpkg-query`'s list, kept in
//!    `/var/lib/myos/desktop/niri/before` (a second run after one that
//!    stopped keeps the first's).
//! 3. trixie-backports in apt's sources at the snapshot of the list
//!    (`/etc/apt/sources.list.d/myos-desktop-niri.list`, with
//!    `check-valid-until=no`; `--archive URL` names another copy of
//!    Debian's archive, also in a run after one that stopped), then
//!    `apt-get update`, then `apt-get install --no-install-recommends`
//!    of the list's packages, Mesa's from trixie-backports. apt runs
//!    without questions, and while it runs no script of a package
//!    starts a service (`guardServices`); what it says goes to
//!    `/var/log/myos-desktop.log`, and a line for each package fetched,
//!    unpacked and set up to the terminal.
//! 4. Which packages it brought: those installed now that were not
//!    before, kept in `/var/lib/myos/desktop/niri/packages`.
//! 5. niri's default configuration with foot in place of alacritty as
//!    the terminal `Super+T` opens, written to `/etc/niri/config.kdl`:
//!    niri reads it where a person has no `~/.config/niri/config.kdl` of
//!    their own, and then writes none into their home. One there that
//!    this program did not write is kept.
//! 6. The mark `/var/lib/myos/desktop/boot`, which has `init` run
//!    `desktop boot` at every boot, and `installed` beside what it kept.
//!
//! The binary, the source and the configuration each have a mark beside
//! what was kept (`binary`, `source`, `config`), written before the
//! file: only what has its mark is this program's to replace and to
//! remove.
//!
//! All of it is in Debian's tree: the mark too, so with Debian removed
//! (`userland remove debian`) nothing of it is left, and MyOS's own
//! boot, which never sees the tree, starts nothing of it.
//!
//! **boot**, as user 0: what a desktop needs before anyone logs in, run
//! by `init` before the first login while the mark is there (by hand
//! too): `systemd-udevd --daemon` (unless it runs), udev's two triggers
//! (subsystems, then devices) and `udevadm settle`; then seatd in the
//! background, `SEATD_VTBOUND=0 seatd -g video` (MyOS has no virtual
//! terminals; the seat is for group `video`), its log in
//! `/var/log/seatd.log` (unless it runs; one that does not answer in 5 s
//! is stopped again). Without the mark it does nothing; a program that
//! is not there is said and left out.
//!
//! **start**, as the person, after `login`: niri, in the foreground,
//! under its own session bus (`dbus-run-session`), with
//! `LIBSEAT_BACKEND=seatd` and `LANG=C.UTF-8` where `LANG` is not set,
//! in a process group of its own: a signal to this program (Ctrl-C, or
//! SIGTERM or SIGHUP) is passed on to that group, and niri waited for.
//! What it says goes to `$XDG_STATE_HOME/niri.log`
//! (`~/.local/state/niri.log`); when it ends with an error, the last
//! lines of that are shown. Refused, saying what to do, where niri is
//! not installed, where udev or seatd does not run (their sockets do not
//! answer), or where the person is not in the groups `video` and
//! `render`.
//!
//! **remove**, as user 0, asked first (`--yes`: no question, for a
//! script): the mark first (the next boot starts neither udev nor
//! seatd), seatd and udevd stopped, then the packages the install
//! brought (where it stopped before it kept their names: those
//! installed now that were not before it). Of those, the ones the list
//! names are marked as installed only for others (`apt-mark auto`; what
//! apt brought for them is so already, and nothing else is marked: a
//! package a person installed by name since is theirs). Then what apt's
//! `autoremove` would take of them is purged by name, and what apt keeps
//! all the same; each purge simulated first, and done only where it
//! takes away none but them (`removePackages`). So a package installed
//! since that needs one of them stays, with all it needs, and one that
//! nothing needed before the install is left as it was. Then the
//! binary, the configuration and the backports source, each where its
//! mark says it is this program's, and what it kept in
//! `/var/lib/myos/desktop/niri`, last. A person's own `~/.config/niri`
//! stays. Where a package of the install's that nothing needs stays
//! (apt would not purge it), that is said, what was kept stays, and the
//! status is 1. Cut off or stopped, the same command goes on.
//!
//! **list**: each desktop the program knows, and whether it is installed.
//!
//! Exit status: 0 when it was done, 1 when it failed (said why), 2 for
//! wrong arguments; `start` ends with niri's own status (128 and the
//! signal's number where one was passed on).

const std = @import("std");
const linux = std.os.linux;
const u = @import("util");
const http = @import("http_get");
const fw = @import("firmware");
const deb = @import("deb");
const dk = @import("desktop");

const NAME = "desktop";
const USAGE =
    "usage: desktop install niri [--from URL [--sha256 HEX]] [--archive URL]\n" ++
    "       desktop start niri\n" ++
    "       desktop remove niri [--yes]\n" ++
    "       desktop boot\n" ++
    "       desktop list\n";
const HELP =
    "desktop: a desktop set up, started and taken away again, under Debian.\n" ++
    "  install niri   (user 0) niri, waybar, fuzzel, foot and what they need, from\n" ++
    "                 Debian's archive and MyOS's release of niri; udev and seatd\n" ++
    "                 start at every boot from then on\n" ++
    "  start niri     (the person, after login) niri, with its session bus\n" ++
    "  remove niri    (user 0) all of it taken away again, asked first (--yes: not)\n" ++
    "  boot           (user 0) udev and seatd, as every boot starts them\n" ++
    "  list           what is installed\n";

const LIST = @embedFile("niri_list");

/// The most packages named in one run of apt.
const MAX_NAMES = 512;

/// Where it keeps what it did, and the mark `init` looks for.
const STATE = "/var/lib/myos/desktop";
const MARK = STATE ++ "/boot";
const KEPT = STATE ++ "/niri";
const BEFORE = KEPT ++ "/before";
const PACKAGES = KEPT ++ "/packages";
/// Marks, each written before the file it is about: the binary, the
/// source and the configuration are this program's, and removed by it.
const BINARY_ADDED = KEPT ++ "/binary";
const SOURCE_ADDED = KEPT ++ "/source";
const CONFIG_ADDED = KEPT ++ "/config";
const INSTALLED = KEPT ++ "/installed";
const BIN_DIR = "/usr/local/bin";
const BINARY = BIN_DIR ++ "/niri";
const PART = ".niri.part";
const SOURCE = "/etc/apt/sources.list.d/myos-desktop-niri.list";
const CONFIG_DIR = "/etc/niri";
const CONFIG = CONFIG_DIR ++ "/config.kdl";
const LOG = "/var/log/myos-desktop.log";
const SEATD_LOG = "/var/log/seatd.log";
const SEATD_SOCKET = "/run/seatd.sock";
const UDEV_CONTROL = "/run/udev/control";

const APT_GET = "/usr/bin/apt-get";
const APT_MARK = "/usr/bin/apt-mark";
const APT_CACHE = "/usr/bin/apt-cache";
const DPKG_QUERY = "/usr/bin/dpkg-query";
const UDEVD = "/usr/lib/systemd/systemd-udevd";
const UDEVADM = "/usr/bin/udevadm";
const SEATD = "/usr/sbin/seatd";
const DBUS_RUN_SESSION = "/usr/bin/dbus-run-session";
/// What keeps a package's scripts from starting a service while apt
/// runs (`guardServices`).
const POLICY = "/usr/sbin/policy-rc.d";
const POLICY_KEPT = POLICY ++ ".myos-desktop";
const DAEMON = "/usr/sbin/start-stop-daemon";
const DAEMON_REAL = DAEMON ++ ".REAL";

const ENV = [_:null]?[*:0]const u8{
    "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    "DEBIAN_FRONTEND=noninteractive",
    "DEBCONF_NONINTERACTIVE_SEEN=true",
    "LC_ALL=C",
    "HOME=/root",
};
const SEATD_ENV = [_:null]?[*:0]const u8{
    "PATH=/usr/sbin:/usr/bin:/sbin:/bin",
    "SEATD_VTBOUND=0",
};

// Not on the stack: the client's buffers are 100 KiB.
var client: http.Client = .{};
var list: dk.List = .{};
var status_before: [1 << 20]u8 = undefined;
var status_after: [1 << 20]u8 = undefined;
var names_buf: [64 * 1024]u8 = undefined;
var some_buf: [64 * 1024]u8 = undefined;
var rest_buf: [64 * 1024]u8 = undefined;
var needed_buf: [64 * 1024]u8 = undefined;
var auto_buf: [256 * 1024]u8 = undefined;
var words_buf: [64 * 1024]u8 = undefined;
var words_args: [16 + MAX_NAMES:null]?[*:0]const u8 = undefined;
var config_buf: [128 * 1024]u8 = undefined;
var args_buf: [dk.MAX_PACKAGES + 16]?[*:0]const u8 = undefined;
var arg_text: [dk.MAX_PACKAGES][160]u8 = undefined;
var env_buf: [512:null]?[*:0]const u8 = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    const environ = init.environ.block.slice;
    for (environ) |entry| {
        const e = u.span(entry orelse continue);
        if (std.mem.startsWith(u8, e, "SSL_CERT_FILE=") and e.len > "SSL_CERT_FILE=".len) client.ca_file = entry.? + "SSL_CERT_FILE=".len;
    }
    dk.parse(LIST, &list) catch |e| {
        u.print(2, NAME ++ ": the built-in list, line {d}: {s}\n", .{ list.bad_line, @errorName(e) });
        return 1;
    };
    if (argv.len < 2) return help();
    const cmd = u.span(argv[1]);
    if (u.eql(cmd, "--help") or u.eql(cmd, "-h") or u.eql(cmd, "help")) return help();
    if (u.eql(cmd, "boot")) return if (argv.len == 2) boot() else usage();
    if (u.eql(cmd, "list")) return if (argv.len == 2) showList() else usage();
    if (!u.eql(cmd, "install") and !u.eql(cmd, "start") and !u.eql(cmd, "remove")) return usage();
    if (argv.len < 3) return usage();
    const which = u.span(argv[2]);
    if (!u.eql(which, list.name)) {
        u.print(2, NAME ++ ": '{s}' is not a desktop known here (there is {s})\n", .{ which, list.name });
        return 2;
    }
    var from: ?[]const u8 = null;
    var sha: ?[32]u8 = null;
    var archive: []const u8 = list.backports;
    var yes = false;
    var i: usize = 3;
    while (i < argv.len) : (i += 1) {
        const a = u.span(argv[i]);
        if (u.eql(cmd, "remove") and u.eql(a, "--yes")) {
            yes = true;
            continue;
        }
        if (!u.eql(cmd, "install") or i + 1 == argv.len) return usage();
        const v = u.span(argv[i + 1]);
        i += 1;
        if (u.eql(a, "--from")) {
            if (!dk.isUrl(v)) {
                u.print(2, NAME ++ ": --from {s}: not an http:// or https:// address\n", .{v});
                return 2;
            }
            from = v;
        } else if (u.eql(a, "--sha256")) {
            sha = dk.parseSha256(v) orelse {
                u.print(2, NAME ++ ": --sha256 {s}: not a SHA-256 (64 hexadecimal digits)\n", .{v});
                return 2;
            };
        } else if (u.eql(a, "--archive")) {
            if (!dk.isUrl(v)) {
                u.print(2, NAME ++ ": --archive {s}: not an http:// or https:// address\n", .{v});
                return 2;
            }
            archive = v;
        } else return usage();
    }
    if (sha != null and from == null) {
        u.print(2, NAME ++ ": --sha256 goes with --from: the release's binary is checked against the list's SHA-256\n", .{});
        return 2;
    }
    if (u.eql(cmd, "start")) return start(environ);
    if (u.eql(cmd, "remove")) return remove(yes);
    return install(from, sha, archive);
}

fn usage() u8 {
    u.print(2, USAGE, .{});
    return 2;
}

fn help() u8 {
    u.print(1, HELP ++ USAGE, .{});
    return 0;
}

// Small things.

fn exists(path: [*:0]const u8) bool {
    var st: u.Stat = .{};
    return !u.isErr(u.sys4(.newfstatat, u.AT_FDCWD, @intFromPtr(path), @intFromPtr(&st), u.AT_SYMLINK_NOFOLLOW));
}

/// Needs user 0 and Debian (its apt), else said.
fn asRootUnderDebian(what: []const u8) bool {
    if (linux.geteuid() != 0) {
        u.print(2, NAME ++ ": {s} needs user 0 (root)\n", .{what});
        return false;
    }
    if (!exists(APT_GET) or !exists(DPKG_QUERY)) {
        u.print(2, NAME ++ ": {s} needs Debian, which is not the userland here: `userland install debian` at MyOS's prompt brings it\n", .{what});
        return false;
    }
    return true;
}

/// Every directory of the absolute `path`, made where it is not there.
fn madePath(path: []const u8) bool {
    var buf: [256]u8 = undefined;
    var at: usize = 1;
    while (at <= path.len) {
        const end = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;
        const part = u.bufZ(&buf, "{s}", .{path[0..end]}) catch {
            u.print(2, NAME ++ ": {s}: too long a path ({d} bytes at most)\n", .{ path, buf.len - 1 });
            return false;
        };
        const rc = linux.mkdir(part, 0o755);
        if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) {
            u.complain(NAME, path[0..end], rc);
            return false;
        }
        at = end + 1;
    }
    return true;
}

/// `content` as the file `path` (mode `mode`), written under another
/// name, synced and renamed into its place.
fn writeFile(path: [*:0]const u8, content: []const u8, mode: linux.mode_t) bool {
    var tmp_buf: [256]u8 = undefined;
    const tmp = u.bufZ(&tmp_buf, "{s}.new", .{u.span(path)}) catch return false;
    const rc = linux.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, mode);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain(NAME, u.span(tmp), rc);
        return false;
    }
    const fd: i32 = @intCast(rc);
    _ = linux.fchmod(fd, mode);
    const written = u.writeAll(rc, content);
    const synced = linux.errno(linux.fsync(fd)) == .SUCCESS;
    _ = linux.close(fd);
    if (!written or !synced) {
        u.print(2, NAME ++ ": {s}: could not be written\n", .{u.span(tmp)});
        _ = linux.unlink(tmp);
        return false;
    }
    const renamed = linux.rename(tmp, path);
    if (linux.errno(renamed) != .SUCCESS) {
        u.complain(NAME, u.span(path), renamed);
        _ = linux.unlink(tmp);
        return false;
    }
    return true;
}

/// The file `path` into `buf`; null where it is not there or larger.
fn readFile(path: [*:0]const u8, buf: []u8) ?[]u8 {
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) return null;
    defer u.close(fd);
    var have: usize = 0;
    while (have < buf.len) {
        const n = u.read(fd, buf[have..]);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            return null;
        }
        if (n == 0) return buf[0..have];
        have += n;
    }
    return null;
}

/// `path` removed where it is there; false, said, where that fails.
fn removed(path: [*:0]const u8) bool {
    const rc = linux.unlink(path);
    if (linux.errno(rc) == .SUCCESS or linux.errno(rc) == .NOENT) return true;
    u.complain(NAME, u.span(path), rc);
    return false;
}

/// The keyboard's signals, and with them those that `start` passes on
/// to niri.
const KEYBOARD = [_]linux.SIG{ .INT, .QUIT };
const PASSED = [_]linux.SIG{ .INT, .QUIT, .TERM, .HUP };

fn onSignals(signals: []const linux.SIG, handler: ?linux.Sigaction.handler_fn) void {
    const act = linux.Sigaction{ .handler = .{ .handler = handler }, .mask = std.mem.zeroes(linux.sigset_t), .flags = 0 };
    for (signals) |sig| _ = linux.sigaction(sig, &act, null);
}

fn ignoreSignals(handler: ?linux.Sigaction.handler_fn) void {
    onSignals(&KEYBOARD, handler);
}

// Running programs.

/// How a program run ended: its exit status, 128 and the signal's
/// number where one ended it; null where it could not be started.
fn waitFor(pid: i32) ?u8 {
    var raw: i32 = 0;
    while (true) {
        const rc = linux.wait4(pid, &raw, 0, null);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return null;
        break;
    }
    const status: u32 = @bitCast(raw);
    if (status & 0x7f != 0) return @intCast(128 + (status & 0x7f));
    return @intCast((status >> 8) & 0xff);
}

/// What the child does before `execve`: signals as they were, and
/// standard input from `/dev/null`.
fn childSetup() void {
    onSignals(&PASSED, linux.SIG.DFL);
    const empty = linux.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(empty) == .SUCCESS and empty != 0) {
        _ = linux.dup2(@intCast(empty), 0);
        _ = linux.close(@intCast(empty));
    }
}

/// `argv` run with `env`, its output on this program's terminal; how it
/// ended.
fn runHere(argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8) ?u8 {
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        u.complain(NAME ++ ": fork", u.span(argv[0].?), forked);
        return null;
    }
    if (forked == 0) {
        childSetup();
        const rc = linux.execve(argv[0].?, argv, env);
        u.complain(NAME, u.span(argv[0].?), rc);
        linux.exit(127);
    }
    return waitFor(@intCast(forked));
}

/// What a run of apt says: into the log whole, a line for each package
/// fetched, unpacked, set up or removed on the terminal, apt's errors
/// and warnings too; the last of it kept to show when it fails.
var output: struct {
    log: i32 = -1,
    line: [512]u8 = undefined,
    line_len: usize = 0,
    tail: [4096]u8 = undefined,
    tail_len: usize = 0,
    /// Into a buffer (`capture`) instead: the whole of it.
    into: ?[]u8 = null,
    into_len: usize = 0,
    overflow: bool = false,
} = .{};

fn openLog() void {
    if (output.log >= 0) return;
    _ = madePath("/var/log");
    const rc = linux.open(LOG, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) == .SUCCESS) output.log = @intCast(rc);
}

/// A line of this program's own, on the terminal and in the log.
fn step(comptime fmt: []const u8, args: anytype) void {
    u.print(1, NAME ++ ": " ++ fmt ++ "\n", args);
    if (output.log >= 0) u.print(@intCast(output.log), NAME ++ ": " ++ fmt ++ "\n", args);
}

fn take(bytes: []const u8) void {
    if (output.into) |buf| {
        const n = @min(bytes.len, buf.len - output.into_len);
        @memcpy(buf[output.into_len..][0..n], bytes[0..n]);
        output.into_len += n;
        if (n < bytes.len) output.overflow = true;
        return;
    }
    if (output.log >= 0) {
        _ = u.writeAll(@intCast(output.log), bytes);
    } else _ = u.writeAll(1, bytes);
    if (bytes.len >= output.tail.len) {
        @memcpy(&output.tail, bytes[bytes.len - output.tail.len ..]);
        output.tail_len = output.tail.len;
    } else {
        const keep = @min(output.tail_len, output.tail.len - bytes.len);
        std.mem.copyForwards(u8, output.tail[0..keep], output.tail[output.tail_len - keep .. output.tail_len]);
        @memcpy(output.tail[keep..][0..bytes.len], bytes);
        output.tail_len = keep + bytes.len;
    }
    for (bytes) |c| {
        if (c == '\n') {
            takeLine(output.line[0..output.line_len]);
            output.line_len = 0;
        } else if (output.line_len < output.line.len) {
            output.line[output.line_len] = c;
            output.line_len += 1;
        }
    }
}

fn takeLine(line: []const u8) void {
    if (output.log < 0) return; // on the terminal already
    const shown = dk.aptLine(line) orelse return;
    switch (shown.kind) {
        .fetching => u.print(1, NAME ++ ": fetched {s}\n", .{shown.what}),
        .unpacking => u.print(1, NAME ++ ": unpacking {s}\n", .{shown.what}),
        .setting_up => u.print(1, NAME ++ ": setting up {s}\n", .{shown.what}),
        .removing => u.print(1, NAME ++ ": removing {s}\n", .{shown.what}),
        .need => u.print(1, NAME ++ ": apt: {s}\n", .{shown.what}),
        .err => u.print(2, NAME ++ ": apt: error: {s}\n", .{shown.what}),
        .warning => u.print(2, NAME ++ ": apt: warning: {s}\n", .{shown.what}),
    }
}

/// `argv` run with apt's environment, what it says read here (`take`);
/// whether it ended well. A failure says so, with the last lines.
fn run(argv: [*:null]const ?[*:0]const u8) bool {
    const name = u.span(argv[0].?);
    var pipe: [2]i32 = .{ -1, -1 };
    const piped = linux.pipe2(&pipe, .{ .CLOEXEC = true });
    if (linux.errno(piped) != .SUCCESS) {
        u.complain(NAME ++ ": pipe", name, piped);
        return false;
    }
    output.tail_len = 0;
    output.line_len = 0;
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        u.complain(NAME ++ ": fork", name, forked);
        _ = linux.close(pipe[0]);
        _ = linux.close(pipe[1]);
        return false;
    }
    if (forked == 0) {
        childSetup();
        _ = linux.dup2(pipe[1], 1);
        _ = linux.dup2(pipe[1], 2);
        const rc = linux.execve(argv[0].?, argv, &ENV);
        u.complain(NAME, name, rc);
        linux.exit(127);
    }
    _ = linux.close(pipe[1]);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(pipe[0], &buf, buf.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        take(buf[0..n]);
    }
    _ = linux.close(pipe[0]);
    if (output.line_len != 0 and output.into == null) {
        takeLine(output.line[0..output.line_len]);
        output.line_len = 0;
    }
    const code = waitFor(@intCast(forked)) orelse return false;
    if (code == 0) return true;
    if (output.into != null) return false;
    u.print(2, NAME ++ ": {s} ended with status {d}", .{ name, code });
    const text = deb.lastLines(output.tail[0..output.tail_len], 12, output.tail_len == output.tail.len);
    if (output.log >= 0 and text.len != 0) {
        u.print(2, "; what it said is in " ++ LOG ++ ", its last lines:\n", .{});
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| u.print(2, "  {s}\n", .{line});
    } else u.print(2, "\n", .{});
    return false;
}

/// What `argv` writes to its output, into `buf`; null where it failed.
fn capture(argv: [*:null]const ?[*:0]const u8, buf: []u8) ?[]u8 {
    output.into = buf;
    output.into_len = 0;
    output.overflow = false;
    defer output.into = null;
    if (!run(argv)) {
        u.print(2, NAME ++ ": {s} failed\n", .{u.span(argv[0].?)});
        return null;
    }
    if (output.overflow) {
        u.print(2, NAME ++ ": {s} said more than {d} bytes\n", .{ u.span(argv[0].?), buf.len });
        return null;
    }
    return buf[0..output.into_len];
}

const DPKG_LIST = [_:null]?[*:0]const u8{ DPKG_QUERY, "-W", "-f", "${Status} ${Package}\\n" };

// install

fn install(from: ?[]const u8, sha: ?[32]u8, archive: []const u8) u8 {
    if (!asRootUnderDebian("installing a desktop")) return 1;
    if (exists(INSTALLED)) {
        u.print(1, NAME ++ ": niri is installed already (`desktop remove niri` takes it away)\n", .{});
        return 0;
    }
    if (!madePath(KEPT)) return 1;
    openLog();
    step("niri {s}, and what it needs from Debian's archive", .{list.version});

    // 1. The binary, and the configuration it carries. Ctrl-C ends the
    // fetch; from the binary's being put in place on, the keyboard's
    // signals are not taken: what follows changes the system.
    if (!fetchBinary(from orelse list.url, sha orelse list.sha256, if (sha == null) list.size else null, sha != null)) {
        forgetNothing();
        return 1;
    }
    ignoreSignals(linux.SIG.IGN);

    // 2. What was there before.
    const before = blk: {
        if (readFile(BEFORE, &status_before)) |text| break :blk text;
        const text = capture(&DPKG_LIST, &status_before) orelse return 1;
        if (!writeFile(BEFORE, text, 0o644)) return 1;
        break :blk text;
    };

    // 3. The packages. The source is written again where it is this
    // program's: a run after one that stopped may name another archive.
    if (exists(SOURCE_ADDED) or !exists(SOURCE)) {
        var line_buf: [1200]u8 = undefined;
        const line = dk.backportsLine(&line_buf, archive) catch return 1;
        if (!writeFile(SOURCE_ADDED, "", 0o644) or !writeFile(SOURCE, line, 0o644)) return 1;
        step("trixie-backports added to apt's sources ({s})", .{SOURCE});
    } else step("{s} is there and not written by desktop: kept as it is", .{SOURCE});
    if (!guardServices()) return 1;
    defer unguardServices();
    step("apt-get update", .{});
    const update = [_:null]?[*:0]const u8{ APT_GET, "-q", "-o", "APT::Color=0", "update" };
    if (!run(&update)) return failed();
    var n: usize = 0;
    for (&[_][]const u8{ APT_GET, "-y", "-q", "-o", "Dpkg::Use-Pty=0", "-o", "APT::Color=0", "install", "--no-install-recommends" }) |a| {
        args_buf[n] = @ptrCast(a.ptr);
        n += 1;
    }
    for (list.packageList(), 0..) |p, k| {
        const text = u.bufZ(&arg_text[k], "{s}{s}", .{ p.name, if (p.backports) "/" ++ dk.BACKPORTS_SUITE else "" }) catch return 1;
        args_buf[n] = text.ptr;
        n += 1;
    }
    args_buf[n] = null;
    step("apt-get install: {d} packages and what they need", .{list.n_packages});
    if (!run(@ptrCast(&args_buf))) return failed();

    // 4. What it brought.
    const after = capture(&DPKG_LIST, &status_after) orelse return 1;
    var w: std.Io.Writer = .fixed(&names_buf);
    const brought = dk.newPackages(before, after, &w) catch {
        u.print(2, NAME ++ ": too many packages to keep their names\n", .{});
        return 1;
    };
    if (!writeFile(PACKAGES, w.buffered(), 0o644)) return 1;
    step("{d} packages installed (their names in {s})", .{ brought, PACKAGES });

    // 5. The configuration.
    if (!writeConfig()) return 1;

    // 6. The mark.
    if (!writeFile(MARK, "niri\n", 0o644) or !writeFile(INSTALLED, list.version, 0o644)) return 1;
    linux.sync();
    step("niri is installed. udev and seatd start at every boot from now on (now: `desktop boot`).", .{});
    u.print(1, NAME ++ ": each person who uses it needs the groups video and render (as root: `usermod -aG video,render NAME`); after `login` they type `desktop start niri`.\n", .{});
    return 0;
}

/// Where nothing was kept yet, the directories for it are taken away
/// again (they go only while empty): niri is then not installed, and
/// not partly.
fn forgetNothing() void {
    _ = linux.rmdir(KEPT);
    _ = linux.rmdir(STATE);
}

fn failed() u8 {
    u.print(2, NAME ++ ": stopped there; `desktop install niri` again goes on from there, `desktop remove niri` takes away what was done\n", .{});
    return 1;
}

/// While apt runs: a `policy-rc.d` that refuses every service (status
/// 101, to `invoke-rc.d`), and a `start-stop-daemon` that does nothing,
/// the real one set aside, as `userland` has them while it configures
/// Debian's packages. So no script of a package starts a daemon: none
/// that would keep apt's output open, and neither udev nor seatd before
/// `desktop boot`. A `policy-rc.d` that was there is set aside and put
/// back.
fn guardServices() bool {
    if (exists(POLICY) and !exists(POLICY_KEPT)) {
        const rc = linux.rename(POLICY, POLICY_KEPT);
        if (linux.errno(rc) != .SUCCESS) {
            u.complain(NAME, POLICY, rc);
            return false;
        }
    }
    if (!writeFile(POLICY, "#!/bin/sh\nexit 101\n", 0o755)) {
        unguardServices();
        return false;
    }
    // Set aside already: a run before this one was cut off.
    if (!exists(DAEMON_REAL)) {
        const rc = linux.rename(DAEMON, DAEMON_REAL);
        // Without one there is nothing to set aside.
        if (linux.errno(rc) == .NOENT) return true;
        if (linux.errno(rc) != .SUCCESS) {
            u.complain(NAME, DAEMON, rc);
            unguardServices();
            return false;
        }
    }
    if (!writeFile(DAEMON, "#!/bin/sh\necho\necho \"Warning: Fake start-stop-daemon called, doing nothing\"\n", 0o755)) {
        unguardServices();
        return false;
    }
    return true;
}

fn unguardServices() void {
    if (exists(POLICY_KEPT)) {
        const rc = linux.rename(POLICY_KEPT, POLICY);
        if (linux.errno(rc) != .SUCCESS) u.complain(NAME, POLICY_KEPT, rc);
    } else _ = linux.unlink(POLICY);
    if (!exists(DAEMON_REAL)) return;
    const rc = linux.rename(DAEMON_REAL, DAEMON);
    if (linux.errno(rc) != .SUCCESS) u.complain(NAME, DAEMON_REAL, rc);
}

/// Ctrl-C while niri is fetched: what was fetched so far is removed,
/// and nothing else was done yet.
fn onFetchCut(_: linux.SIG) callconv(.c) void {
    _ = linux.unlink(BIN_DIR ++ "/" ++ PART);
    forgetNothing();
    const said = "\n" ++ NAME ++ ": stopped while fetching niri; nothing was installed\n";
    _ = linux.write(2, said, said.len);
    linux.exit(130);
}

/// niri's binary from `url` into its place, checked against `sha` (and
/// `size`, where given); kept where it is there and right. Its default
/// configuration is looked for before it is put in place (`takeConfig`;
/// `own`: a binary with a SHA-256 of its own). One there that this
/// program did not put there and that is another is not replaced.
fn fetchBinary(url: []const u8, sha: [32]u8, size: ?u64, own: bool) bool {
    if (!madePath(BIN_DIR)) return false;
    const dir_rc = linux.open(BIN_DIR, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dir_rc) != .SUCCESS) {
        u.complain(NAME, BIN_DIR, dir_rc);
        return false;
    }
    const dir: i32 = @intCast(dir_rc);
    defer _ = linux.close(dir);
    const file: fw.File = .{ .path = "", .dest = "niri", .sha256 = sha, .licence = false };
    if (fw.isRight(dir, file)) {
        if (!takeConfig(dir, "niri", own)) {
            u.print(2, NAME ++ ": nothing was installed\n", .{});
            return false;
        }
        step("{s} is there with its SHA-256, and kept", .{BINARY});
        if (exists(BINARY_ADDED)) _ = linux.chmod(BINARY, 0o755);
        return true;
    }
    if (exists(BINARY) and !exists(BINARY_ADDED)) {
        u.print(2, NAME ++ ": {s} is there, not put there by desktop, and is not the niri asked for (SHA-256 {s}): it is not replaced, and nothing was installed. Move it away and type the command again; or have that one taken, with `--from` an address it is at and `--sha256` its own SHA-256 (`sha256sum {s}`).\n", .{ BINARY, &std.fmt.bytesToHex(sha, .lower), BINARY });
        return false;
    }
    step("fetching niri from {s}", .{url});
    ignoreSignals(onFetchCut);
    const fd_rc = linux.openat(dir, PART, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(fd_rc) != .SUCCESS) {
        u.complain(NAME, BIN_DIR ++ "/" ++ PART, fd_rc);
        return false;
    }
    const fd: i32 = @intCast(fd_rc);
    var sink: fw.Sink = .{ .fd = fd };
    const got = client.get(url, &sink);
    var ok = true;
    if (got) |_| {} else |e| {
        ok = false;
        if (sink.write_errno != 0) {
            u.print(2, NAME ++ ": {s}: it could not be written: {s}\n", .{ BIN_DIR ++ "/" ++ PART, u.message(sink.write_errno) });
        } else if (e == error.Status) {
            u.print(2, NAME ++ ": {s}: the server answers {d}\n", .{ url, client.status });
        } else u.print(2, NAME ++ ": {s}: {s}\n", .{ url, fw.describe(e) });
    }
    var sum: [32]u8 = undefined;
    sink.hash.final(&sum);
    if (ok and size != null and sink.got != size.?) {
        u.print(2, NAME ++ ": {s}: {d} bytes, not the list's {d}; refused\n", .{ url, sink.got, size.? });
        ok = false;
    } else if (ok and !std.mem.eql(u8, &sum, &sha)) {
        u.print(2, NAME ++ ": {s}: its SHA-256 is {s}, not {s}; refused\n", .{ url, &std.fmt.bytesToHex(sum, .lower), &std.fmt.bytesToHex(sha, .lower) });
        ok = false;
    }
    if (ok) ok = linux.errno(linux.fsync(fd)) == .SUCCESS;
    _ = linux.fchmod(fd, 0o755);
    _ = linux.close(fd);
    // From here on it is not cut off: the mark, then the binary.
    ignoreSignals(linux.SIG.IGN);
    if (ok) ok = takeConfig(dir, PART, own);
    if (ok) ok = writeFile(BINARY_ADDED, "", 0o644);
    if (ok) {
        const rc = linux.renameat(dir, PART, dir, "niri");
        if (linux.errno(rc) != .SUCCESS) {
            u.complain(NAME, BINARY, rc);
            ok = false;
        }
    }
    if (!ok) {
        _ = linux.unlinkat(dir, PART, 0);
        u.print(2, NAME ++ ": niri was not put in place; nothing was installed\n", .{});
        return false;
    }
    step("{s}: {d} bytes, its SHA-256 {s}", .{ BINARY, sink.got, &std.fmt.bytesToHex(sum, .lower) });
    return true;
}

/// niri's default configuration with foot, as `takeConfig` took it from
/// the binary into `config_buf`: its length (0: none was found), and
/// whether it was found by its marks alone and names the terminal that
/// foot takes the place of.
var config_len: usize = 0;
var config_by_marks = false;
var config_names_terminal = false;

/// niri's default configuration looked for in the binary `name` of the
/// directory `dir`, before a package is touched: the one with the
/// list's size and SHA-256. The list's own binary carries it (false,
/// said, where it does not: the list is wrong). A binary with a SHA-256
/// of its own (`own`) may be another version of niri, with another
/// default configuration: that is then found by its marks, and where
/// there is none the install goes on without one (`writeConfig` says
/// so).
fn takeConfig(dir: i32, name: [*:0]const u8, own: bool) bool {
    config_len = 0;
    config_by_marks = false;
    const fd_rc = linux.openat(dir, name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) {
        u.complain(NAME, BINARY, fd_rc);
        return false;
    }
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var st: u.Stat = .{};
    if (u.isErr(u.sys2(.fstat, @intCast(fd), @intFromPtr(&st))) or st.size <= 0) return false;
    const len: usize = @intCast(st.size);
    const PROT_READ = 1;
    const MAP_PRIVATE = 2;
    const addr = linux.syscall6(.mmap, 0, len, PROT_READ, MAP_PRIVATE, @intCast(fd), 0);
    if (u.isErr(addr)) {
        u.complain(NAME, BINARY, addr);
        return false;
    }
    defer _ = linux.syscall2(.munmap, addr, len);
    const bytes = @as([*]const u8, @ptrFromInt(addr))[0..len];
    const default = dk.findConfig(bytes, list.config_size, list.config_sha256) orelse blk: {
        if (!own) {
            u.print(2, NAME ++ ": niri's binary carries no default configuration of {d} bytes with the list's SHA-256, though it is the list's binary: the list built into desktop is wrong\n", .{list.config_size});
            return false;
        }
        config_by_marks = true;
        break :blk dk.findConfigByMarks(bytes) orelse return true;
    };
    var w: std.Io.Writer = .fixed(&config_buf);
    dk.withFoot(default, &w) catch return !config_by_marks;
    config_len = w.buffered().len;
    config_names_terminal = std.mem.indexOf(u8, default, dk.TERMINAL_WAS) != null;
    return true;
}

/// niri's default configuration from its binary, with foot, at
/// `/etc/niri/config.kdl`; one there that this program did not write is
/// kept. Where the binary carries none that was found, none is written.
fn writeConfig() bool {
    if (exists(CONFIG) and !exists(CONFIG_ADDED)) {
        step("{s} is there and not written by desktop: kept as it is", .{CONFIG});
        return true;
    }
    if (config_len == 0) {
        step("no default configuration was found in this niri (another version than {s}): {s} is not written. niri writes its own into a person's ~/.config/niri/config.kdl at its first start; the terminal Super+T opens is set there by hand (foot is the one installed).", .{ list.version, CONFIG });
        return true;
    }
    if (!madePath(CONFIG_DIR)) return false;
    if (!writeFile(CONFIG_ADDED, "", 0o644) or !writeFile(CONFIG, config_buf[0..config_len], 0o644)) return false;
    if (!config_by_marks) {
        step("niri's default configuration, with foot as its terminal, in {s}", .{CONFIG});
    } else if (config_names_terminal) {
        step("this niri's own default configuration (not {s}'s), with foot as its terminal, in {s}", .{ list.version, CONFIG });
    } else step("this niri's own default configuration (not {s}'s) in {s}; it names no alacritty to put foot in the place of: the terminal Super+T opens is as niri has it", .{ list.version, CONFIG });
    return true;
}

// boot

fn boot() u8 {
    if (linux.geteuid() != 0) {
        u.print(2, NAME ++ ": boot needs user 0 (root)\n", .{});
        return 1;
    }
    if (!exists(MARK)) {
        u.print(1, NAME ++ ": no desktop is installed ({s} is not there): nothing to start\n", .{MARK});
        return 0;
    }
    var ok = true;
    if (!exists(UDEVD) or !exists(UDEVADM)) {
        u.print(2, NAME ++ ": udev is not installed ({s}): left out\n", .{UDEVD});
        ok = false;
    } else {
        const ping = [_:null]?[*:0]const u8{ UDEVADM, "control", "--ping" };
        const running = exists(UDEV_CONTROL) and runQuiet(&ping) == 0;
        if (!running) {
            const udevd = [_:null]?[*:0]const u8{ UDEVD, "--daemon" };
            if (runHere(&udevd, &SEATD_ENV) != 0) {
                u.print(2, NAME ++ ": {s} --daemon failed\n", .{UDEVD});
                ok = false;
            }
        }
        const subsystems = [_:null]?[*:0]const u8{ UDEVADM, "trigger", "--type=subsystems", "--action=add" };
        const devices = [_:null]?[*:0]const u8{ UDEVADM, "trigger", "--type=devices", "--action=add" };
        const settle = [_:null]?[*:0]const u8{ UDEVADM, "settle", "--timeout=120" };
        if (ok) {
            if (runHere(&subsystems, &SEATD_ENV) != 0 or runHere(&devices, &SEATD_ENV) != 0 or runHere(&settle, &SEATD_ENV) != 0) {
                u.print(2, NAME ++ ": udevadm failed: devices may be missing\n", .{});
                ok = false;
            }
        }
    }
    if (!exists(SEATD)) {
        u.print(2, NAME ++ ": seatd is not installed ({s}): left out\n", .{SEATD});
        ok = false;
    } else if (!seatdAnswers()) {
        if (!startSeatd()) ok = false;
    }
    u.print(1, NAME ++ ": udev and seatd {s}\n", .{if (ok) "run" else "do not all run"});
    return if (ok) 0 else 1;
}

/// `argv` run with nothing of its output shown; its status.
fn runQuiet(argv: [*:null]const ?[*:0]const u8) ?u8 {
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) return null;
    if (forked == 0) {
        childSetup();
        const null_fd = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
        if (linux.errno(null_fd) == .SUCCESS) {
            _ = linux.dup2(@intCast(null_fd), 1);
            _ = linux.dup2(@intCast(null_fd), 2);
        }
        _ = linux.execve(argv[0].?, argv, &SEATD_ENV);
        linux.exit(127);
    }
    return waitFor(@intCast(forked));
}

/// seatd in a session of its own, its output in its log; waited for
/// until its socket answers (5 s at most).
fn startSeatd() bool {
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        u.complain(NAME ++ ": fork", SEATD, forked);
        return false;
    }
    if (forked == 0) {
        childSetup();
        _ = linux.setsid();
        const log = linux.open(SEATD_LOG, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true }, 0o644);
        if (linux.errno(log) == .SUCCESS) {
            _ = linux.dup2(@intCast(log), 1);
            _ = linux.dup2(@intCast(log), 2);
            if (log > 2) _ = linux.close(@intCast(log));
        }
        const argv = [_:null]?[*:0]const u8{ SEATD, "-g", "video" };
        const rc = linux.execve(SEATD, &argv, &SEATD_ENV);
        u.complain(NAME, SEATD, rc);
        linux.exit(127);
    }
    const until = u.nowNs() + 5 * std.time.ns_per_s;
    while (u.nowNs() < until) {
        if (seatdAnswers()) return true;
        var status: i32 = 0;
        const rc = linux.wait4(@intCast(forked), &status, linux.W.NOHANG, null);
        if (linux.errno(rc) == .SUCCESS and rc != 0) {
            u.print(2, NAME ++ ": seatd ended at once (its log: {s})\n", .{SEATD_LOG});
            return false;
        }
        u.sleepNs(20 * std.time.ns_per_ms);
    }
    // Not left running where it is said not to run.
    _ = linux.kill(@intCast(forked), linux.SIG.TERM);
    const grace = u.nowNs() + 2 * std.time.ns_per_s;
    while (true) {
        var status: i32 = 0;
        const rc = linux.wait4(@intCast(forked), &status, linux.W.NOHANG, null);
        if (linux.errno(rc) != .SUCCESS or rc != 0) break;
        if (u.nowNs() >= grace) {
            _ = linux.kill(@intCast(forked), linux.SIG.KILL);
            _ = waitFor(@intCast(forked));
            break;
        }
        u.sleepNs(20 * std.time.ns_per_ms);
    }
    u.print(2, NAME ++ ": seatd does not answer on {s} after 5 s (its log: {s}): it was stopped again\n", .{ SEATD_SOCKET, SEATD_LOG });
    return false;
}

/// What a connection to the socket at `path` (of the type `kind`) comes
/// to: something listens there, nothing does (or it is not there), or
/// this user may not ask.
const Answer = enum { listens, nothing, denied };

fn socketAnswer(path: []const u8, kind: u32) Answer {
    const fd_rc = linux.socket(linux.AF.UNIX, kind | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return .nothing;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var addr: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    if (path.len >= addr.path.len) return .nothing;
    @memcpy(addr.path[0..path.len], path);
    return switch (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.un)))) {
        .SUCCESS => .listens,
        .ACCES, .PERM => .denied,
        else => .nothing,
    };
}

fn seatdAnswers() bool {
    return socketAnswer(SEATD_SOCKET, linux.SOCK.STREAM) == .listens;
}

/// Whether udevd runs: its control socket answers. That socket is user
/// 0's alone, so for a person it is the socket being there and a
/// process of udevd's name.
fn udevdRuns() bool {
    return switch (socketAnswer(UDEV_CONTROL, linux.SOCK.SEQPACKET)) {
        .listens => true,
        .nothing => false,
        .denied => isSocket(UDEV_CONTROL) and findProcess("systemd-udevd") != null,
    };
}

// start

/// niri's process group while it runs, and the signal passed on to it,
/// if one was.
var niri_group = std.atomic.Value(i32).init(0);
var passed_on = std.atomic.Value(u32).init(0);

fn signalGroup(group: i32, sig: u32) usize {
    return u.sys2(.kill, @bitCast(-@as(isize, group)), sig);
}

/// A signal to this program while niri runs is passed on to niri and
/// what it started (their group), which then end; this program waits
/// for them.
fn onPass(sig: linux.SIG) callconv(.c) void {
    _ = passed_on.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
    const group = niri_group.load(.seq_cst);
    if (group != 0) _ = signalGroup(group, @backingInt(sig));
}

fn start(environ: []const ?[*:0]const u8) u8 {
    if (!exists(BINARY)) {
        u.print(2, NAME ++ ": niri is not installed ({s} is not there): as root, `desktop install niri`\n", .{BINARY});
        return 1;
    }
    if (!exists(DBUS_RUN_SESSION)) {
        u.print(2, NAME ++ ": {s} is not there (dbus-bin): as root, `desktop install niri` again\n", .{DBUS_RUN_SESSION});
        return 1;
    }
    var home: ?[]const u8 = null;
    var state: ?[]const u8 = null;
    var runtime = false;
    var lang = false;
    for (environ) |entry| {
        const e = u.span(entry orelse continue);
        if (std.mem.startsWith(u8, e, "HOME=")) home = e[5..];
        if (std.mem.startsWith(u8, e, "XDG_STATE_HOME=") and e.len > 15) state = e[15..];
        if (std.mem.startsWith(u8, e, "XDG_RUNTIME_DIR=") and e.len > 16) runtime = true;
        if (std.mem.startsWith(u8, e, "LANG=") and e.len > 5) lang = true;
    }
    if (!runtime) {
        u.print(2, NAME ++ ": XDG_RUNTIME_DIR is not set: a session from `login` has it\n", .{});
        return 1;
    }
    if (linux.geteuid() != 0) {
        if (missingGroups()) |missing| {
            var passwd_buf: [64 * 1024]u8 = undefined;
            const passwd = readFile("/etc/passwd", &passwd_buf) orelse "";
            u.print(2, NAME ++ ": you are not in the group{s} {s}, which niri needs for the seat and the GPU: as root, `usermod -aG video,render {s}`, then log in again\n", .{ if (std.mem.indexOf(u8, missing, " and ") != null) "s" else "", missing, dk.userName(passwd, linux.getuid()) orelse "NAME (your user's name)" });
            return 1;
        }
    }
    if (!udevdRuns()) {
        u.print(2, NAME ++ ": udev does not run ({s}): as root, `desktop boot` (or restart the machine)\n", .{UDEV_CONTROL});
        return 1;
    }
    if (!seatdAnswers()) {
        u.print(2, NAME ++ ": seatd does not run ({s}): as root, `desktop boot` (or restart the machine)\n", .{SEATD_SOCKET});
        return 1;
    }
    // The log: $XDG_STATE_HOME/niri.log, or ~/.local/state/niri.log.
    // Opened here, so that one that cannot be is said as that.
    var dir_buf: [512]u8 = undefined;
    const dir = if (state) |s| s else (std.fmt.bufPrint(&dir_buf, "{s}/.local/state", .{home orelse {
        u.print(2, NAME ++ ": HOME is not set\n", .{});
        return 1;
    }}) catch {
        u.print(2, NAME ++ ": HOME is too long a path for niri's log\n", .{});
        return 1;
    });
    if (!madePath(dir)) return 1;
    var log_buf: [600]u8 = undefined;
    const log_path = u.bufZ(&log_buf, "{s}/niri.log", .{dir}) catch {
        u.print(2, NAME ++ ": {s}: too long a path for niri's log\n", .{dir});
        return 1;
    };
    const log_rc = linux.open(log_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(log_rc) != .SUCCESS) {
        u.print(2, NAME ++ ": niri's log {s} could not be opened: {s}; niri was not started\n", .{ log_path, u.message(@intCast(@backingInt(linux.errno(log_rc)))) });
        return 1;
    }
    const log: i32 = @intCast(log_rc);

    // The environment: the person's, with the seat's backend and a
    // language.
    var n: usize = 0;
    for (environ) |entry| {
        const e = u.span(entry orelse continue);
        if (std.mem.startsWith(u8, e, "LIBSEAT_BACKEND=")) continue;
        if (n + 3 >= env_buf.len) break;
        env_buf[n] = entry;
        n += 1;
    }
    env_buf[n] = "LIBSEAT_BACKEND=seatd";
    n += 1;
    if (!lang) {
        env_buf[n] = "LANG=C.UTF-8";
        n += 1;
    }
    env_buf[n] = null;

    u.print(1, NAME ++ ": starting niri; its log is {s}. Super+Shift+E leaves it.\n", .{log_path});
    // niri in a group of its own: a signal to this program (Ctrl-C, or
    // one that would end it) goes on to that group.
    onSignals(&PASSED, onPass);
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        u.complain(NAME ++ ": fork", "niri", forked);
        return 1;
    }
    if (forked == 0) {
        _ = linux.setpgid(0, 0);
        childSetup();
        _ = linux.dup2(log, 1);
        _ = linux.dup2(log, 2);
        const argv = [_:null]?[*:0]const u8{ DBUS_RUN_SESSION, "--", BINARY };
        const rc = linux.execve(DBUS_RUN_SESSION, &argv, &env_buf);
        u.complain(NAME, DBUS_RUN_SESSION, rc);
        linux.exit(127);
    }
    _ = linux.close(log);
    const group: i32 = @intCast(forked);
    _ = linux.setpgid(group, group);
    niri_group.store(group, .seq_cst);
    // One that came before the group was known.
    if (passed_on.load(.seq_cst) != 0) _ = signalGroup(group, passed_on.load(.seq_cst));
    const code = waitFor(group) orelse 1;
    const sig = passed_on.load(.seq_cst);
    if (sig != 0) {
        // The session bus's program ends at once; niri takes the time
        // it needs to leave.
        const until = u.nowNs() + 10 * std.time.ns_per_s;
        while (u.nowNs() < until and linux.errno(signalGroup(group, 0)) != .SRCH) u.sleepNs(50 * std.time.ns_per_ms);
        if (linux.errno(signalGroup(group, 0)) != .SRCH) {
            _ = signalGroup(group, @backingInt(linux.SIG.KILL));
            u.print(2, NAME ++ ": niri did not end within 10 s of signal {d}, and was killed\n", .{sig});
        } else u.print(1, NAME ++ ": niri ended, stopped by signal {d}\n", .{sig});
        return @intCast(128 + (sig & 0x7f));
    }
    if (code == 0) {
        u.print(1, NAME ++ ": niri ended\n", .{});
        return 0;
    }
    u.print(2, NAME ++ ": niri ended with status {d}; the last lines of {s}:\n", .{ code, log_path });
    showEnd(log_path);
    return code;
}

/// The groups of `video` and `render` the person is not in, by name
/// (null: in both, or the groups are not there).
fn missingGroups() ?[]const u8 {
    var group_buf: [64 * 1024]u8 = undefined;
    const text = readFile("/etc/group", &group_buf) orelse return null;
    var groups: [256]u32 = undefined;
    const rc = linux.syscall2(.getgroups, groups.len, @intFromPtr(&groups));
    const count: usize = if (u.isErr(rc)) 0 else rc;
    const have = groups[0..count];
    const gid = linux.getegid();
    const State = struct {
        var missing: [32]u8 = undefined;
    };
    var len: usize = 0;
    for ([_][]const u8{ "video", "render" }) |name| {
        const id = dk.groupId(text, name) orelse continue;
        if (id == gid or std.mem.indexOfScalar(u32, have, id) != null) continue;
        if (len != 0) {
            @memcpy(State.missing[len..][0..5], " and ");
            len += 5;
        }
        @memcpy(State.missing[len..][0..name.len], name);
        len += name.len;
    }
    if (len == 0) return null;
    return State.missing[0..len];
}

/// The last lines of the file `path`.
fn showEnd(path: [*:0]const u8) void {
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) return;
    defer u.close(fd);
    var st: u.Stat = .{};
    if (u.isErr(u.sys2(.fstat, fd, @intFromPtr(&st)))) return;
    var buf: [4096]u8 = undefined;
    const size: u64 = @intCast(@max(st.size, 0));
    const from = size -| buf.len;
    const n = linux.pread(@intCast(fd), &buf, buf.len, @intCast(from));
    if (u.isErr(n)) return;
    const text = deb.lastLines(buf[0..n], 12, from != 0);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| u.print(2, "  {s}\n", .{line});
}

// remove

fn remove(yes: bool) u8 {
    if (!asRootUnderDebian("removing a desktop")) return 1;
    if (!exists(KEPT) and !exists(MARK)) {
        u.print(1, NAME ++ ": niri is not installed here: nothing to remove\n", .{});
        return 0;
    }
    if (findProcess("niri")) |pid| {
        u.print(2, NAME ++ ": niri runs (process {d}): it is left first (Super+Shift+E); nothing was done\n", .{pid});
        return 1;
    }
    const names = broughtNames() orelse return 1;
    const count = stillInstalled(names) orelse return 1;
    if (!yes) {
        u.print(1, NAME ++ ": this removes niri: {s}, {s}, the {d} packages `desktop install niri` brought (one installed by name since stays, with what it needs), the trixie-backports source it added, and the boot step that starts udev and seatd. A person's own ~/.config/niri stays.\n", .{ BINARY, CONFIG, count });
        if (!answeredYes()) {
            u.print(1, NAME ++ ": nothing was done\n", .{});
            return 1;
        }
    }
    openLog();
    ignoreSignals(linux.SIG.IGN);
    // The boot step first: from here on no boot starts udev or seatd,
    // and niri is no longer installed whole.
    if (!removed(MARK) or !removed(INSTALLED)) return 1;
    linux.sync();
    step("the boot step is removed: the next boot starts neither udev nor seatd", .{});
    if (findProcess("seatd")) |pid| {
        _ = linux.kill(pid, linux.SIG.TERM);
        saidStopped("seatd", "seatd");
    }
    if (findProcess("systemd-udevd")) |pid| {
        const exit = [_:null]?[*:0]const u8{ UDEVADM, "control", "--exit" };
        if (!exists(UDEVADM) or runQuiet(&exit) != 0) _ = linux.kill(pid, linux.SIG.TERM);
        saidStopped("systemd-udevd", "udevd");
    }
    if (count != 0 and !removePackages(names)) return 1;
    if (exists(BINARY_ADDED)) {
        if (!removed(BINARY)) return 1;
    } else if (exists(BINARY)) step("{s} was not put there by desktop: left", .{BINARY});
    _ = removed(BIN_DIR ++ "/" ++ PART);
    if (exists(CONFIG_ADDED)) {
        if (!removed(CONFIG)) return 1;
        _ = linux.rmdir(CONFIG_DIR);
    }
    if (exists(SOURCE_ADDED) and !removed(SOURCE)) return 1;
    _ = removed(SEATD_LOG);
    for ([_][*:0]const u8{ PACKAGES, BEFORE, CONFIG_ADDED, SOURCE_ADDED, BINARY_ADDED }) |p| if (!removed(p)) return 1;
    _ = linux.rmdir(KEPT);
    _ = linux.rmdir(STATE);
    linux.sync();
    step("niri is removed (what apt said is in {s})", .{LOG});
    return 0;
}

/// The process named `comm`, asked to end, waited for (5 s, then
/// killed and 2 s more); what came of it is said, `shown` its name.
fn saidStopped(comm: []const u8, comptime shown: []const u8) void {
    var until = u.nowNs() + 5 * std.time.ns_per_s;
    while (u.nowNs() < until and findProcess(comm) != null) u.sleepNs(20 * std.time.ns_per_ms);
    if (findProcess(comm)) |pid| {
        _ = linux.kill(pid, linux.SIG.KILL);
        until = u.nowNs() + 2 * std.time.ns_per_s;
        while (u.nowNs() < until and findProcess(comm) != null) u.sleepNs(20 * std.time.ns_per_ms);
    }
    if (findProcess(comm)) |pid| {
        u.print(2, NAME ++ ": " ++ shown ++ " (process {d}) does not end: it still runs\n", .{pid});
    } else step(shown ++ " is stopped", .{});
}

/// The packages the install brought, a name a line: what it kept; or,
/// where it stopped before it kept them, those installed now that were
/// not before it. None where it stopped before apt ran.
fn broughtNames() ?[]const u8 {
    if (readFile(PACKAGES, &names_buf)) |text| return text;
    const before = readFile(BEFORE, &status_after) orelse return "";
    const now = capture(&DPKG_LIST, &status_before) orelse return null;
    var w: std.Io.Writer = .fixed(&names_buf);
    _ = dk.newPackages(before, now, &w) catch {
        u.print(2, NAME ++ ": too many packages to work out which the install brought\n", .{});
        return null;
    };
    return w.buffered();
}

const AUTOREMOVE_SIMULATED = [_:null]?[*:0]const u8{ APT_GET, "-s", "-q", "-o", "APT::Color=0", "autoremove", "--purge" };
const SHOWAUTO = [_:null]?[*:0]const u8{ APT_MARK, "showauto" };

/// The package a removal stopped at, kept apart from apt's output.
var in_the_way: [160]u8 = undefined;

/// Why packages stay, as a simulated purge of them shows it.
const Why = union(enum) {
    nothing,
    refused,
    truncated,
    beyond: []const u8,
    installs: []const u8,

    fn of(s: ?dk.Simulated) Why {
        const got = s orelse return .refused;
        switch (got) {
            .within => return .nothing,
            .truncated => return .truncated,
            .beyond, .installs => |name| {
                const n = @min(name.len, in_the_way.len);
                @memcpy(in_the_way[0..n], name[0..n]);
                return if (got == .beyond) .{ .beyond = in_the_way[0..n] } else .{ .installs = in_the_way[0..n] };
            },
        }
    }
};

/// The packages `names` (those the install brought) taken away, as far
/// as nothing else needs them: those of them the list names marked as
/// installed for others only, then, over and over, what apt's
/// `autoremove` would take of them purged by name, and then what apt
/// keeps all the same (a package it protects, or one that a package
/// left recommends). Each purge is simulated first and done only where
/// it takes away nothing but those names. Where it would take away
/// another package (one a person installed since, or by name), that one
/// stays with all it needs, and the rest is tried again. False, said,
/// where one of them that nothing needs stays, or apt fails: what was
/// kept of the install stays then, and the same command goes on.
fn removePackages(names: []const u8) bool {
    if (!guardServices()) return false;
    defer unguardServices();
    {
        const now = capture(&DPKG_LIST, &status_before) orelse return false;
        var w: std.Io.Writer = .fixed(&some_buf);
        const n = dk.namesToMark(list.packageList(), names, now, &w) catch return false;
        if (n != 0 and !aptWithNames(&.{ APT_MARK, "auto" }, w.buffered(), null)) return removeStopped();
    }
    var why: Why = .nothing;
    var said_others = false;
    // What needs some of them, and all that it needs.
    var holders: usize = 0;
    var holder_buf: [160]u8 = undefined;
    var holder: []const u8 = "";
    var needed_len: usize = 0;
    var round: usize = 0;
    while (round < 16) : (round += 1) {
        const simulated = capture(&AUTOREMOVE_SIMULATED, &status_after) orelse return removeStopped();
        var w: std.Io.Writer = .fixed(&some_buf);
        const found = dk.removalsAmong(simulated, names, &w) catch return false;
        if (found.others != 0 and !said_others) {
            said_others = true;
            step("{d} packages that nothing needs were not brought by `desktop install niri`: left (`apt-get autoremove` takes them)", .{found.others});
        }
        var some: []const u8 = w.buffered();
        const kept = found.among == 0;
        if (kept) {
            // What apt keeps though it is there for others only, but
            // for what a package that stays needs.
            const auto = installedOf(names, true) orelse return removeStopped();
            var rest: std.Io.Writer = .fixed(&rest_buf);
            _ = dk.namesWhere(auto, needed_buf[0..needed_len], false, &rest) catch return false;
            some = rest.buffered();
            if (some.len == 0) break;
        }
        why = Why.of(simulatedPurge(some, kept));
        if (why == .beyond and kept) {
            // That one stays, with all it needs; the rest again.
            const other = why.beyond;
            const before = needed_len;
            needed_len += (dependedOn(other, needed_buf[needed_len..]) orelse return removeStopped()).len;
            var none: std.Io.Writer = .fixed(&some_buf);
            const fewer = dk.namesWhere(some, needed_buf[before..needed_len], true, &none) catch return false;
            if (fewer == 0) break;
            if (holders == 0) {
                const n = @min(other.len, holder_buf.len);
                @memcpy(holder_buf[0..n], other[0..n]);
                holder = holder_buf[0..n];
            }
            holders += 1;
            why = .nothing;
            continue;
        }
        if (why != .nothing) break;
        step("apt-get purge: {d} packages that nothing else needs", .{std.mem.count(u8, some, "\n")});
        const purge: []const [*:0]const u8 = if (kept) &.{ APT_GET, "-y", "-q", "-o", "Dpkg::Use-Pty=0", "-o", "APT::Color=0", "--allow-remove-essential", "purge" } else &.{ APT_GET, "-y", "-q", "-o", "Dpkg::Use-Pty=0", "-o", "APT::Color=0", "purge" };
        if (!aptWithNames(purge, some, null)) return removeStopped();
    }
    const yours = installedOf(names, false) orelse return removeStopped();
    if (yours.len != 0) {
        step("{d} of the packages it brought stay, installed by name since:", .{std.mem.count(u8, yours, "\n")});
        var it = std.mem.tokenizeScalar(u8, yours, '\n');
        while (it.next()) |name| step("  {s}", .{name});
    }
    const auto = installedOf(names, true) orelse return removeStopped();
    var rest: std.Io.Writer = .fixed(&rest_buf);
    const n = dk.namesWhere(auto, needed_buf[0..needed_len], false, &rest) catch return false;
    const needed = std.mem.count(u8, auto, "\n") - n;
    if (needed != 0) {
        if (holders > 1) {
            step("{d} of the packages it brought stay: {s} and {d} more, which stay, need them (`apt-get autoremove --purge` takes them once nothing does)", .{ needed, holder, holders - 1 });
        } else step("{d} of the packages it brought stay: {s}, which stays, needs them (`apt-get autoremove --purge` takes them once nothing does)", .{ needed, holder });
    }
    if (n == 0) return true;
    switch (why) {
        .beyond => |other| u.print(2, NAME ++ ": {d} of the packages `desktop install niri` brought stay: purging them would take away {s} too, which it did not bring. With that one purged (`apt-get purge {s}`), `desktop remove niri` again goes on; niri's binary and what was kept of the install stay until then.\n", .{ n, other, other }),
        .installs => |other| u.print(2, NAME ++ ": {d} of the packages `desktop install niri` brought stay: purging them would install {s} in their place. `desktop remove niri` again goes on once apt would not; niri's binary and what was kept of the install stay until then.\n", .{ n, other }),
        .truncated => u.print(2, NAME ++ ": {d} of the packages `desktop install niri` brought stay: apt said more about purging them than {d} bytes, so what would go with them is not known. `desktop remove niri` again goes on; niri's binary and what was kept of the install stay until then.\n", .{ n, status_after.len }),
        .refused, .nothing => u.print(2, NAME ++ ": {d} of the packages `desktop install niri` brought stay: apt would not purge them (`apt-get -s purge` of them says why; their names are in {s}). `desktop remove niri` again goes on; niri's binary and what was kept of the install stay until then.\n", .{ n, PACKAGES }),
    }
    // Their names kept, where the install had not kept them.
    if (!exists(PACKAGES)) _ = writeFile(PACKAGES, names, 0o644);
    return false;
}

/// The package `name` and every installed package it depends on, as
/// apt has them, a name a line into `into`; null, said, where apt does
/// not say.
fn dependedOn(name: []const u8, into: []u8) ?[]const u8 {
    var name_buf: [200]u8 = undefined;
    const name_z = u.bufZ(&name_buf, "{s}", .{name}) catch return null;
    const argv = [_:null]?[*:0]const u8{ APT_CACHE, "depends", "--recurse", "--no-recommends", "--no-suggests", "--no-conflicts", "--no-breaks", "--no-replaces", "--no-enhances", "--installed", name_z.ptr };
    const text = capture(&argv, &status_after) orelse return null;
    var w: std.Io.Writer = .fixed(into);
    _ = dk.dependedOn(text, &w) catch {
        u.print(2, NAME ++ ": too many packages to keep the names of what {s} needs\n", .{name});
        return null;
    };
    return w.buffered();
}

fn removeStopped() bool {
    u.print(2, NAME ++ ": stopped there; `desktop remove niri` again goes on\n", .{});
    return false;
}

/// How many of `names` are installed now.
fn stillInstalled(names: []const u8) ?usize {
    if (names.len == 0) return 0;
    const now = capture(&DPKG_LIST, &status_before) orelse return null;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, names, " \n");
    while (it.next()) |name| {
        if (dk.isInstalled(now, name)) n += 1;
    }
    return n;
}

/// Those of `names` installed now that apt has as installed for others
/// only (`auto`), or those it has as asked for by name; a name a line,
/// in `some_buf`.
fn installedOf(names: []const u8, auto: bool) ?[]const u8 {
    const now = capture(&DPKG_LIST, &status_before) orelse return null;
    const marked = capture(&SHOWAUTO, &auto_buf) orelse return null;
    var w: std.Io.Writer = .fixed(&some_buf);
    _ = dk.installedOf(names, now, marked, auto, &w) catch return null;
    return w.buffered();
}

/// What a simulated purge of `names` comes to, held against them; null
/// where apt would not.
fn simulatedPurge(names: []const u8, essential: bool) ?dk.Simulated {
    output.overflow = false;
    const prefix: []const [*:0]const u8 = if (essential) &.{ APT_GET, "-s", "-q", "-o", "APT::Color=0", "--allow-remove-essential", "purge" } else &.{ APT_GET, "-s", "-q", "-o", "APT::Color=0", "purge" };
    if (!aptWithNames(prefix, names, &status_after)) return null;
    return dk.checkSimulated(status_after[0..output.into_len], output.overflow, names);
}

/// `prefix` run with those of `names` that are installed, `MAX_NAMES`
/// at a time; what it says into `into` where given (all of the runs',
/// one after the other), else shown. Whether every run ended well.
/// `names` may be in `some_buf`, not in `status_before`.
fn aptWithNames(prefix: []const [*:0]const u8, names: []const u8, into: ?[]u8) bool {
    const now = capture(&DPKG_LIST, &status_before) orelse return false;
    output.into_len = 0;
    for (prefix, 0..) |a, k| words_args[k] = a;
    var n = prefix.len;
    var used: usize = 0;
    var ok = true;
    var it = std.mem.tokenizeAny(u8, names, " \n");
    var more = true;
    while (more) {
        const name = it.next();
        more = name != null;
        if (name) |nm| if (dk.isInstalled(now, nm)) {
            const text = u.bufZ(words_buf[used..], "{s}", .{nm}) catch return false;
            used += text.len + 1;
            words_args[n] = text.ptr;
            n += 1;
        };
        if (n == prefix.len or (more and n - prefix.len < MAX_NAMES and words_buf.len - used > 200)) continue;
        words_args[n] = null;
        if (into) |buf| {
            const kept = output.into_len;
            output.into = buf;
            output.into_len = kept;
            if (!run(@ptrCast(&words_args))) ok = false;
            output.into = null;
        } else if (!run(@ptrCast(&words_args))) ok = false;
        n = prefix.len;
        used = 0;
    }
    return ok;
}

/// The answer to the question, read from the terminal: yes only for
/// `y` or `yes`.
fn answeredYes() bool {
    u.print(1, "Remove it? [y/N] ", .{});
    var line: [64]u8 = undefined;
    var len: usize = 0;
    while (len < line.len) {
        const n = linux.read(0, line[len..].ptr, 1);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0 or line[len] == '\n') break;
        len += 1;
    }
    const answer = std.mem.trim(u8, line[0..len], " \t\r");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

/// A process whose name (`/proc/<pid>/comm`) is `name`, if one runs.
fn findProcess(name: []const u8) ?i32 {
    const dir = u.open("/proc", u.O.RDONLY | u.O.DIRECTORY | u.O.CLOEXEC, 0);
    if (u.isErr(dir)) return null;
    defer u.close(dir);
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const n = linux.getdents64(@intCast(dir), &buf, buf.len);
        if (u.isErr(n) or n == 0) return null;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const entry = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            const pid = std.fmt.parseInt(i32, entry, 10) catch continue;
            var path_buf: [64]u8 = undefined;
            const path = u.bufZ(&path_buf, "/proc/{d}/comm", .{pid}) catch continue;
            var comm_buf: [64]u8 = undefined;
            const comm = readFile(path, &comm_buf) orelse continue;
            if (u.eql(std.mem.trimEnd(u8, comm, "\n"), name)) return pid;
        }
    }
}

// list

fn showList() u8 {
    if (exists(INSTALLED)) {
        const names = readFile(PACKAGES, &names_buf) orelse "";
        var count: usize = 0;
        var it = std.mem.tokenizeAny(u8, names, " \n");
        while (it.next()) |_| count += 1;
        u.print(1, "{s} {s}: installed ({s}, {d} packages brought; udev and seatd start at boot)\n", .{ list.name, list.version, BINARY, count });
    } else if (exists(KEPT)) {
        u.print(1, "{s} {s}: partly installed (`desktop install niri` goes on, `desktop remove niri` takes it away)\n", .{ list.name, list.version });
    } else u.print(1, "{s} {s}: not installed\n", .{ list.name, list.version });
    return 0;
}

/// Whether `path` is a socket.
fn isSocket(path: [*:0]const u8) bool {
    var st: u.Stat = .{};
    if (u.isErr(u.stat(path, &st))) return false;
    return st.mode & 0o170000 == 0o140000;
}
