//! `userland install debian`: Debian's smallest tree, brought from
//! Debian's own archive into a tree of its own on the state volume,
//! `/var/lib/myos/userlands/debian`, as MyOS's prompt sees it. A program
//! of the image's own (at `/usr/lib/myos/userland`, a path no package of
//! Debian's has, and `/usr/bin/userland`), static and without a C
//! library: nothing of Debian's is there to run before it is done.
//!
//! What is fetched is the list built into the image (`app/userlands/`,
//! made by `tools/userland-list` from the archive's `Packages` index at
//! the snapshot the seed is pinned to): each package's path below the
//! archive, its size and its SHA-256. The archive is
//! snapshot.debian.org at that snapshot, over plain HTTP
//! (`app/http_get.zig`): the checksums are the check, and a package
//! whose size or checksum differs is refused. An archive or a list at
//! an `https://` address is fetched over TLS, checked against the CA
//! bundle at `/etc/ssl/certs/ca-certificates.crt`, or the one
//! `SSL_CERT_FILE` names, as OpenSSL and curl take it.
//!
//! In three steps, each over every package before the next begins:
//!
//! 1. Fetch. Each `.deb` goes to `var/cache/apt/archives/partial/` in
//!    the tree, its SHA-256 taken as it comes, and is renamed into
//!    `var/cache/apt/archives/` once its size and checksum are right
//!    (where `apt` keeps what it fetched, and where `dpkg` takes it from
//!    in step 3). One already there is checked again and kept if it is
//!    right. A failed fetch is tried three times; a network that stays
//!    down stops it with what was fetched kept, so the next run fetches
//!    only the rest. A wrong package stops it before anything is
//!    unpacked.
//! 2. Unpack. As `debootstrap`'s first stage: the links of merged `/usr`
//!    first (`bin -> usr/bin` and the like, `deb.MERGED`), then each
//!    package's `data.tar` (`app/deb.zig`, `app/untar.zig`), with names
//!    below those links written below `usr/` (the unpacker never goes
//!    through a link); then `dpkg`'s empty database (`var/lib/dpkg/status`,
//!    `available`, `arch`, `info/`) and `debootstrap`'s `etc/fstab`, a
//!    comment that says it is not configured.
//!    Done once: a tree that has `var/lib/dpkg/status` was unpacked whole
//!    before, and is `dpkg`'s from then on (unpacking over what `dpkg`
//!    configured would undo it).
//! 3. Install, by Debian's own `dpkg` run in the tree (`installWithDpkg`),
//!    as `debootstrap`'s second stage: the tree entered with `chroot`,
//!    with `/proc`, `/sys`, `/dev` and `/dev/pts` mounted in it for as
//!    long as that takes. `dpkg` marked installed in its empty database,
//!    then `base-passwd`, `base-files`, `dpkg`, `libc6`, `perl-base`,
//!    `mawk` and `debconf` with `dpkg --force-depends --install`, one
//!    after the other; then every package `--unpack`ed from the cache and
//!    all of it configured (`--configure --pending`), with a
//!    `policy-rc.d` that starts no service. So the database and every
//!    maintainer script are `dpkg`'s own work, and nothing is taken on
//!    trust from step 2. It needs user 0; without, it is left out and
//!    said. What the tree's programs say goes to the tree's
//!    `var/log/bootstrap.log` (`LOG`), with a line on the terminal for
//!    each package unpacked and set up; one that fails shows the file's
//!    last lines.
//! 4. The tree's `etc/apt/sources.list` (the list's archive, the snapshot
//!    the packages were checked against), unless the tree has one.
//!    And, for the tree at its own place, MyOS's accounts carried into
//!    the tree's `etc` (`carryAccounts`): the accounts of MyOS's
//!    `/etc/passwd`, `/etc/shadow` and `/etc/group` that Debian's lack,
//!    and root's password where Debian's was never set (`root:*`), so the
//!    password that logs in on MyOS logs in on Debian too, as Debian's
//!    installer writes the one it was given. MyOS's own files are not
//!    changed, and stay as they are when Debian is removed.
//! 5. The volume's link `/var/lib/myos/userland` -> `userlands/debian`,
//!    made under another name and renamed: the kernel lays the tree it
//!    names over the root at the next boot (`src/kernel/fs/sysdisk.zig`).
//!    Nothing changes for what runs now: this prompt stays MyOS's own
//!    until the machine is started again. Only for the tree at its own
//!    place (not with `--root`).
//! 6. The packages out of the cache, by Debian's own `apt-get clean` in
//!    the tree (`aptClean`): last, so a run that stops before it finds
//!    what it fetched. One that fails leaves them, and is only said.
//!
//! A step that fails stops it there, and what the steps before left
//! stays: the packages in the cache; the unpacked tree; what `dpkg`
//! installed, which its database knows. The link is the last thing made,
//! so until every step is done MyOS boots as it did before. A second run
//! goes on from there: what is in the cache is checked and kept, a tree
//! unpacked whole is not unpacked again, `dpkg` passes over what it has
//! installed, sources that are there are kept; with the link in place
//! there is nothing to do.
//!
//! Cut off in step 3 (Ctrl+C, SIGTERM, the terminal gone), it does not
//! end before everything it started in the tree has: `dpkg` and what
//! that started run in a process group of their own, which is ended
//! (SIGTERM, SIGKILL after a while) and waited for until no process is
//! in it. A process that left the group (`setsid`) is found too: this
//! program is a subreaper for the step (`PR_SET_CHILD_SUBREAPER`), so
//! once its parent has ended it is this program's child, and it is ended
//! and collected the same way (`endAdopted`). Then the mounts are taken
//! away and the guards against services removed, as after any other end
//! of the step (`inTree`). In steps 1 and 2 nothing else runs, and the
//! signal ends the program. Ctrl+Z in step 3 stops the group with this
//! program, and `fg` or `bg` lets both go on (`onStop`).
//! One `userland install` works in a tree at a time (`lockTree`).
//!
//! `--archive URL` fetches from another copy of the archive (the tests'
//! server), `--list FILE` takes another list, `--root DIR` another tree
//! (the program runs on the host too, for trying it there). A list from
//! an address, `--list URL`, is fetched as the packages are (over plain
//! HTTP, or TLS for `https://`), and holds the checksums everything else is checked against: it
//! is taken only with its own SHA-256 given, `--sha256 HEX`, and checked
//! against that before it is read (without it, the command refuses; a
//! list that differs is refused, and nothing is done). `--sha256` checks
//! a list from a file too, where it is given.
//!
//! Run where Debian is the userland already (its `dpkg` is at
//! `/usr/bin/dpkg`; the volume's own root, with the tree and the link, is
//! not seen from there), it says so and does nothing.
//!
//! Run where no state volume is laid over the root (MyOS started from
//! its ISO, which runs from memory), it says so and does nothing: the
//! tree could not be kept there. MyOS is installed onto a disk first
//! (`myos-install`), and Debian from the system that starts from it.
//! (`--root DIR` names another place, and is not refused.)
//!
//! Exit status: 0 when every step there is was done (or was before), 1
//! when one failed (said why, and what is left), when another works in
//! the tree and under Debian itself, 2 for wrong arguments, 128 and the
//! signal's number when step 3 was cut off (130 for Ctrl+C).
//!
//! `userland remove debian` takes the tree away again: the volume's link
//! removed, the tree deleted, the room it took back on the volume.
//! Everything else on the volume stays: `/root` and `/home` are the
//! volume's own, and so is what MyOS itself wrote. It says what it will
//! delete and asks first (`--yes`: no question, for a script). Always
//! done from MyOS's own root, where the tree is a directory nothing runs
//! from (`remove`):
//!
//! 1. The tree's lock taken, as an install takes it (`lockTree`): a
//!    removal beside an install, an apt in the tree or another removal
//!    is refused. The question. What an install that was killed left
//!    mounted in the tree is taken away.
//! 2. The link removed, if it names the tree: from here on the next boot
//!    is MyOS's own.
//! 3. The tree renamed to `debian.removing` beside it: from here on
//!    there is no Debian tree, and an install would begin a new one (it
//!    is refused until the removal is done, so the room is there).
//! 4. Everything in it deleted (never through a link, never into
//!    something mounted there), the lock's file and its directories
//!    last, then the directory itself; the volume's free room said, and
//!    how much of it came back.
//!
//! Cut off (Ctrl+C, the power), it leaves one of three things, and the
//! same command finishes each: the tree without its link (as an install
//! leaves it before its last step: asked again, done from step 2), or
//! `debian.removing` (not asked again: gone on from step 4), or nothing.
//!
//! Under Debian itself (the tree laid over the root: the volume's own
//! root, with the link, is not seen, and a root cannot be deleted under
//! what runs from it) the removal is for the next boot: the question,
//! then the mark `/var/lib/myos/userland.remove` written in the tree
//! (`markForRemoval`). The kernel does not lay a tree over the root that
//! has it (`src/kernel/fs/sysdisk.zig`), so the next boot is MyOS's own,
//! and `init` runs `userland remove --pending` before the first shell,
//! which does the steps above without a question (it was asked), and
//! also finishes a `debian.removing` a cut left. Until the restart
//! nothing has changed, and deleting the mark keeps Debian. Not where
//! the command line names the userland (`userland=`): it would be made
//! again, empty, at every boot.
//!
//! Its exit status: 0 when the tree is gone (or was not there), or is
//! marked; 1 when the answer was no, when another works in the tree, or
//! something could not be deleted (said, and a second run goes on).

const std = @import("std");
const linux = std.os.linux;
const u = @import("util");
const untar = @import("untar");
const deb = @import("deb");
const accounts = @import("accounts");
const http = @import("http_get");

const USAGE =
    "usage: userland install debian [--archive URL] [--list FILE | --list URL --sha256 HEX] [--root DIR]\n" ++
    "       userland remove debian [--yes] [--root DIR]\n";
const DEFAULT_ROOT = "/var/lib/myos/userlands/debian";
const ARCHIVES = "var/cache/apt/archives";
const PARTIAL = ARCHIVES ++ "/partial";
/// `dpkg`'s database: there once the tree is unpacked whole.
const DPKG_STATUS = "var/lib/dpkg/status";
/// Where a package's `data.tar` is decompressed to, to be unpacked.
const DATA_TAR = PARTIAL ++ "/data.tar";
/// Tries of one package's fetch, and the pause between them.
const TRIES = 3;
const PAUSE_NS = 2 * std.time.ns_per_s;
/// The largest list read from a file.
const LIST_MAX = 1 << 20;

/// The list of the image's own Debian tree.
const DEBIAN_LIST = @embedFile("debian_list");

// Not on the stack: the client's buffers are 100 KiB, the reader's 72 KiB.
var client: http.Client = .{};
var reader: untar.Reader = undefined;
var unpacker: untar.Unpacker = undefined;
var copy_buf: [256 * 1024]u8 = undefined;
var list_buf: [LIST_MAX]u8 = undefined;
var url_buf: [http.URL_MAX]u8 = undefined;
var name_buf: [untar.PATH_MAX + 8]u8 = undefined;
var link_buf: [untar.PATH_MAX + 8]u8 = undefined;
var path_buf: [untar.PATH_MAX + 1]u8 = undefined;
var second_path_buf: [untar.PATH_MAX + 1]u8 = undefined;

