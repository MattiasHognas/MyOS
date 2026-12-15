//! MyOS's `init`: the first program, which the kernel starts (from
//! `/usr/lib/myos/init`, which `/sbin/init` names in the image) and which
//! starts everything else. It runs the shell on the terminal, starts it
//! again whenever it ends, and collects the exit status of every orphan
//! the kernel hands it, so none stays a zombie.
//!
//! Its arguments are the words after `--` on the kernel's command line
//! (`src/main.zig`, as Linux gives init the words it does not know). With
//! `seed` among them (CI's image with Debian's first tree beside it,
//! whose command line also names the userland `debian`), and the kernel
//! having a seed (`/dev/seed`), it runs MyOS's `seed`
//! (`/usr/lib/myos/seed`) before the first shell and waits for it: that
//! unpacks Debian's first tree into the userland tree laid over the root
//! at the first boot, and finds it there at the others. Without the word
//! nothing is unpacked, whatever the kernel has, and the shell is MyOS's
//! own (a release's image has neither).
//!
//! Where the volume's own root is seen and a userland's removal is to be
//! finished there (in `/var/lib/myos/userlands`, a tree with the mark of
//! one asked for under the userland itself, which is for this boot, or
//! one under its removal's name, which was cut off), it runs `userland
//! remove --pending` (`/usr/lib/myos/userland`) before the first shell
//! and waits for it (`finishRemoval`); at every other boot it starts
//! nothing.
//!
//! Then, at every boot, it runs `profiles load` (`/usr/lib/myos/profiles`)
//! and waits for it: the kernel's table of profiles, which it applies
//! at `execve` from then on (`loadProfiles`).
//!
//! Where no state volume is laid over the root (MyOS started from its
//! ISO, or from a disk whose state is not there), it says before the
//! first shell that MyOS runs from memory and nothing written is kept,
//! and how it is installed onto a disk.
//!
//! The environment it starts the shell with is its own defaults with
//! `/etc/environment` over them (`env_file.zig`), read again each time
//! the shell is started: a variable put there counts from the next shell
//! on, as from the next login on Linux. The shell is started as a login
//! shell (`-sh`), so it reads `/etc/profile` and `~/.profile` itself.
//!
//! `init --restarts N` (for tests) starts the shell again only N times,
//! and then ends with the last shell's status. Another word is said on
//! the console and passed over.

const std = @import("std");
const u = @import("util");
const env_file = @import("env_file");

// The one user there is to programs (`/etc/passwd`): its name, home and
// shell, and where temporary files go. The search path is Debian's for
// root, without /usr/local: the programs of /usr/sbin too.
const defaults = [_][]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/root", "USER=root", "LOGNAME=root", "SHELL=/bin/sh", "TMPDIR=/tmp", "TERM=vt100" };

const ENVIRONMENT = "/etc/environment";

// The file is read whole into this: 16 KiB, as much as the shell keeps
// for all its variables. What is past it is not read (and said so).
var file_buf: [16384]u8 = undefined;
// The defaults and the file's variables, as the shell is given them.
var env: env_file.Env(16384 + 512, 256) = .{};

