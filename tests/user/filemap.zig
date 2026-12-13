//! `/test/filemap`: mappings of files on a disk filesystem, on the test
//! disk's myfs volume (its fourth partition) mounted read-write at /mnt.
//!
//! Private mappings, filled as they are touched (`user_memory.handleFault`,
//! "A page of a file on a disk"):
//!
//!   lazy      a private mapping of 2 MiB of a file costs memory only for
//!             the pages touched, and all of them read right; what the
//!             program writes into it is its own; unmapped, the memory
//!             goes back;
//!   huge      a private mapping of a terabyte (a sparse file) touched at
//!             three places far apart;
//!   code      machine code in a file on the volume, mapped to be run, is
//!             run (what a dynamic loader does with a program's segments);
//!   copies    `read` into a mapping not touched yet and `write` from one:
//!             the kernel's copy faults, and the fault reads the disk;
//!   sigbus    a page of a mapping wholly past the file's end, also after
//!             the file was cut short under it: `SIGBUS`;
//!   threads   four threads fault the same pages of one mapping at once,
//!             each writing its mark into every page: no page is filled
//!             twice, no mark lost;
//!   race      two files mapped in turn at one address while three
//!             threads fault there: once `mmap` returns, every page is the
//!             new file's;
//!   signal    a signal sent while a thread's faults read the disk is
//!             taken when the fault returns to the program.
//!
//! Shared mappings, the page cache's pages (`filemap.zig`):
//!
//!   shared    what the mapping writes `read` sees and what `write` writes
//!             the mapping sees; a read-only mapping sees both and cannot
//!             be made writable; on the medium after `msync`, writes after
//!             it on the medium after `fsync` (a page written back is
//!             made read-only, and its next write marks it dirty again),
//!             the rest after `munmap` and unmounting (the volume mounted
//!             again and read); a page read before it is written; a child
//!             made by `fork` sees and writes the same pages, also after
//!             the parent wrote them back;
//!   cut       a file cut short under its mapping: pages past the new end
//!             give `SIGBUS` though they were mapped, the tail of the last
//!             one reads as zeroes, and grown again, zeroes;
//!   together  four threads write the same shared pages while the main
//!             thread writes them back over and over: on the medium after,
//!             every last write.
//!
//! Private mappings again, now that they map the cache's pages until they
//! write one (`filemap.zig`, "Private mappings"):
//!
//!   seen      what `write` puts in the file is seen on a page the mapping
//!             has read, not on one it has written;
//!   own       a write leaves the file and another mapping as they were;
//!             a child made by `fork` has the parent's copies and the
//!             file's pages, and its write is its own; a mapping made
//!             writable by `mprotect` copies too;
//!   settid    a child's `CLONE_CHILD_SETTID` into a page of a writable
//!             private mapping that was only read: in its own copy; into
//!             one it may only read: not written;
//!   cut       pages past a cut, read and written ones alike, `SIGBUS`;
//!   once      eight processes mapping the same 1 MiB and reading it
//!             take its pages once;
//!   exec      this program copied onto the volume and run eight times
//!             (`hold`): its data and `.bss` as linked, its writes its
//!             own, and the eight take its segments' pages once;
//!   busy      while that copy is open for writing it is not run, and
//!             while it runs it is not opened for writing nor cut by its
//!             path (`ETXTBSY`), but read, and renamed over; it may be
//!             written again once the process that ran it has ended or
//!             run another program, and not while a child it made by
//!             `fork` is there.
//!
//! Everything made is removed and the volume unmounted. Exits with 0, or
//! with the number of the first failing check.

const std = @import("std");

const lib = @import("lib");
pub const panic = lib.panic;
comptime {
    _ = lib; // its `_start` calls `main`
}
const abi = lib.abi;
const Sys = lib.Sys;
const O = abi.O;
const FUTEX = abi.FUTEX;

const DEVICE = "/dev/nvme0n1p4";
const PAGE = 4096;
const R = abi.PROT.READ;
const RW = abi.PROT.READ | abi.PROT.WRITE;
const PRIVATE = abi.MAP.PRIVATE;
const SIGBUS = 7;

const CLONE_VM = 0x100;
const CLONE_FS = 0x200;
const CLONE_FILES = 0x400;
const CLONE_SIGHAND = 0x800;
const CLONE_THREAD = 0x10000;
const CLONE_PARENT_SETTID = 0x100000;
const CLONE_CHILD_CLEARTID = 0x200000;
const CLONE_CHILD_SETTID = 0x1000000;
const SIGCHLD = 17;
const THREAD_FLAGS = CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD | CLONE_PARENT_SETTID | CLONE_CHILD_CLEARTID;

// clone_raw(flags, stack, ptid, ctid, tls) -> tid, as in `/test/threads`;
// the restorer for signal handlers; and a read that may fault, which the
// `SIGBUS` handler sends on as FAULTED.
comptime {
    asm (
        \\.section .text
        \\.global fm_clone
        \\fm_clone:
        \\  mov %rcx, %r10
        \\  mov $56, %eax
        \\  syscall
        \\  test %rax, %rax
        \\  jnz 1f
        \\  pop %rdi
        \\  pop %rax
        \\  call *%rax
        \\  mov %eax, %edi
        \\  mov $60, %eax
        \\  syscall
        \\  ud2
        \\1:
        \\  ret
        \\.global fm_restorer
        \\fm_restorer:
        \\  mov $15, %eax
        \\  syscall
        \\  ud2
        \\.global fm_read
        \\fm_read:
        \\  mov $-1, %rax
        \\.global fm_read_at
        \\fm_read_at:
        \\  movzbl (%rdi), %eax
        \\.global fm_read_end
        \\fm_read_end:
        \\  ret
    );
}
extern fn fm_clone(flags: u64, stack: u64, ptid: u64, ctid: u64, tls: u64) callconv(.c) u64;
extern fn fm_restorer() callconv(.c) void;
extern fn fm_read(addr: u64) callconv(.c) u64;
extern const fm_read_at: u8;
extern const fm_read_end: u8;

/// What `fm_read` gives for an address that faulted.
const FAULTED = ~@as(u64, 0);
const SA_SIGINFO = 0x4;
const SA_RESTORER = 0x0400_0000;

const UContext = extern struct {
    flags: u64,
    link: u64,
    stack_sp: u64,
    stack_flags: i32,
    stack_size: u64,
    regs: [16]u64, // r8 ... rsp, as the kernel lays them out
    rip: u64,
};

/// `SIGBUS` at `fm_read`: it gives FAULTED; anywhere else, a failed check.
fn onBus(_: i32, _: *anyopaque, uc: *UContext) callconv(.c) void {
    if (uc.rip == @intFromPtr(&fm_read_at)) {
        uc.rip = @intFromPtr(&fm_read_end);
    } else _ = lib.syscall(Sys.exit_group, 249, 0, 0);
}

fn expect(ok: bool, check: u64) void {
    if (!ok) _ = lib.syscall(Sys.exit_group, check, 0, 0);
}

fn mount(source: [*:0]const u8, target: [*:0]const u8, fstype: [*:0]const u8, flags: u64) u64 {
    return lib.syscall6(Sys.mount, @intFromPtr(source), @intFromPtr(target), @intFromPtr(fstype), flags, 0, 0);
}

fn umount(target: [*:0]const u8) u64 {
    return lib.syscall(Sys.umount2, @intFromPtr(target), 0, 0);
}

fn open(path: [*:0]const u8, flags: u64) u64 {
    return lib.syscall(Sys.open, @intFromPtr(path), flags, 0o644);
}

fn mmap(addr: u64, len: u64, prot: u64, flags: u64, fd: u64, offset: u64) u64 {
    return lib.syscall6(Sys.mmap, addr, len, prot, flags, fd, offset);
}

fn pwrite(fd: u64, data: []const u8, offset: u64) u64 {
    return lib.syscall6(Sys.pwrite64, fd, @intFromPtr(data.ptr), data.len, offset, 0, 0);
}