const Args = struct {
    archive: ?[]const u8 = null,
    list: ?[*:0]const u8 = null,
    /// The SHA-256 the list must have (`--sha256`), as given.
    list_sha256: ?[]const u8 = null,
    root: [*:0]const u8 = DEFAULT_ROOT,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    // The CA bundle `https://` is checked against: another where
    // `SSL_CERT_FILE` names one, as OpenSSL and curl take it.
    for (init.environ.block.slice) |entry| {
        const e = u.span(entry orelse continue);
        if (std.mem.startsWith(u8, e, "SSL_CERT_FILE=") and e.len > "SSL_CERT_FILE=".len) client.ca_file = entry.? + "SSL_CERT_FILE=".len;
    }
    if (argv.len < 3) return usage();
    const removing = u.eql(u.span(argv[1]), "remove");
    if (!removing and !u.eql(u.span(argv[1]), "install")) return usage();
    // What `init` asks before the first shell: finish what was begun.
    if (removing and argv.len == 3 and u.eql(u.span(argv[2]), "--pending"))
        return remove(.{ .tree = DEFAULT_ROOT, .pending = true });
    if (!u.eql(u.span(argv[2]), "debian")) {
        u.print(2, "userland: '{s}' is not a userland known here (there is debian)\n", .{u.span(argv[2])});
        return 2;
    }
    var args: Args = .{};
    var yes = false;
    var i: usize = 3;
    while (i < argv.len) : (i += 1) {
        const a = u.span(argv[i]);
        if (removing and u.eql(a, "--yes")) {
            yes = true;
            continue;
        }
        if (i + 1 == argv.len) return usage();
        if (!removing and u.eql(a, "--archive")) {
            args.archive = u.span(argv[i + 1]);
        } else if (!removing and u.eql(a, "--list")) {
            args.list = argv[i + 1];
        } else if (!removing and u.eql(a, "--sha256")) {
            args.list_sha256 = u.span(argv[i + 1]);
        } else if (u.eql(a, "--root")) {
            args.root = argv[i + 1];
            // A tree of its own, never the system that runs: the
            // install mounts in it, enters it and takes the mounts away.
            if (std.mem.trimEnd(u8, u.span(args.root), "/").len == 0) {
                u.print(2, "userland: --root is a directory for the tree, not the root itself\n", .{});
                return 2;
            }
        } else return usage();
        i += 1;
    }
    if (removing) return remove(.{ .tree = args.root, .yes = yes });
    if (args.list_sha256) |hex| {
        if (args.list == null) return usage();
        if (parseSha256(hex) == null) {
            u.print(2, "userland: --sha256 {s}: not a SHA-256 (64 hexadecimal digits)\n", .{hex});
            return 2;
        }
    } else if (args.list) |list| if (isAddress(u.span(list))) {
        u.print(2, "userland: --list {s}: a list from an address is taken only with its SHA-256 (--sha256 HEX): it holds the checksums every package is checked against. Nothing was done.\n", .{u.span(list)});
        return 2;
    };
    return install(args);
}

fn usage() u8 {
    u.print(2, USAGE, .{});
    return 2;
}

fn install(args: Args) u8 {
    const list_text = if (args.list) |path| readList(path) orelse return 1 else DEBIAN_LIST;
    if (args.list_sha256) |hex| {
        const want = parseSha256(hex).?; // checked in `main`
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(list_text, &sum, .{});
        if (!std.mem.eql(u8, &sum, &want)) {
            u.print(2, "userland: {s}: its SHA-256 is {s}, --sha256 says {s}: the list is refused, and nothing was done\n", .{ u.span(args.list.?), &std.fmt.bytesToHex(sum, .lower), &std.fmt.bytesToHex(want, .lower) });
            return 1;
        }
    }
    // The list read through once: wrong lines are found before anything
    // is fetched.
    var count: usize = 0;
    var total: u64 = 0;
    var l = deb.List.init(list_text);
    while (true) {
        const p = l.next() catch |e| {
            u.print(2, "userland: the list, line {d}: {s}\n", .{ l.line, @errorName(e) });
            return 1;
        } orelse break;
        count += 1;
        total += p.size;
    }
    const archive = args.archive orelse l.archive orelse {
        u.print(2, "userland: the list names no archive, and none was given\n", .{});
        return 1;
    };
    if (count == 0) {
        u.print(2, "userland: the list has no packages\n", .{});
        return 1;
    }

    const own_place = u.eql(u.span(args.root), DEFAULT_ROOT);
    if (own_place) {
        // From the ISO, or a disk whose state is not there: the tree's
        // place is not on a volume, and nothing made there is kept.
        if (!u.rootKept()) {
            u.print(2, "userland: MyOS runs from memory here (no state volume is laid over the root), so Debian's tree could not be kept: nothing was done. Install MyOS onto a disk first (`myos-install`), start the machine from that disk, and run `userland install debian` there.\n", .{});
            return 1;
        }
        // Under Debian already: its tree is the root, and the volume's
        // own root, where the tree and the link are, is not seen.
        if (linux.errno(linux.faccessat(linux.AT.FDCWD, "/usr/bin/dpkg", linux.F_OK, 0)) == .SUCCESS) {
            u.print(2, "userland: Debian is the userland here already (its dpkg is at /usr/bin/dpkg): there is nothing to install. More of Debian comes with apt.\n", .{});
            return 1;
        }
        // Marked under Debian to be removed, and not removed yet: the
        // kernel does not lay it over the root as it is.
        if (exists(DEFAULT_ROOT ++ MARK)) {
            u.print(2, "userland: Debian's tree is marked to be removed ({s} is there), and MyOS starts without it. `userland remove debian` removes it; deleting that file keeps it, and it is the userland again from the next boot on. Nothing was done here.\n", .{DEFAULT_ROOT ++ MARK});
            return 1;
        }
        if (linked() and linux.errno(linux.faccessat(linux.AT.FDCWD, DEFAULT_ROOT ++ "/var/lib/dpkg/status", linux.F_OK, 0)) == .SUCCESS) {
            u.print(1, "userland: Debian is installed in {s}, and {s} names it: nothing to do. It is the userland from the next boot on (`reboot`).\n", .{ DEFAULT_ROOT, LINK });
            return 0;
        }
    }
    // A removal that was cut off: its rest holds the room a new tree needs.
    if (removingPath(args.root)) |rest| if (isDir(rest)) {
        u.print(2, "userland: a removal of Debian's tree was begun and not finished ({s} is there). `userland remove debian` finishes it; then install. Nothing was done here.\n", .{u.span(rest)});
        return 1;
    };

    if (!makePath(linux.AT.FDCWD, u.span(args.root))) return 1;
    const root_rc = linux.open(args.root, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(root_rc) != .SUCCESS) {
        u.complain("userland", u.span(args.root), root_rc);
        return 1;
    }
    const root: i32 = @intCast(root_rc);
    defer _ = linux.close(root);
    if (!makePath(root, PARTIAL)) return 1;
    // One install in a tree at a time; held until this program ends.
    if (!lockTree(root)) return 1;

    u.print(1, "userland: Debian's tree in {s}: {d} packages, {d} MiB, from {s}\n", .{ u.span(args.root), count, total >> 20, archive });
    if (freeBytes(root)) |free| u.print(1, "userland: the volume has {d} KiB free\n", .{free >> 10});
    if (!fetchAll(root, list_text, archive, count)) return 1;
    if (linux.errno(linux.faccessat(root, DPKG_STATUS, linux.F_OK, linux.AT.SYMLINK_NOFOLLOW)) == .SUCCESS) {
        u.print(1, "userland: the tree was unpacked before (it has {s}), and is dpkg's since: not unpacked again\n", .{DPKG_STATUS});
    } else {
        if (!unpackAll(root, list_text, count)) return 1;
        // The files on the disk before what says they are all there.
        linux.sync();
        if (!dpkgDatabase(root)) return 1;
    }
    linux.sync();
    switch (installWithDpkg(root, args.root, list_text, count)) {
        .done => {},
        .left_out => return 0,
        .cut => |sig| {
            // (On a line of its own: the cut may have come in the middle
            // of a line a program of the tree was writing.)
            u.print(2, "\nuserland: cut off (signal {d}). dpkg and everything it started in the tree were ended first, the mounts in the tree taken away and its start-stop-daemon put back. What was done stays, and dpkg's database knows how far it came: run `userland install debian` again to go on from it.{s}\n", .{ sig, if (own_place) " " ++ LINK ++ " is as it was." else "" });
            return 128 + @as(u8, @intCast(sig & 0x7f));
        },
        .failed => {
            u.print(2, "userland: stopped there. What was done stays: the packages in {s}, the unpacked tree, and what dpkg installed in it (its database knows). {s}Run `userland install debian` again to go on from it.\n", .{ ARCHIVES, if (own_place) "The tree is not the userland yet: " ++ LINK ++ " is as it was, and MyOS starts as before. " else "" });
            return 1;
        },
    }
    if (!aptSources(root, l.archive orelse archive)) return 1;
    if (own_place and !carryAccounts(root)) return 1;
    linux.sync();
    if (!own_place) {
        if (aptClean(root, args.root)) |status| return status;
        u.print(1, "userland: Debian is installed in {s}. It is not at {s}, so it is not made the userland.\n", .{ u.span(args.root), DEFAULT_ROOT });
        return 0;
    }
    if (!makeLink()) return 1;
    linux.sync();
    if (aptClean(root, args.root)) |status| return status;
    u.print(1, "userland: Debian is installed: {d} packages, by its own dpkg, in {s}. It is the userland from the next boot on ({s} -> {s}): what runs now, this prompt too, stays MyOS's own until then. `reboot` starts it.\n", .{ count, DEFAULT_ROOT, LINK, LINK_TARGET });
    return 0;
}

/// Step 6: the packages out of the cache, now that `dpkg` has installed
/// them (29 MiB of the seed's), by Debian's own `apt-get clean` in the
/// tree. Last, after the link: until then a second run takes up what a
/// first left with the packages it fetched, and does not fetch them
/// again. One that fails leaves them there, said, for `apt clean` to
/// remove later; nothing else changes. apt is told not to take its
/// locks (`Debug::NoLocking`): this program holds the cache's for it
/// (`lockTree`). Null when it is done or left; the exit status when it
/// was cut off (the rest is done).
fn aptClean(root: i32, root_path: [*:0]const u8) ?u8 {
    if (linux.errno(linux.faccessat(root, "usr/bin/apt-get", linux.X_OK, 0)) != .SUCCESS) {
        u.print(1, "userland: the tree has no usr/bin/apt-get: the packages stay in {s}\n", .{ARCHIVES});
        return null;
    }
    openLog(root);
    defer closeLog();
    step("userland: apt-get clean: the installed packages taken out of {s}\n", .{ARCHIVES});
    var a: Argv = .{};
    a.words(&.{ "/usr/bin/apt-get", "-o", "Debug::NoLocking=true", "clean" });
    onSignals(onCut);
    onStopSignal(onStop);
    const cleaned = inTree(root_path, a.end().?);
    onStopSignal(linux.SIG.DFL);
    onSignals(linux.SIG.DFL);
    const sig = cut.load(.seq_cst);
    if (sig != 0) {
        u.print(2, "\nuserland: cut off (signal {d}) in apt-get clean. Debian is installed; the packages it was installed from may be left in {s}, for `apt clean` to remove.\n", .{ sig, ARCHIVES });
        return 128 + @as(u8, @intCast(sig & 0x7f));
    }
    if (!cleaned) u.print(2, "userland: the packages stay in {s}, for `apt clean` to remove; Debian is installed all the same\n", .{ARCHIVES});
    return null;
}

/// Whether `--list`'s value is an address, not a file.
fn isAddress(list: []const u8) bool {
    return std.mem.indexOf(u8, list, "://") != null;
}

