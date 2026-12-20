//! `seed`: Debian's first tree, unpacked at the first boot. `init` runs
//! it (from `/usr/lib/myos/seed`, a path no package of Debian's has)
//! before anything else when its command line asks for it (`seed`) and
//! the kernel has a seed: an archive the boot loader put in memory
//! beside the image, which the kernel offers as the read-only block
//! device `/dev/seed` (`src/kernel/block/seed.zig`). It needs no C
//! library: nothing of Debian's is there to run before it is done.
//!
//! The archive is a plain tar (`tools/seed/`), unpacked onto `/` with
//! owners, modes, links and times (`app/untar.zig`). What is written to
//! `/` goes to the userland tree the kernel laid over the root
//! (`/var/lib/myos/userlands/debian` on the state volume, named by the
//! image's command line, `userland=debian`: `src/kernel/fs/sysdisk.zig`),
//! so the tree is Debian's alone. MyOS's accounts (its `/etc/passwd`,
//! `/etc/shadow` and `/etc/group`, read before Debian's files hide them)
//! are then carried into the tree's (`accounts.carryInto`), root's
//! password with them, as `userland install debian` carries them. Once
//! all of it is there and synced,
//! `/var/lib/myos/seeded` (in the tree) is written, synced too: a boot
//! that finds it unpacks nothing, and a boot that ended halfway (no such
//! file) unpacks it all again, over what is there. Either way the seed's
//! memory is then given back to the kernel (`BLKFLSBUF` on `/dev/seed`,
//! as `freeramdisk` asks it of Linux's RAM disk).
//!
//! `seed ARCHIVE ROOT` unpacks the tar file ARCHIVE onto the directory
//! ROOT the same way, marker and all: for trying a seed, on MyOS or on
//! the host (the program is a static Linux program).
//!
//! Exit status: 0 when the tree is there (now or from before), 1 when it
//! could not all be unpacked (the next boot tries again), 2 for wrong
//! arguments.

const std = @import("std");
const linux = std.os.linux;
const u = @import("util");
const untar = @import("untar");
const accounts = @import("accounts");

const DEVICE = "/dev/seed";
/// Below the root: written last, once everything is on the disk.
const MARKER_DIR = "var/lib/myos";
const MARKER = MARKER_DIR ++ "/seeded";
const MARKER_NEW = MARKER_DIR ++ "/seeded.new";

const BLKGETSIZE64: u32 = 0x8008_1272;
const BLKFLSBUF: u32 = 0x1261;

// Not on the stack: the reader's buffers are 72 KiB, and the copy's
// 256 KiB.
var reader: untar.Reader = undefined;
var unpacker: untar.Unpacker = undefined;
var copy_buf: [256 * 1024]u8 = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    const args = init.args.vector;
    if (args.len == 1) return fromDevice();
    if (args.len == 3) return fromFile(args[1], args[2]);
    u.print(2, "usage: seed [ARCHIVE ROOT]\n", .{});
    return 2;
}

/// At boot: `/dev/seed` onto `/`, unless that was done before.
fn fromDevice() u8 {
    const fd = u.open(DEVICE, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        if (u.errnoOf(fd) == 2) return 0; // no seed: nothing to do
        u.complain("seed", DEVICE, fd);
        return 1;
    }
    defer u.close(fd);
    const status = unpackOnce(@intCast(fd), deviceSize(@intCast(fd)), "/");
    giveBack(@intCast(fd));
    return status;
}

