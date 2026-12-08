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
//! 3. Install, by Debian's own `dpkg` in the tree, as `debootstrap`'s
//!    second stage: not yet (`installWithDpkg`). Until it is, the tree has
//!    no `dpkg` database, and is not a userland to boot into: the link
//!    `/var/lib/myos/userland` is not made.
//!
//! `--archive URL` fetches from another copy of the archive (the tests'
//! server), `--list FILE` takes another list, `--root DIR` another tree
//! (the program runs on the host too, for trying it there).
//!
//! Exit status: 0 when every step there is was done, 1 when one failed
//! (said why, and what is left), 2 for wrong arguments.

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

    if (!makePath(linux.AT.FDCWD, u.span(args.root))) return 1;
    const root_rc = linux.open(args.root, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(root_rc) != .SUCCESS) {
        u.complain("userland", u.span(args.root), root_rc);
        return 1;
    }
    const root: i32 = @intCast(root_rc);
    defer _ = linux.close(root);
    if (!makePath(root, PARTIAL)) return 1;

    u.print(1, "userland: Debian's tree in {s}: {d} packages, {d} MiB, from {s}\n", .{ u.span(args.root), count, total >> 20, archive });
    if (!fetchAll(root, list_text, archive, count)) return 1;
    if (!unpackAll(root, list_text, count)) return 1;
    if (!dpkgDatabase(root)) return 1;
    linux.sync();
    return switch (installWithDpkg(root, u.span(args.root))) {
        .done => 0,
        .not_yet => 0,
        .failed => 1,
    };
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
    const files = [_]struct { [*:0]const u8, []const u8 }{
        .{ "var/lib/dpkg/status", "" },
        .{ "var/lib/dpkg/available", "" },
        .{ "var/lib/dpkg/arch", "amd64\n" },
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

const Installed = enum { done, not_yet, failed };

/// Debian's own `dpkg`, run in the tree, installing every package from
/// the cache again and configuring it, as `debootstrap`'s second stage:
/// `dpkg` marked installed, then `base-passwd`, `base-files`, `dpkg` and
/// the C library with `dpkg --force-depends --install`, then the rest
/// `--unpack`ed and all of it `--configure`d. Not yet: `dpkg` does not
/// run on MyOS yet (PROG-1), and nothing runs in the tree before it is
/// laid over the root or entered by `chroot` (FS-53).
fn installWithDpkg(root: i32, root_path: []const u8) Installed {
    _ = root;
    u.print(1, "userland: Debian's packages are unpacked in {s}, and in {s} there; left, not done by this version: Debian's own dpkg in the tree installs and configures each of them, then the link /var/lib/myos/userland makes it the userland of the next boot\n", .{ root_path, ARCHIVES });
    return .not_yet;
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