/// The SHA-256 written as 64 hexadecimal digits (either case), or null.
fn parseSha256(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch return null;
    return out;
}

/// A list given by `--list`: a file, or an address it is fetched from
/// (`http://`, as the packages are).
fn readList(path: [*:0]const u8) ?[]const u8 {
    if (isAddress(u.span(path))) return fetchList(u.span(path));
    const fd = u.open(path, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        u.complain("userland", u.span(path), fd);
        return null;
    }
    defer u.close(fd);
    var have: usize = 0;
    while (have < list_buf.len) {
        const n = u.read(fd, list_buf[have..]);
        if (u.isErr(n)) {
            if (u.errnoOf(n) == 4) continue;
            u.complain("userland", u.span(path), n);
            return null;
        }
        if (n == 0) return list_buf[0..have];
        have += n;
    }
    u.print(2, "userland: {s}: longer than {d} bytes\n", .{ u.span(path), LIST_MAX });
    return null;
}

/// What a list fetched by `--list` is written to: `list_buf`.
const ListSink = struct {
    have: usize = 0,

    pub fn begin(_: *ListSink, length: ?u64) bool {
        return if (length) |n| n <= LIST_MAX else true;
    }

    pub fn write(s: *ListSink, bytes: []const u8) bool {
        if (bytes.len > list_buf.len - s.have) return false;
        @memcpy(list_buf[s.have..][0..bytes.len], bytes);
        s.have += bytes.len;
        return true;
    }
};

/// A list given by `--list` as an address.
fn fetchList(url: []const u8) ?[]const u8 {
    var sink: ListSink = .{};
    _ = client.get(url, &sink) catch |e| {
        switch (e) {
            error.Sink => u.print(2, "userland: {s}: longer than {d} bytes\n", .{ url, LIST_MAX }),
            error.Status => u.print(2, "userland: {s}: the server answers {d}\n", .{ url, client.status }),
            else => u.print(2, "userland: {s}: {s}{s}\n", .{ url, describe(e), detail(e) }),
        }
        return null;
    };
    return list_buf[0..sink.have];
}

// Step 1: fetch.

fn fetchAll(root: i32, list_text: []const u8, archive: []const u8, count: usize) bool {
    var cached: usize = 0;
    var fetched: usize = 0;
    var bytes: u64 = 0;
    var l = deb.List.init(list_text);
    const started = u.nowNs();
    while (l.next() catch unreachable) |p| {
        switch (inCache(root, p)) {
            .right => {
                cached += 1;
                continue;
            },
            .missing => {},
            .wrong => u.print(1, "userland: {s}: the copy in the cache is not the right one; fetched again\n", .{p.fileName()}),
        }
        switch (fetch(root, archive, p)) {
            .done => {
                fetched += 1;
                bytes += p.size;
            },
            .refused => {
                u.print(2, "userland: {s} is refused, and nothing is unpacked: it was damaged on the way, or the list or the archive is not the right one\n", .{p.fileName()});
                return false;
            },
            .stopped => {
                u.print(2, "userland: stopped; nothing is unpacked\n", .{});
                return false;
            },
            .network => {
                const left = count - cached - fetched;
                u.print(2, "userland: {d} of {d} packages are in {s} ({d} fetched now, {d} from before), {d} still to fetch; nothing is unpacked. Run `userland install debian` again to fetch the rest: what is there is checked and kept.\n", .{ cached + fetched, count, ARCHIVES, fetched, cached, left });
                return false;
            },
        }
    }
    const ms = (u.nowNs() - started) / std.time.ns_per_ms;
    u.print(1, "userland: {d} packages fetched ({d} KiB) in {d}.{d:0>3} s, {d} in the cache already\n", .{ fetched, bytes >> 10, ms / 1000, ms % 1000, cached });
    return true;
}

const Cached = enum { right, missing, wrong };