fn pread(fd: u64, out: []u8, offset: u64) u64 {
    return lib.syscall6(Sys.pread64, fd, @intFromPtr(out.ptr), out.len, offset, 0, 0);
}

fn unlink(path: [*:0]const u8) u64 {
    return lib.syscall(Sys.unlink, @intFromPtr(path), 0, 0);
}

fn wait(pid: u64) i32 {
    var status: i32 = -1;
    _ = lib.syscall6(Sys.wait4, pid, @intFromPtr(&status), 0, 0, 0, 0);
    return status;
}

/// The byte at `offset` of a patterned file: not the same in any two
/// pages, nor anywhere else in one.
fn patternByte(offset: u64) u8 {
    return @truncate((offset / PAGE) *% 7 +% offset % 251);
}

var page_buf: [16 * PAGE]u8 = undefined;

/// A file of `pages` pages of the pattern at `path`, open for reading and
/// writing.
fn patterned(path: [*:0]const u8, pages: u64) u64 {
    const fd = open(path, O.RDWR | O.CREAT | O.TRUNC);
    expect(!lib.isError(fd), 240);
    var at: u64 = 0;
    while (at < pages * PAGE) : (at += page_buf.len) {
        const n = @min(page_buf.len, pages * PAGE - at);
        for (page_buf[0..n], 0..) |*b, i| b.* = patternByte(at + i);
        expect(pwrite(fd, page_buf[0..n], at) == n, 241);
    }
    return fd;
}

fn isPattern(data: []const u8, offset: u64) bool {
    for (data, 0..) |b, i| if (b != patternByte(offset + i)) return false;
    return true;
}

var statm_buf: [128]u8 = undefined;

/// Pages the process has (`/proc/self/statm`'s second field).
fn resident() u64 {
    const fd = open("/proc/self/statm", O.RDONLY);
    expect(!lib.isError(fd), 242);
    defer _ = lib.close(fd);
    const n = lib.read(fd, &statm_buf);
    expect(!lib.isError(n) and n > 0, 243);
    var it = std.mem.tokenizeScalar(u8, statm_buf[0..n], ' ');
    _ = it.next();
    return std.fmt.parseInt(u64, it.next() orelse "", 10) catch lib.exit(244);
}

/// Whether a child that runs `touch` dies of `SIGBUS`.
fn diesOfSigbus(comptime touch: fn () void) bool {
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        touch();
        lib.exit(0);
    }
    return wait(pid) & 0x7F == SIGBUS;
}

var bus_at: u64 = 0;

fn touchBus() void {
    _ = @as(*const volatile u8, @ptrFromInt(bus_at)).*;
}

// Threads.

const WORKERS = 3;
const STACK_SIZE = 64 * 1024;
const MARKED_PAGES = 256;

const Handle = struct {
    tid: std.atomic.Value(u32) = .init(0),
    stack: u64 = 0,
};

var handles: [WORKERS]Handle = @splat(.{});
var go: std.atomic.Value(u32) = .init(0);
var ready: std.atomic.Value(u32) = .init(0);
var shared_map: u64 = 0;
var wrong: std.atomic.Value(u32) = .init(0);

/// Thread `who` (0 to 3): every page of the mapping read and checked, its
/// mark written at byte `who` of each, all four starting together.
fn marker(who: usize) callconv(.c) u32 {
    _ = ready.fetchAdd(1, .acq_rel);
    while (go.load(.acquire) == 0) std.atomic.spinLoopHint();
    const bytes: [*]volatile u8 = @ptrFromInt(shared_map);
    for (0..MARKED_PAGES) |page| {
        const at = page * PAGE;
        if (bytes[at + 100] != patternByte(at + 100)) _ = wrong.cmpxchgStrong(0, 70, .acq_rel, .monotonic);
        bytes[at + who] = @intCast(0xA0 + who);
    }
    return 0;
}

fn workerEntry(who: usize) callconv(.c) u32 {
    return marker(who);
}

fn futexWait(addr: *const std.atomic.Value(u32), value: u32) void {
    _ = lib.syscall6(Sys.futex, @intFromPtr(addr), FUTEX.WAIT, value, 0, 0, 0);
}

