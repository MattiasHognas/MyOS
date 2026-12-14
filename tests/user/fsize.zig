//! `/test/fsize`: `RLIMIT_FSIZE`, the largest a process may make a
//! regular file, as Linux keeps it. With the limit set and `SIGXFSZ`
//! caught: a write that would go past it is cut at it, and one that
//! starts there is `EFBIG` with `SIGXFSZ` sent; the same for `pwrite64`,
//! `writev` and `pwritev` (cut without a signal when a later buffer meets
//! it), a write with `O_APPEND` (counted from the end), `sendfile` and
//! `copy_file_range`; `ftruncate`, `truncate` and `fallocate` that would
//! make the file larger than the limit are `EFBIG` with the signal, ones
//! that do not are not. With the signal ignored the calls fail all the
//! same and the program goes on; by default the signal ends it. A pipe,
//! a socket and `/dev/null` take writes of any size; with no limit a
//! file grows as before.
//!
//! Exits with 0, or with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const O = abi.O;

const SIGXFSZ = 25;
const SA_RESTORER = 0x0400_0000;
const FALLOC_FL_KEEP_SIZE = 1;
const PAGE = 4096;
/// Not a whole number of pages, so that a cut is seen to be at it.
const LIMIT = 3 * PAGE + 100;
const PATH = "/tmp/fsize-test";

// The restorer the handler returns through: `rt_sigreturn`.
comptime {
    asm (
        \\.section .text
        \\.global fsize_restorer
        \\fsize_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\  ud2
    );
}
extern fn fsize_restorer() callconv(.c) void;

var caught: u32 = 0;

fn onSignal(sig: i32) callconv(.c) void {
    if (sig == SIGXFSZ) @atomicStore(u32, &caught, @atomicLoad(u32, &caught, .monotonic) + 1, .monotonic);
}

fn signals() u32 {
    return @atomicLoad(u32, &caught, .monotonic);
}

fn expect(ok: bool, check: u64) void {
    if (!ok) {
        _ = lib.syscall(Sys.unlink, @intFromPtr(PATH.ptr), 0, 0);
        lib.exit(check);
    }
}

fn setAction(handler: u64) bool {
    const act = abi.SigAction{ .handler = handler, .flags = SA_RESTORER, .restorer = @intFromPtr(&fsize_restorer) };
    return lib.syscall6(Sys.rt_sigaction, SIGXFSZ, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) == 0;
}

fn setLimit(cur: u64) bool {
    const lim = abi.RLimit{ .cur = cur, .max = abi.RLIM_INFINITY };
    return lib.syscall6(Sys.prlimit64, 0, abi.RLIMIT.FSIZE, @intFromPtr(&lim), 0, 0, 0) == 0;
}

fn openFile(flags: u64) u64 {
    return lib.syscall6(Sys.openat, @bitCast(@as(i64, abi.AT_FDCWD)), @intFromPtr(PATH.ptr), flags, 0o600, 0, 0);
}

fn write(fd: u64, bytes: []const u8) u64 {
    return lib.syscall(Sys.write, fd, @intFromPtr(bytes.ptr), bytes.len);
}

fn pwrite(fd: u64, bytes: []const u8, at: u64) u64 {
    return lib.syscall6(Sys.pwrite64, fd, @intFromPtr(bytes.ptr), bytes.len, at, 0, 0);
}

fn seek(fd: u64, at: u64) u64 {
    return lib.syscall(Sys.lseek, fd, at, 0);
}

fn sizeOf(fd: u64) u64 {
    var st: abi.Stat = undefined;
    if (lib.syscall(Sys.fstat, fd, @intFromPtr(&st), 0) != 0) return std.math.maxInt(u64);
    return @intCast(st.size);
}