/// Whether the package is in the cache, whole and right.
fn inCache(root: i32, p: deb.Package) Cached {
    const z = zpath2(&path_buf, ARCHIVES, p.fileName()) orelse return .missing;
    const rc = linux.openat(root, z, .{ .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return .missing;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var check: deb.Check = .init(p);
    var whole = true;
    while (true) {
        const n = linux.read(fd, &copy_buf, copy_buf.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS) whole = false;
        if (!whole or n == 0) break;
        if (!check.update(copy_buf[0..n])) break;
    }
    var sum: [32]u8 = undefined;
    if (whole and check.verdict(&sum) == .right) return .right;
    _ = linux.unlinkat(root, z, 0);
    return .wrong;
}

/// What the body of an answer is written to: the package's file in
/// `partial/`, checked as it comes.
const Sink = struct {
    fd: i32,
    check: deb.Check,
    /// What `Content-Length` said, when it is not the list's size.
    other_length: ?u64 = null,
    write_failed: usize = 0,

    pub fn begin(s: *Sink, length: ?u64) bool {
        if (!s.check.lengthOk(length)) {
            s.other_length = length;
            return false;
        }
        return true;
    }

    pub fn write(s: *Sink, bytes: []const u8) bool {
        if (!s.check.update(bytes)) return false;
        var done: usize = 0;
        while (done < bytes.len) {
            const rc = linux.write(s.fd, bytes[done..].ptr, bytes.len - done);
            if (linux.errno(rc) == .INTR) continue;
            if (linux.errno(rc) != .SUCCESS or rc == 0) {
                s.write_failed = rc;
                return false;
            }
            done += rc;
        }
        return true;
    }
};

const Fetched = enum { done, refused, stopped, network };

/// One package from the archive into the cache: under a temporary name
/// until it is whole and right.
fn fetch(root: i32, archive: []const u8, p: deb.Package) Fetched {
    const name = p.fileName();
    const url = std.fmt.bufPrint(&url_buf, "{s}{s}{s}", .{ archive, if (std.mem.endsWith(u8, archive, "/")) "" else "/", p.path }) catch {
        u.print(2, "userland: {s}: the address is too long\n", .{name});
        return .stopped;
    };
    const partial = zpath2(&path_buf, PARTIAL, name) orelse return .stopped;
    var tries: usize = 0;
    while (true) {
        tries += 1;
        const rc = linux.openat(root, partial, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644);
        if (linux.errno(rc) != .SUCCESS) {
            u.complain("userland", name, rc);
            return .stopped;
        }
        const fd: i32 = @intCast(rc);
        var sink: Sink = .{ .fd = fd, .check = .init(p) };
        var result = client.get(url, &sink);
        const synced = linux.fsync(fd);
        _ = linux.close(fd);
        var sum: [32]u8 = undefined;
        const verdict = sink.check.verdict(&sum);
        // A body that ended early with no length said: cut off on the way.
        if (result) |_| {
            if (verdict == .too_short) result = error.Truncated;
        } else |_| {}
        if (result) |_| {
            if (verdict != .right) {
                if (verdict == .too_long) {
                    u.print(2, "userland: {s}: longer than the list's {d} bytes\n", .{ name, p.size });
                    return removeRefused(root, partial);
                }
                if (verdict != .wrong_sum) {
                    u.print(2, "userland: {s}: {d} bytes came, the list says {d}\n", .{ name, sink.check.got, p.size });
                    return removeRefused(root, partial);
                }
                u.print(2, "userland: {s}: its SHA-256 is {s}, the list says {s}\n", .{ name, &std.fmt.bytesToHex(sum, .lower), &std.fmt.bytesToHex(p.sha256, .lower) });
                return removeRefused(root, partial);
            }
            if (linux.errno(synced) != .SUCCESS) {
                u.complain("userland", name, synced);
                return removeStopped(root, partial);
            }
            const final = zpath2(&second_path_buf, ARCHIVES, name) orelse return removeStopped(root, partial);
            const renamed = linux.renameat(root, partial, root, final);
            if (linux.errno(renamed) != .SUCCESS) {
                u.complain("userland", name, renamed);
                return removeStopped(root, partial);
            }
            u.print(1, "userland: fetched {s} ({d} KiB)\n", .{ name, p.size >> 10 });
            return .done;
        } else |e| {
            // What the package itself is wrong in: not tried again.
            if (e == error.Sink) {
                if (sink.other_length) |len| {
                    u.print(2, "userland: {s}: the archive says it is {d} bytes, the list {d}\n", .{ name, len, p.size });
                } else if (sink.check.over) {
                    u.print(2, "userland: {s}: longer than the list's {d} bytes\n", .{ name, p.size });
                } else {
                    u.complain("userland", name, sink.write_failed);
                    return removeStopped(root, partial);
                }
                return removeRefused(root, partial);
            }
            if (e == error.Status and client.status < 500) {
                u.print(2, "userland: {s}: the archive answers {d}\n", .{ url, client.status });
                _ = linux.unlinkat(root, partial, 0);
                return .stopped;
            }
            if (e == error.NotHttp or e == error.BadUrl or e == error.BadRedirect or e == error.Chunked or e == error.Downgrade or e == error.NoBundle or e == error.HostMismatch or e == error.Untrusted) {
                u.print(2, "userland: {s}: {s}{s}\n", .{ url, describe(e), detail(e) });
                _ = linux.unlinkat(root, partial, 0);
                return .stopped;
            }
            u.print(2, "userland: {s}: {s}{s}{s}\n", .{ name, describe(e), detail(e), if (tries < TRIES) "; trying again" else "" });
            if (tries >= TRIES) {
                _ = linux.unlinkat(root, partial, 0);
                return .network;
            }
            u.sleepNs(PAUSE_NS * tries);
        }
    }
}

fn removeRefused(root: i32, partial: [*:0]const u8) Fetched {
    _ = linux.unlinkat(root, partial, 0);
    return .refused;
}

fn removeStopped(root: i32, partial: [*:0]const u8) Fetched {
    _ = linux.unlinkat(root, partial, 0);
    return .stopped;
}

var detail_buf: [256]u8 = undefined;

/// What more the client knows of a failure: what TLS said, or which
/// bundle could not be read.
fn detail(e: http.Error) []const u8 {
    return switch (e) {
        error.Untrusted, error.Tls => if (client.tls_error.len == 0) "" else std.fmt.bufPrint(&detail_buf, " ({s})", .{client.tls_error}) catch "",
        error.NoBundle => std.fmt.bufPrint(&detail_buf, " ({s})", .{u.span(client.ca_file)}) catch "",
        else => "",
    };
}

fn describe(e: http.Error) []const u8 {
    return switch (e) {
        error.BadUrl => "not an address that can be fetched",
        error.NotHttp => "only http:// and https:// are spoken here",
        error.Downgrade => "a redirect from https:// to http://, which is not followed",
        error.NoBundle => "the CA bundle cannot be read, or holds no certificate",
        error.HostMismatch => "the server's certificate is not for this host",
        error.Untrusted => "the server's certificate is not vouched for by the CA bundle",
        error.Tls => "TLS failed",
        error.NoSuchName => "no such host",
        error.NoAnswer => "no name server answered",
        error.Connect => "no connection could be made",
        error.Send => "the request could not be sent",
        error.Timeout => "nothing came for 30 s",
        error.Read => "the connection could not be read",
        error.Truncated => "the connection closed before all of it came",
        error.BadAnswer => "that is no HTTP answer",
        error.Chunked => "an answer in chunks, which was not asked for",
        error.Status => "the archive answered with an error",
        error.BadRedirect => "a redirect that goes nowhere, or too many",
        error.Sink => "it could not be written",
    };
}

// Step 2: unpack.

fn unpackAll(root: i32, list_text: []const u8, count: usize) bool {
    if (!mergedUsr(root)) return false;
    const started = u.nowNs();
    unpacker = .{ .root = root, .src = -1, .buf = &copy_buf, .options = .{ .owners = linux.geteuid() == 0, .prefix = "userland" } };
    var l = deb.List.init(list_text);
    var n: usize = 0;
    while (l.next() catch unreachable) |p| {
        n += 1;
        if (!unpackOne(root, p)) {
            u.print(2, "userland: unpacked {d} of {d} packages; the tree is not whole, and the next run unpacks them all again\n", .{ n - 1, count });
            return false;
        }
    }
    const c = unpacker.counts;
    if (c.devices + c.unknown + c.xattrs + c.mount_points != 0)
        u.print(1, "userland: not made: {d} device nodes and FIFOs, {d} members of other types; {d} extended attributes not kept; {d} directories with something mounted on them left as they are\n", .{ c.devices, c.unknown, c.xattrs, c.mount_points });
    if (c.problems != 0) {
        u.print(2, "userland: {d} things could not be unpacked; the tree is not whole, and the next run unpacks it again\n", .{c.problems});
        return false;
    }
    const ms = (u.nowNs() - started) / std.time.ns_per_ms;
    u.print(1, "userland: unpacked {d} packages: {d} files ({d} MiB), {d} directories, {d} symbolic links, {d} hard links, in {d}.{d:0>3} s\n", .{ count, c.files, c.bytes >> 20, c.directories, c.symlinks, c.hard_links, ms / 1000, ms % 1000 });
    return true;
}

/// The links of merged `/usr`, before anything is unpacked, as
/// `debootstrap` makes them: `bin -> usr/bin`, with `usr/bin` made.
fn mergedUsr(root: i32) bool {
    if (!makePath(root, "usr")) return false;
    for (deb.MERGED) |d| {
        const usr_d = zpath2(&path_buf, "usr", d) orelse return false;
        const made = linux.mkdirat(root, usr_d, 0o755);
        if (linux.errno(made) != .SUCCESS and linux.errno(made) != .EXIST) {
            u.complain("userland", "usr directory", made);
            return false;
        }
        const name = zpath1(&second_path_buf, d) orelse return false;
        const target = zpath2(&path_buf, "usr", d) orelse return false;
        const rc = linux.symlinkat(target, root, name);
        if (linux.errno(rc) == .EXIST) {
            // Right if it is the link already (a second run).
            var buf: [32]u8 = undefined;
            const n = linux.readlinkat(root, name, &buf, buf.len);
            if (linux.errno(n) == .SUCCESS and std.mem.eql(u8, buf[0..n], std.mem.span(target))) continue;
            u.print(2, "userland: /{s} is in the tree and is not the link to usr/{s}\n", .{ d, d });
            return false;
        }
        if (linux.errno(rc) != .SUCCESS) {
            u.complain("userland", d, rc);
            return false;
        }
    }
    return true;
}

/// One package's `data.tar` onto the tree.
fn unpackOne(root: i32, p: deb.Package) bool {
    const name = p.fileName();
    const z = zpath2(&path_buf, ARCHIVES, name) orelse return false;
    const rc = linux.openat(root, z, .{ .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", name, rc);
        return false;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const len: usize = @intCast(p.size);
    const mapped = linux.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (linux.errno(mapped) != .SUCCESS) {
        u.complain("userland", name, mapped);
        return false;
    }
    const bytes = @as([*]const u8, @ptrFromInt(mapped))[0..len];
    defer _ = linux.munmap(bytes.ptr, len);
    const d = deb.openDeb(bytes) catch |e| {
        u.print(2, "userland: {s}: {s}\n", .{ name, @errorName(e) });
        return false;
    };

    const tar_rc = linux.openat(root, DATA_TAR, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(tar_rc) != .SUCCESS) {
        u.complain("userland", DATA_TAR, tar_rc);
        return false;
    }
    const tar: i32 = @intCast(tar_rc);
    defer {
        _ = linux.close(tar);
        _ = linux.unlinkat(root, DATA_TAR, 0);
    }
    _ = deb.decompress(d.data_compression, d.data, tar, &copy_buf, deb.DATA_MAX) catch |e| {
        u.print(2, "userland: {s}: its data.tar: {s}\n", .{ name, @errorName(e) });
        return false;
    };

    unpacker.src = tar;
    unpacker.checked_len = null;
    for ([_]bool{ false, true }) |second| {
        reader = .{ .fd = tar };
        while (true) {
            const m = reader.next() catch |e| {
                u.print(2, "userland: {s}: its data.tar, at byte {d}: {s}\n", .{ name, reader.offset, @errorName(e) });
                return false;
            } orelse break;
            const merged = mergedMember(m) orelse continue;
            if (second) unpacker.finishDirectory(merged) else unpacker.member(merged);
        }
    }
    return true;
}

/// A member as it is unpacked in a tree of merged `/usr`; null if it is
/// one of the links themselves.
fn mergedMember(m: untar.Member) ?untar.Member {
    var r = m;
    switch (deb.mergedName(m.name, &name_buf)) {
        .skip => return null,
        .name => |n| r.name = n,
    }
    if (m.kind == .hard_link) switch (deb.mergedName(m.link, &link_buf)) {
        .skip => return null,
        .name => |n| r.link = n,
    };
    return r;
}

/// `dpkg`'s database, empty, as `debootstrap`'s first stage leaves it:
/// what `dpkg` needs to install the first package; and the `etc/fstab`
/// that stage writes where the tree has none, which says it is not
/// configured (no package has one: it is the machine's). What is there
/// is kept.
fn dpkgDatabase(root: i32) bool {
    if (!makePath(root, "var/lib/dpkg/info") or !makePath(root, "etc")) return false;
    // `status` last: it is what says the tree was unpacked whole.
    const files = [_]struct { [*:0]const u8, []const u8 }{
        .{ "etc/fstab", "# UNCONFIGURED FSTAB FOR BASE SYSTEM\n" },
        .{ "var/lib/dpkg/available", "" },
        .{ "var/lib/dpkg/arch", "amd64\n" },
        .{ DPKG_STATUS, "" },
    };
    for (files) |f| {
        const rc = linux.openat(root, f[0], .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644);
        if (linux.errno(rc) == .EXIST) continue;
        if (linux.errno(rc) != .SUCCESS) {
            u.complain("userland", u.span(f[0]), rc);
            return false;
        }
        const ok = u.writeAll(rc, f[1]);
        _ = linux.close(@intCast(rc));
        if (!ok) {
            u.print(2, "userland: {s}: could not be written\n", .{u.span(f[0])});
            return false;
        }
    }
    return true;
}

// Step 3: install, by `dpkg`.

const Installed = union(enum) {
    done,
    left_out,
    failed,
    /// Cut off by this signal, and everything of the step ended.
    cut: u32,
};

/// apt's own lock on its cache of packages, taken as apt takes it (a
/// record lock on the whole file): a second `userland install` in the
/// same tree, or an apt fetching there, finds it held.
const TREE_LOCK = ARCHIVES ++ "/lock";

/// Whether this program has the tree to itself. The lock goes when the
/// program ends, however it ends; its descriptor stays open until then.
fn lockTree(root: i32) bool {
    const rc = linux.openat(root, TREE_LOCK, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o640);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", TREE_LOCK, rc);
        return false;
    }
    const whole = linux.Flock{ .type = linux.F.WRLCK, .whence = 0, .start = 0, .len = 0, .pid = 0, ._unused = {} };
    const locked = linux.fcntl(@intCast(rc), linux.F.SETLK, @intFromPtr(&whole));
    switch (linux.errno(locked)) {
        .SUCCESS => return true,
        .AGAIN, .ACCES => u.print(2, "userland: another `userland` (or an apt) works in this tree now: it holds {s}. Nothing was done here; run this again when that one has ended.\n", .{TREE_LOCK}),
        else => u.complain("userland: lock", TREE_LOCK, locked),
    }
    _ = linux.close(@intCast(rc));
    return false;
}

/// The signal that cut the step off (0: none), and the process group of
/// what runs in the tree now (0: nothing). Both are the handler's too.
var cut = std.atomic.Value(u32).init(0);
var tree_group = std.atomic.Value(i32).init(0);

/// The signals that end the step: Ctrl+C, `kill`, the terminal gone.
const CUT_SIGNALS = [_]linux.SIG{ .INT, .TERM, .HUP };

/// How long what runs in the tree has to end after SIGTERM before it
/// is killed, and how long a killed one is waited for.
const GRACE_NS = 5 * std.time.ns_per_s;
const KILLED_NS = 30 * std.time.ns_per_s;

fn signalGroup(group: i32, sig: u32) usize {
    return u.sys2(.kill, @bitCast(-@as(isize, group)), sig);
}

/// A handler, not "ignore": what is started in the tree does not
/// inherit it. It notes the signal and tells the tree's programs to
/// end at once, so a wait for them that began meanwhile still returns.
fn onCut(sig: linux.SIG) callconv(.c) void {
    _ = cut.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
    const group = tree_group.load(.seq_cst);
    if (group != 0) {
        _ = signalGroup(group, @backingInt(linux.SIG.TERM));
        _ = signalGroup(group, @backingInt(linux.SIG.CONT));
    }
}

fn onSignals(handler: ?linux.Sigaction.handler_fn) void {
    const act = linux.Sigaction{ .handler = .{ .handler = handler }, .mask = std.mem.zeroes(linux.sigset_t), .flags = 0 };
    for (CUT_SIGNALS) |sig| _ = linux.sigaction(sig, &act, null);
}

/// Ctrl+Z (SIGTSTP) while the tree's programs run: they are stopped
/// with this program, which the terminal's signal reaches alone (their
/// group is not the foreground one), and go on with it at `fg` or `bg`
/// (SIGCONT, which ends the stop here).
fn onStop(_: linux.SIG) callconv(.c) void {
    const group = tree_group.load(.seq_cst);
    if (group != 0) _ = signalGroup(group, @backingInt(linux.SIG.STOP));
    _ = linux.kill(linux.getpid(), .STOP);
    if (group != 0) _ = signalGroup(group, @backingInt(linux.SIG.CONT));
}

fn onStopSignal(handler: ?linux.Sigaction.handler_fn) void {
    const act = linux.Sigaction{ .handler = .{ .handler = handler }, .mask = std.mem.zeroes(linux.sigset_t), .flags = 0 };
    _ = linux.sigaction(.TSTP, &act, null);
}

/// Whether no process is in the group any more: `kill` finds none. A
/// process whose parent ended is still in its group (this program's
/// child now), so this covers those as well as dpkg's own children.
fn groupGone(group: i32) bool {
    return linux.errno(signalGroup(group, 0)) == .SRCH;
}

fn waitGone(group: i32, ns: u64) bool {
    const from = u.nowNs();
    while (true) {
        // Those of the group adopted here (`installWithDpkg`) that have
        // ended: collected, as a zombie is still in its group on Linux.
        _ = collectEnded();
        if (groupGone(group)) return true;
        if (u.nowNs() - from > ns) return false;
        u.sleepNs(20 * std.time.ns_per_ms);
    }
}

/// Collect every child of this program that has ended; whether it has
/// children left at all.
fn collectEnded() bool {
    while (true) {
        var status: i32 = 0;
        const rc = linux.wait4(-1, &status, linux.W.NOHANG, null);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return false; // ECHILD: none
        if (rc == 0) return true;
    }
}

/// `sig` to each child of this program; how many there were.
fn signalChildren(sig: linux.SIG) usize {
    const me = linux.getpid();
    const fd_rc = linux.open("/proc", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return 0;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var n: usize = 0;
    var buf: [4096]u8 align(8) = undefined;
    while (true) {
        const len = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(len) != .SUCCESS or len == 0) break;
        var at: usize = 0;
        while (at < len) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
            at += reclen;
            const pid = std.fmt.parseInt(i32, name, 10) catch continue;
            if (parentOf(pid) != me) continue;
            _ = linux.kill(pid, sig);
            n += 1;
        }
    }
    return n;
}

/// The parent of process `pid`, from `/proc/<pid>/stat` ("pid (comm) S
/// ppid ..."); 0 if it cannot be read.
fn parentOf(pid: i32) i32 {
    var name: [32]u8 = undefined;
    const path = u.bufZ(&name, "/proc/{d}/stat", .{pid}) catch return 0;
    const rc = linux.open(path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return 0;
    defer _ = linux.close(@intCast(rc));
    var stat: [512]u8 = undefined;
    const len = linux.read(@intCast(rc), &stat, stat.len);
    if (linux.errno(len) != .SUCCESS) return 0;
    const close = std.mem.lastIndexOfScalar(u8, stat[0..len], ')') orelse return 0;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 .. len], ' ');
    _ = fields.next() orelse return 0; // the state
    return std.fmt.parseInt(i32, fields.next() orelse return 0, 10) catch 0;
}

/// What the tree's programs left outside their group: a process that
/// left it (`setsid`, a session of its own) is not ended with the group,
/// and once its parent has ended it is this program's child (a subreaper
/// for the step, `installWithDpkg`). Each is told to end, killed if it
/// has not after `GRACE_NS`, and collected; what it leaves in turn comes
/// here and is ended the same way, until this program has no child.
fn endAdopted(name: []const u8) void {
    const from = u.nowNs();
    var said = false;
    while (collectEnded()) {
        const waited = u.nowNs() - from;
        if (waited > GRACE_NS + KILLED_NS) {
            u.print(2, "userland: something {s} started in the tree outside its process group still runs {d} s after it was killed\n", .{ name, KILLED_NS / std.time.ns_per_s });
            return;
        }
        if (!said and cut.load(.seq_cst) == 0) {
            u.print(2, "userland: {s} in the tree left something running there outside its process group: it is ended too\n", .{name});
            said = true;
        }
        if (waited > GRACE_NS) {
            _ = signalChildren(.KILL);
        } else {
            _ = signalChildren(.TERM);
            _ = signalChildren(.CONT);
        }
        u.sleepNs(20 * std.time.ns_per_ms);
    }
}

/// Nothing of the group runs when this returns: what its first program
/// left behind is told to end, killed if it has not after `GRACE_NS`,
/// and waited for; then what it left outside the group (`endAdopted`).
fn endGroup(group: i32, name: []const u8) void {
    endGroupItself(group, name);
    endAdopted(name);
}

fn endGroupItself(group: i32, name: []const u8) void {
    // Ended, and its parent with it: a moment until it is collected.
    if (waitGone(group, 500 * std.time.ns_per_ms)) return;
    if (cut.load(.seq_cst) == 0) u.print(2, "userland: {s} in the tree ended and left something running there: it is ended too\n", .{name});
    _ = signalGroup(group, @backingInt(linux.SIG.TERM));
    _ = signalGroup(group, @backingInt(linux.SIG.CONT));
    if (waitGone(group, GRACE_NS)) return;
    _ = signalGroup(group, @backingInt(linux.SIG.KILL));
    if (waitGone(group, KILLED_NS)) return;
    u.print(2, "userland: something {s} started in the tree (process group {d}) still runs {d} s after it was killed\n", .{ name, group, KILLED_NS / std.time.ns_per_s });
}

/// What a program run in the tree is given: Debian's own places, and
/// no questions asked of anyone (`debootstrap` sets the two `DEB*`).
const TREE_ENV = [_:null]?[*:0]const u8{
    "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    "DEBIAN_FRONTEND=noninteractive",
    "DEBCONF_NONINTERACTIVE_SEEN=true",
    "LC_ALL=C",
    "HOME=/root",
};

/// The kernel's filesystems a tree entered with `chroot` needs, in the
/// order they are mounted (and taken away again, last first).
const TREE_MOUNTS = [_]struct { dir: []const u8, kind: [*:0]const u8 }{
    .{ .dir = "proc", .kind = "proc" },
    .{ .dir = "sys", .kind = "sysfs" },
    .{ .dir = "dev", .kind = "devtmpfs" },
    .{ .dir = "dev/pts", .kind = "devpts" },
    .{ .dir = "dev/shm", .kind = "tmpfs" },
};

/// The arguments of one `dpkg` run: every package of the largest list
/// (`ARGS_MAX`), each by its path in the cache.
const ARGS_MAX = 1024;
var arg_text: [128 * 1024]u8 = undefined;
var arg_ptrs: [ARGS_MAX + 1]?[*:0]const u8 = undefined;

const Argv = struct {
    n: usize = 0,
    used: usize = 0,
    full: bool = false,

    fn add(a: *Argv, comptime fmt: []const u8, args: anytype) void {
        if (a.n == ARGS_MAX) {
            a.full = true;
            return;
        }
        const s = u.bufZ(arg_text[a.used..], fmt, args) catch {
            a.full = true;
            return;
        };
        arg_ptrs[a.n] = s.ptr;
        a.n += 1;
        a.used += s.len + 1;
    }

    fn words(a: *Argv, list: []const []const u8) void {
        for (list) |w| a.add("{s}", .{w});
    }

    fn end(a: *Argv) ?[*:null]const ?[*:0]const u8 {
        if (a.full) {
            u.print(2, "userland: more packages than one run of dpkg is given here ({d})\n", .{ARGS_MAX});
            return null;
        }
        arg_ptrs[a.n] = null;
        return @ptrCast(&arg_ptrs);
    }
};

/// Debian's own `dpkg`, run in the tree, installing every package from
/// the cache again and configuring it, as `debootstrap`'s second stage
/// (`second_stage_install`): what the head of this file says of step 3.
///
/// A signal that would end this program (`CUT_SIGNALS`) ends the step
/// instead: what runs in the tree is ended and waited for, and the
/// step's own way out takes the mounts away and puts the guards back,
/// before anything is said and the program ends.
fn installWithDpkg(root: i32, root_path: [*:0]const u8, list_text: []const u8, count: usize) Installed {
    // What the tree's programs leave when they end is this program's to
    // collect and to end (`endAdopted`), not `init`'s.
    _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0);
    onSignals(onCut);
    onStopSignal(onStop);
    const result = dpkgStep(root, root_path, list_text, count);
    onStopSignal(linux.SIG.DFL);
    onSignals(linux.SIG.DFL);
    const sig = cut.load(.seq_cst);
    return if (sig != 0) .{ .cut = sig } else result;
}

