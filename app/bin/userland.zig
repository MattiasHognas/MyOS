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
//! whose size or checksum differs is refused.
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
//!    `available`, `arch`, `info/`).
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
//!    said.
//! 4. The tree's `etc/apt/sources.list` (the list's archive, the snapshot
//!    the packages were checked against), unless the tree has one.
//! 5. The volume's link `/var/lib/myos/userland` -> `userlands/debian`,
//!    made under another name and renamed: the kernel lays the tree it
//!    names over the root at the next boot (`src/kernel/fs/sysdisk.zig`).
//!    Nothing changes for what runs now: this prompt stays MyOS's own
//!    until the machine is started again. Only for the tree at its own
//!    place (not with `--root`).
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
//! in it; then the mounts are taken away and the guards against
//! services removed, as after any other end of the step (`inTree`). In
//! steps 1 and 2 nothing else runs, and the signal ends the program.
//! One `userland install` works in a tree at a time (`lockTree`).
//!
//! `--archive URL` fetches from another copy of the archive (the tests'
//! server), `--list FILE` takes another list, `--root DIR` another tree
//! (the program runs on the host too, for trying it there).
//!
//! Run where Debian is the userland already (its `dpkg` is at
//! `/usr/bin/dpkg`; the volume's own root, with the tree and the link, is
//! not seen from there), it says so and does nothing.
//!
//! Exit status: 0 when every step there is was done (or was before), 1
//! when one failed (said why, and what is left), when another works in
//! the tree and under Debian itself, 2 for wrong arguments, 128 and the
//! signal's number when step 3 was cut off (130 for Ctrl+C).

const std = @import("std");
const linux = std.os.linux;
const u = @import("util");
const untar = @import("untar");
const deb = @import("deb");
const http = @import("http_get");

const USAGE = "usage: userland install debian [--archive URL] [--list FILE] [--root DIR]\n";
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
    root: [*:0]const u8 = DEFAULT_ROOT,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    const argv = init.args.vector;
    if (argv.len < 3 or !u.eql(u.span(argv[1]), "install")) return usage();
    if (!u.eql(u.span(argv[2]), "debian")) {
        u.print(2, "userland: '{s}' is not a userland known here (there is debian)\n", .{u.span(argv[2])});
        return 2;
    }
    var args: Args = .{};
    var i: usize = 3;
    while (i < argv.len) : (i += 1) {
        const a = u.span(argv[i]);
        if (i + 1 == argv.len) return usage();
        if (u.eql(a, "--archive")) {
            args.archive = u.span(argv[i + 1]);
        } else if (u.eql(a, "--list")) {
            args.list = argv[i + 1];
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
    return install(args);
}

fn usage() u8 {
    u.print(2, USAGE, .{});
    return 2;
}

fn install(args: Args) u8 {
    const list_text = if (args.list) |path| readList(path) orelse return 1 else DEBIAN_LIST;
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
        // Under Debian already: its tree is the root, and the volume's
        // own root, where the tree and the link are, is not seen.
        if (linux.errno(linux.faccessat(linux.AT.FDCWD, "/usr/bin/dpkg", linux.F_OK, 0)) == .SUCCESS) {
            u.print(2, "userland: Debian is the userland here already (its dpkg is at /usr/bin/dpkg): there is nothing to install. More of Debian comes with apt.\n", .{});
            return 1;
        }
        if (linked() and linux.errno(linux.faccessat(linux.AT.FDCWD, DEFAULT_ROOT ++ "/var/lib/dpkg/status", linux.F_OK, 0)) == .SUCCESS) {
            u.print(1, "userland: Debian is installed in {s}, and {s} names it: nothing to do. It is the userland from the next boot on (`reboot`).\n", .{ DEFAULT_ROOT, LINK });
            return 0;
        }
    }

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
            u.print(2, "userland: cut off (signal {d}). dpkg and everything it started in the tree were ended first, the mounts in the tree taken away and its start-stop-daemon put back. What was done stays, and dpkg's database knows how far it came: run `userland install debian` again to go on from it.{s}\n", .{ sig, if (own_place) " " ++ LINK ++ " is as it was." else "" });
            return 128 + @as(u8, @intCast(sig & 0x7f));
        },
        .failed => {
            u.print(2, "userland: stopped there. What was done stays: the packages in {s}, the unpacked tree, and what dpkg installed in it (its database knows). {s}Run `userland install debian` again to go on from it.\n", .{ ARCHIVES, if (own_place) "The tree is not the userland yet: " ++ LINK ++ " is as it was, and MyOS starts as before. " else "" });
            return 1;
        },
    }
    if (!aptSources(root, l.archive orelse archive)) return 1;
    linux.sync();
    if (!own_place) {
        u.print(1, "userland: Debian is installed in {s}. It is not at {s}, so it is not made the userland.\n", .{ u.span(args.root), DEFAULT_ROOT });
        return 0;
    }
    if (!makeLink()) return 1;
    linux.sync();
    u.print(1, "userland: Debian is installed: {d} packages, by its own dpkg, in {s}. It is the userland from the next boot on ({s} -> {s}): what runs now, this prompt too, stays MyOS's own until then. `reboot` starts it.\n", .{ count, DEFAULT_ROOT, LINK, LINK_TARGET });
    return 0;
}