/// `seed ARCHIVE ROOT`.
fn fromFile(archive: [*:0]const u8, root: [*:0]const u8) u8 {
    const fd = u.open(archive, u.O.RDONLY | u.O.CLOEXEC, 0);
    if (u.isErr(fd)) {
        u.complain("seed", u.span(archive), fd);
        return 1;
    }
    defer u.close(fd);
    var st: linux.Statx = undefined;
    const rc = linux.statx(@intCast(fd), "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st);
    if (linux.errno(rc) != .SUCCESS) {
        u.complain("seed", u.span(archive), rc);
        return 1;
    }
    return unpackOnce(@intCast(fd), st.size, root);
}

fn deviceSize(fd: i32) u64 {
    var size: u64 = 0;
    if (linux.errno(linux.ioctl(fd, BLKGETSIZE64, @intFromPtr(&size))) != .SUCCESS) return 0;
    return size;
}

/// The seed's memory back to the kernel, which has no more use for it.
fn giveBack(fd: i32) void {
    const size = deviceSize(fd);
    const rc = linux.ioctl(fd, BLKFLSBUF, 0);
    if (linux.errno(rc) != .SUCCESS) return u.complain("seed", "giving the seed's memory back", rc);
    u.print(1, "seed: the seed's {d} MiB of memory given back\n", .{size >> 20});
}

/// Unpack the archive `src` (of `size` bytes) onto `root_path` if its
/// marker is not there yet.
fn unpackOnce(src: i32, size: u64, root_path: [*:0]const u8) u8 {
    const root_rc = u.open(root_path, u.O.RDONLY | u.O.DIRECTORY | u.O.CLOEXEC, 0);
    if (u.isErr(root_rc)) {
        u.complain("seed", u.span(root_path), root_rc);
        return 1;
    }
    const root: i32 = @intCast(root_rc);
    defer _ = linux.close(root);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(root, MARKER, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) == .SUCCESS) {
        u.print(1, "seed: Debian's tree is unpacked already; nothing to do\n", .{});
        return 0;
    }
    // MyOS's own accounts, read before Debian's files are there to hide
    // them, and carried into Debian's after (`accounts.carryInto`).
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const mine = accounts.read(arena.allocator(), null, "/etc") catch {
        u.print(2, "seed: /etc: MyOS's account files cannot be read\n", .{});
        return 1;
    };
    u.print(1, "seed: unpacking Debian's tree ({d} MiB) onto {s}\n", .{ size >> 20, u.span(root_path) });
    const started = u.nowNs();
    unpacker = .{ .root = root, .src = src, .buf = &copy_buf, .options = .{ .owners = linux.geteuid() == 0 } };
    // First everything made, then the directories given their modes,
    // owners and times (what is made in a directory changes its times).
    for ([_]bool{ false, true }) |second| {
        reader = .{ .fd = src };
        while (true) {
            const m = reader.next() catch |e| {
                u.print(2, "seed: the archive, at byte {d}: {s}; Debian's tree is not whole\n", .{ reader.offset, @errorName(e) });
                return 1;
            } orelse break;
            if (second) unpacker.finishDirectory(m) else unpacker.member(m);
        }
    }
    const c = unpacker.counts;
    if (c.devices + c.unknown + c.xattrs + c.kernel_dirs + c.mount_points != 0)
        u.print(1, "seed: not made: {d} device nodes and FIFOs, {d} members of other types, {d} below /dev, /proc and /sys; {d} extended attributes not kept; {d} directories with something mounted on them left as they are\n", .{ c.devices, c.unknown, c.kernel_dirs, c.xattrs, c.mount_points });
    if (c.problems != 0) {
        u.print(2, "seed: {d} things could not be unpacked; Debian's tree is not whole, and the next boot unpacks it again\n", .{c.problems});
        return 1;
    }
    if (!accounts.carryInto("seed", arena.allocator(), mine, @as(usize, @intCast(root)), "etc")) {
        u.print(2, "seed: MyOS's accounts are not in Debian's tree, and the next boot unpacks it again\n", .{});
        return 1;
    }
    linux.sync();
    if (!writeMarker(root, size)) return 1;
    const ms = (u.nowNs() - started) / std.time.ns_per_ms;
    u.print(1, "seed: Debian's tree is unpacked: {d} files ({d} MiB), {d} directories, {d} symbolic links, {d} hard links, in {d}.{d:0>3} s\n", .{ c.files, c.bytes >> 20, c.directories, c.symlinks, c.hard_links, ms / 1000, ms % 1000 });
    return 0;
}

/// `/var/lib/myos/seeded`, whole and on the disk (made under another
/// name and renamed, then the directory synced), after everything else.
fn writeMarker(root: i32, size: u64) bool {
    var at: usize = 0;
    while (at < MARKER_DIR.len) {
        at = std.mem.indexOfScalarPos(u8, MARKER_DIR, at + 1, '/') orelse MARKER_DIR.len;
        var path: [MARKER_DIR.len + 1]u8 = undefined;
        @memcpy(path[0..at], MARKER_DIR[0..at]);
        path[at] = 0;
        const rc = linux.mkdirat(root, path[0..at :0], 0o755);
        if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) return markerFailed(rc);
    }
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true };
    const fd_rc = linux.openat(root, MARKER_NEW, flags, 0o644);
    if (linux.errno(fd_rc) != .SUCCESS) return markerFailed(fd_rc);
    const fd: i32 = @intCast(fd_rc);
    var text: [128]u8 = undefined;
    const line = std.fmt.bufPrint(&text, "Debian's first tree, unpacked from a seed of {d} bytes\n", .{size}) catch unreachable;
    const w = linux.write(fd, line.ptr, line.len);
    const synced = linux.fsync(fd);
    _ = linux.close(fd);
    if (linux.errno(w) != .SUCCESS) return markerFailed(w);
    if (linux.errno(synced) != .SUCCESS) return markerFailed(synced);
    const renamed = linux.renameat(root, MARKER_NEW, root, MARKER);
    if (linux.errno(renamed) != .SUCCESS) return markerFailed(renamed);
    const dir = linux.openat(root, MARKER_DIR, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dir) == .SUCCESS) {
        _ = linux.fsync(@intCast(dir));
        _ = linux.close(@intCast(dir));
    }
    linux.sync();
    return true;
}

fn markerFailed(rc: usize) bool {
    u.complain("seed", "/" ++ MARKER, rc);
    return false;
}