fn dpkgStep(root: i32, root_path: [*:0]const u8, list_text: []const u8, count: usize) Installed {
    if (linux.geteuid() != 0) {
        u.print(1, "userland: Debian's packages are unpacked in {s}; left out, as it needs user 0 (chroot, and the mounts in the tree): Debian's own dpkg installing and configuring each of them there\n", .{u.span(root_path)});
        return .left_out;
    }
    if (linux.errno(linux.faccessat(root, "usr/bin/dpkg", linux.X_OK, 0)) != .SUCCESS) {
        u.print(2, "userland: the tree has no usr/bin/dpkg to install its packages with: the list is not of a Debian that installs itself\n", .{});
        return .failed;
    }
    const dpkg_package = deb.find(list_text, "dpkg") orelse {
        u.print(2, "userland: the list has no dpkg\n", .{});
        return .failed;
    };
    const started = u.nowNs();

    var mounted: [TREE_MOUNTS.len]bool = @splat(false);
    defer for (0..TREE_MOUNTS.len) |k| {
        const i = TREE_MOUNTS.len - 1 - k;
        if (!mounted[i]) continue;
        const z = u.bufZ(&path_buf, "{s}/{s}", .{ u.span(root_path), TREE_MOUNTS[i].dir }) catch continue;
        const rc = linux.umount2(z.ptr, 0);
        if (linux.errno(rc) != .SUCCESS) u.complain("userland: umount", z, rc);
    };
    for (TREE_MOUNTS, 0..) |m, i| {
        if (!makePath(root, m.dir)) return .failed;
        const z = u.bufZ(&path_buf, "{s}/{s}", .{ u.span(root_path), m.dir }) catch return .failed;
        const rc = linux.mount(m.kind, z.ptr, m.kind, 0, 0);
        // Mounted there already: a run before this one was cut off.
        if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .BUSY) {
            u.complain("userland: mount", z, rc);
            return .failed;
        }
        mounted[i] = true;
    }

    openLog(root);
    defer closeLog();
    step("userland: Debian's own dpkg installs the {d} packages in the tree\n", .{count});
    {
        var a: Argv = .{};
        a.words(&.{"/usr/sbin/ldconfig"});
        if (!inTree(root_path, a.end() orelse return .failed)) return .failed;
    }

    // dpkg in its own database, while that is empty.
    if (!feignDpkg(root, dpkg_package.version)) return .failed;

    // base-files asks for an awk before mawk's own script names one: a
    // link until then (one a run that was cut off left is this one too).
    var awk_buf: [8]u8 = undefined;
    const awk_rc = linux.symlinkat("mawk", root, "usr/bin/awk");
    const awk_len = linux.readlinkat(root, "usr/bin/awk", &awk_buf, awk_buf.len);
    const made_awk = linux.errno(awk_rc) == .SUCCESS or
        (linux.errno(awk_len) == .SUCCESS and std.mem.eql(u8, awk_buf[0..awk_len], "mawk"));
    for (deb.CORE) |name| {
        const p = deb.find(list_text, name) orelse continue;
        if (made_awk and u.eql(name, "mawk")) _ = linux.unlinkat(root, "usr/bin/awk", 0);
        var a: Argv = .{};
        a.words(&.{ "/usr/bin/dpkg", "--force-depends", "--install" });
        a.add("/{s}/{s}", .{ ARCHIVES, p.fileName() });
        step("userland: dpkg --force-depends --install {s}\n", .{name});
        if (!inTree(root_path, a.end() orelse return .failed)) return .failed;
    }

    {
        var a: Argv = .{};
        a.words(&.{ "/usr/bin/dpkg", "--force-depends", "--skip-same-version", "--unpack" });
        var l = deb.List.init(list_text);
        while (l.next() catch unreachable) |p| a.add("/{s}/{s}", .{ ARCHIVES, p.fileName() });
        step("userland: dpkg --force-depends --skip-same-version --unpack, every package\n", .{});
        if (!inTree(root_path, a.end() orelse return .failed)) return .failed;
    }

    // No service is started by a package's script: nothing here runs
    // them, and the tree is not the system yet.
    const guarded = guardServices(root);
    defer unguardServices(root);
    if (!guarded) return .failed;
    {
        var a: Argv = .{};
        a.words(&.{ "/usr/bin/dpkg", "--configure", "--pending", "--force-configure-any", "--force-depends" });
        step("userland: dpkg --configure --pending --force-configure-any --force-depends\n", .{});
        if (!inTree(root_path, a.end() orelse return .failed)) return .failed;
    }
    const ms = (u.nowNs() - started) / std.time.ns_per_ms;
    step("userland: dpkg installed and configured {d} packages in {d}.{d:0>3} s\n", .{ count, ms / 1000, ms % 1000 });
    if (output.log >= 0) u.print(1, "userland: what dpkg said, {d} lines ({d} of them warnings, {d} packages set up), is in {s}/{s}\n", .{ output.lines, output.warnings, output.set_up, std.mem.trimEnd(u8, u.span(root_path), "/"), LOG });
    return .done;
}