/// The defaults with `/etc/environment` over them, in `env`. A file that
/// is not there is no file; a line that is wrong is said on the console
/// and passed over.
fn loadEnvironment() void {
    env = .{};
    for (defaults) |d| _ = env.setEntry(d);
    const fd = u.open(ENVIRONMENT, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        if (u.errnoOf(fd) != 2) u.complain("init", ENVIRONMENT, fd);
        return;
    }
    defer u.close(fd);
    var len: usize = 0;
    while (len < file_buf.len) {
        const n = u.read(fd, file_buf[len..]);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            u.complain("init", ENVIRONMENT, n);
            break;
        }
        if (n == 0) break;
        len += n;
    }
    var text = file_buf[0..len];
    if (len == file_buf.len) {
        var probe: [1]u8 = undefined;
        const more = u.read(fd, &probe);
        if (!u.isErr(more) and more > 0) {
            // A line cut in two is not half read: up to the last whole one.
            text = text[0..(std.mem.lastIndexOfScalar(u8, text, '\n') orelse 0)];
            u.print(2, "init: {s}: longer than {d} bytes; the rest is not read\n", .{ ENVIRONMENT, file_buf.len });
        }
    }
    var lines: env_file.Lines = .{ .text = text };
    while (lines.next()) |l| switch (l.line) {
        .nothing => {},
        .wrong => |p| u.print(2, "init: {s}: line {d}: {s}; passed over\n", .{ ENVIRONMENT, l.number, p.text() }),
        .set => |s| if (!env.set(s.name, s.value)) {
            u.print(2, "init: {s}: line {d}: no room for {s}; passed over\n", .{ ENVIRONMENT, l.number, s.name });
        },
    };
}

fn startShell() usize {
    loadEnvironment();
    while (true) {
        const pid = u.sys0(.fork);
        if (u.isErr(pid)) {
            u.print(2, "init: cannot start the shell: {s}\n", .{u.message(u.errnoOf(pid))});
            pause(1);
            continue;
        }
        if (pid == 0) {
            // A process group of its own, which the shell gives the
            // terminal to.
            _ = u.sys2(.setpgid, 0, 0);
            _ = u.sys1(.chdir, @intFromPtr("/root"));
            // `-sh`: a login shell, as `login` starts one.
            const argv = [_:null]?[*:0]const u8{"-sh"};
            const rc = u.sys3(.execve, @intFromPtr("/bin/sh"), @intFromPtr(&argv), @intFromPtr(&env.list));
            u.print(2, "init: /bin/sh: {s}\n", .{u.message(u.errnoOf(rc))});
            _ = u.sys1(.exit_group, 127);
        }
        _ = u.sys2(.setpgid, pid, pid);
        return pid;
    }
}

const SEED = "/usr/lib/myos/seed";

/// Debian's first tree, when asked for (`seed`) and the kernel has a seed
/// (`/dev/seed`): MyOS's `seed` unpacks it onto the root (the userland
/// tree laid over it), or finds it there from an earlier boot, and gives
/// its memory back. Before the shell, and before anything of Debian's
/// runs; waited for.
fn unpackSeed() void {
    var st: u.Stat = undefined;
    if (u.isErr(u.stat("/dev/seed", &st))) return;
    const argv = [_:null]?[*:0]const u8{"seed"};
    const raw = runFirst(SEED, &argv) orelse return;
    if (raw != 0) u.print(2, "init: {s} ended with status {d}: Debian's tree is not whole\n", .{ SEED, statusOf(raw) });
}

/// The program `path` run with `argv` and waited for, before the shell.
/// How it ended (0: well), as `wait4` says it; null if it could not be
/// started (said).
fn runFirst(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) ?u32 {
    const pid = u.sys0(.fork);
    if (u.isErr(pid)) {
        u.print(2, "init: cannot start {s}: {s}\n", .{ u.span(path), u.message(u.errnoOf(pid)) });
        return null;
    }
    if (pid == 0) {
        const envp = [_:null]?[*:0]const u8{};
        const rc = u.sys3(.execve, @intFromPtr(path), @intFromPtr(argv), @intFromPtr(&envp));
        u.print(2, "init: {s}: {s}\n", .{ u.span(path), u.message(u.errnoOf(rc)) });
        _ = u.sys1(.exit_group, 127);
    }
    var raw: u32 = 0;
    while (true) {
        const rc = u.sys4(.wait4, pid, @intFromPtr(&raw), 0, 0);
        if (!u.isErr(rc) or u.errnoOf(rc) != 4) break;
    }
    return raw;
}

fn statusOf(raw: u32) u32 {
    return if (raw & 0x7F != 0) raw & 0x7F else (raw >> 8) & 0xFF;
}