pub fn main() noreturn {
    const argv = lib.argv();
    if (argv.len == 2) {
        const mode = std.mem.span(argv[1]);
        if (std.mem.eql(u8, mode, "hold")) holdMode();
        if (std.mem.eql(u8, mode, "exit")) lib.exit(0);
        if (std.mem.eql(u8, mode, "rerun")) rerunMode();
        if (std.mem.eql(u8, mode, "forked")) forkedMode();
    }
    expect(mount(DEVICE, "/mnt", "myfs", 0) == 0, 1);
    var dir_buf: [32]u8 = undefined;
    const dir = std.fmt.bufPrint(&dir_buf, "/mnt/fm{d}\x00", .{lib.syscall(Sys.getpid, 0, 0, 0)}) catch unreachable;
    const dir_z: [*:0]const u8 = @ptrCast(dir.ptr);
    expect(lib.syscall(Sys.mkdir, @intFromPtr(dir_z), 0o755, 0) == 0, 2);
    expect(lib.syscall(Sys.chdir, @intFromPtr(dir_z), 0, 0) == 0, 3);

    // lazy: 2 MiB mapped, three pages touched, then all of them.
    {
        const pages = 512;
        const fd = patterned("lazy", pages);
        const before = resident();
        const m = mmap(0, pages * PAGE, RW, PRIVATE, fd, 0);
        expect(!lib.isError(m), 10);
        const bytes: [*]volatile u8 = @ptrFromInt(m);
        expect(bytes[0] == patternByte(0) and bytes[500 * PAGE + 7] == patternByte(500 * PAGE + 7) and bytes[pages * PAGE - 1] == patternByte(pages * PAGE - 1), 11);
        // Three pages and the page tables for them, not 1024.
        expect(resident() -| before <= 3 + 6, 12);
        for (0..pages) |page| {
            const at = page * PAGE;
            if (!isPattern(@volatileCast(bytes[at .. at + PAGE]), at)) expect(false, 13);
        }
        expect(resident() -| before >= pages, 14);
        // Written: the program's own page, not the file's.
        bytes[PAGE] = 0x55;
        expect(pread(fd, page_buf[0..1], PAGE) == 1 and page_buf[0] == patternByte(PAGE), 15);
        expect(bytes[PAGE] == 0x55, 16);
        expect(lib.munmap(m, pages * PAGE) == 0, 17);
        expect(resident() <= before + 2, 18);
        expect(lib.close(fd) == 0 and unlink("lazy") == 0, 19);
    }

    // huge: a terabyte, touched at three places.
    {
        const fd = open("huge", O.RDWR | O.CREAT);
        expect(!lib.isError(fd) and lib.syscall(Sys.ftruncate, fd, 1 << 40, 0) == 0, 20);
        expect(pwrite(fd, "far", (1 << 39) + 5) == 3, 21);
        const before = resident();
        const m = mmap(0, 1 << 40, R, PRIVATE, fd, 0);
        expect(!lib.isError(m), 22);
        const bytes: [*]const volatile u8 = @ptrFromInt(m);
        expect(bytes[0] == 0 and bytes[(1 << 39) + 5] == 'f' and bytes[(1 << 39) + 7] == 'r' and bytes[(1 << 40) - 1] == 0, 23);
        expect(resident() -| before <= 3 + 9, 24);
        expect(lib.munmap(m, 1 << 40) == 0 and lib.close(fd) == 0 and unlink("huge") == 0, 25);
    }

    // code: run from a mapping of a file on the volume.
    {
        const fd = open("code", O.RDWR | O.CREAT | O.TRUNC);
        const code = [_]u8{ 0xB8, 0x2A, 0x00, 0x00, 0x00, 0xC3 }; // mov eax, 42; ret
        expect(!lib.isError(fd) and pwrite(fd, &code, 2 * PAGE + 16) == code.len, 30);
        const m = mmap(0, 3 * PAGE, R | abi.PROT.EXEC, PRIVATE, fd, 0);
        expect(!lib.isError(m), 31);
        const func: *const fn () callconv(.c) u32 = @ptrFromInt(m + 2 * PAGE + 16);
        expect(func() == 42, 32);
        expect(lib.munmap(m, 3 * PAGE) == 0 and lib.close(fd) == 0 and unlink("code") == 0, 33);
    }

    // copies: the kernel's copies fault on pages not read yet.
    {
        const a = patterned("a", 4);
        const b = open("b", O.RDWR | O.CREAT | O.TRUNC);
        expect(!lib.isError(b), 40);
        @memset(page_buf[0 .. 2 * PAGE], 0x3C);
        expect(pwrite(b, page_buf[0 .. 2 * PAGE], 0) == 2 * PAGE, 41);
        // `read` into a mapping of `a`: its pages are faulted in (from the
        // disk) by the copy, and then written over.
        const into = mmap(0, 4 * PAGE, RW, PRIVATE, a, 0);
        expect(!lib.isError(into), 42);
        const into_bytes: [*]u8 = @ptrFromInt(into);
        expect(pread(b, into_bytes[PAGE / 2 .. PAGE / 2 + 2 * PAGE], 0) == 2 * PAGE, 43);
        expect(isPattern(into_bytes[0 .. PAGE / 2], 0) and std.mem.allEqual(u8, into_bytes[PAGE / 2 .. PAGE / 2 + 2 * PAGE], 0x3C), 44);
        expect(isPattern(into_bytes[PAGE / 2 + 2 * PAGE .. 4 * PAGE], PAGE / 2 + 2 * PAGE), 45);
        // `write` from a mapping of `a` not touched yet: the copy reads it.
        const from = mmap(0, 4 * PAGE, R, PRIVATE, a, 0);
        expect(!lib.isError(from), 46);
        const from_bytes: [*]const u8 = @ptrFromInt(from);
        expect(pwrite(b, from_bytes[100 .. 3 * PAGE], 0) == 3 * PAGE - 100, 47);
        expect(pread(b, page_buf[0 .. 3 * PAGE - 100], 0) == 3 * PAGE - 100 and isPattern(page_buf[0 .. 3 * PAGE - 100], 100), 48);
        expect(lib.munmap(into, 4 * PAGE) == 0 and lib.munmap(from, 4 * PAGE) == 0, 49);
        expect(lib.close(a) == 0 and lib.close(b) == 0 and unlink("a") == 0 and unlink("b") == 0, 50);
    }

    // sigbus: past the end, and past an end cut short under it.
    {
        const fd = patterned("short", 4);
        const m = mmap(0, 5 * PAGE, R, PRIVATE, fd, 0);
        expect(!lib.isError(m), 55);
        const bytes: [*]const volatile u8 = @ptrFromInt(m);
        expect(bytes[3 * PAGE + 9] == patternByte(3 * PAGE + 9), 56);
        bus_at = m + 4 * PAGE; // wholly past the end
        expect(diesOfSigbus(touchBus), 57);
        expect(lib.syscall(Sys.ftruncate, fd, PAGE + 10, 0) == 0, 58);
        bus_at = m + 2 * PAGE + 100; // past the new end, never touched
        expect(diesOfSigbus(touchBus), 59);
        // Within the new last page: what is past the end reads as zeroes.
        expect(bytes[PAGE + 9] == patternByte(PAGE + 9) and bytes[PAGE + 10] == 0 and bytes[2 * PAGE - 1] == 0, 60);
        expect(lib.munmap(m, 5 * PAGE) == 0 and lib.close(fd) == 0 and unlink("short") == 0, 62);
    }

    // threads: four at once on the same pages.
    {
        const fd = patterned("marked", MARKED_PAGES);
        shared_map = mmap(0, MARKED_PAGES * PAGE, RW, PRIVATE, fd, 0);
        expect(!lib.isError(shared_map), 65);
        go.store(0, .release);
        ready.store(0, .release);
        for (&handles, 0..) |*h, i| {
            h.stack = lib.mmap(0, STACK_SIZE, RW, abi.MAP.STACK);
            expect(!lib.isError(h.stack), 66);
            const top: [*]u64 = @ptrFromInt(h.stack + STACK_SIZE);
            (top - 1)[0] = @intFromPtr(&workerEntry);
            (top - 2)[0] = i + 1;
            expect(!lib.isError(fm_clone(THREAD_FLAGS, @intFromPtr(top - 2), @intFromPtr(&h.tid), @intFromPtr(&h.tid), 0)), 67);
        }
        while (ready.load(.acquire) < WORKERS) std.atomic.spinLoopHint();
        go.store(1, .release);
        _ = marker(0);
        for (&handles) |*h| {
            while (true) {
                const tid = h.tid.load(.acquire);
                if (tid == 0) break;
                futexWait(&h.tid, tid);
            }
            _ = lib.munmap(h.stack, STACK_SIZE);
        }
        expect(wrong.load(.acquire) == 0, 68);
        const bytes: [*]const u8 = @ptrFromInt(shared_map);
        for (0..MARKED_PAGES) |page| {
            const at = page * PAGE;
            for (0..4) |who| expect(bytes[at + who] == 0xA0 + who, 69);
            expect(isPattern(bytes[at + 4 .. at + PAGE], at + 4), 71);
        }
        expect(lib.munmap(shared_map, MARKED_PAGES * PAGE) == 0 and lib.close(fd) == 0 and unlink("marked") == 0, 72);
    }

    racePart();
    signalPart();
    sharedParts(dir);
    privateParts();
    execParts();

    expect(lib.syscall(Sys.chdir, @intFromPtr("/"), 0, 0) == 0, 90);
    expect(lib.syscall(Sys.rmdir, @intFromPtr(dir_z), 0, 0) == 0, 91);
    expect(umount("/mnt") == 0, 92);
    lib.exit(0);
}

const RACE_PAGES = 16;
var race_base: u64 = 0;
var race_stop: std.atomic.Value(u32) = .init(0);