/// A program run in the tree: a child that enters it with `chroot`, its
/// input empty. Whether it ended with status 0 (said, if not).
///
/// It is the first of a process group of its own, which everything it
/// starts is in: the group is what a cut ends (`onCut`), and nothing of
/// it runs when this returns (`endGroup`), a cut or not. So Ctrl+C at
/// the terminal reaches this program alone, not dpkg, which would take
/// it for one script's failure and go on with the next package. The
/// group is not the terminal's foreground one: its programs write to
/// the terminal as before, and with SIGTTIN and SIGTTOU ignored a read
/// from it fails (their input is empty as it is) and a change of its
/// settings is done, where either would stop them otherwise.
fn inTree(root_path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) bool {
    const name = u.span(argv[0].?);
    if (cut.load(.seq_cst) != 0) return false;
    // What it says, read here (`take`): into the log, and a line for
    // each package onto the terminal.
    var out: [2]i32 = .{ -1, -1 };
    const piped = linux.pipe2(&out, .{ .CLOEXEC = true });
    if (linux.errno(piped) != .SUCCESS) {
        u.complain("userland: pipe", name, piped);
        return false;
    }
    output.tail_len = 0;
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        u.complain("userland: fork", name, forked);
        _ = linux.close(out[0]);
        _ = linux.close(out[1]);
        return false;
    }
    if (forked == 0) {
        _ = linux.setpgid(0, 0);
        onSignals(linux.SIG.DFL);
        onStopSignal(linux.SIG.DFL);
        const ign = linux.Sigaction{ .handler = .{ .handler = linux.SIG.IGN }, .mask = std.mem.zeroes(linux.sigset_t), .flags = 0 };
        for ([_]linux.SIG{ .TTIN, .TTOU }) |sig| _ = linux.sigaction(sig, &ign, null);
        _ = linux.dup2(out[1], 1);
        _ = linux.dup2(out[1], 2);
        var rc = linux.chroot(root_path);
        if (linux.errno(rc) == .SUCCESS) rc = linux.chdir("/");
        if (linux.errno(rc) != .SUCCESS) {
            u.complain("userland: chroot", u.span(root_path), rc);
            linux.exit(126);
        }
        const empty = linux.open("/dev/null", .{}, 0);
        if (linux.errno(empty) == .SUCCESS and empty != 0) {
            _ = linux.dup2(@intCast(empty), 0);
            _ = linux.close(@intCast(empty));
        }
        rc = linux.execve(argv[0].?, argv, &TREE_ENV);
        u.complain("userland: in the tree", name, rc);
        linux.exit(127);
    }
    _ = linux.close(out[1]);
    const from = out[0];
    defer _ = linux.close(from);
    // Read without waiting: what a process the program left behind
    // still holds open never ends this read.
    _ = linux.fcntl(from, linux.F.SETFL, @as(u32, @bitCast(linux.O{ .NONBLOCK = true })));
    const pid: i32 = @intCast(forked);
    // Here as well as in the child: whichever runs first, the group is
    // there before anything is sent to it.
    _ = linux.setpgid(pid, pid);
    tree_group.store(pid, .seq_cst);
    defer tree_group.store(0, .seq_cst);
    var status: i32 = 0;
    var cut_at: u64 = 0;
    var killed = false;
    var open = true;
    while (true) {
        // A cut before the group was known sent it nothing; one after
        // did (`onCut`), and the wait below sees either. Once cut, the
        // grace period runs out by the clock.
        const is_cut = cut.load(.seq_cst) != 0;
        if (is_cut and cut_at == 0) {
            cut_at = u.nowNs();
            _ = signalGroup(pid, @backingInt(linux.SIG.TERM));
            _ = signalGroup(pid, @backingInt(linux.SIG.CONT));
        }
        if (is_cut and !killed and u.nowNs() - cut_at > GRACE_NS) {
            killed = true;
            _ = signalGroup(pid, @backingInt(linux.SIG.KILL));
        }
        if (open) open = drain(from);
        const rc = linux.wait4(pid, &status, linux.W.NOHANG, null);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) {
            u.complain("userland: wait", name, rc);
            endGroup(pid, name);
            _ = drain(from);
            takeEnd();
            return false;
        }
        if (rc != 0) break;
        // Until it says more or the clock is up (a signal ends it too).
        if (open) {
            var fds = [_]linux.pollfd{.{ .fd = from, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&fds, 1, 20);
        } else u.sleepNs(20 * std.time.ns_per_ms);
    }
    endGroup(pid, name);
    _ = drain(from);
    takeEnd();
    if (cut.load(.seq_cst) != 0) return false;
    const bits: u32 = @bitCast(status);
    if (bits & 0x7f != 0) {
        u.print(2, "userland: {s} in the tree was ended by signal {d}\n", .{ name, bits & 0x7f });
        showTail(root_path);
        return false;
    }
    const code = (bits >> 8) & 0xff;
    if (code != 0) {
        u.print(2, "userland: {s} in the tree ended with status {d}\n", .{ name, code });
        showTail(root_path);
    }
    return code == 0;
}

// What the tree's programs say.

/// Where it goes: a file of the tree, the one `debootstrap` leaves its
/// own log as when it is done (`var/log/bootstrap.log`). For the seed's
/// packages `dpkg` says some 700 lines, the warnings of the forced
/// order among them; the terminal gets a line for each package unpacked
/// and set up, this program's own lines (which go into the file too),
/// and at the end how much was said and where. A program that fails
/// shows the last lines it said, and names the file.
const LOG = "var/log/bootstrap.log";
/// The longest line looked at for a package's name, and how much of
/// the end of a program's output is kept to show when it fails.
const LINE_MAX = 512;
const TAIL_MAX = 4096;
const TAIL_LINES = 12;

var output: struct {
    /// The file (-1: none, and all of it goes to the terminal).
    log: i32 = -1,
    lines: u64 = 0,
    warnings: u64 = 0,
    set_up: u64 = 0,
    /// The line being read, as far as `LINE_MAX`.
    line: [LINE_MAX]u8 = undefined,
    line_len: usize = 0,
    /// The last bytes the program that runs now said.
    tail: [TAIL_MAX]u8 = undefined,
    tail_len: usize = 0,
} = .{};

/// The tree's log, opened to be added to (made if it is not there).
/// Without it, what the programs say goes to the terminal as it is.
fn openLog(root: i32) void {
    output.lines = 0;
    output.warnings = 0;
    output.set_up = 0;
    if (!makePath(root, "var/log")) return;
    const rc = linux.openat(root, LOG, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", LOG, rc);
        u.print(2, "userland: what the tree's programs say goes to the terminal instead\n", .{});
        return;
    }
    output.log = @intCast(rc);
}

fn closeLog() void {
    if (output.log < 0) return;
    _ = linux.close(output.log);
    output.log = -1;
}

/// A line of this program's own: on the terminal, and in the log, so
/// that the log says which run each of its parts is of.
fn step(comptime fmt: []const u8, args: anytype) void {
    u.print(1, fmt, args);
    if (output.log >= 0) u.print(@intCast(output.log), fmt, args);
}

/// Everything there is to read from `fd` now; false once it is at its
/// end (every writer gone).
fn drain(fd: i32) bool {
    var buf: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return false else take(buf[0..rc]),
            .INTR => {},
            else => return true, // EAGAIN: nothing more now
        }
    }
}

/// What a program in the tree said: into the log whole, kept for a
/// failure to show, and read line by line (`takeLine`).
fn take(bytes: []const u8) void {
    if (output.log >= 0) {
        _ = u.writeAll(@intCast(output.log), bytes);
    } else _ = u.writeAll(1, bytes);
    if (bytes.len >= TAIL_MAX) {
        @memcpy(&output.tail, bytes[bytes.len - TAIL_MAX ..]);
        output.tail_len = TAIL_MAX;
    } else {
        const keep = @min(output.tail_len, TAIL_MAX - bytes.len);
        std.mem.copyForwards(u8, output.tail[0..keep], output.tail[output.tail_len - keep .. output.tail_len]);
        @memcpy(output.tail[keep..][0..bytes.len], bytes);
        output.tail_len = keep + bytes.len;
    }
    for (bytes) |c| {
        if (c == '\n') {
            takeLine(output.line[0..output.line_len]);
            output.line_len = 0;
        } else if (output.line_len < LINE_MAX) {
            output.line[output.line_len] = c;
            output.line_len += 1;
        }
    }
}

/// A last line without its newline, when the program is done.
fn takeEnd() void {
    if (output.line_len == 0) return;
    takeLine(output.line[0..output.line_len]);
    output.line_len = 0;
}

/// One line a program said: counted, and where it is dpkg's word that a
/// package is unpacked or set up, a line on the terminal with the
/// package's name and version.
fn takeLine(line: []const u8) void {
    output.lines += 1;
    if (std.mem.indexOf(u8, line, "warning:") != null) output.warnings += 1;
    if (output.log < 0) return; // the line is on the terminal already
    const p = deb.progress(line) orelse return;
    if (p.kind == .setting_up) output.set_up += 1;
    u.print(1, "userland: {s} {s}\n", .{ if (p.kind == .setting_up) "setting up" else "unpacking", p.what });
}

/// The last lines the program that failed said, and where the rest is.
fn showTail(root_path: [*:0]const u8) void {
    if (output.log < 0) return; // all of it is on the terminal already
    const text = deb.lastLines(output.tail[0..output.tail_len], TAIL_LINES, output.tail_len == TAIL_MAX);
    const tree = std.mem.trimEnd(u8, u.span(root_path), "/");
    if (text.len == 0) {
        u.print(2, "userland: it said nothing (what the others said is in {s}/{s})\n", .{ tree, LOG });
        return;
    }
    u.print(2, "userland: what it said is in {s}/{s}; its last lines:\n", .{ tree, LOG });
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| u.print(2, "  {s}\n", .{line});
}

/// `dpkg`'s entry in its database while that is empty, and its (empty)
/// list of files, as `debootstrap`'s `x_feign_install`.
fn feignDpkg(root: i32, version: []const u8) bool {
    var st: u.Stat = .{};
    const rc = u.sys4(.newfstatat, @bitCast(@as(isize, root)), @intFromPtr(DPKG_STATUS.ptr), @intFromPtr(&st), linux.AT.SYMLINK_NOFOLLOW);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", DPKG_STATUS, rc);
        return false;
    }
    if (st.size != 0) return true;
    var buf: [256]u8 = undefined;
    const entry = deb.feignedStatus(&buf, version) catch return false;
    return writeFile(root, "var/lib/dpkg/info/dpkg.list", "", 0o644) and writeFile(root, DPKG_STATUS, entry, 0o644);
}

const POLICY = "usr/sbin/policy-rc.d";
const DAEMON = "usr/sbin/start-stop-daemon";
const DAEMON_REAL = DAEMON ++ ".REAL";

