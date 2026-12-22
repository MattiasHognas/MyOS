//! MyOS's `init`: the first program, which the kernel starts (from
//! `/usr/lib/myos/init`, which `/sbin/init` names in the image) and which
//! starts everything else. It runs MyOS's `login` on the terminal, as a
//! Linux distribution runs a getty there, starts it again whenever it
//! ends (the person logged out, or the tries ran out), and collects the
//! exit status of every orphan the kernel hands it, so none stays a
//! zombie.
//!
//! Its arguments are the words after `--` on the kernel's command line
//! (`src/main.zig`, as Linux gives init the words it does not know). With
//! `seed` among them (CI's image with Debian's first tree beside it,
//! whose command line also names the userland `debian`), and the kernel
//! having a seed (`/dev/seed`), it runs MyOS's `seed`
//! (`/usr/lib/myos/seed`) before the first login and waits for it: that
//! unpacks Debian's first tree into the userland tree laid over the root
//! at the first boot, and finds it there at the others. Without the word
//! nothing is unpacked, whatever the kernel has, and the userland is
//! MyOS's own (a release's image has neither).
//!
//! Where the volume's own root is seen and a userland's removal is to be
//! finished there (in `/var/lib/myos/userlands`, a tree with the mark of
//! one asked for under the userland itself, which is for this boot, or
//! one under its removal's name, which was cut off), it runs `userland
//! remove --pending` (`/usr/lib/myos/userland`) before the first login
//! and waits for it (`finishRemoval`); at every other boot it starts
//! nothing.
//!
//! Then, at every boot, it runs `profiles load` (`/usr/lib/myos/profiles`)
//! and waits for it: the kernel's table of profiles, which it applies
//! at `execve` from then on (`loadProfiles`).
//!
//! Where no state volume is laid over the root (MyOS started from its
//! ISO, or from a disk whose state is not there), it says before the
//! first login that MyOS runs from memory and nothing written is kept,
//! and how it is installed onto a disk.
//!
//! Before the first login it mounts a `tmpfs` on `/run`, as Linux has
//! one there at every boot: nothing there is kept to the next boot, and
//! `login` has where to put a session's runtime directory where the root
//! is the read-only image alone.
//!
//! Then, where a desktop is installed (its mark, `/var/lib/myos/desktop/boot`,
//! which `desktop install` writes in Debian's tree and `desktop remove`
//! removes), it runs `desktop boot` (`/usr/lib/myos/desktop`) and waits
//! for it: udev and seatd, which a desktop needs before anyone logs in
//! (`startDesktop`). Without the mark nothing of it runs; MyOS's own boot
//! never sees Debian's tree, so with Debian removed there is no mark.
//!
//! `login` (`app/bin/login.zig`) is started as user 0, in a process
//! group of its own, in `/`, with the terminal's type (`TERM`) as its
//! one variable: the person's environment, `/etc/environment` with what
//! a login sets, is login's to make, and is read again at every login.
//! Where MyOS runs from memory (its ISO's live system, which keeps
//! nothing) it is `login -f root`: root's session without a password, as
//! a Linux distribution's live ISO logs its user in. Everywhere else
//! login asks.
//!
//! `init --restarts N` (for tests) starts login again only N times, and
//! then ends with the last login's status (the person's shell's, when
//! there was a session). Another word is said on the console and passed
//! over.

const std = @import("std");
const u = @import("util");

const LOGIN = "/usr/lib/myos/login";

/// A `tmpfs` on `/run` at every boot, as Linux has it: what a running
/// system puts there (sockets, process IDs, the runtime directories) is
/// not kept to the next boot, and there is one on the read-only image too.
fn mountRun() void {
    const MS_NOSUID = 0x2;
    const MS_NODEV = 0x4;
    const rc = std.os.linux.syscall5(.mount, @intFromPtr("tmpfs"), @intFromPtr("/run"), @intFromPtr("tmpfs"), MS_NOSUID | MS_NODEV, @intFromPtr("mode=0755"));
    if (u.isErr(rc)) {
        u.complain("init", "/run", rc);
        return;
    }
    // `/var/lock` names it in Debian's tree, as Debian's boot makes it.
    _ = u.sys2(.mkdir, @intFromPtr("/run/lock"), 0o755);
    _ = u.sys2(.chmod, @intFromPtr("/run/lock"), 0o1777);
}