fn nowNs() u64 {
    var ts: abi.TimeSpec = undefined;
    _ = lib.syscall(Sys.clock_gettime, abi.CLOCK.MONOTONIC, @intFromPtr(&ts), 0);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// The other file of the race: each byte the pattern's, inverted.
fn otherByte(offset: u64) u8 {
    return ~patternByte(offset);
}

/// A reader of the race: faults the pages of the mapping in, over and over
/// (each fault reads the disk without the address-space lock).
fn raceReader(who: usize) callconv(.c) u32 {
    _ = ready.fetchAdd(1, .acq_rel);
    const bytes: [*]const volatile u8 = @ptrFromInt(race_base);
    var page: usize = who;
    while (race_stop.load(.acquire) == 0) : (page = (page + 7) % RACE_PAGES) {
        const b = bytes[page * PAGE + 3];
        if (b != patternByte(page * PAGE + 3) and b != otherByte(page * PAGE + 3)) _ = wrong.cmpxchgStrong(0, 75, .acq_rel, .monotonic);
    }
    return 0;
}

/// Mappings of two files replaced by each other at one address while
/// three threads fault their pages in: once `mmap` has returned, every
/// page there is the new file's (a fault that read the old file's page
/// while the lock was let go looks again before it maps it).
fn racePart() void {
    const x = patterned("x", RACE_PAGES);
    const y = open("y", O.RDWR | O.CREAT | O.TRUNC);
    expect(!lib.isError(y), 76);
    for (0..RACE_PAGES) |page| {
        for (page_buf[0..PAGE], 0..) |*b, i| b.* = otherByte(page * PAGE + i);
        expect(pwrite(y, page_buf[0..PAGE], page * PAGE) == PAGE, 77);
    }
    race_base = mmap(0, RACE_PAGES * PAGE, R, PRIVATE, x, 0);
    expect(!lib.isError(race_base), 78);
    race_stop.store(0, .release);
    ready.store(0, .release);
    for (&handles, 0..) |*h, i| {
        h.stack = lib.mmap(0, STACK_SIZE, RW, abi.MAP.STACK);
        expect(!lib.isError(h.stack), 79);
        const top: [*]u64 = @ptrFromInt(h.stack + STACK_SIZE);
        (top - 1)[0] = @intFromPtr(&raceReader);
        (top - 2)[0] = i;
        expect(!lib.isError(fm_clone(THREAD_FLAGS, @intFromPtr(top - 2), @intFromPtr(&h.tid), @intFromPtr(&h.tid), 0)), 80);
    }
    while (ready.load(.acquire) < WORKERS) std.atomic.spinLoopHint();
    const until = nowNs() + 100 * std.time.ns_per_ms;
    var round: usize = 0;
    while (round < 20 or nowNs() < until) : (round += 1) {
        const now_y = round % 2 == 0;
        const at = mmap(race_base, RACE_PAGES * PAGE, R, PRIVATE | abi.MAP.FIXED, if (now_y) y else x, 0);
        expect(at == race_base, 81);
        const bytes: [*]const volatile u8 = @ptrFromInt(race_base);
        for (0..RACE_PAGES) |page| {
            const b = bytes[page * PAGE + 3];
            const want = if (now_y) otherByte(page * PAGE + 3) else patternByte(page * PAGE + 3);
            expect(b == want, 82);
        }
    }
    race_stop.store(1, .release);
    for (&handles) |*h| {
        while (true) {
            const tid = h.tid.load(.acquire);
            if (tid == 0) break;
            futexWait(&h.tid, tid);
        }
        _ = lib.munmap(h.stack, STACK_SIZE);
    }
    expect(wrong.load(.acquire) == 0, 83);
    expect(lib.munmap(race_base, RACE_PAGES * PAGE) == 0, 84);
    expect(lib.close(x) == 0 and lib.close(y) == 0 and unlink("x") == 0 and unlink("y") == 0, 85);
}

const SIGUSR1 = 10;
var signalled: std.atomic.Value(u32) = .init(0);
var fault_started: std.atomic.Value(u32) = .init(0);
var fault_done: std.atomic.Value(u32) = .init(0);

fn onUsr1(_: i32, _: *anyopaque, _: *UContext) callconv(.c) void {
    signalled.store(1, .release);
}

/// The thread the signal is for: page faults that read the disk (with
/// interrupts on), then nothing but reading memory it has, waiting for
/// the signal's handler, for a while at most.
fn faulter(_: usize) callconv(.c) u32 {
    fault_started.store(1, .release);
    const bytes: [*]const volatile u8 = @ptrFromInt(race_base);
    var sum: u32 = 0;
    for (0..SIGNAL_PAGES) |page| sum +%= bytes[page * PAGE];
    var spins: u64 = 0;
    while (signalled.load(.acquire) == 0 and spins < 1 << 26) : (spins += 1) sum +%= bytes[(spins % SIGNAL_PAGES) * PAGE];
    fault_done.store(sum | 1, .release);
    return 0;
}

const SIGNAL_PAGES = 256;

/// A signal sent to a thread while its page faults read a disk (with
/// interrupts on) is taken when the fault returns to the program, as
/// after any interrupt: the thread does not have to come through the
/// kernel again for it.
fn signalPart() void {
    const act = abi.SigAction{ .handler = @intFromPtr(&onUsr1), .flags = SA_SIGINFO | SA_RESTORER, .restorer = @intFromPtr(&fm_restorer), .mask = 0 };
    expect(lib.syscall6(Sys.rt_sigaction, SIGUSR1, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) == 0, 86);
    const fd = patterned("signalled", SIGNAL_PAGES);
    for (0..4) |_| {
        race_base = mmap(0, SIGNAL_PAGES * PAGE, R, PRIVATE, fd, 0);
        expect(!lib.isError(race_base), 87);
        signalled.store(0, .release);
        fault_started.store(0, .release);
        fault_done.store(0, .release);
        const h = &handles[0];
        h.stack = lib.mmap(0, STACK_SIZE, RW, abi.MAP.STACK);
        expect(!lib.isError(h.stack), 88);
        const top: [*]u64 = @ptrFromInt(h.stack + STACK_SIZE);
        (top - 1)[0] = @intFromPtr(&faulter);
        (top - 2)[0] = 0;
        expect(!lib.isError(fm_clone(THREAD_FLAGS, @intFromPtr(top - 2), @intFromPtr(&h.tid), @intFromPtr(&h.tid), 0)), 89);
        while (fault_started.load(.acquire) == 0) std.atomic.spinLoopHint();
        const pid = lib.syscall(Sys.getpid, 0, 0, 0);
        expect(lib.syscall(Sys.tgkill, pid, h.tid.load(.acquire), SIGUSR1) == 0, 93);
        while (true) {
            const tid = h.tid.load(.acquire);
            if (tid == 0) break;
            futexWait(&h.tid, tid);
        }
        _ = lib.munmap(h.stack, STACK_SIZE);
        expect(signalled.load(.acquire) == 1, 94);
        expect(lib.munmap(race_base, SIGNAL_PAGES * PAGE) == 0, 95);
    }
    expect(lib.close(fd) == 0 and unlink("signalled") == 0, 96);
    const dfl = abi.SigAction{};
    _ = lib.syscall6(Sys.rt_sigaction, SIGUSR1, @intFromPtr(&dfl), 0, abi.SIGSET_SIZE, 0, 0);
}

const SHARED = abi.MAP.SHARED;

fn msync(addr: u64, len: u64) u64 {
    return lib.syscall(Sys.msync, addr, len, abi.MSYNC.SYNC);
}

/// The volume unmounted and mounted again: what it says now is what is on
/// the medium (the cache's pages of the partition are dropped with the
/// unmount: `pagecache.closeDevice`).
fn remount(dir: []const u8) void {
    expect(lib.syscall(Sys.chdir, @intFromPtr("/"), 0, 0) == 0, 200);
    expect(umount("/mnt") == 0, 201);
    expect(mount(DEVICE, "/mnt", "myfs", 0) == 0, 202);
    var b: [40]u8 = undefined;
    const z = std.fmt.bufPrint(&b, "{s}\x00", .{dir}) catch unreachable;
    expect(lib.syscall(Sys.chdir, @intFromPtr(z.ptr), 0, 0) == 0, 203);
}

/// The byte at `offset` of the file `path`.
fn byteAt(path: [*:0]const u8, offset: u64) u8 {
    const fd = open(path, O.RDONLY);
    expect(!lib.isError(fd), 204);
    defer _ = lib.close(fd);
    var one: [1]u8 = undefined;
    expect(pread(fd, &one, offset) == 1, 205);
    return one[0];
}

const SHARED_PAGES = 64;
var shared_rounds: std.atomic.Value(u32) = .init(0);

/// Thread `who`: its mark (the round) written at byte `who` of every page
/// of the shared mapping, round after round, while the main thread
/// writes the pages back (`msync`) under it.
fn sharedMarker(who: usize) callconv(.c) u32 {
    _ = ready.fetchAdd(1, .acq_rel);
    while (go.load(.acquire) == 0) std.atomic.spinLoopHint();
    const bytes: [*]volatile u8 = @ptrFromInt(shared_map);
    for (1..21) |round| {
        for (0..SHARED_PAGES) |page| bytes[page * PAGE + who] = @intCast(round);
    }
    _ = shared_rounds.fetchAdd(1, .acq_rel);
    return 0;
}

/// Shared mappings of a myfs file (`filemap.zig`).
fn sharedParts(dir: []const u8) void {
    // One copy: the mapping's writes are `read`'s, `write`'s are the
    // mapping's.
    {
        const fd = patterned("shared", 8);
        const m = mmap(0, 8 * PAGE, RW, SHARED, fd, 0);
        expect(!lib.isError(m), 100);
        const bytes: [*]volatile u8 = @ptrFromInt(m);
        expect(bytes[PAGE + 3] == patternByte(PAGE + 3), 101);
        bytes[100] = 'X';
        expect(pread(fd, page_buf[0..1], 100) == 1 and page_buf[0] == 'X', 102);
        expect(pwrite(fd, "YZ", 2 * PAGE + 5) == 2, 103);
        expect(bytes[2 * PAGE + 5] == 'Y' and bytes[2 * PAGE + 6] == 'Z', 104);
        bytes[3 * PAGE + 7] = 'W'; // a page `write` has not seen yet
        expect(pwrite(fd, "V", 3 * PAGE + 8) == 1 and bytes[3 * PAGE + 7] == 'W' and bytes[3 * PAGE + 8] == 'V', 105);
        // A mapping that may only read sees them as well, and cannot be
        // made writable through a descriptor not open for writing.
        const ro_fd = open("shared", O.RDONLY);
        const ro = mmap(0, 8 * PAGE, R, SHARED, ro_fd, 0);
        expect(!lib.isError(ro) and @as(*const volatile u8, @ptrFromInt(ro + 100)).* == 'X', 106);
        expect(lib.mprotect(ro, PAGE, RW) == lib.err(.ACCES), 107);
        expect(mmap(0, PAGE, RW, SHARED, ro_fd, 0) == lib.err(.ACCES), 108);
        expect(lib.munmap(ro, 8 * PAGE) == 0 and lib.close(ro_fd) == 0, 109);
        // On the medium after `msync`: written again after it (the pages
        // were made read-only to be written back, so the next write faults
        // and makes them dirty again), on it after `fsync`.
        bytes[4 * PAGE] = 'M';
        expect(msync(m, 8 * PAGE) == 0, 110);
        bytes[4 * PAGE + 1] = 'N';
        bytes[100] = 'x';
        expect(lib.syscall(Sys.fsync, fd, 0, 0) == 0, 111);
        // And with neither: on it once unmapped and unmounted; also a page
        // read first and written after (mapped read-only, then made
        // writable by its write fault).
        bytes[5 * PAGE + 9] = 'U';
        expect(bytes[7 * PAGE + 2] == patternByte(7 * PAGE + 2), 112);
        bytes[7 * PAGE + 2] = 'R';
        // Shared with a child made by `fork`, both ways; the child's
        // writes are found when the page is written back (it is one of the
        // object's mappers): it writes, the parent writes the page back,
        // the child writes again.
        var to_parent: [2]i32 = undefined;
        var to_child: [2]i32 = undefined;
        expect(lib.syscall(Sys.pipe, @intFromPtr(&to_parent), 0, 0) == 0 and lib.syscall(Sys.pipe, @intFromPtr(&to_child), 0, 0) == 0, 141);
        const pid = lib.syscall(Sys.fork, 0, 0, 0);
        if (pid == 0) {
            if (bytes[5 * PAGE + 9] != 'U') lib.exit(1);
            bytes[6 * PAGE] = 'C';
            var one: [1]u8 = .{0};
            _ = lib.syscall(Sys.write, @intCast(to_parent[1]), @intFromPtr(&one), 1);
            if (lib.read(@intCast(to_child[0]), &one) != 1) lib.exit(2);
            bytes[6 * PAGE + 1] = 'D';
            lib.exit(0);
        }
        var one: [1]u8 = undefined;
        expect(lib.read(@intCast(to_parent[0]), &one) == 1, 142);
        expect(bytes[6 * PAGE] == 'C' and pread(fd, page_buf[0..1], 6 * PAGE) == 1 and page_buf[0] == 'C', 113);
        expect(msync(m, 8 * PAGE) == 0, 143);
        expect(lib.syscall(Sys.write, @intCast(to_child[1]), @intFromPtr(&one), 1) == 1, 144);
        expect(wait(pid) == 0, 145);
        for ([_]i32{ to_parent[0], to_parent[1], to_child[0], to_child[1] }) |p| _ = lib.close(@intCast(p));
        expect(lib.munmap(m, 8 * PAGE) == 0 and lib.close(fd) == 0, 114);
        remount(dir);
        expect(byteAt("shared", 100) == 'x' and byteAt("shared", 2 * PAGE + 5) == 'Y', 115);
        expect(byteAt("shared", 4 * PAGE) == 'M' and byteAt("shared", 4 * PAGE + 1) == 'N', 116);
        expect(byteAt("shared", 5 * PAGE + 9) == 'U' and byteAt("shared", 6 * PAGE) == 'C', 117);
        expect(byteAt("shared", 6 * PAGE + 1) == 'D', 146);
        expect(byteAt("shared", 7 * PAGE + 2) == 'R' and byteAt("shared", 7 * PAGE + 1) == patternByte(7 * PAGE + 1), 118);
        expect(unlink("shared") == 0, 119);
    }

    // Cut short under the mapping: pages past the new end, touched
    // before, are gone (`SIGBUS`); the last one's tail reads as zeroes;
    // grown again, zeroes.
    {
        const act = abi.SigAction{ .handler = @intFromPtr(&onBus), .flags = SA_SIGINFO | SA_RESTORER, .restorer = @intFromPtr(&fm_restorer), .mask = 0 };
        expect(lib.syscall6(Sys.rt_sigaction, SIGBUS, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) == 0, 120);
        const fd = patterned("cut", 4);
        const m = mmap(0, 4 * PAGE, RW, SHARED, fd, 0);
        expect(!lib.isError(m), 121);
        for (0..4) |page| expect(fm_read(m + page * PAGE + 1) == patternByte(page * PAGE + 1), 122);
        @as(*volatile u8, @ptrFromInt(m + 3 * PAGE)).* = 'D'; // dirty, and then cut off
        expect(lib.syscall(Sys.ftruncate, fd, PAGE + 10, 0) == 0, 123);
        expect(fm_read(m + 2 * PAGE + 1) == FAULTED and fm_read(m + 3 * PAGE) == FAULTED, 124);
        expect(fm_read(m + PAGE + 9) == patternByte(PAGE + 9) and fm_read(m + PAGE + 10) == 0, 125);
        expect(lib.syscall(Sys.ftruncate, fd, 3 * PAGE, 0) == 0, 126);
        expect(fm_read(m + 2 * PAGE + 1) == 0 and fm_read(m + PAGE + 100) == 0, 127);
        expect(lib.munmap(m, 4 * PAGE) == 0 and lib.close(fd) == 0 and unlink("cut") == 0, 128);
        const dfl = abi.SigAction{};
        _ = lib.syscall6(Sys.rt_sigaction, SIGBUS, @intFromPtr(&dfl), 0, abi.SIGSET_SIZE, 0, 0);
    }

    // Four threads write the same shared pages while the main thread
    // writes them back over and over: no write is lost.
    {
        const fd = patterned("together", SHARED_PAGES);
        shared_map = mmap(0, SHARED_PAGES * PAGE, RW, SHARED, fd, 0);
        expect(!lib.isError(shared_map), 130);
        go.store(0, .release);
        ready.store(0, .release);
        shared_rounds.store(0, .release);
        for (&handles, 0..) |*h, i| {
            h.stack = lib.mmap(0, STACK_SIZE, RW, abi.MAP.STACK);
            expect(!lib.isError(h.stack), 131);
            const top: [*]u64 = @ptrFromInt(h.stack + STACK_SIZE);
            (top - 1)[0] = @intFromPtr(&sharedMarker);
            (top - 2)[0] = i + 1;
            expect(!lib.isError(fm_clone(THREAD_FLAGS, @intFromPtr(top - 2), @intFromPtr(&h.tid), @intFromPtr(&h.tid), 0)), 132);
        }
        while (ready.load(.acquire) < WORKERS) std.atomic.spinLoopHint();
        go.store(1, .release);
        while (shared_rounds.load(.acquire) < WORKERS) expect(msync(shared_map, SHARED_PAGES * PAGE) == 0, 133);
        for (&handles) |*h| {
            while (true) {
                const tid = h.tid.load(.acquire);
                if (tid == 0) break;
                futexWait(&h.tid, tid);
            }
            _ = lib.munmap(h.stack, STACK_SIZE);
        }
        expect(msync(shared_map, SHARED_PAGES * PAGE) == 0, 134);
        expect(lib.munmap(shared_map, SHARED_PAGES * PAGE) == 0 and lib.close(fd) == 0, 135);
        remount(dir);
        const again = open("together", O.RDONLY);
        expect(!lib.isError(again), 136);
        for (0..SHARED_PAGES) |page| {
            expect(pread(again, page_buf[0..8], page * PAGE) == 8, 137);
            for (1..4) |who| expect(page_buf[who] == 20, 138);
            expect(page_buf[0] == patternByte(page * PAGE) and page_buf[4] == patternByte(page * PAGE + 4), 139);
        }
        expect(lib.close(again) == 0 and unlink("together") == 0, 140);
    }
}

// Private mappings: the cache's pages until written.

/// `MemFree` of `/proc/meminfo`, in pages.
fn freePages() u64 {
    const fd = open("/proc/meminfo", O.RDONLY);
    expect(!lib.isError(fd), 245);
    defer _ = lib.close(fd);
    var buf: [512]u8 = undefined;
    const n = lib.read(fd, &buf);
    expect(!lib.isError(n) and n > 0, 246);
    const at = std.mem.indexOf(u8, buf[0..n], "MemFree:") orelse lib.exit(247);
    var it = std.mem.tokenizeAny(u8, buf[at + 8 .. n], " \n");
    return (std.fmt.parseInt(u64, it.next() orelse "", 10) catch lib.exit(248)) / 4;
}

const ONCE_PAGES = 256;
const ONCE_CHILDREN = 8;

fn privateParts() void {
    // seen: what `write` puts in the file is seen through a private
    // mapping on a page it has read (the cache's page), not on one it has
    // written (its own copy), as on Linux.
    {
        const fd = patterned("seen", 4);
        const m = mmap(0, 4 * PAGE, RW, PRIVATE, fd, 0);
        expect(!lib.isError(m), 150);
        const bytes: [*]volatile u8 = @ptrFromInt(m);
        expect(bytes[PAGE + 1] == patternByte(PAGE + 1), 151);
        expect(pwrite(fd, "new", PAGE + 5) == 3, 152);
        expect(bytes[PAGE + 5] == 'n' and bytes[PAGE + 7] == 'w', 153);
        bytes[2 * PAGE] = 'O'; // its own from now on
        expect(pwrite(fd, "late", 2 * PAGE + 1) == 4, 154);
        expect(bytes[2 * PAGE] == 'O' and bytes[2 * PAGE + 1] == patternByte(2 * PAGE + 1), 155);
        expect(pread(fd, page_buf[0..2], 2 * PAGE) == 2 and page_buf[0] == patternByte(2 * PAGE) and page_buf[1] == 'l', 156);
        expect(lib.munmap(m, 4 * PAGE) == 0 and lib.close(fd) == 0 and unlink("seen") == 0, 157);
    }

    // own: a write leaves the file, another mapping and the other
    // process as they were; a child made by `fork` has the parent's
    // copies and the file's pages, and its own write is its own.
    {
        const fd = patterned("own", 4);
        const a = mmap(0, 4 * PAGE, RW, PRIVATE, fd, 0);
        const b = mmap(0, 4 * PAGE, R, PRIVATE, fd, 0);
        expect(!lib.isError(a) and !lib.isError(b), 160);
        const ab: [*]volatile u8 = @ptrFromInt(a);
        const bb: [*]const volatile u8 = @ptrFromInt(b);
        expect(bb[3] == patternByte(3) and ab[PAGE + 3] == patternByte(PAGE + 3), 161);
        ab[0] = 0x77;
        expect(bb[0] == patternByte(0) and byteAt("own", 0) == patternByte(0), 162);
        const pid = lib.syscall(Sys.fork, 0, 0, 0);
        if (pid == 0) {
            if (ab[0] != 0x77 or bb[0] != patternByte(0) or ab[PAGE + 3] != patternByte(PAGE + 3)) lib.exit(1);
            ab[PAGE] = 0x66;
            if (ab[PAGE] != 0x66 or bb[PAGE] != patternByte(PAGE)) lib.exit(2);
            lib.exit(0);
        }
        expect(wait(pid) == 0, 163);
        expect(ab[PAGE] == patternByte(PAGE) and bb[PAGE] == patternByte(PAGE) and byteAt("own", PAGE) == patternByte(PAGE), 164);
        // Made writable, a mapping that only read copies at its first
        // write too.
        expect(lib.mprotect(b, PAGE, RW) == 0, 165);
        @as(*volatile u8, @ptrFromInt(b + 9)).* = 0x55;
        expect(bb[9] == 0x55 and byteAt("own", 9) == patternByte(9) and ab[9] == patternByte(9), 166);
        expect(lib.munmap(a, 4 * PAGE) == 0 and lib.munmap(b, 4 * PAGE) == 0 and lib.close(fd) == 0 and unlink("own") == 0, 167);
    }

    // settid: a child made with `CLONE_CHILD_SETTID` pointed into a page
    // of a private writable mapping that was read and never written (the
    // cache's page, mapped read-only until a write copies it) finds its
    // ID there, in a copy of its own: the parent's page and the file are
    // as they were. Pointed into a mapping it may only read, nothing is
    // written, and the child runs all the same, as on Linux.
    {
        const fd = patterned("settid", 2);
        const m = mmap(0, 2 * PAGE, RW, PRIVATE, fd, 0);
        const r = mmap(0, PAGE, R, PRIVATE, fd, 0);
        expect(!lib.isError(m) and !lib.isError(r), 228);
        const bytes: [*]const volatile u8 = @ptrFromInt(m);
        const rbytes: [*]const volatile u8 = @ptrFromInt(r);
        expect(bytes[PAGE + 64] == patternByte(PAGE + 64) and rbytes[64] == patternByte(64), 229);
        for ([_]u64{ m + PAGE + 64, r + 64 }) |at| {
            const pid = lib.syscall6(Sys.clone, CLONE_CHILD_SETTID | SIGCHLD, 0, 0, at, 0, 0);
            if (pid == 0) {
                const tid: u32 = @intCast(lib.syscall(Sys.gettid, 0, 0, 0));
                const got = @as(*const volatile u32, @ptrFromInt(at)).*;
                if (at == r + 64) lib.exit(if (got == std.mem.readInt(u32, &[4]u8{ patternByte(64), patternByte(65), patternByte(66), patternByte(67) }, .little)) 0 else 2);
                lib.exit(if (got == tid) 0 else 1);
            }
            expect(!lib.isError(pid) and wait(pid) == 0, 230);
        }
        expect(isPattern(@volatileCast(bytes[PAGE .. 2 * PAGE]), PAGE) and byteAt("settid", PAGE + 64) == patternByte(PAGE + 64), 231);
        expect(lib.munmap(m, 2 * PAGE) == 0 and lib.munmap(r, PAGE) == 0 and lib.close(fd) == 0 and unlink("settid") == 0, 232);
    }

    // cut: pages past a cut are taken out of a private mapping,
    // read ones and written ones alike (Linux: `SIGBUS` for both).
    {
        const act = abi.SigAction{ .handler = @intFromPtr(&onBus), .flags = SA_SIGINFO | SA_RESTORER, .restorer = @intFromPtr(&fm_restorer), .mask = 0 };
        expect(lib.syscall6(Sys.rt_sigaction, SIGBUS, @intFromPtr(&act), 0, abi.SIGSET_SIZE, 0, 0) == 0, 170);
        const fd = patterned("cutp", 4);
        const m = mmap(0, 4 * PAGE, RW, PRIVATE, fd, 0);
        expect(!lib.isError(m), 171);
        for (0..4) |page| expect(fm_read(m + page * PAGE + 1) == patternByte(page * PAGE + 1), 172);
        @as(*volatile u8, @ptrFromInt(m + 2 * PAGE)).* = 'P'; // its own copy, then cut off
        expect(lib.syscall(Sys.ftruncate, fd, PAGE + 10, 0) == 0, 173);
        expect(fm_read(m + 2 * PAGE) == FAULTED and fm_read(m + 3 * PAGE + 1) == FAULTED, 174);
        expect(fm_read(m + PAGE + 9) == patternByte(PAGE + 9) and fm_read(m + PAGE + 10) == 0, 175);
        expect(lib.munmap(m, 4 * PAGE) == 0 and lib.close(fd) == 0 and unlink("cutp") == 0, 176);
        const dfl = abi.SigAction{};
        _ = lib.syscall6(Sys.rt_sigaction, SIGBUS, @intFromPtr(&dfl), 0, abi.SIGSET_SIZE, 0, 0);
    }

    // once: eight processes, each mapping the same 1 MiB of a file
    // private and reading it, take its pages once, not eight times.
    {
        const fd = patterned("once", ONCE_PAGES);
        const m = mmap(0, ONCE_PAGES * PAGE, R, PRIVATE, fd, 0);
        expect(!lib.isError(m), 180);
        for (0..ONCE_PAGES) |page| expect(@as(*const volatile u8, @ptrFromInt(m + page * PAGE + 2)).* == patternByte(page * PAGE + 2), 181); // in the cache
        expect(lib.munmap(m, ONCE_PAGES * PAGE) == 0, 179);
        var ready_pipe: [2]i32 = undefined;
        var hold_pipe: [2]i32 = undefined;
        expect(lib.syscall(Sys.pipe, @intFromPtr(&ready_pipe), 0, 0) == 0 and lib.syscall(Sys.pipe, @intFromPtr(&hold_pipe), 0, 0) == 0, 182);
        const before = freePages();
        var pids: [ONCE_CHILDREN]u64 = undefined;
        for (&pids) |*pid| {
            pid.* = lib.syscall(Sys.fork, 0, 0, 0);
            if (pid.* == 0) {
                _ = lib.close(@intCast(hold_pipe[1])); // its end only the parent's: the children see it close
                const own = mmap(0, ONCE_PAGES * PAGE, R, PRIVATE, fd, 0);
                if (lib.isError(own)) lib.exit(3);
                const bytes: [*]const volatile u8 = @ptrFromInt(own);
                for (0..ONCE_PAGES) |page| {
                    if (bytes[page * PAGE + 2] != patternByte(page * PAGE + 2)) lib.exit(1);
                }
                var one: [1]u8 = .{0};
                _ = lib.syscall(Sys.write, @intCast(ready_pipe[1]), @intFromPtr(&one), 1);
                _ = lib.read(@intCast(hold_pipe[0]), &one); // until the parent has looked
                lib.exit(0);
            }
            expect(!lib.isError(pid.*), 183);
        }
        _ = lib.close(@intCast(hold_pipe[0]));
        var one: [1]u8 = undefined;
        for (0..ONCE_CHILDREN) |_| expect(lib.read(@intCast(ready_pipe[0]), &one) == 1, 184);
        const taken = before -| freePages();
        _ = lib.close(@intCast(hold_pipe[1]));
        for (pids) |pid| expect(wait(pid) == 0, 185);
        _ = lib.close(@intCast(ready_pipe[0]));
        _ = lib.close(@intCast(ready_pipe[1]));
        // Each child: its stack, its page tables, its kernel stack, and
        // pages written since `fork`; with a copy of the file each, eight
        // times 256 pages more.
        if (taken >= ONCE_CHILDREN * ONCE_PAGES / 2) lib.print("filemap: {d} mappings of {d} pages took {d} pages\n", .{ ONCE_CHILDREN, ONCE_PAGES, taken });
        expect(taken < ONCE_CHILDREN * ONCE_PAGES / 2, 186);
        expect(lib.close(fd) == 0 and unlink("once") == 0, 187);
    }
}

// A program run from a file on the volume: its segments mapped from
// the cache's pages (`elf.loadAt`), its data and `.bss` as they are to be.

var exec_data: u64 = 0x1234_5678_9ABC_DEF0;
var exec_bss: [3 * PAGE]u8 = @splat(0);
/// Read-only data, one page of it read: so that the image is larger
/// than what each run takes of its own in any build (a ReleaseFast one
/// is a few pages of code).
export const exec_ballast: [64 * PAGE]u8 = @splat(0x5A);

/// `/test/filemap hold`, run from a copy of it on the volume: its data
/// and `.bss` as linked, written (a copy of the data's page for this
/// process alone), then a byte to standard output and a wait for the
/// end of standard input.
fn holdMode() noreturn {
    if (exec_data != 0x1234_5678_9ABC_DEF0) lib.exit(1);
    for (exec_bss) |b| if (b != 0) lib.exit(2);
    if (@as(*const volatile u8, &exec_ballast[10 * PAGE + 3]).* != 0x5A) lib.exit(4);
    exec_data = 7;
    @memset(&exec_bss, 0xEE);
    var one: [1]u8 = .{0};
    _ = lib.syscall(Sys.write, 1, @intFromPtr(&one), 1);
    _ = lib.read(0, &one);
    lib.exit(if (exec_data == 7 and exec_bss[PAGE] == 0xEE) 0 else 3);
}

/// `prog rerun`: `/test/filemap hold` run in its place.
fn rerunMode() noreturn {
    const args = [_:null]?[*:0]const u8{ "filemap", "hold" };
    const env = [_:null]?[*:0]const u8{};
    _ = lib.syscall(Sys.execve, @intFromPtr("/test/filemap"), @intFromPtr(&args), @intFromPtr(&env));
    lib.exit(5);
}

/// `prog forked`: a child made by `fork` writes a byte to standard output
/// and waits for the end of standard input; this one ends at once.
fn forkedMode() noreturn {
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        var one: [1]u8 = .{0};
        _ = lib.syscall(Sys.write, 1, @intFromPtr(&one), 1);
        while (lib.read(0, &one) > 0) {}
        lib.exit(0);
    }
    lib.exit(if (lib.isError(pid)) 6 else 0);
}