/// While packages are configured: a `policy-rc.d` that refuses every
/// service (status 101, to `invoke-rc.d`), and a `start-stop-daemon`
/// that does nothing, the real one set aside. As `debootstrap`.
fn guardServices(root: i32) bool {
    if (!writeFile(root, POLICY, "#!/bin/sh\nexit 101\n", 0o755)) return false;
    // Set aside already: a run before this one was cut off.
    if (linux.errno(linux.faccessat(root, DAEMON_REAL, linux.F_OK, linux.AT.SYMLINK_NOFOLLOW)) != .SUCCESS) {
        const rc = linux.renameat(root, DAEMON, root, DAEMON_REAL);
        // A tree without one has nothing to set aside.
        if (linux.errno(rc) == .NOENT) return true;
        if (linux.errno(rc) != .SUCCESS) {
            u.complain("userland", DAEMON, rc);
            return false;
        }
    }
    return writeFile(root, DAEMON, "#!/bin/sh\necho\necho \"Warning: Fake start-stop-daemon called, doing nothing\"\n", 0o755);
}

fn unguardServices(root: i32) void {
    _ = linux.unlinkat(root, POLICY, 0);
    if (linux.errno(linux.faccessat(root, DAEMON_REAL, linux.F_OK, linux.AT.SYMLINK_NOFOLLOW)) != .SUCCESS) return;
    const rc = linux.renameat(root, DAEMON_REAL, root, DAEMON);
    if (linux.errno(rc) != .SUCCESS) u.complain("userland", DAEMON_REAL, rc);
}

/// A file of the tree with that content, whatever was there.
fn writeFile(root: i32, path: [*:0]const u8, content: []const u8, mode: linux.mode_t) bool {
    const rc = linux.openat(root, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, mode);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", u.span(path), rc);
        return false;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    _ = linux.fchmod(fd, mode);
    if (!u.writeAll(rc, content)) {
        u.print(2, "userland: {s}: could not be written\n", .{u.span(path)});
        return false;
    }
    return true;
}

// Step 4: where `apt` fetches from.

const SOURCES = "etc/apt/sources.list";
const SOURCES_NEW = SOURCES ++ ".userland-new";

/// The tree's `etc/apt/sources.list`, naming the archive the packages
/// came from; one that is there (a run before, or a person's) is kept.
/// Written under another name and renamed.
fn aptSources(root: i32, archive: []const u8) bool {
    if (linux.errno(linux.faccessat(root, "etc/apt", linux.F_OK, 0)) != .SUCCESS) {
        u.print(1, "userland: the tree has no etc/apt: no sources written\n", .{});
        return true;
    }
    if (linux.errno(linux.faccessat(root, SOURCES, linux.F_OK, linux.AT.SYMLINK_NOFOLLOW)) == .SUCCESS) {
        u.print(1, "userland: {s} is there, and kept\n", .{SOURCES});
        return true;
    }
    var buf: [2048]u8 = undefined;
    const text = deb.sourcesList(&buf, archive) catch {
        u.print(2, "userland: the archive's address is too long for {s}\n", .{SOURCES});
        return false;
    };
    if (!writeFile(root, SOURCES_NEW, text, 0o644)) return false;
    const rc = linux.renameat(root, SOURCES_NEW, root, SOURCES);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", SOURCES, rc);
        return false;
    }
    u.print(1, "userland: apt fetches from {s} ({s})\n", .{ std.mem.trimEnd(u8, archive, "/"), SOURCES });
    return true;
}

/// MyOS's accounts (`/etc`, as MyOS's own root has them) carried into
/// the tree's `etc` (`accounts.carryInto`). Done again by a second run:
/// what was carried before is there, and nothing changes.
fn carryAccounts(root: i32) bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const mine = accounts.read(arena.allocator(), null, "/etc") catch {
        u.print(2, "userland: /etc: MyOS's account files cannot be read\n", .{});
        return false;
    };
    if (!accounts.carryInto("userland", arena.allocator(), mine, @as(usize, @intCast(root)), "etc")) return false;
    u.print(1, "userland: MyOS's accounts carried into the tree (etc/passwd, etc/shadow, etc/group)\n", .{});
    return true;
}

// Step 5: the userland of the next boot.

const LINK = "/var/lib/myos/userland";
const LINK_NEW = LINK ++ ".new";
const LINK_TARGET = "userlands/debian";

/// Whether the volume's link names the tree.
fn linked() bool {
    var buf: [64]u8 = undefined;
    const n = linux.readlink(LINK, &buf, buf.len);
    return linux.errno(n) == .SUCCESS and std.mem.eql(u8, buf[0..n], LINK_TARGET);
}

/// The volume's link to the tree: made under another name, then renamed
/// over whatever the name had, so it is never there half-made.
fn makeLink() bool {
    if (linked()) return true;
    _ = linux.unlink(LINK_NEW);
    var rc = linux.symlink(LINK_TARGET, LINK_NEW);
    if (linux.errno(rc) == .SUCCESS) rc = linux.rename(LINK_NEW, LINK);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", LINK, rc);
        _ = linux.unlink(LINK_NEW);
        u.print(2, "userland: Debian is installed in {s}, but is not the userland: {s} could not be made. Run `userland install debian` again.\n", .{ DEFAULT_ROOT, LINK });
        return false;
    }
    return true;
}

// `userland remove debian`.

/// What the tree is renamed to before it is deleted (`.removing` after
/// its name), and the mark of a removal asked for under Debian, as it is
/// named there and as the kernel looks for it in the tree
/// (`sysdisk.REMOVE_MARK`).
const REMOVING = u.USERLAND_REMOVING;
const MARK = "/" ++ u.USERLAND_REMOVE_MARK;

const Removal = struct {
    tree: [*:0]const u8,
    yes: bool = false,
    /// `init`'s, before the first shell: only what was asked for before
    /// (a marked tree, the rest of a removal), and no question.
    pending: bool = false,
};

var removing_buf: [untar.PATH_MAX + 1]u8 = undefined;

/// The name a tree at `tree` has while it is deleted.
fn removingPath(tree: [*:0]const u8) ?[*:0]const u8 {
    return (u.bufZ(&removing_buf, "{s}" ++ REMOVING, .{std.mem.trimEnd(u8, u.span(tree), "/")}) catch return null).ptr;
}

fn exists(path: [*:0]const u8) bool {
    var st: u.Stat = .{};
    return linux.errno(u.sys4(.newfstatat, u.AT_FDCWD, @intFromPtr(path), @intFromPtr(&st), linux.AT.SYMLINK_NOFOLLOW)) == .SUCCESS;
}

fn isDir(path: [*:0]const u8) bool {
    var st: u.Stat = .{};
    return linux.errno(u.sys4(.newfstatat, u.AT_FDCWD, @intFromPtr(path), @intFromPtr(&st), linux.AT.SYMLINK_NOFOLLOW)) == .SUCCESS and u.isDir(st.mode);
}

/// `struct statfs` of x86-64 Linux.
const Statfs = extern struct {
    type: i64 = 0,
    bsize: i64 = 0,
    blocks: i64 = 0,
    bfree: i64 = 0,
    bavail: i64 = 0,
    files: i64 = 0,
    ffree: i64 = 0,
    fsid: [2]i32 = .{ 0, 0 },
    namelen: i64 = 0,
    frsize: i64 = 0,
    flags: i64 = 0,
    spare: [4]i64 = .{ 0, 0, 0, 0 },
};

/// The free room of the filesystem `fd` is on, in bytes; null if it
/// does not say.
fn freeBytes(fd: i32) ?u64 {
    var s: Statfs = .{};
    if (linux.errno(u.sys2(.fstatfs, @intCast(fd), @intFromPtr(&s))) != .SUCCESS) return null;
    if (s.bsize <= 0 or s.bfree < 0) return null;
    return @as(u64, @intCast(s.bfree)) * @as(u64, @intCast(s.bsize));
}

fn openDir(path: [*:0]const u8) ?i32 {
    const rc = linux.open(path, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", u.span(path), rc);
        return null;
    }
    return @intCast(rc);
}

