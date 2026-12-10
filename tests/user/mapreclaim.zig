//! `/test/mapreclaim`: a file mapped shared that is larger than the page
//! cache may be (the kernel test bounds the cache to a few dozen pages
//! while this runs; the volume is mounted at `/mnt` by it). Every page is
//! read through the mapping, twice, and then written through it, read
//! again, synced, and read with `pread`: the cache takes pages back out of
//! the mapping to make room (`pagecache_core.unmapOne`), has those written
//! through it written back first, and a page touched again comes back
//! from the cache or from the file with what was last written to it.
//! Before, the first touch that found the cache full of mapped pages was
//! refused for want of memory.
//!
//! With `private`, the file is mapped private instead (`privatePass`).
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

const PAGE = 4096;
const PAGES = 160;

fn expect(ok: bool, check: u64) void {
    if (!ok) lib.exit(check);
}

/// The byte at `offset` of the file as it is made: not the same in any
/// two pages.
fn made(offset: u64) u8 {
    return @truncate((offset / PAGE) *% 13 +% offset % 241 +% 1);
}

var piece: [8 * PAGE]u8 = undefined;
var path_buf: [48]u8 = undefined;

/// Whether page `page` at `bytes` is as made, but for its byte 5 if it
/// was `written`.
fn pageIs(bytes: []const volatile u8, page: u64, written: bool) bool {
    const at = page * PAGE;
    for ([_]u64{ 0, 5, 6, 1000, PAGE - 1 }) |i| {
        const want = if (written and i == 5) ~made(at + i) else made(at + i);
        if (bytes[i] != want) return false;
    }
    return true;
}

pub fn main() noreturn {
    const pid = lib.syscall(Sys.getpid, 0, 0, 0);
    const path: [*:0]const u8 = @ptrCast((std.fmt.bufPrint(&path_buf, "/mnt/reclaim-{d}\x00", .{pid}) catch lib.exit(1)).ptr);
    const fd = lib.syscall(Sys.open, @intFromPtr(path), O.RDWR | O.CREAT | O.TRUNC, 0o644);
    expect(!lib.isError(fd), 2);
    var at: u64 = 0;
    while (at < PAGES * PAGE) : (at += piece.len) {
        for (&piece, 0..) |*b, i| b.* = made(at + i);
        expect(lib.syscall6(Sys.pwrite64, fd, @intFromPtr(&piece), piece.len, at, 0, 0) == piece.len, 3);
    }
    const argv = lib.argv();
    if (argv.len == 2 and std.mem.eql(u8, std.mem.span(argv[1]), "private")) privatePass(fd, path);
    const m = lib.syscall6(Sys.mmap, 0, PAGES * PAGE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.SHARED, fd, 0);
    expect(!lib.isError(m), 4);
    const bytes: [*]volatile u8 = @ptrFromInt(m);

    // Read, every page; and again from the end.
    for (0..PAGES) |p| expect(pageIs(bytes[p * PAGE ..][0..PAGE], p, false), 10);
    var p: u64 = PAGES;
    while (p > 0) {
        p -= 1;
        expect(pageIs(bytes[p * PAGE ..][0..PAGE], p, false), 11);
    }
    // Written, every page: more dirty pages than the cache may hold.
    for (0..PAGES) |q| bytes[q * PAGE + 5] = ~made(q * PAGE + 5);
    for (0..PAGES) |q| expect(pageIs(bytes[q * PAGE ..][0..PAGE], q, true), 12);
    // A page written, taken back and written again keeps both.
    for (0..PAGES) |q| bytes[q * PAGE + 6] = made(q * PAGE + 6);
    expect(lib.syscall(Sys.msync, m, PAGES * PAGE, 4) == 0, 13); // MS_SYNC
    for (0..PAGES) |q| expect(pageIs(bytes[q * PAGE ..][0..PAGE], q, true), 14);
    // The file has it.
    at = 0;
    while (at < PAGES * PAGE) : (at += piece.len) {
        expect(lib.syscall6(Sys.pread64, fd, @intFromPtr(&piece), piece.len, at, 0, 0) == piece.len, 15);
        for (0..piece.len / PAGE) |i| expect(pageIs(piece[i * PAGE ..][0..PAGE], at / PAGE + i, true), 16);
    }
    expect(lib.munmap(m, PAGES * PAGE) == 0, 17);
    expect(lib.close(fd) == 0, 18);
    expect(lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0) == 0, 19);
    lib.exit(0);
}

/// `/test/mapreclaim private`: the file mapped private instead, its pages
/// the cache's until written. Every page read, twice: the cache takes
/// pages back out of the mapping to make room (the kernel test counts
/// them), and a page touched again comes back from the file. Some
/// written: those are the program's own, kept whatever the cache does,
/// and the file is as made.
fn privatePass(fd: u64, path: [*:0]const u8) noreturn {
    const m = lib.syscall6(Sys.mmap, 0, PAGES * PAGE, abi.PROT.READ | abi.PROT.WRITE, abi.MAP.PRIVATE, fd, 0);
    expect(!lib.isError(m), 30);
    const bytes: [*]volatile u8 = @ptrFromInt(m);
    for (0..PAGES) |p| expect(pageIs(bytes[p * PAGE ..][0..PAGE], p, false), 31);
    // Every eighth page written: a copy of its own.
    var q: u64 = 0;
    while (q < PAGES) : (q += 8) bytes[q * PAGE + 5] = ~made(q * PAGE + 5);
    var p: u64 = PAGES;
    while (p > 0) {
        p -= 1;
        expect(pageIs(bytes[p * PAGE ..][0..PAGE], p, p % 8 == 0), 32);
    }
    for (0..PAGES) |r| expect(pageIs(bytes[r * PAGE ..][0..PAGE], r, r % 8 == 0), 33);
    var at: u64 = 0;
    while (at < PAGES * PAGE) : (at += piece.len) {
        expect(lib.syscall6(Sys.pread64, fd, @intFromPtr(&piece), piece.len, at, 0, 0) == piece.len, 34);
        for (0..piece.len / PAGE) |i| expect(pageIs(piece[i * PAGE ..][0..PAGE], at / PAGE + i, false), 35);
    }
    expect(lib.munmap(m, PAGES * PAGE) == 0, 36);
    expect(lib.close(fd) == 0, 37);
    expect(lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0) == 0, 38);
    lib.exit(0);
}