const EXEC_CHILDREN = 8;

fn execParts() void {
    // A copy of this program on the volume.
    const src = open("/test/filemap", O.RDONLY);
    expect(!lib.isError(src), 190);
    const dst = open("prog", O.RDWR | O.CREAT | O.TRUNC);
    expect(!lib.isError(dst) and lib.syscall(Sys.fchmod, dst, 0o755, 0) == 0, 191);
    var size: u64 = 0;
    var image_pages: u64 = 0;
    while (true) {
        const n = lib.read(src, &page_buf);
        expect(!lib.isError(n), 192);
        if (n == 0) break;
        if (size == 0) image_pages = loadPages(page_buf[0..n]);
        expect(pwrite(dst, page_buf[0..n], size) == n, 193);
        size += n;
    }
    expect(image_pages > 32, 188);
    // Open for writing, it is not run (`ETXTBSY`), as on Linux.
    expect(runOnce() == @backingInt(abi.E.TXTBSY), 206);
    expect(lib.close(dst) == 0, 207);
    // Twice: the first round's `execve`s grow the kernel's heap (each
    // reads the program whole, 1.2 MiB, at once), which it keeps; the
    // second is what the programs take.
    _ = runHolders();
    const taken = runHolders();
    // Their writes were their own: the file is as copied.
    const copied = open("prog", O.RDONLY);
    expect(!lib.isError(copied), 208);
    var at: u64 = 0;
    var mine: [PAGE]u8 = undefined;
    while (at < size) : (at += PAGE) {
        const n = pread(src, &mine, at);
        expect(pread(copied, page_buf[0..n], at) == n and std.mem.eql(u8, page_buf[0..n], mine[0..n]), 198);
    }
    _ = lib.close(src);
    _ = lib.close(copied);
    // Each copied whole, the eight took its pages eight times over; each
    // mapping it, its own pages only (data, `.bss`, stack, tables).
    if (taken >= EXEC_CHILDREN * image_pages * 2 / 3) lib.print("filemap: {d} programs of {d} pages took {d} pages\n", .{ EXEC_CHILDREN, image_pages, taken });
    expect(taken < EXEC_CHILDREN * image_pages * 2 / 3, 199);
    busyParts();
    expect(unlink("prog") == 0, 189);
}