/// A list given by `--list`.
fn readList(path: [*:0]const u8) ?[]const u8 {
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

// ---------------------------------------------------------------------------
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
                } else if (sink.check.got > p.size) {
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
            if (e == error.NotHttp or e == error.BadUrl or e == error.BadRedirect or e == error.Chunked) {
                u.print(2, "userland: {s}: {s}\n", .{ url, describe(e) });
                _ = linux.unlinkat(root, partial, 0);
                return .stopped;
            }
            u.print(2, "userland: {s}: {s}{s}\n", .{ name, describe(e), if (tries < TRIES) "; trying again" else "" });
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

fn describe(e: http.Error) []const u8 {
    return switch (e) {
        error.BadUrl => "not an address that can be fetched",
        error.NotHttp => "only http:// is spoken here (the checksums are the check)",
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

// ---------------------------------------------------------------------------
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
    _ = deb.decompress(d.data_compression, d.data, tar, &copy_buf) catch |e| {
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
/// what `dpkg` needs to install the first package. What is there is kept.
fn dpkgDatabase(root: i32) bool {
    if (!makePath(root, "var/lib/dpkg/info")) return false;
    // `status` last: it is what says the tree was unpacked whole.
    const files = [_]struct { [*:0]const u8, []const u8 }{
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

// ---------------------------------------------------------------------------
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
        .AGAIN, .ACCES => u.print(2, "userland: another `userland install` (or an apt) works in this tree now: it holds {s}. Nothing was done here; run this again when that one has ended.\n", .{TREE_LOCK}),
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

/// Whether no process is in the group any more: `kill` finds none. A
/// process whose parent ended is still in its group (init's child
/// now), so this covers those as well as dpkg's own children.
fn groupGone(group: i32) bool {
    return linux.errno(signalGroup(group, 0)) == .SRCH;
}

fn waitGone(group: i32, ns: u64) bool {
    const from = u.nowNs();
    while (!groupGone(group)) {
        if (u.nowNs() - from > ns) return false;
        u.sleepNs(20 * std.time.ns_per_ms);
    }
    return true;
}

/// Nothing of the group runs when this returns: what its first program
/// left behind is told to end, killed if it has not after `GRACE_NS`,
/// and waited for.
fn endGroup(group: i32, name: []const u8) void {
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
    onSignals(onCut);
    const result = dpkgStep(root, root_path, list_text, count);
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

    u.print(1, "userland: Debian's own dpkg installs the {d} packages in the tree\n", .{count});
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
        u.print(1, "userland: dpkg --force-depends --install {s}\n", .{name});
        if (!inTree(root_path, a.end() orelse return .failed)) return .failed;
    }

    {
        var a: Argv = .{};
        a.words(&.{ "/usr/bin/dpkg", "--force-depends", "--skip-same-version", "--unpack" });
        var l = deb.List.init(list_text);
        while (l.next() catch unreachable) |p| a.add("/{s}/{s}", .{ ARCHIVES, p.fileName() });
        u.print(1, "userland: dpkg --force-depends --skip-same-version --unpack, every package\n", .{});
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
        u.print(1, "userland: dpkg --configure --pending --force-configure-any --force-depends\n", .{});
        if (!inTree(root_path, a.end() orelse return .failed)) return .failed;
    }
    const ms = (u.nowNs() - started) / std.time.ns_per_ms;
    u.print(1, "userland: dpkg installed and configured {d} packages in {d}.{d:0>3} s\n", .{ count, ms / 1000, ms % 1000 });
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
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        u.complain("userland: fork", name, forked);
        return false;
    }
    if (forked == 0) {
        _ = linux.setpgid(0, 0);
        onSignals(linux.SIG.DFL);
        const ign = linux.Sigaction{ .handler = .{ .handler = linux.SIG.IGN }, .mask = std.mem.zeroes(linux.sigset_t), .flags = 0 };
        for ([_]linux.SIG{ .TTIN, .TTOU }) |sig| _ = linux.sigaction(sig, &ign, null);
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
    const pid: i32 = @intCast(forked);
    // Here as well as in the child: whichever runs first, the group is
    // there before anything is sent to it.
    _ = linux.setpgid(pid, pid);
    tree_group.store(pid, .seq_cst);
    defer tree_group.store(0, .seq_cst);
    var status: i32 = 0;
    var cut_at: u64 = 0;
    var killed = false;
    while (true) {
        // A cut before the group was known sent it nothing; one after
        // did (`onCut`), and the wait below returns for either. Once
        // cut, the wait only looks, so the grace period can run out.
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
        const rc = linux.wait4(pid, &status, if (is_cut) linux.W.NOHANG else 0, null);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) {
            u.complain("userland: wait", name, rc);
            endGroup(pid, name);
            return false;
        }
        if (rc != 0) break;
        u.sleepNs(20 * std.time.ns_per_ms);
    }
    endGroup(pid, name);
    if (cut.load(.seq_cst) != 0) return false;
    const bits: u32 = @bitCast(status);
    if (bits & 0x7f != 0) {
        u.print(2, "userland: {s} in the tree was ended by signal {d}\n", .{ name, bits & 0x7f });
        return false;
    }
    const code = (bits >> 8) & 0xff;
    if (code != 0) u.print(2, "userland: {s} in the tree ended with status {d}\n", .{ name, code });
    return code == 0;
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

// ---------------------------------------------------------------------------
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

// ---------------------------------------------------------------------------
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

// ---------------------------------------------------------------------------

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