fn remove(r: Removal) u8 {
    const own_place = u.eql(u.span(r.tree), DEFAULT_ROOT);
    const rest = removingPath(r.tree) orelse return 1;
    const have_tree = isDir(r.tree);
    const have_rest = isDir(rest);
    // Under Debian: its tree is the root, and nothing of the volume's own
    // root is seen. For the next boot.
    if (own_place and !r.pending and !have_tree and !have_rest and exists("/usr/bin/dpkg")) return markForRemoval(r.yes);
    const is_linked = own_place and linked();
    if (r.pending and !have_rest and !(have_tree and is_linked and exists(DEFAULT_ROOT ++ MARK))) return 0;
    if (!have_tree and !have_rest) {
        // The link alone: it names nothing.
        if (is_linked and linux.errno(linux.unlink(LINK)) == .SUCCESS) {
            linux.sync();
            u.print(1, "userland: {s} named a tree that is not there, and is removed\n", .{LINK});
        }
        u.print(1, "userland: there is no Debian here ({s} is not there): nothing to remove\n", .{u.span(r.tree)});
        return 0;
    }

    const root = openDir(if (have_tree) r.tree else rest) orelse return 1;
    defer _ = linux.close(root);
    // One at work in a tree at a time, an install or a removal; held
    // until this program ends.
    if (!makePath(root, ARCHIVES) or !lockTree(root)) return 1;
    if (have_tree) {
        if (r.pending) {
            u.print(1, "userland: Debian's tree was marked to be removed before this boot ({s}): removing it\n", .{DEFAULT_ROOT ++ MARK});
        } else if (!r.yes) {
            u.print(1, "userland: this deletes Debian's tree, {s}, with everything in it: Debian's programs and packages, and all that was written under Debian outside /root and /home (its /etc, /var, /usr, /opt, /srv).{s} What stays: /root and /home, which are the volume's own, and MyOS's own files.\n", .{ u.span(r.tree), if (is_linked) " " ++ LINK ++ ", which names it the userland, is removed, and MyOS starts with its own prompt." else "" });
            if (!answeredYes()) {
                u.print(1, "userland: nothing was done\n", .{});
                return 1;
            }
        }
        if (!unmountLeft(r.tree)) return 1;
        if (is_linked) {
            const rc = linux.unlink(LINK);
            if (linux.errno(rc) != .SUCCESS) {
                u.complain("userland", LINK, rc);
                return 1;
            }
            // On the disk before anything of the tree goes: a boot from
            // here on never has a tree half deleted as its root.
            linux.sync();
        }
        // The rest of an older removal in the way of the new name,
        // counted apart from the tree's.
        if (have_rest) {
            const old = openDir(rest) orelse return 1;
            defer _ = linux.close(old);
            if (!deleteTree(old) or !removeDir(rest)) return stopped(rest);
            u.print(1, "userland: the rest of an earlier removal ({s}) is deleted: {d} files and links, {d} directories\n", .{ u.span(rest), deleted.files, deleted.directories });
            deleted = .{};
        }
        const rc = linux.rename(r.tree, rest);
        if (linux.errno(rc) != .SUCCESS) {
            u.complain("userland", u.span(r.tree), rc);
            return 1;
        }
    } else {
        u.print(1, "userland: a removal of Debian's tree was begun before and not finished ({s} is there): going on with it\n", .{u.span(rest)});
    }

    // The directory the tree is in: the volume's room is asked there,
    // before and after.
    const beside_rc = linux.openat(root, "..", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    const beside: ?i32 = if (linux.errno(beside_rc) == .SUCCESS) @intCast(beside_rc) else null;
    defer if (beside) |fd| {
        _ = linux.close(fd);
    };
    linux.sync();
    const free_before = if (beside) |fd| freeBytes(fd) else null;
    const started = u.nowNs();
    if (!deleteTree(root) or !removeDir(rest)) return stopped(rest);
    linux.sync();
    const ms = (u.nowNs() - started) / std.time.ns_per_ms;
    u.print(1, "userland: Debian's tree is deleted: {d} files and links, {d} directories, in {d}.{d:0>3} s\n", .{ deleted.files, deleted.directories, ms / 1000, ms % 1000 });
    const free_after = if (beside) |fd| freeBytes(fd) else null;
    if (free_before != null and free_after != null) {
        const back = free_after.? -| free_before.?;
        u.print(1, "userland: the volume has {d} KiB free, {d} KiB more than before\n", .{ free_after.? >> 10, back >> 10 });
    }
    if (own_place) u.print(1, "userland: Debian is removed. /root, /home and MyOS's own files are as they were; `userland install debian` brings Debian in again.\n", .{});
    return 0;
}

fn stopped(rest: [*:0]const u8) u8 {
    u.print(2, "userland: stopped there. What is left of the tree is in {s}, and is nobody's userland. Run `userland remove debian` again to delete the rest.\n", .{u.span(rest)});
    return 1;
}

/// The answer to the question, read from the terminal: yes only for
/// `y` or `yes`.
fn answeredYes() bool {
    u.print(1, "Delete it? [y/N] ", .{});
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

/// What an install that was killed left mounted in the tree, taken
/// away. False, said, if something there is still in use.
fn unmountLeft(tree: [*:0]const u8) bool {
    if (linux.geteuid() != 0) return true;
    for (0..TREE_MOUNTS.len) |k| {
        const m = TREE_MOUNTS[TREE_MOUNTS.len - 1 - k];
        const z = u.bufZ(&path_buf, "{s}/{s}", .{ u.span(tree), m.dir }) catch return false;
        const rc = linux.umount2(z.ptr, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => u.print(1, "userland: {s} was still mounted (an install was killed there), and is taken away\n", .{z}),
            // Nothing mounted there, or no such directory.
            .INVAL, .NOENT, .NOTDIR => {},
            else => {
                u.complain("userland: umount", z, rc);
                u.print(2, "userland: something is still at work in the tree (a dpkg an install left running?). Nothing was deleted; run this again when it has ended.\n", .{});
                return false;
            },
        }
    }
    return true;
}

/// What was deleted, and the device the tree is on (a directory of
/// another one has something mounted on it).
var deleted: struct { files: u64 = 0, directories: u64 = 0 } = .{};
var tree_dev: u64 = 0;
/// The path, below the tree, of what is deleted now: for what is said.
var del_path: [untar.PATH_MAX]u8 = undefined;
var del_len: usize = 0;

/// The lock's file, by its directories: deleted last, so that the lock
/// is there for as long as anything of the tree is.
const KEPT = [_][*:0]const u8{ "var", "cache", "apt", "archives", "lock" };
/// The same, each by its path in the tree, the file first.
const KEPT_PATHS = [_][*:0]const u8{ TREE_LOCK, ARCHIVES, "var/cache/apt", "var/cache", "var" };

const DT_DIR = 4;

/// Everything in the directory `root` is open on, which stays, empty.
/// False, said, if something could not be deleted.
fn deleteTree(root: i32) bool {
    var st: u.Stat = .{};
    const rc = u.sys2(.fstat, @intCast(root), @intFromPtr(&st));
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", "the tree", rc);
        return false;
    }
    tree_dev = st.dev;
    del_len = 0;
    if (!deleteIn(root, 0)) return false;
    // The lock's file and the directories it is in: all that is left.
    for (KEPT_PATHS, 0..) |z, i| {
        const gone = linux.unlinkat(root, z, if (i == 0) 0 else linux.AT.REMOVEDIR);
        if (linux.errno(gone) != .SUCCESS and linux.errno(gone) != .NOENT) {
            u.complain("userland: cannot delete", u.span(z), gone);
            return false;
        }
        if (linux.errno(gone) == .SUCCESS) {
            if (i == 0) deleted.files += 1 else deleted.directories += 1;
        }
    }
    return true;
}

/// Everything in the directory `dir` is open on but, with `kept` given,
/// the entry `KEPT[kept]`: of that directory everything but the next
/// one, and so on down to the lock's file. Listed from its start again
/// after each part of the listing: it changes as entries go.
fn deleteIn(dir: i32, kept: ?usize) bool {
    var buf: [4096]u8 align(8) = undefined;
    var ok = true;
    while (true) {
        _ = linux.lseek(dir, 0, linux.SEEK.SET);
        const n = linux.getdents64(dir, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) {
            u.complain("userland: cannot list", del_path[0..del_len], n);
            return false;
        }
        if (n == 0) break;
        var gone = false;
        var at: usize = 0;
        while (at < n) {
            const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
            const kind = buf[at + 18];
            const name: [*:0]const u8 = @ptrCast(buf[at + 19 ..].ptr);
            at += reclen;
            const text = u.span(name);
            if (u.eql(text, ".") or u.eql(text, "..")) continue;
            if (kept) |k| if (u.eql(text, u.span(KEPT[k]))) continue;
            if (deleteOne(dir, name, kind)) gone = true else ok = false;
        }
        // Only what cannot be deleted (said), or what is kept, is left.
        if (!gone) break;
    }
    if (!ok) return false;
    const k = kept orelse return true;
    if (k + 1 == KEPT.len) return true;
    const rc = linux.openat(dir, KEPT[k], .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    // Not there (deleted before, in a run that was cut off), or no
    // directory: then nothing is kept in it.
    if (linux.errno(rc) != .SUCCESS) return true;
    defer _ = linux.close(@intCast(rc));
    const from = pushName(u.span(KEPT[k]));
    defer del_len = from;
    return deleteIn(@intCast(rc), k + 1);
}

/// `name` put after the path of what is deleted; where it ended before.
fn pushName(name: []const u8) usize {
    const from = del_len;
    if (del_len + 1 + name.len <= del_path.len) {
        if (del_len != 0) {
            del_path[del_len] = '/';
            del_len += 1;
        }
        @memcpy(del_path[del_len..][0..name.len], name);
        del_len += name.len;
    }
    return from;
}

/// The entry `name` of the directory `dir` is open on, with what is in
/// it. A symbolic link is deleted, never followed; a directory with
/// something mounted on it is not gone into, and said.
fn deleteOne(dir: i32, name: [*:0]const u8, kind: u8) bool {
    const from = pushName(u.span(name));
    defer del_len = from;
    if (kind != DT_DIR) {
        const rc = linux.unlinkat(dir, name, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                deleted.files += 1;
                return true;
            },
            .NOENT => return true,
            // A directory after all (a listing that names no types).
            .ISDIR, .PERM => {},
            else => {
                u.complain("userland: cannot delete", del_path[0..del_len], rc);
                return false;
            },
        }
    }
    const rc = linux.openat(dir, name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland: cannot delete", del_path[0..del_len], rc);
        return false;
    }
    const fd: i32 = @intCast(rc);
    var st: u.Stat = .{};
    const stat_rc = u.sys2(.fstat, @intCast(fd), @intFromPtr(&st));
    const mounted = linux.errno(stat_rc) == .SUCCESS and st.dev != tree_dev;
    const emptied = !mounted and deleteIn(fd, null);
    _ = linux.close(fd);
    if (mounted) {
        u.print(2, "userland: {s} in the tree has something mounted on it, and is left as it is: take that away (`umount`) and run this again\n", .{del_path[0..del_len]});
        return false;
    }
    if (!emptied) return false;
    const gone = linux.unlinkat(dir, name, linux.AT.REMOVEDIR);
    if (linux.errno(gone) != .SUCCESS and linux.errno(gone) != .NOENT) {
        u.complain("userland: cannot delete", del_path[0..del_len], gone);
        return false;
    }
    deleted.directories += 1;
    return true;
}

fn removeDir(path: [*:0]const u8) bool {
    const rc = linux.rmdir(path);
    if (linux.errno(rc) == .SUCCESS or linux.errno(rc) == .NOENT) return true;
    u.complain("userland: cannot delete", u.span(path), rc);
    return false;
}

/// Whether the kernel's command line names the userland (`userland=`,
/// before `--`): then the link is not what decides.
fn namedOnCommandLine() bool {
    const fd = u.open("/proc/cmdline", u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) return false;
    defer u.close(fd);
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = u.read(fd, buf[len..]);
        if (u.isErr(n) or n == 0) break;
        len += n;
    }
    var words = std.mem.tokenizeAny(u8, buf[0..len], " \n");
    while (words.next()) |w| {
        if (u.eql(w, "--")) break;
        if (std.mem.startsWith(u8, w, "userland=")) return true;
    }
    return false;
}

/// Asked under Debian: the removal is for the next boot. The mark is
/// written in the tree, which is the root here.
fn markForRemoval(yes: bool) u8 {
    if (namedOnCommandLine()) {
        u.print(2, "userland: Debian is the userland here because the kernel's command line names it (userland=), not the volume's link: taken away, its tree would be made again, empty, at the next boot. Nothing was done.\n", .{});
        return 1;
    }
    if (exists(MARK)) {
        u.print(1, "userland: Debian is marked to be removed already ({s}): the next boot is MyOS's own, and deletes it. `rm {s}` before then keeps it.\n", .{ MARK, MARK });
        return 0;
    }
    if (!yes) {
        u.print(1, "userland: Debian is the userland that runs now, so it is removed at the next boot: MyOS starts with its own prompt and deletes Debian's tree before it, with everything in it: Debian's programs and packages, and all that was written under Debian outside /root and /home (its /etc, /var, /usr, /opt, /srv). What stays: /root and /home, which are the volume's own, and MyOS's own files.\n", .{});
        if (!answeredYes()) {
            u.print(1, "userland: nothing was done\n", .{});
            return 1;
        }
    }
    if (!makePath(linux.AT.FDCWD, std.fs.path.dirname(MARK).?)) return 1;
    const rc = linux.open(MARK, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("userland", MARK, rc);
        return 1;
    }
    const written = u.writeAll(rc, "`userland remove debian` wrote this: MyOS starts without this tree at the next boot, and deletes it. Deleting this file before then keeps the tree.\n");
    const synced = linux.fsync(@intCast(rc));
    _ = linux.close(@intCast(rc));
    if (!written or linux.errno(synced) != .SUCCESS) {
        _ = linux.unlink(MARK);
        u.print(2, "userland: {s} could not be written: nothing is marked, and Debian stays\n", .{MARK});
        return 1;
    }
    linux.sync();
    u.print(1, "userland: Debian is marked to be removed ({s}). Nothing has changed yet: the next boot is MyOS's own, and deletes Debian's tree before its prompt (`reboot` starts it). `rm {s}` before then keeps Debian.\n", .{ MARK, MARK });
    return 0;
}

/// Every directory of `path` (below `dir`) made if missing.
fn makePath(dir: i32, path: []const u8) bool {
    var end: usize = 0;
    while (end < path.len) {
        end = std.mem.indexOfScalarPos(u8, path, end + 1, '/') orelse path.len;
        if (end == 0) continue;
        const z = zpath1(&second_path_buf, path[0..end]) orelse return false;
        const rc = linux.mkdirat(dir, z, 0o755);
        if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) {
            u.complain("userland", path[0..end], rc);
            return false;
        }
    }
    return true;
}

fn zpath1(buf: *[untar.PATH_MAX + 1]u8, a: []const u8) ?[*:0]const u8 {
    return (u.bufZ(buf, "{s}", .{a}) catch return null).ptr;
}

fn zpath2(buf: *[untar.PATH_MAX + 1]u8, a: []const u8, b: []const u8) ?[*:0]const u8 {
    return (u.bufZ(buf, "{s}/{s}", .{ a, b }) catch return null).ptr;
}