/// `prog exit` run in a child: the exit status, 0 if it ran, the error's
/// number if `execve` failed.
fn runOnce() u64 {
    const args = [_:null]?[*:0]const u8{ "prog", "exit" };
    const env = [_:null]?[*:0]const u8{};
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        const r = lib.syscall(Sys.execve, @intFromPtr("prog"), @intFromPtr(&args), @intFromPtr(&env));
        lib.exit(@truncate(~r +% 1));
    }
    expect(!lib.isError(pid), 209);
    return @intCast((wait(pid) >> 8) & 0xFF);
}

/// A program file that a process runs is not written while it does, and
/// one open for writing is not run, as on Linux (`filemap.zig`, "Programs
/// that run from it"); it is read, renamed over and removed all the
/// same. `prog` is this program on the volume, closed.
fn busyParts() void {
    var ready_pipe: [2]i32 = undefined;
    var hold_pipe: [2]i32 = undefined;
    // Running: not opened for writing, nor cut by its path; opened for
    // reading. A process that ends lets it be written again.
    {
        const pid = startHolder("hold", &ready_pipe, &hold_pipe);
        expect(open("prog", O.WRONLY) == lib.err(.TXTBSY), 210);
        expect(open("prog", O.RDWR | O.TRUNC) == lib.err(.TXTBSY), 211);
        expect(lib.syscall(Sys.truncate, @intFromPtr("prog"), 0, 0) == lib.err(.TXTBSY), 212);
        const r = open("prog", O.RDONLY);
        expect(!lib.isError(r) and lib.close(r) == 0, 213);
        stopHolder(pid, &ready_pipe, &hold_pipe, 214);
        const w = open("prog", O.WRONLY);
        expect(!lib.isError(w) and lib.close(w) == 0, 215);
    }
    // One that runs another program (`execve` again) lets it be written:
    // `prog rerun` runs `/test/filemap hold`.
    {
        const pid = startHolder("rerun", &ready_pipe, &hold_pipe);
        const w = open("prog", O.WRONLY);
        expect(!lib.isError(w) and lib.close(w) == 0, 216);
        stopHolder(pid, &ready_pipe, &hold_pipe, 217);
    }
    // A child made by `fork` runs it too: `prog forked` forks a child that
    // waits, and ends. While the child is there, the file is not written;
    // once it has ended (the ready pipe's last writer gone), it is.
    {
        const pid = startHolder("forked", &ready_pipe, &hold_pipe);
        expect(wait(pid) == 0, 218);
        expect(open("prog", O.WRONLY) == lib.err(.TXTBSY), 219);
        _ = lib.close(@intCast(hold_pipe[1]));
        _ = lib.close(@intCast(ready_pipe[1]));
        var one: [1]u8 = undefined;
        expect(lib.read(@intCast(ready_pipe[0]), &one) == 0, 220);
        _ = lib.close(@intCast(ready_pipe[0]));
        const w = open("prog", O.WRONLY);
        expect(!lib.isError(w) and lib.close(w) == 0, 221);
    }
    // Running, a new file is renamed over it (how a package manager
    // replaces a program), and the one that runs goes on.
    {
        const pid = startHolder("hold", &ready_pipe, &hold_pipe);
        const fd = open("prog.new", O.WRONLY | O.CREAT | O.TRUNC);
        expect(!lib.isError(fd) and pwrite(fd, "new", 0) == 3 and lib.close(fd) == 0, 222);
        expect(lib.syscall(Sys.rename, @intFromPtr("prog.new"), @intFromPtr("prog"), 0) == 0, 223);
        stopHolder(pid, &ready_pipe, &hold_pipe, 224);
    }
}