fn waitFor(pid: u64) u32 {
    var status: u32 = 0xFFFF;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

var data: [4 * PAGE]u8 = undefined;

pub fn main() noreturn {
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 7 +% 1);
    expect(setAction(@intFromPtr(&onSignal)), 1);
    expect(setLimit(LIMIT), 2);
    var got: abi.RLimit = undefined;
    expect(lib.syscall6(Sys.prlimit64, 0, abi.RLIMIT.FSIZE, 0, @intFromPtr(&got), 0, 0) == 0 and got.cur == LIMIT, 3);

    // write: whole below the limit, cut at it, then EFBIG and the signal.
    const fd = openFile(O.RDWR | O.CREAT | O.TRUNC);
    expect(!lib.isError(fd), 10);
    expect(write(fd, data[0 .. 2 * PAGE]) == 2 * PAGE and signals() == 0, 11);
    expect(write(fd, data[0 .. 2 * PAGE]) == LIMIT - 2 * PAGE and signals() == 0, 12);
    expect(sizeOf(fd) == LIMIT, 13);
    expect(write(fd, data[0..1]) == lib.err(.FBIG) and signals() == 1, 14);
    expect(write(fd, data[0..0]) == 0 and signals() == 1, 15); // nothing to write: no limit met
    expect(sizeOf(fd) == LIMIT, 16);

    // pwrite64: by its own offset.
    expect(pwrite(fd, data[0..100], LIMIT - 10) == 10 and signals() == 1, 20);
    expect(pwrite(fd, data[0..1], LIMIT + 5) == lib.err(.FBIG) and signals() == 2, 21);
    expect(pwrite(fd, data[0..50], 0) == 50, 22); // well below: as always

    // writev and pwritev: cut at the limit inside a later buffer, or
    // before one that starts at it, with no signal; EFBIG at the limit.
    const two = [2]abi.IoVec{
        .{ .base = @intFromPtr(&data), .len = 30 },
        .{ .base = @intFromPtr(&data) + 30, .len = 100 },
    };
    expect(seek(fd, LIMIT - 50) == LIMIT - 50, 30);
    expect(lib.syscall(Sys.writev, fd, @intFromPtr(&two), 2) == 50 and signals() == 2, 31);
    expect(lib.syscall6(Sys.pwritev, fd, @intFromPtr(&two), 2, LIMIT - 30, 0, 0) == 30 and signals() == 2, 32);
    expect(lib.syscall(Sys.writev, fd, @intFromPtr(&two), 2) == lib.err(.FBIG) and signals() == 3, 33);
    expect(lib.syscall6(Sys.pwritev, fd, @intFromPtr(&two), 2, LIMIT, 0, 0) == lib.err(.FBIG) and signals() == 4, 34);

    // O_APPEND: from the end, which is the limit.
    const app = openFile(O.WRONLY | O.APPEND);
    expect(!lib.isError(app), 40);
    expect(write(app, data[0..1]) == lib.err(.FBIG) and signals() == 5, 41);
    expect(lib.close(app) == 0, 42);

    // ftruncate and truncate: larger than the limit is refused; smaller,
    // or up to it, is not.
    expect(lib.syscall(Sys.ftruncate, fd, LIMIT + 1, 0) == lib.err(.FBIG) and signals() == 6, 50);
    expect(sizeOf(fd) == LIMIT, 51);
    expect(lib.syscall(Sys.ftruncate, fd, 100, 0) == 0 and sizeOf(fd) == 100, 52);
    expect(lib.syscall(Sys.ftruncate, fd, LIMIT, 0) == 0 and sizeOf(fd) == LIMIT, 53);
    expect(lib.syscall(Sys.ftruncate, fd, 100, 0) == 0, 54);
    expect(lib.syscall(Sys.truncate, @intFromPtr(PATH.ptr), LIMIT + PAGE, 0) == lib.err(.FBIG) and signals() == 7, 55);
    expect(sizeOf(fd) == 100, 56);
    expect(lib.syscall(Sys.truncate, @intFromPtr(PATH.ptr), LIMIT, 0) == 0 and sizeOf(fd) == LIMIT, 57);

    // fallocate: making the file larger than the limit is refused, as
    // Linux's filesystems do (`inode_newsize_ok`); keeping its size is not.
    expect(lib.syscall6(Sys.fallocate, fd, 0, LIMIT, 10, 0, 0) == lib.err(.FBIG) and signals() == 8, 60);
    expect(lib.syscall6(Sys.fallocate, fd, FALLOC_FL_KEEP_SIZE, LIMIT, 10, 0, 0) == 0 and signals() == 8, 61);
    expect(lib.syscall6(Sys.fallocate, fd, 0, 0, 10, 0, 0) == 0 and sizeOf(fd) == LIMIT, 62);

    // sendfile and copy_file_range write the file in the kernel: the same.
    const motd = lib.open("/etc/motd");
    expect(!lib.isError(motd), 70);
    expect(seek(fd, LIMIT - 5) == LIMIT - 5, 71);
    expect(lib.syscall6(Sys.sendfile, fd, motd, 0, 16, 0, 0) == 5 and signals() == 8, 72);
    expect(lib.syscall6(Sys.sendfile, fd, motd, 0, 16, 0, 0) == lib.err(.FBIG) and signals() == 9, 73);
    var off_in: u64 = 0;
    var off_out: u64 = LIMIT - 3;
    expect(lib.syscall6(Sys.copy_file_range, motd, @intFromPtr(&off_in), fd, @intFromPtr(&off_out), 16, 0) == 3 and signals() == 9, 74);
    expect(lib.syscall6(Sys.copy_file_range, motd, @intFromPtr(&off_in), fd, @intFromPtr(&off_out), 16, 0) == lib.err(.FBIG) and signals() == 10, 75);
    expect(off_out == LIMIT and sizeOf(fd) == LIMIT, 76);
    expect(lib.close(motd) == 0, 77);

    // Ignored: the calls fail all the same, and the program goes on.
    expect(setAction(1), 80);
    expect(write(fd, data[0..1]) == lib.err(.FBIG), 81);
    expect(lib.syscall(Sys.ftruncate, fd, 2 * LIMIT, 0) == lib.err(.FBIG), 82);
    expect(signals() == 10, 83);

    // What is no regular file has no such limit.
    expect(setLimit(100), 90);
    var p: [2]i32 = .{ -1, -1 };
    expect(lib.syscall(Sys.pipe2, @intFromPtr(&p), 0, 0) == 0, 91);
    expect(write(@intCast(p[1]), data[0..PAGE]) == PAGE, 92);
    var back: [PAGE]u8 = undefined;
    var n: usize = 0;
    while (n < PAGE) {
        const r = lib.read(@intCast(p[0]), back[n..]);
        expect(!lib.isError(r) and r != 0, 93);
        n += r;
    }
    _ = lib.close(@intCast(p[0]));
    _ = lib.close(@intCast(p[1]));
    var s: [2]i32 = .{ -1, -1 };
    expect(lib.syscall6(Sys.socketpair, 1, 1, 0, @intFromPtr(&s), 0, 0) == 0, 94); // AF_UNIX, SOCK_STREAM
    expect(write(@intCast(s[0]), data[0..PAGE]) == PAGE, 95);
    _ = lib.close(@intCast(s[0]));
    _ = lib.close(@intCast(s[1]));
    const null_dev = lib.syscall6(Sys.openat, @bitCast(@as(i64, abi.AT_FDCWD)), @intFromPtr("/dev/null"), O.WRONLY, 0, 0, 0);
    expect(!lib.isError(null_dev) and write(null_dev, data[0..PAGE]) == PAGE, 96);
    _ = lib.close(null_dev);

    // By default the signal ends the process.
    expect(setAction(0), 100);
    const child = lib.syscall(Sys.fork, 0, 0, 0);
    if (child == 0) {
        _ = write(fd, data[0..1]);
        lib.exit(1); // not reached
    }
    expect(!lib.isError(child) and waitFor(child) & 0x7f == SIGXFSZ, 101);

    // No limit: the file grows past where it was.
    expect(setLimit(abi.RLIM_INFINITY), 110);
    expect(pwrite(fd, data[0..PAGE], LIMIT) == PAGE and sizeOf(fd) == LIMIT + PAGE, 111);

    expect(lib.close(fd) == 0, 120);
    expect(lib.syscall(Sys.unlink, @intFromPtr(PATH.ptr), 0, 0) == 0, 121);
    lib.exit(0);
}