fn startLogin(automatic: bool) usize {
    while (true) {
        const pid = u.sys0(.fork);
        if (u.isErr(pid)) {
            u.print(2, "init: cannot start {s}: {s}\n", .{ LOGIN, u.message(u.errnoOf(pid)) });
            pause(1);
            continue;
        }
        if (pid == 0) {
            // A process group of its own, which login gives the terminal
            // to, and takes back from the person's shell after.
            _ = u.sys2(.setpgid, 0, 0);
            _ = u.sys1(.chdir, @intFromPtr("/"));
            const asked = [_:null]?[*:0]const u8{"login"};
            const root = [_:null]?[*:0]const u8{ "login", "-f", "root" };
            const argv: [*:null]const ?[*:0]const u8 = if (automatic) &root else &asked;
            const envp = [_:null]?[*:0]const u8{"TERM=vt100"};
            const rc = u.sys3(.execve, @intFromPtr(LOGIN), @intFromPtr(argv), @intFromPtr(&envp));
            u.print(2, "init: {s}: {s}\n", .{ LOGIN, u.message(u.errnoOf(rc)) });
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
/// its memory back. Before the first login, and before anything of
/// Debian's runs; waited for.
fn unpackSeed() void {
    var st: u.Stat = undefined;
    if (u.isErr(u.stat("/dev/seed", &st))) return;
    const argv = [_:null]?[*:0]const u8{"seed"};
    const raw = runFirst(SEED, &argv) orelse return;
    if (raw != 0) u.print(2, "init: {s} ended with status {d}: Debian's tree is not whole\n", .{ SEED, statusOf(raw) });
}

/// The program `path` run with `argv` and waited for, before the first
/// login. How it ended (0: well), as `wait4` says it; null if it could
/// not be started (said).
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
/// first login and waited for: what the programs started after it are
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
/// `userland remove --pending` does it, before the first login; waited for.
/// Only where the volume's own root is seen and has such a tree
/// (`u.userlandRemovalPending`).
fn finishRemoval() void {
    if (!u.userlandRemovalPending(USERLANDS)) return;
    const argv = [_:null]?[*:0]const u8{ "userland", "remove", "--pending" };
    const raw = runFirst(USERLAND, &argv) orelse return;
    if (raw != 0) u.print(2, "init: {s} remove --pending ended with status {d}: `userland remove debian` at the prompt goes on with it\n", .{ USERLAND, statusOf(raw) });
}

const DESKTOP = "/usr/lib/myos/desktop";
/// The mark `desktop install` leaves while a desktop is installed.
const DESKTOP_MARK = "/var/lib/myos/desktop/boot";

/// udev and seatd, where a desktop is installed: `desktop boot`, before
/// the first login and after `/run` is there (their sockets are in it);
/// waited for (seatd goes on in the background, and is collected here
/// when it ends).
fn startDesktop() void {
    var st: u.Stat = undefined;
    if (u.isErr(u.stat(DESKTOP_MARK, &st))) return;
    const argv = [_:null]?[*:0]const u8{ "desktop", "boot" };
    const raw = runFirst(DESKTOP, &argv) orelse return;
    if (raw != 0) u.print(2, "init: {s} boot ended with status {d}: the desktop may not start\n", .{ DESKTOP, statusOf(raw) });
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
    mountRun();
    startDesktop();
    const kept = u.rootKept();
    if (!kept) u.print(1, "MyOS runs from memory: nothing written here is kept when the machine stops. `myos-install` installs MyOS onto a disk.\n", .{});
    var session = startLogin(!kept);
    var quick_ends: u32 = 0;
    var started = now();
    while (true) {
        var raw: u32 = 0;
        const pid = u.sys4(.wait4, @bitCast(@as(isize, -1)), @intFromPtr(&raw), 0, 0);
        if (u.isErr(pid)) {
            if (u.errnoOf(pid) == 10) session = startLogin(!kept); // no children at all: should not happen
            continue;
        }
        if (pid != session) continue; // an orphan, collected
        const by_signal = raw & 0x7F != 0;
        const value = if (by_signal) raw & 0x7F else (raw >> 8) & 0xFF;
        if (restarts_left) |*left| {
            if (left.* == 0) {
                u.print(1, "init: the session ended (status {d}); done\n", .{value});
                return if (by_signal) 128 else @intCast(value);
            }
            left.* -= 1;
        }
        u.print(1, "init: the session ended ({s} {d}); a new login\n", .{ if (by_signal) "signal" else "status", value });
        // One that cannot even start is not restarted in a tight loop.
        quick_ends = if (now() - started < 2) quick_ends + 1 else 0;
        if (quick_ends >= 3) pause(2);
        session = startLogin(!kept);
        started = now();
    }
}

fn now() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = u.sys2(.clock_gettime, 1, @intFromPtr(&ts));
    return @intCast(ts.sec);
}