/// `prog <mode>` started in a child, its standard input the end of
/// `hold_pipe` to wait on and its standard output `ready_pipe`, which
/// it has written a byte to when this returns.
fn startHolder(mode: [*:0]const u8, ready_pipe: *[2]i32, hold_pipe: *[2]i32) u64 {
    expect(lib.syscall(Sys.pipe, @intFromPtr(ready_pipe), 0, 0) == 0 and lib.syscall(Sys.pipe, @intFromPtr(hold_pipe), 0, 0) == 0, 225);
    const args = [_:null]?[*:0]const u8{ "prog", mode };
    const env = [_:null]?[*:0]const u8{};
    const pid = lib.syscall(Sys.fork, 0, 0, 0);
    if (pid == 0) {
        _ = lib.close(@intCast(hold_pipe[1]));
        _ = lib.close(@intCast(ready_pipe[0]));
        _ = lib.syscall(Sys.dup2, @intCast(hold_pipe[0]), 0, 0);
        _ = lib.syscall(Sys.dup2, @intCast(ready_pipe[1]), 1, 0);
        _ = lib.syscall(Sys.execve, @intFromPtr("prog"), @intFromPtr(&args), @intFromPtr(&env));
        lib.exit(99);
    }
    expect(!lib.isError(pid), 226);
    _ = lib.close(@intCast(hold_pipe[0]));
    var one: [1]u8 = undefined;
    expect(lib.read(@intCast(ready_pipe[0]), &one) == 1, 227);
    return pid;
}