const PROFILES = "/usr/lib/myos/profiles";

/// The kernel's table of profiles (`profiles load`), loaded before the
/// first shell and waited for: what the programs started after it are
/// narrowed to (`docs/decisions.md`, "Profiles come before the first
/// desktop"). After Debian's tree is in place, whose files it reads too.
fn loadProfiles() void {
    const argv = [_:null]?[*:0]const u8{ "profiles", "load" };
    const raw = runFirst(PROFILES, &argv) orelse return;
    if (raw != 0) u.print(2, "init: {s} load ended with status {d}: some profiles are not loaded\n", .{ PROFILES, statusOf(raw) });
}

const USERLAND = "/usr/lib/myos/userland";
/// Where the userland trees are, as MyOS's own root sees the volume.
const USERLANDS = "/var/lib/myos/userlands";

/// A userland's removal that was asked for and is not done: one marked
/// under the userland itself, which the kernel therefore did not lay
/// over the root at this boot, or one that was cut off. MyOS's
/// `userland remove --pending` does it, before the shell; waited for.
/// Only where the volume's own root is seen and has such a tree
/// (`u.userlandRemovalPending`).
fn finishRemoval() void {
    if (!u.userlandRemovalPending(USERLANDS)) return;
    const argv = [_:null]?[*:0]const u8{ "userland", "remove", "--pending" };
    const raw = runFirst(USERLAND, &argv) orelse return;
    if (raw != 0) u.print(2, "init: {s} remove --pending ended with status {d}: `userland remove debian` at the prompt goes on with it\n", .{ USERLAND, statusOf(raw) });
}

fn pause(seconds: u64) void {
    const ts = std.os.linux.timespec{ .sec = @intCast(seconds), .nsec = 0 };
    _ = u.sys2(.nanosleep, @intFromPtr(&ts), 0);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    var restarts_left: ?u64 = null;
    var seed = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = u.span(args[i]);
        if (u.eql(arg, "--restarts") and i + 1 < args.len) {
            i += 1;
            restarts_left = std.fmt.parseInt(u64, u.span(args[i]), 10) catch null;
        } else if (u.eql(arg, "seed")) {
            seed = true;
        } else u.print(2, "init: {s}: not a word init knows; passed over\n", .{arg});
    }
    if (seed) unpackSeed();
    finishRemoval();
    loadProfiles();
    if (!u.rootKept()) u.print(1, "MyOS runs from memory: nothing written here is kept when the machine stops. `myos-install` installs MyOS onto a disk.\n", .{});
    var shell = startShell();
    var quick_ends: u32 = 0;
    var started = now();
    while (true) {
        var raw: u32 = 0;
        const pid = u.sys4(.wait4, @bitCast(@as(isize, -1)), @intFromPtr(&raw), 0, 0);
        if (u.isErr(pid)) {
            if (u.errnoOf(pid) == 10) shell = startShell(); // no children at all: should not happen
            continue;
        }
        if (pid != shell) continue; // an orphan, collected
        const by_signal = raw & 0x7F != 0;
        const value = if (by_signal) raw & 0x7F else (raw >> 8) & 0xFF;
        if (restarts_left) |*left| {
            if (left.* == 0) {
                u.print(1, "init: the shell ended (status {d}); done\n", .{value});
                return if (by_signal) 128 else @intCast(value);
            }
            left.* -= 1;
        }
        u.print(1, "init: the shell ended ({s} {d}); starting a new one\n", .{ if (by_signal) "signal" else "status", value });
        // One that cannot even start is not restarted in a tight loop.
        quick_ends = if (now() - started < 2) quick_ends + 1 else 0;
        if (quick_ends >= 3) pause(2);
        shell = startShell();
        started = now();
    }
}

fn now() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = u.sys2(.clock_gettime, 1, @intFromPtr(&ts));
    return @intCast(ts.sec);
}
