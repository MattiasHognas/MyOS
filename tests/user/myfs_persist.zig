//! `/test/myfs_persist write|read`: the ring-3 half of the "persist"
//! scenario, on the myfs volume the kernel has mounted at `/mnt`
//! (`tests/kernel/myfs_persist.zig` says what is written and what is
//! promised). `write`, in the first boot: makes the files, `fsync`ing
//! some and saying so (`MYOS_MYFS_REC S <mark>`), and leaves the rest
//! unsynced. `read`, in the second boot: checks the promises with every
//! `fsync` of the first boot returned. Exits with 0, or the number of the
//! first failing step or promise.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const plan = @import("myfs_persist");
const abi = lib.abi;
const Sys = lib.Sys;
const O = abi.O;

const ROOT = "/mnt";

var path_buf: [128]u8 = undefined;

/// `ROOT` and `path`, with a NUL.
fn at(path: []const u8) [*:0]const u8 {
    const s = std.fmt.bufPrint(&path_buf, ROOT ++ "{s}\x00", .{path}) catch lib.exit(250);
    return @ptrCast(s.ptr);
}

fn expect(ok: bool, step: u64) void {
    if (!ok) lib.exit(step);
}

var data: [plan.BUF_LEN]u8 = undefined;

/// Write all of `f` to its path (or `path`), in pieces of 3000 bytes;
/// `fsync` it if `sync`. Returns the descriptor, open.
fn writeFile(f: plan.File, path: []const u8, step: u64) u64 {
    const fd = lib.syscall(Sys.open, @intFromPtr(at(path)), O.WRONLY | O.CREAT | O.TRUNC, 0o644);
    expect(!lib.isError(fd), step);
    plan.fill(f, &data);
    var done: usize = 0;
    while (done < f.len) {
        const n = @min(3000, f.len - done);
        expect(lib.syscall(Sys.write, fd, @intFromPtr(&data[done]), n) == n, step + 1);
        done += n;
    }
    return fd;
}

fn mark(name: []const u8) void {
    lib.print("MYOS_MYFS_REC S {s}\n", .{name});
}

fn fsync(fd: u64, step: u64) void {
    expect(lib.syscall(Sys.fsync, fd, 0, 0) == 0, step);
}

fn writePhase() noreturn {
    expect(lib.syscall(Sys.mkdir, @intFromPtr(at(plan.DIR)), 0o755, 0) == 0, 10);
    for (plan.DEEP_DIRS) |d| expect(lib.syscall(Sys.mkdir, @intFromPtr(at(d)), 0o755, 0) == 0, 11);
    // A file synced.
    var fd = writeFile(plan.synced, plan.synced.path, 20);
    fsync(fd, 22);
    _ = lib.close(fd);
    mark("synced");
    // The deep one, synced by `fdatasync`.
    fd = writeFile(plan.deep, plan.deep.path, 30);
    expect(lib.syscall(Sys.fdatasync, fd, 0, 0) == 0, 32);
    _ = lib.close(fd);
    mark("deep");
    // A file synced, then removed without a sync.
    fd = writeFile(plan.gone, plan.gone.path, 40);
    fsync(fd, 42);
    _ = lib.close(fd);
    mark("gone");
    expect(lib.syscall(Sys.unlink, @intFromPtr(at(plan.gone.path)), 0, 0) == 0, 43);
    // Made its size, written through a shared mapping, `msync`ed.
    {
        const f = plan.mapped;
        fd = lib.syscall(Sys.open, @intFromPtr(at(f.path)), O.RDWR | O.CREAT | O.TRUNC, 0o644);
        expect(!lib.isError(fd) and lib.syscall(Sys.ftruncate, fd, f.len, 0) == 0, 44);
        const len = std.mem.alignForward(usize, f.len, 4096);
        const m = lib.syscall6(Sys.mmap, 0, len, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.SHARED, fd, 0);
        expect(!lib.isError(m), 45);
        plan.fill(f, &data);
        @memcpy(@as([*]u8, @ptrFromInt(m))[0..f.len], data[0..f.len]);
        expect(lib.syscall(Sys.msync, m, len, abi.MSYNC.SYNC) == 0, 46);
        mark("mapped");
        expect(lib.syscall(Sys.munmap, m, len, 0) == 0, 47);
        _ = lib.close(fd);
    }
    // `state`, replaced by a temporary file renamed over it: the first
    // versions synced after the rename (by `fsync` of the directory), the
    // last not.
    var version: u64 = 1;
    while (version <= plan.STATE_VERSIONS) : (version += 1) {
        fd = writeFile(plan.stateFile(version), plan.STATE_TMP, 50);
        _ = lib.close(fd);
        const old = at(plan.STATE_TMP);
        var new_buf: [128]u8 = undefined;
        const new = std.fmt.bufPrint(&new_buf, ROOT ++ "{s}\x00", .{plan.STATE}) catch lib.exit(250);
        expect(lib.syscall(Sys.rename, @intFromPtr(old), @intFromPtr(new.ptr), 0) == 0, 52);
        if (version <= plan.STATE_SYNCED) {
            const dir = lib.syscall(Sys.open, @intFromPtr(at(plan.DIR)), O.RDONLY | O.DIRECTORY, 0);
            expect(!lib.isError(dir), 53);
            fsync(dir, 54);
            _ = lib.close(dir);
            var name: [16]u8 = undefined;
            mark(std.fmt.bufPrint(&name, "state{d}", .{version}) catch unreachable);
        }
    }
    // Never synced.
    fd = writeFile(plan.unsynced, plan.unsynced.path, 60);
    _ = lib.close(fd);
    lib.exit(0);
}

/// The volume through the system calls, for `plan.check`.
const Reader = struct {
    pub fn contents(_: Reader, path: []const u8, buf: []u8) ?[]const u8 {
        const fd = lib.syscall(Sys.open, @intFromPtr(at(path)), O.RDONLY, 0);
        if (lib.isError(fd)) return null;
        defer _ = lib.close(fd);
        var len: usize = 0;
        while (len < buf.len) {
            const n = lib.read(fd, buf[len..]);
            if (lib.isError(n)) return null;
            if (n == 0) break;
            len += n;
        }
        return buf[0..len];
    }
};

fn readPhase() noreturn {
    const broken = plan.check(Reader{}, plan.Marks.all, &data);
    if (broken != 0) lib.exit(100 + broken);
    lib.exit(0);
}

pub fn main() noreturn {
    const args = lib.argv();
    expect(args.len == 2, 1);
    const what = std.mem.span(args[1]);
    if (std.mem.eql(u8, what, "write")) writePhase();
    if (std.mem.eql(u8, what, "read")) readPhase();
    lib.exit(2);
}