/// The child `startHolder` started let go of, and its exit status 0.
fn stopHolder(pid: u64, ready_pipe: *[2]i32, hold_pipe: *[2]i32, check: u64) void {
    _ = lib.close(@intCast(hold_pipe[1]));
    expect(wait(pid) == 0, check);
    _ = lib.close(@intCast(ready_pipe[0]));
    _ = lib.close(@intCast(ready_pipe[1]));
}

/// `prog hold` run `EXEC_CHILDREN` times at once: the pages the machine
/// had less while all of them ran.
fn runHolders() u64 {
    var ready_pipe: [2]i32 = undefined;
    var hold_pipe: [2]i32 = undefined;
    expect(lib.syscall(Sys.pipe, @intFromPtr(&ready_pipe), 0, 0) == 0 and lib.syscall(Sys.pipe, @intFromPtr(&hold_pipe), 0, 0) == 0, 194);
    const args = [_:null]?[*:0]const u8{ "prog", "hold" };
    const env = [_:null]?[*:0]const u8{};
    const before = freePages();
    var pids: [EXEC_CHILDREN]u64 = undefined;
    for (&pids) |*pid| {
        pid.* = lib.syscall(Sys.fork, 0, 0, 0);
        if (pid.* == 0) {
            _ = lib.close(@intCast(hold_pipe[1])); // its end only the parent's: the children see it close
            _ = lib.syscall(Sys.dup2, @intCast(hold_pipe[0]), 0, 0);
            _ = lib.syscall(Sys.dup2, @intCast(ready_pipe[1]), 1, 0);
            _ = lib.syscall(Sys.execve, @intFromPtr("prog"), @intFromPtr(&args), @intFromPtr(&env));
            lib.exit(99);
        }
        expect(!lib.isError(pid.*), 195);
    }
    _ = lib.close(@intCast(hold_pipe[0]));
    var one: [1]u8 = undefined;
    for (0..EXEC_CHILDREN) |_| expect(lib.read(@intCast(ready_pipe[0]), &one) == 1, 196);
    const taken = before -| freePages();
    _ = lib.close(@intCast(hold_pipe[1]));
    for (pids) |pid| expect(wait(pid) == 0, 197);
    _ = lib.close(@intCast(ready_pipe[0]));
    _ = lib.close(@intCast(ready_pipe[1]));
    return taken;
}

/// The pages the `PT_LOAD` segments of the ELF file starting with
/// `head` take in memory.
fn loadPages(head: []const u8) u64 {
    const phoff = std.mem.readInt(u64, head[0x20..0x28], .little);
    const phnum = std.mem.readInt(u16, head[0x38..0x3A], .little);
    var pages: u64 = 0;
    for (0..phnum) |i| {
        const ph = head[phoff + i * 56 ..][0..56];
        if (std.mem.readInt(u32, ph[0..4], .little) != 1) continue;
        const vaddr = std.mem.readInt(u64, ph[16..24], .little);
        const memsz = std.mem.readInt(u64, ph[40..48], .little);
        pages += (std.mem.alignForward(u64, vaddr + memsz, PAGE) - std.mem.alignBackward(u64, vaddr, PAGE)) / PAGE;
    }
    return pages;
}
